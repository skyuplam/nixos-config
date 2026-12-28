#!/bin/bash
# One-time adaptation, run as root INSIDE a fresh macOS guest before sealing.
# Usage: sudo bash fleet-darwin-adapt.sh --forbid-key-file <path>... \
#   <guest-user> <authorized-key-file> <kit-dir>
# Each --forbid-key-file holds public keys that must not be the worker key (the
# VM control and relay keys, and tlamini's agent, admin and fleet-worker keys);
# at least one is required. The kit holds vsock-sshd-bridge (built for macOS) and
# fleet-darwin-boot.sh.
set -euo pipefail
export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022

LIBEXEC=/usr/local/libexec/fleet-darwin
PLIST=/Library/LaunchDaemons/com.fleet.darwin.boot.plist

fail() {
  echo "fleet-darwin-adapt: $1" >&2
  exit 1
}

usage() {
  echo "usage: sudo bash fleet-darwin-adapt.sh --forbid-key-file <path> [--forbid-key-file <path>]... <guest-user> <authorized-key-file> <kit-dir>" >&2
  exit 2
}

[[ $(id -u) == 0 ]] || fail "must run as root"
forbid_files=()
while [[ ${1-} == --forbid-key-file ]]; do
  [[ $# -ge 2 ]] || usage
  forbid_files+=("$2")
  shift 2
done
[[ $# -eq 3 ]] || usage
guest_user=$1
key_file=$2
kit_dir=$3

user_re='^[a-z_][a-z0-9_.-]{0,31}$'
[[ $guest_user =~ $user_re && $guest_user != root ]] || fail "invalid guest user"
id "$guest_user" >/dev/null 2>&1 || fail "the guest user does not exist"
groups=$(id -Gn "$guest_user") || fail "cannot determine the groups of the guest user"
case " $groups " in
  *" admin "*) fail "the guest user must not be in the admin group" ;;
esac

[[ -f $key_file && ! -L $key_file ]] || fail "the authorized key file is not a regular file"
# The sentinel keeps every trailing newline, so that only one is accepted.
key_text=$(cat -- "$key_file" && printf x) || fail "cannot read the authorized key file"
key_text=${key_text%x}
key_text=${key_text%$'\n'}
key_re='^(ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42})( [^[:cntrl:]]*)?$'
[[ $key_text =~ $key_re ]] || fail "the authorized key file must hold exactly one ssh-ed25519 public key"
public_key=${BASH_REMATCH[1]}

# Every non-comment line must hold a key, so that a typo cannot skip the check.
forbidden_re='(^|[[:space:]])(ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42})($|[[:space:]])'
((${#forbid_files[@]} > 0)) || fail "at least one --forbid-key-file is required"
for forbid_file in "${forbid_files[@]}"; do
  [[ -f $forbid_file && ! -L $forbid_file ]] || fail "a forbidden key file is not a regular file"
  forbidden_count=0
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line =~ $forbidden_re ]] || fail "a forbidden key file has a line without an ssh-ed25519 public key"
    [[ ${BASH_REMATCH[2]} != "$public_key" ]] || fail "the worker key must differ from every forbidden key"
    forbidden_count=$((forbidden_count + 1))
  done <"$forbid_file"
  ((forbidden_count > 0)) || fail "a forbidden key file holds no public key"
done

for name in vsock-sshd-bridge fleet-darwin-boot.sh; do
  [[ -f $kit_dir/$name ]] || fail "the kit lacks $name"
done

echo "Type FLEET-DARWIN-BASE to confirm adapting this guest:"
read -r confirm || confirm=
[[ $confirm == FLEET-DARWIN-BASE ]] || fail "aborted"

install -d -m 0755 -o root -g wheel "$LIBEXEC"
install -m 0755 -o root -g wheel "$kit_dir/vsock-sshd-bridge" "$LIBEXEC/vsock-sshd-bridge"
install -m 0755 -o root -g wheel "$kit_dir/fleet-darwin-boot.sh" "$LIBEXEC/fleet-darwin-boot.sh"

cat >"$LIBEXEC/pi-worker-shim-exec" <<'SHIM_EOF'
#!/bin/bash
# The only command of the fleet SSH key. SSH_ORIGINAL_COMMAND is never read.
set -euo pipefail
if [[ $# -ne 0 ]]; then
  echo "pi-worker-shim-exec: no arguments are accepted" >&2
  exit 1
fi
cd /var/empty
exec /Volumes/FLEETRT/bin/bun --no-env-file --no-install \
  --config=/Volumes/FLEETRT/share/pi-config/fleet/cli/bunfig.toml \
  /Volumes/FLEETRT/share/pi-config/fleet/worker-shim/main.ts --stdio --darwin-vm
SHIM_EOF
chown root:wheel "$LIBEXEC/pi-worker-shim-exec"
chmod 0755 "$LIBEXEC/pi-worker-shim-exec"

# Root-owned, so that the guest user cannot change them.
printf 'restrict %s\n' "$public_key" >/etc/ssh/fleet_authorized_keys
chown root:wheel /etc/ssh/fleet_authorized_keys
chmod 0644 /etc/ssh/fleet_authorized_keys

cat >/etc/ssh/fleet_sshd_config <<SSHD_EOF
# Used only by \`sshd -i\` behind vsock-sshd-bridge. No SFTP subsystem.
HostKey /private/var/run/fleet-sshd/ssh_host_ed25519_key
AuthorizedKeysFile /etc/ssh/fleet_authorized_keys
AllowUsers ${guest_user}
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitTTY no
PermitUserEnvironment no
PermitUserRC no
DisableForwarding yes
AllowTcpForwarding no
AllowAgentForwarding no
X11Forwarding no
MaxSessions 1
# Keeps a live, quiet session above the bridge's idle timeout.
ClientAliveInterval 60
ClientAliveCountMax 3
ForceCommand ${LIBEXEC}/pi-worker-shim-exec
SSHD_EOF
chown root:wheel /etc/ssh/fleet_sshd_config
chmod 0644 /etc/ssh/fleet_sshd_config

cat >"$PLIST" <<'PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.fleet.darwin.boot</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/libexec/fleet-darwin/fleet-darwin-boot.sh</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
  <key>StandardOutPath</key>
  <string>/private/var/log/fleet-darwin-boot.log</string>
  <key>StandardErrorPath</key>
  <string>/private/var/log/fleet-darwin-boot.log</string>
</dict>
</plist>
PLIST_EOF
chown root:wheel "$PLIST"
chmod 0644 "$PLIST"

# No stock sshd, so that the guest listens on no TCP port.
launchctl disable system/com.openssh.sshd || fail "cannot disable com.openssh.sshd"
launchctl bootout system/com.openssh.sshd 2>/dev/null || true
if launchctl print system/com.openssh.sshd >/dev/null 2>&1; then
  fail "com.openssh.sshd is still loaded"
fi

# The first boot of every clone must find no sentinel.
rm -f -- /private/var/db/fleet-darwin-booted /private/var/log/fleet-darwin-boot.log

echo "Adapted. Shut down now with: sudo shutdown -h now"
