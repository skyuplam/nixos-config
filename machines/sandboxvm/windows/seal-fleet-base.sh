#!/usr/bin/env bash
# Host helper that turns a COPY of golden.raw into the sealed fleet-windows
# base image. golden.raw is only ever read.
#
#   prepare  copy golden.raw to <work>/adapt.raw and build <work>/kit.iso
#            (then run fleet-adapt.ps1 inside the copy, under QEMU)
#   seal     publish the adapted copy as base.raw, root:root 0400
#
# Under sudo, everything written into <work> is written as the invoking user:
# root never writes into a directory that user controls.
set -euo pipefail
# A failure inside $(...) must not yield an empty hash or key.
shopt -s inherit_errexit
umask 077
export LC_ALL=C

readonly default_golden=/var/lib/sandboxvm/pi-agent-win/golden.raw
readonly default_dest=/var/lib/sandboxvm/fleet-windows/base.raw
readonly ed25519_re='^(ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43})( [ -~]*)?$'
readonly octet_re='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
readonly ipv4_re="^($octet_re\\.){3}$octet_re\$"

# Command prefix that drops to the invoking user (empty when not under sudo).
run_as=()
# Partial output removed on exit.
partial=""

die() {
  printf 'seal-fleet-base: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat >&2 <<'USAGE'
usage: seal-fleet-base.sh prepare --work DIR --authorized-key-file FILE
                          (--pinned-host-key KEY | --pinned-host-key-file FILE)
                          --mac XX:XX:XX:XX:XX:XX --guest-ip IPV4 --host-ip IPV4
                          [--prefix 1..32] [--agent-user NAME] [--golden FILE]
       seal-fleet-base.sh seal --work DIR [--golden FILE] [--dest FILE] [--force]
USAGE
  exit 2
}

as_owner() {
  "${run_as[@]}" "$@"
}

cleanup() {
  if [[ -n $partial ]]; then
    as_owner rm -f -- "$partial"
  fi
}
trap cleanup EXIT

require_commands() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null ||
      die "missing command: $cmd (try: nix shell nixpkgs#jq nixpkgs#xorriso)"
  done
}

check_golden() {
  [[ -f $1 && ! -L $1 ]] || die "golden image $1 must be a regular file, not a symlink (is sudo needed to read it?)"
}

hash_of() {
  local sum
  sum=$(sha256sum <"$1")
  printf '%s' "${sum%% *}"
}

# Prints a small public-key file without its trailing newline. The content is
# never echoed in errors: it could be a private key passed by mistake.
read_key_file() {
  [[ -f $1 ]] || die "key file $1 is not a regular file"
  (($(stat -L -c %s -- "$1") <= 4096)) || die "key file $1 is too large for a public key"
  cat -- "$1"
}

prepare() {
  local golden=$default_golden work="" key_file="" pinned="" pinned_file=""
  local mac="" guest_ip="" host_ip="" prefix=24 agent_user=pi-agent
  while (($#)); do
    (($# >= 2)) || usage
    case $1 in
      --golden) golden=$2 ;;
      --work) work=$2 ;;
      --authorized-key-file) key_file=$2 ;;
      --pinned-host-key) pinned=$2 ;;
      --pinned-host-key-file) pinned_file=$2 ;;
      --mac) mac=$2 ;;
      --guest-ip) guest_ip=$2 ;;
      --host-ip) host_ip=$2 ;;
      --prefix) prefix=$2 ;;
      --agent-user) agent_user=$2 ;;
      *) usage ;;
    esac
    shift 2
  done
  [[ -n $work && -n $key_file && -n $mac && -n $guest_ip && -n $host_ip ]] || usage
  if [[ -n $pinned && -n $pinned_file ]] || [[ -z $pinned && -z $pinned_file ]]; then
    die "give exactly one of --pinned-host-key and --pinned-host-key-file"
  fi

  require_commands jq xorriso sha256sum stat realpath

  local authorized_key
  authorized_key=$(read_key_file "$key_file")
  [[ $authorized_key =~ $ed25519_re ]] || die "$key_file is not a single-line ssh-ed25519 public key"
  if [[ -n $pinned_file ]]; then
    pinned=$(read_key_file "$pinned_file")
  fi
  [[ $pinned =~ $ed25519_re ]] || die "pinned host key is not a single-line ssh-ed25519 public key"
  pinned=${BASH_REMATCH[1]}
  [[ $mac =~ ^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$ ]] || die "bad --mac"
  mac=${mac^^}
  mac=${mac//:/-}
  [[ $guest_ip =~ $ipv4_re ]] || die "bad --guest-ip"
  [[ $host_ip =~ $ipv4_re ]] || die "bad --host-ip"
  [[ $prefix =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || die "bad --prefix"
  [[ $agent_user =~ ^[a-z_][a-z0-9_.-]{0,63}$ ]] || die "bad --agent-user"
  check_golden "$golden"

  local owner owner_uid
  if ((EUID == 0)); then
    # sandboxvm-win-install refuses root, so a root-owned kit is unusable.
    owner=${SUDO_USER:-root}
    [[ $owner != root ]] || die "run prepare via sudo from your own account, not from a root shell"
    require_commands runuser dd
    run_as=(runuser -u "$owner" --)
  else
    owner=$(id -un)
  fi
  owner_uid=$(id -u -- "$owner")

  [[ ! -L $work ]] || die "--work must not be a symlink"
  work=$(as_owner realpath -m -- "$work")
  # QEMU splits -drive options on commas.
  case $work in
    *,*) die "--work must not contain a comma" ;;
    /nix/store/* | /var/lib/sandboxvm | /var/lib/sandboxvm/*) die "--work must be a directory you own" ;;
  esac
  as_owner mkdir -p -m 0700 -- "$work"
  [[ $(stat -c '%u:%a' -- "$work") == "$owner_uid:700" ]] ||
    die "$work must be owned by $owner with mode 0700"

  local adapt=$work/adapt.raw iso_src=$work/iso-src
  [[ ! -L $adapt && ! -s $adapt ]] ||
    die "$adapt already exists; remove it (with adapt.raw.vars.fd and adapt.raw.tpm) to start over"

  local script_dir golden_hash
  script_dir=$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")

  echo "hashing $golden ..."
  golden_hash=$(hash_of "$golden")
  printf '%s  %s\n' "$golden_hash" "$golden" | as_owner tee -- "$work/golden.sha256" >/dev/null

  echo "copying $golden to $adapt ..."
  partial=$adapt.partial
  as_owner rm -f -- "$partial"
  if ((${#run_as[@]})); then
    # The user cannot open golden.raw: root opens it, the user's dd reads the
    # inherited descriptor and creates the copy (excl: never follow or reuse).
    as_owner dd of="$partial" bs=4M iflag=fullblock conv=sparse,excl status=none <"$golden"
  else
    cp --reflink=auto --sparse=always -- "$golden" "$partial"
  fi
  as_owner chmod 0600 -- "$partial"
  as_owner mv -f -- "$partial" "$adapt"
  partial=""

  as_owner rm -rf -- "$iso_src"
  as_owner mkdir -m 0700 -- "$iso_src"
  as_owner cp -- "$script_dir/fleet-adapt.ps1" "$script_dir/fleet-boot.ps1" "$iso_src/"
  jq -n \
    --arg agentUser "$agent_user" \
    --arg authorizedKey "$authorized_key" \
    --arg pinnedHostKey "$pinned" \
    --arg mac "$mac" \
    --arg guestAddress "$guest_ip" \
    --argjson prefixLength "$prefix" \
    --arg hostAddress "$host_ip" \
    '$ARGS.named' |
    as_owner tee -- "$iso_src/fleet-config.json" >/dev/null

  as_owner rm -f -- "$work/kit.iso"
  as_owner xorriso -as mkisofs -R -J -V FLEETADAPT -o "$work/kit.iso" "$iso_src"

  printf '\nPrepared %s. Next steps:\n\n' "$work"
  printf '1. As %s (not root), boot the COPY in a graphical session on this host.\n' "$owner"
  printf '   Headless: run a password-protected VNC X server bound to localhost and\n'
  printf '   reach it only through an SSH tunnel:\n'
  printf '     nix shell nixpkgs#tigervnc\n'
  printf '     vncpasswd %q\n' "$work/vncpasswd"
  printf '     Xvnc :9 -localhost -SecurityTypes VncAuth -rfbauth %q &\n' "$work/vncpasswd"
  printf '     # on your machine: ssh -L 5909:127.0.0.1:5909 <this-host>, then VNC to 127.0.0.1:5909\n'
  printf '     DISPLAY=:9 sandboxvm-win-install --image %q --virtio-iso %q\n' "$adapt" "$work/kit.iso"
  printf '2. In the guest, in an elevated PowerShell (D: is the FLEETADAPT CD):\n'
  printf '     powershell -NoProfile -ExecutionPolicy Bypass -File D:\\fleet-adapt.ps1\n'
  printf '     shutdown /s /t 0\n'
  printf '3. After QEMU has exited:\n'
  printf '     sudo %q seal --work %q --golden %q\n' "$script_dir/seal-fleet-base.sh" "$work" "$golden"
}

seal() {
  local golden=$default_golden work="" dest=$default_dest force=0
  while (($#)); do
    case $1 in
      --force)
        force=1
        shift
        continue
        ;;
    esac
    (($# >= 2)) || usage
    case $1 in
      --golden) golden=$2 ;;
      --work) work=$2 ;;
      --dest) dest=$2 ;;
      *) usage ;;
    esac
    shift 2
  done
  [[ -n $work ]] || usage
  ((EUID == 0)) || die "seal must run as root (use sudo)"
  require_commands sha256sum stat realpath find

  [[ -d $work && ! -L $work ]] || die "--work $work is not a directory"
  work=$(realpath -e -- "$work")
  local adapt=$work/adapt.raw sha_file=$work/golden.sha256
  [[ -f $adapt && ! -L $adapt && -s $adapt ]] || die "$adapt is missing, empty or not a regular file"
  [[ -f $sha_file && ! -L $sha_file ]] || die "$sha_file is missing; run prepare first"
  check_golden "$golden"

  [[ $dest == /* && $dest != */ ]] || die "--dest must be an absolute file path"
  local dest_dir
  dest=$(realpath -ms -- "$dest")
  dest_dir=$(dirname -- "$dest")
  [[ ${dest##*/} != golden.raw && ! $dest -ef $golden ]] || die "refusing to write over a golden image"
  if [[ -e $dest || -L $dest ]]; then
    [[ -f $dest && ! -L $dest ]] || die "$dest exists and is not a regular file"
    ((force)) || die "$dest already exists (use --force to replace it)"
  fi

  # A running QEMU would leave a torn image. Checked before we open it ourselves.
  local holder
  holder=$(find -L /proc/[0-9]*/fd -maxdepth 1 -samefile "$adapt" -print -quit 2>/dev/null || true)
  [[ -z $holder ]] || die "$adapt is still open; shut down the guest and let QEMU exit"

  # Open once, then check that what was opened is the file at that path: the
  # work directory belongs to the user.
  exec 3<"$adapt"
  [[ $(stat -c '%F:%d:%i' -- "$adapt") == "$(stat -L -c '%F:%d:%i' /proc/self/fd/3)" ]] ||
    die "$adapt changed while it was being opened"

  local expected actual
  read -r expected _ <"$sha_file" || die "$sha_file is malformed"
  [[ $expected =~ ^[0-9a-f]{64}$ ]] || die "$sha_file is malformed"
  echo "verifying that $golden is unchanged ..."
  actual=$(hash_of "$golden")
  [[ $actual == "$expected" ]] || die "$golden no longer matches $sha_file; not sealing"

  if [[ ! -e $dest_dir && ! -L $dest_dir ]]; then
    (umask 022 && mkdir -p -- "$(dirname -- "$dest_dir")")
    install -d -m 0710 -o root -g root -- "$dest_dir"
  fi
  local dir_meta
  dir_meta=$(stat -c '%u:%a' -- "$dest_dir")
  if [[ ! -d $dest_dir || -L $dest_dir || ${dir_meta%%:*} != 0 ]] || ((8#${dir_meta##*:} & 8#022)); then
    die "$dest_dir must be a root-owned directory that is not group/world-writable"
  fi

  echo "sealing $dest ..."
  partial=$(mktemp -- "$dest_dir/.base.raw.XXXXXX")
  cp --reflink=auto --sparse=always -- /proc/self/fd/3 "$partial"
  exec 3<&-
  chown root:root -- "$partial"
  chmod 0400 -- "$partial"
  if ((force)); then
    mv -fT -- "$partial" "$dest"
  else
    # link() fails if dest appeared meanwhile; rename would replace it.
    ln -T -- "$partial" "$dest"
    rm -f -- "$partial"
  fi
  partial=""

  sha256sum -- "$dest"
  printf '\nSealed. The work directory is no longer needed: rm -rf -- %q\n' "$work"
}

case ${1:-} in
  prepare)
    shift
    prepare "$@"
    ;;
  seal)
    shift
    seal "$@"
    ;;
  *) usage ;;
esac
