#!/bin/bash
# Root LaunchDaemon inside the macOS guest, run on every boot. It serves SSH for
# one boot only: it takes this boot's host key from the FLEETKEY disk, unmounts
# and zero-wipes that disk, checks the read-only FLEETRT runtime, then starts the
# vsock bridge. Every failed check leaves the guest without sshd.
set -euo pipefail
export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

SENTINEL=/private/var/db/fleet-darwin-booted
RUN_DIR=/private/var/run/fleet-sshd
RUNTIME=/Volumes/FLEETRT
BRIDGE=/usr/local/libexec/fleet-darwin/vsock-sshd-bridge

fail() {
  echo "fleet-darwin-boot: $1" >&2
  exit 1
}

[[ $(id -u) == 0 ]] || fail "must run as root"

# A second boot of the same disk is a guest reboot: treat the VM as dead.
if [[ -e $SENTINEL || -L $SENTINEL ]]; then
  fail "$SENTINEL exists; refusing to start sshd after a guest reboot"
fi
(set -C && : >"$SENTINEL") || fail "cannot create $SENTINEL"
sync

# Print "<volume> <whole disk> [<APFS physical store>]" for the one volume with
# this label, from a single `diskutil list`. macOS ships perl with JSON::PP.
find_volume() {
  diskutil list -plist 2>/dev/null \
    | plutil -convert json -o - - 2>/dev/null \
    | /usr/bin/perl -MJSON::PP -e '
        my $label = shift;
        local $/;
        my $list = decode_json(<STDIN>);
        my @found;
        for my $disk (@{ $list->{AllDisksAndPartitions} || [] }) {
          my @stores = map { $_->{DeviceIdentifier} // $_->{APFSPhysicalStore} // "" }
            @{ $disk->{APFSPhysicalStores} || [] };
          for my $volume (@{ $disk->{APFSVolumes} || [] }, @{ $disk->{Partitions} || [] }) {
            next unless ($volume->{VolumeName} // "") eq $label;
            # An APFS volume without exactly one known store fails closed.
            exit 1 if $disk->{APFSVolumes} && (@stores != 1 || $stores[0] eq "");
            push @found, [$volume->{DeviceIdentifier} // "", $disk->{DeviceIdentifier} // "", @stores];
          }
        }
        exit 1 unless @found == 1 && @{ $found[0] } <= 3;
        print "@{ $found[0] }\n";
      ' "$1"
}

wait_for_volume() {
  local deadline=$((SECONDS + 30)) found
  while ((SECONDS < deadline)); do
    if found=$(find_volume "$1"); then
      printf '%s\n' "$found"
      return 0
    fi
    sleep 0.5
  done
  return 1
}

# Exactly one mount at the path, and it is read-only.
require_read_only() {
  mount | awk -v point="$1" '
    index($0, " on " point " (") { found++; if ($0 ~ /[(, ]read-only[,)]/) readonly++ }
    END { exit !(found == 1 && readonly == 1) }
  ' || fail "$1 is not mounted read-only"
}

# Overwrite a whole device with zeros, then read it back. Its size comes from the
# file or the disk ioctls; an unknown size must end in ENOSPC within 128 MiB.
wipe_device() {
  /usr/bin/perl -e '
    use strict;
    use warnings;
    use Fcntl qw(O_RDWR O_NOFOLLOW);
    use IO::Handle;
    sysopen(my $disk, $ARGV[0], O_RDWR | O_NOFOLLOW) or die "open: $!\n";
    my $size;
    if (-f $disk) {
      $size = -s _;
    } else {
      # DKIOCGETBLOCKSIZE and DKIOCGETBLOCKCOUNT of <sys/disk.h>.
      my ($block, $count) = ("\0" x 4, "\0" x 8);
      $size = unpack("L", $block) * unpack("Q", $count)
        if ioctl($disk, 0x40046418, $block) && ioctl($disk, 0x40086419, $count);
    }
    my ($min, $max) = (65536, 128 * 1024 * 1024);
    die "unexpected size $size\n" if defined $size && ($size < $min || $size > $max);
    my $limit = $size // $max;
    my $zero = "\0" x $min;
    my ($done, $full) = (0, 0);
    while ($done < $limit) {
      my $wrote = syswrite($disk, $zero, $limit - $done < $min ? $limit - $done : $min);
      if (!defined $wrote) {
        # Any other error, such as EACCES, EROFS, EPERM or EBUSY, fails.
        die "write at $done: $!\n" unless !defined $size && $!{ENOSPC} && $done >= $min;
        $full = 1;
        last;
      }
      die "write at $done: nothing was written\n" unless $wrote;
      $done += $wrote;
    }
    die "no end of the device within $max bytes\n" unless defined $size || $full;
    $disk->sync or die "fsync: $!\n";
    sysseek($disk, 0, 0) or die "seek: $!\n";
    my $seen = 0;
    while ($seen < $done) {
      my $got = sysread($disk, my $chunk, $done - $seen < $min ? $done - $seen : $min);
      die "cannot read back at $seen\n" unless $got;
      die "not zero after the wipe at $seen\n" if $chunk =~ tr/\0//c;
      $seen += $got;
    }
  ' "$1"
}

disk_re='^disk[0-9]+$'
slice_re='^(disk[0-9]+)(s[0-9]+)+$'
key_volume=$(wait_for_volume FLEETKEY) || fail "FLEETKEY volume not found"
read -r key_name key_disk key_phys <<<"$key_volume"
[[ $key_name =~ $slice_re ]] || fail "unexpected FLEETKEY volume name"
[[ $key_disk =~ $disk_re ]] || fail "unexpected FLEETKEY disk name"
key_dev=/dev/$key_name
# The disks whose raw sectors hold the key: the volume's (an APFS container)
# and the one under its physical store. The latter, or else the former, is the
# backing device of the whole image.
key_disks=("$key_disk")
backing_disk=$key_disk
if [[ -n $key_phys ]]; then
  [[ $key_phys =~ $slice_re ]] || fail "unexpected FLEETKEY physical store"
  backing_disk=${BASH_REMATCH[1]}
  [[ $backing_disk == "$key_disk" ]] || key_disks+=("$backing_disk")
fi

key_mount=$(mktemp -d /private/var/run/fleet-key.XXXXXX)
# mount and umount go straight to the kernel: `diskutil mount` and `unmount`
# deadlock against diskarbitrationd this early in boot.
trap 'umount -f "$key_mount" >/dev/null 2>&1 || true' EXIT
umount -f "$key_dev" >/dev/null 2>&1 || true
mount -t apfs -o rdonly,nobrowse "$key_dev" "$key_mount" >/dev/null
require_read_only "$key_mount"

for name in ssh_host_ed25519_key ssh_host_ed25519_key.pub boot_id; do
  [[ -f $key_mount/$name && ! -L $key_mount/$name ]] || fail "FLEETKEY lacks $name"
done
rm -rf -- "$RUN_DIR"
# Not `install`: on a fresh macOS it is a shim for the absent developer tools.
mkdir -p "$RUN_DIR"
chown root:wheel "$RUN_DIR"
chmod 0755 "$RUN_DIR"
for name in ssh_host_ed25519_key ssh_host_ed25519_key.pub boot_id; do
  cp -- "$key_mount/$name" "$RUN_DIR/$name"
  chown root:wheel "$RUN_DIR/$name"
done
chmod 0600 "$RUN_DIR/ssh_host_ed25519_key"
chmod 0644 "$RUN_DIR/ssh_host_ed25519_key.pub" "$RUN_DIR/boot_id"

# Unmount FLEETKEY before any SSH session exists.
umount -f "$key_mount" >/dev/null || fail "cannot unmount FLEETKEY"
trap - EXIT
rmdir "$key_mount"
for disk in "${key_disks[@]}"; do
  [[ -e /dev/$disk ]] || continue
  # Failures are ignored here: the mount table check below fails closed.
  for sdev in "/dev/$disk" "/dev/${disk}s"[0-9]*; do
    [[ -e $sdev ]] || continue
    umount -f "$sdev" >/dev/null 2>&1 || true
  done
done
mounts=$(mount) || fail "cannot read the mount table"
[[ $mounts != *" on $key_mount ("* && $mounts != *FLEETKEY* ]] || fail "FLEETKEY is still mounted"
for disk in "${key_disks[@]}"; do
  [[ $'\n'$mounts != *$'\n'"/dev/$disk on "* && $'\n'$mounts != *$'\n'"/dev/${disk}s"[0-9]* ]] \
    || fail "the FLEETKEY disk $disk is still mounted"
done
# A virtio block device cannot be ejected: destroy the key and every other byte
# on it before any SSH session exists. The raw device bypasses the buffer cache.
if [[ -e /dev/$backing_disk ]]; then
  wipe_dev=/dev/r$backing_disk
  [[ -e $wipe_dev ]] || wipe_dev=/dev/$backing_disk
  wipe_device "$wipe_dev" || fail "cannot wipe the FLEETKEY disk $backing_disk"
fi
# A disk that stays attached must not be readable except by root.
for disk in "${key_disks[@]}"; do
  for node in "/dev/$disk" "/dev/r$disk" "/dev/${disk}s"[0-9]* "/dev/r${disk}s"[0-9]*; do
    [[ -e $node ]] || continue
    chown root:wheel "$node" || fail "cannot change the owner of $node"
    chmod 0600 "$node" || fail "cannot change the mode of $node"
    [[ $(stat -f '%u:%Lp' "$node") == 0:600 ]] || fail "$node is not restricted to root"
  done
done

runtime_volume=$(wait_for_volume FLEETRT) || fail "FLEETRT volume not found"
read -r runtime_name _ <<<"$runtime_volume"
[[ $runtime_name =~ $slice_re ]] || fail "unexpected FLEETRT volume name"
runtime_dev=/dev/$runtime_name
umount -f "$runtime_dev" >/dev/null 2>&1 || true
[[ ! -L $RUNTIME ]] || fail "$RUNTIME is a symlink"
mkdir -p "$RUNTIME"
chown root:wheel "$RUNTIME"
chmod 0755 "$RUNTIME"
mount -t apfs -o rdonly,nobrowse "$runtime_dev" "$RUNTIME" >/dev/null
require_read_only "$RUNTIME"
# The entrypoints of pi-worker-shim-exec; the host checked the whole tree.
for file in \
  bin/bun \
  share/pi-config/fleet/worker-shim/main.ts \
  share/pi-config/fleet/cli/bunfig.toml; do
  [[ -f $RUNTIME/$file && ! -L $RUNTIME/$file ]] || fail "FLEETRT lacks $file"
done
[[ -x $RUNTIME/bin/bun ]] || fail "FLEETRT bin/bun is not executable"

# Containment, checked here as well as on the host: only loopback and
# link-local addresses, and no default route. The one exception is the link-local,
# interface-scoped IPv6 default that macOS itself adds for each utun interface.
interfaces=$(/sbin/ifconfig -a) || fail "cannot list the network interfaces"
[[ -n $interfaces ]] || fail "the network interface list is empty"
printf '%s\n' "$interfaces" | awk '
  $1 == "inet" && $2 !~ /^(127\.|169\.254\.)/ { bad = 1 }
  $1 == "inet6" {
    address = tolower($2)
    sub(/%.*/, "", address)
    if (address != "::1" && address !~ /^fe[89ab][0-9a-f]:/) bad = 1
  }
  END { exit bad }
' || fail "the guest has a routable network address"
routes=$(/usr/sbin/netstat -rn) || fail "cannot list the routes"
[[ -n $routes ]] || fail "the route list is empty"
printf '%s\n' "$routes" | awk '
  $1 == "default" && $2 ~ /^fe80::%utun[0-9]+$/ && $3 ~ /I/ && $4 ~ /^utun[0-9]+$/ && substr($2, 8) == $4 { next }
  $1 == "default" || $1 == "0.0.0.0" || $1 == "0.0.0.0/0" || $1 == "::" || $1 == "::/0" { bad = 1 }
  END { exit bad }
' || fail "the guest has a default route"

exec "$BRIDGE" 2222
