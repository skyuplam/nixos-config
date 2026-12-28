#!/bin/bash
# Root-only, on tlamini: seal an adapted, shut-down Tart VM as the root-owned
# base that every run is cloned from.
# Usage: fleet-darwin-seal <source-tart-vm-dir> [state-dir]
# The source is an absolute path, owned by root or by the user who runs sudo.
set -euo pipefail
export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022

fail() {
  echo "fleet-darwin-seal: $1" >&2
  exit 1
}

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: fleet-darwin-seal <source-tart-vm-dir> [state-dir]" >&2
  exit 2
fi
[[ $(id -u) == 0 ]] || fail "must run as root"
source_dir=$1
state=${2:-/var/lib/fleet-darwin}

# The rule of tlaminiDarwinVm.stateDir.
state_re='^/var/lib/[a-z0-9][a-z0-9._-]{0,46}$'
[[ $state =~ $state_re ]] || fail "the state directory must be a directory directly under /var/lib"

# Only the files Tart needs: control.sock, vsock-*.sock and saved state stay behind.
files=(config.json disk.img nvram.bin)
# Refuse any path component, from / down, that someone other than root could
# change. Components that do not exist yet are created by root below.
# With a second argument, for the source only, that uid may own components too,
# and they may have `deny` ACL entries, which grant nothing: macOS puts one on
# every home folder.
assert_safe_dir_chain() {
  local target=$1 source_uid=${2:-} current="" part info mode listing owner entry
  local deny_re='^ *[0-9]+: [^ ]+( inherited)? deny [a-z_,]+$'
  local -a parts
  # Apple's own /var -> private/var is the only symlink that is followed.
  if [[ $target == /var/* && -L /var && $(readlink /var) == private/var ]]; then
    target=/private$target
  fi
  IFS=/ read -r -a parts <<<"${target#/}"
  for part in "" "${parts[@]}"; do
    current=${current%/}/$part
    [[ ! -L $current ]] || fail "$current is a symlink"
    [[ -e $current ]] || return 0
    [[ -d $current ]] || fail "$current is not a directory"
    info=$(stat -f '%u %Lp' "$current") || fail "cannot stat $current"
    owner=${info%% *}
    [[ $owner == 0 || (-n $source_uid && $owner == "$source_uid") ]] || fail "$current is not owned by root"
    mode=${info##* }
    [[ $mode =~ ^[0-7]+$ ]] || fail "cannot read the mode of $current"
    (((8#$mode & 8#022) == 0)) || fail "$current is group or world writable"
    listing=$(ls -lde "$current") || fail "cannot list $current"
    # An ACL shows as `+`, or only as extra lines when the entry also has `@`.
    if [[ ${listing%% *} == *+ || $listing == *$'\n'* ]]; then
      [[ -n $source_uid && $listing == *$'\n'* ]] || fail "$current has an ACL"
      while IFS= read -r entry; do
        [[ $entry =~ $deny_re ]] || fail "$current has an ACL that is not deny-only"
      done <<<"${listing#*$'\n'}"
    fi
  done
}

# sudo names the invoking user; without it only a root-owned source is accepted.
source_uid=${SUDO_UID:-0}
[[ $source_uid =~ ^[0-9]+$ ]] || fail "SUDO_UID is not a number"
[[ $source_dir == /* && $source_dir/ != */./* && $source_dir/ != */../* ]] \
  || fail "the source must be an absolute path without . or .. components"
[[ -d $source_dir && ! -L $source_dir ]] || fail "the source is not a plain directory"
for name in "${files[@]}"; do
  [[ -f $source_dir/$name && ! -L $source_dir/$name ]] || fail "the source lacks a regular $name"
done
assert_safe_dir_chain "$source_dir" "$source_uid"
# A running Tart VM listens on control.sock; a stopped one may leave it behind.
if [[ -e $source_dir/control.sock || -L $source_dir/control.sock ]]; then
  [[ -S $source_dir/control.sock && ! -L $source_dir/control.sock ]] \
    || fail "control.sock in the source is not a socket"
  # Connect by relative name: the full path may exceed the sun_path limit.
  probe=0
  (cd -- "$source_dir" || exit 2
    exec /usr/bin/perl -MSocket -e '
    socket(my $s, PF_UNIX, SOCK_STREAM, 0) or exit 2;
    connect($s, sockaddr_un("control.sock")) and exit 0;
    exit($!{ECONNREFUSED} || $!{ENOENT} ? 1 : 2);
  ') || probe=$?
  ((probe != 0)) || fail "the source VM is running; shut it down first"
  ((probe == 1)) || fail "cannot tell whether the source VM is running"
fi

# Owned by root and writable by nobody else.
require_root_only() {
  local info mode
  [[ -d $1 && ! -L $1 ]] || fail "$1 is not a plain directory"
  info=$(stat -f '%u %Lp' "$1") || fail "cannot stat $1"
  [[ ${info%% *} == 0 ]] || fail "$1 is not owned by root"
  mode=${info##* }
  (((8#$mode & 8#022) == 0)) || fail "$1 is group or world writable"
}

vms=$state/tart-home/vms
for dir in "$state" "$state/tart-home" "$vms"; do
  assert_safe_dir_chain "$dir"
  if [[ ! -e $dir && ! -L $dir ]]; then
    install -d -m 0755 -o root -g wheel "$dir"
  fi
  require_root_only "$dir"
done

base=$vms/fleet-darwin-base
[[ ! -L $base ]] || fail "$base is a symlink"
staged=$(mktemp -d "$vms/.fleet-darwin-base.XXXXXX")
trap 'rm -rf -- "$staged"' EXIT
# The source may belong to an unprivileged user, so no pathname is resolved
# again after its check: open the directory once, fchdir to it, open each file
# once without following a symlink, and copy from the descriptor that fstat saw.
/usr/bin/perl -e '
  use strict;
  use warnings;
  use Fcntl qw(:DEFAULT O_NOFOLLOW :mode);
  my ($source, $staged, $invoker, @names) = @ARGV;
  sysopen(my $dir, $source, O_RDONLY | O_NOFOLLOW) or die "cannot open the source: $!\n";
  my @info = stat($dir) or die "cannot stat the source: $!\n";
  die "the source is not a directory\n" unless S_ISDIR($info[2]);
  my $owner = $info[4];
  die "the source is not owned by root or the invoking user\n" unless $owner == 0 || $owner == $invoker;
  die "the source is group or world writable\n" if $info[2] & 022;
  chdir($dir) or die "cannot enter the source: $!\n";
  my $block = 1 << 20;
  my $zero = "\0" x $block;
  for my $name (@names) {
    # O_NONBLOCK: opening a FIFO must not hang.
    sysopen(my $in, $name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or die "cannot open $name: $!\n";
    my @file = stat($in) or die "cannot stat $name: $!\n";
    die "$name is not a regular file\n" unless S_ISREG($file[2]);
    die "$name must have exactly one link\n" unless $file[3] == 1;
    die "$name and the source have different owners\n" unless $file[4] == $owner;
    sysopen(my $out, "$staged/$name", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)
      or die "cannot create $name: $!\n";
    my $size = 0;
    while (1) {
      my $got = sysread($in, my $chunk, $block);
      die "cannot read $name: $!\n" unless defined $got;
      last unless $got;
      $size += $got;
      # Seek over zero blocks, so that the sparse disk image stays sparse.
      if ($chunk eq substr($zero, 0, $got)) {
        sysseek($out, $got, 1) or die "cannot seek in $name: $!\n";
        next;
      }
      my $done = 0;
      while ($done < $got) {
        my $wrote = syswrite($out, $chunk, $got - $done, $done);
        die "cannot write $name: $!\n" unless $wrote;
        $done += $wrote;
      }
    }
    truncate($out, $size) or die "cannot set the size of $name: $!\n";
    close($out) or die "cannot close $name: $!\n";
  }
' "$source_dir" "$staged" "$source_uid" "${files[@]}" || fail "cannot copy the source"
chown -R root:wheel "$staged"
# Drops any ACL that the new files inherited.
chmod -R -N "$staged"
# Only root reads the base: vmctl-root clones it and gives the clone to vmUser.
chmod 0700 "$staged"
chmod 0600 "$staged/config.json" "$staged/disk.img" "$staged/nvram.bin"

# A directory cannot be renamed over a non-empty one, so move the old base aside.
# The host refuses to start a VM in the moment without a base.
old=
if [[ -e $base ]]; then
  assert_safe_dir_chain "$base"
  require_root_only "$base"
  old=$(mktemp -d "$vms/.fleet-darwin-old.XXXXXX")
  mv "$base" "$old/base"
fi
if ! mv "$staged" "$base"; then
  [[ -z $old ]] || mv "$old/base" "$base"
  fail "cannot install the new base"
fi
[[ -z $old ]] || rm -rf -- "$old"

digest=$(shasum -a 256 "$base/config.json" | awk '{ print $1 }')
printf 'sealed %s\nconfig.json sha256: %s\n' "$base" "$digest"
