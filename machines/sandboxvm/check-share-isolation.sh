# shellcheck shell=bash
# Start-up isolation guard for sandbox VM virtiofs exports. Packaged by
# share-isolation.nix with pkgs.writeShellApplication (bash, strict mode,
# static analysis at build time).
#
# Guards the trust boundary between
#   * read-only exports (a Windows `piDir`: a host bare Git repository that
#     the guest clones from and that the host trusts; every `gcloudDir`; the
#     staged host-key directories), and
#   * writable exports (every `inputDir`, every Linux `piDir`),
# against symlink, bind-mount, hard-link, case-folding and nested-mount
# aliases that the eval-time string checks in share-isolation.nix cannot see.
# Both directions are checked at the start of every virtiofsd unit so the
# result does not depend on start order:
#   --mode trusted   target = the trusted piDir (no symlink component, no
#                    on-disk symlink and no hard-linked file inside);
#                    against = configured writable dirs plus every export of a
#                    running or leased writable virtiofsd; --readonly-peers =
#                    the configured read-only exports other than the piDir,
#                    which, like every export of a running or leased read-only
#                    virtiofsd, it must also be disjoint from (--allow-self-socket
#                    exempts only the --readonly daemon with that socket, the
#                    VM's own running pi daemon, for the host-side check);
#                    --require-exclusive-owner UID: every ancestor of the piDir
#                    is owned by root or UID and not group/other-writable (a
#                    root-owned sticky directory excepted), and every entry of
#                    the tree is owned by UID and not group/other-writable.
#   --mode readonly  target(s) = other read-only exports (gcloudDir, host-key
#                    dir): the same disjointness checks as trusted (including
#                    no symlink component), but a path may not exist yet and
#                    on-disk links are fine; no --writable-peers;
#                    --readonly-peers = the configured trusted piDirs (a
#                    read-only export may not alias one), which together with
#                    every running or leased pi export (a --readonly daemon
#                    whose socket is named pi_share_socket_name, or a trusted lease)
#                    the target is checked against. Other read-only exports
#                    are not compared with each other (two VMs may share one
#                    gcloudDir).
#   --mode writable  target = writable export(s) (no symlink component, and
#                    pairwise disjoint from each other); against = configured
#                    read-only dirs (every piDir of a Windows VM, gcloudDir,
#                    host keys) plus every export of a running --readonly
#                    or writable virtiofsd; --writable-peers = the configured
#                    writable exports of the other VMs.
#
# Compared: resolved paths; the (st_dev, st_ino) identity of each directory,
# of its ancestors and of the mounts below it (so spellings that differ only
# by case on a case-folding filesystem still alias); and the backing-filesystem
# identity (MAJ:MIN, path within that filesystem) of everything exposed at or
# under each directory, including submounts, and of the live opened root of
# each running virtiofsd (read from its /proc/PID/mountinfo, so a renamed
# --shared-dir is still caught; every mount of a daemon that pivoted into
# its own mount namespace, and every nested mount of one that did not, is
# included). Mount data comes from one findmnt --json call at start-up (no
# hex-escaped text; all lookups then use the parsed table, with no further
# findmnt or jq process) and is passed around NUL-delimited, and resolved
# paths come from `realpath -z`, so unusual path characters (including
# trailing newlines) never split, get stripped or miscompare. Every path in a
# diagnostic goes through fmt_path, so control characters and invisible
# Unicode in untrusted names never reach a terminal or log raw. Fails closed.
#
# Without --pin-and-exec (the host-side sandboxvm-win-check-pi pre-flight)
# this is a start-time check, not a lock: virtiofsd
# opens --shared-dir only afterwards. --lock-file serializes overlapping
# start-up checks (so two units starting together cannot each pass before the
# other is visible in /proc); the lock is released once the disjointness checks
# are done (before the piDir tree walk, in trusted mode) or when this process
# exits, in any case before virtiofsd starts, and does not cover the unit's
# later lifetime. With --pin-and-exec the gap between releasing the lock and
# virtiofsd being visible in /proc is bridged by a lease (see below). Checking
# the configured path lists as well makes the outcome independent of start
# order. The unit hardening (ProtectSystem=strict, --readonly) keeps the unit
# itself from changing mounts.
#
# Every export path is first checked prefix by prefix before it is followed
# (check_ancestors_disjoint): no symlink component, and no ancestor that is
# or sits inside a guest-writable directory (or, for a writable export, any
# other export), including through bind mounts.
#
# --pin-and-exec MOUNTPOINT -- CMD...  (single target) closes the gap between
# this check and virtiofsd opening its --shared-dir. The units run with
# PrivateTmp=, so inside their own mount namespace the guard bind-mounts the
# validated target onto MOUNTPOINT (read-only for trusted and readonly),
# validates the pinned mount itself against a fresh mount table (and, in trusted
# mode, scans it for symlinks and hard links), releases the lock and exec-s CMD
# in place, so the daemon (CMD: virtiofsd --shared-dir=MOUNTPOINT ...) opens
# exactly the directory that was validated and systemd tracks it as MainPID.
# MOUNTPOINT must be the pinned share directory (the value substituted for
# @pinnedShareDir@ by share-isolation.nix, its single source of truth): other
# units recognize a running daemon that exports it by its live mountinfo (it
# names a directory only in the namespace of the unit that owns it). A failure
# after the bind mount detaches it again.
#
# With --lock-file, --pin-and-exec also writes, still under the lock and before
# releasing it, a lease LOCKDIR/leases/PID.lease recording the mode, the PID and
# its kernel start time (field 22 of /proc/PID/stat), the daemon's
# --socket-path and the pinned (MAJ:MIN, fsroot) pairs. exec keeps both the PID
# and the start time, so the lease covers the whole window from releasing the
# lock, through the trusted tree walk and exec, until the daemon is a
# recognizable virtiofsd with the pinned mount in /proc, even across
# configuration generations. A start-up check that holds the lock treats every
# live lease as a running daemon of its mode (except one whose PID is its own
# or whose socket is --allow-self-socket) and deletes a lease whose process is
# gone (PID and start time no longer match). A failure after the lease was
# written removes it again.
#
# --allow-shared-target (--mode writable with exactly one --target; anything
# else is a usage error) lets several VMs share one and the same inputDir: a
# running or leased writable virtiofsd whose export is EXACTLY the target
# (same MAJ:MIN and backing path) is not a conflict. Nothing else is relaxed:
# the target and each of its ancestors stay fully disjoint from --against,
# every read-only export and every --writable-peers entry; no running writable
# daemon may export a strict ancestor of the target or anything below it, and
# no strict ancestor of the target may lie inside one.
#
# usage: sandboxvm-check-share-isolation [--lock-file FILE] --mode trusted|readonly|writable
#          --target PATH... [--against PATH...] [--writable-peers PATH...]
#          [--readonly-peers PATH...] [--allow-self-socket SOCKET]
#          [--require-exclusive-owner UID] [--allow-shared-target]
#          [--pin-and-exec MOUNTPOINT -- CMD...]

usage() {
  echo "usage: sandboxvm-check-share-isolation [--lock-file FILE] --mode trusted|readonly|writable --target PATH... [--against PATH...] [--writable-peers PATH...] [--readonly-peers PATH...] [--allow-self-socket SOCKET] [--require-exclusive-owner UID] [--allow-shared-target] [--pin-and-exec MOUNTPOINT -- CMD...]" >&2
  exit 2
}

# fmt_path <string>: prints the string with ASCII/C1 control characters,
# bidi (including U+061C), zero-width, soft hyphen, variation selector,
# interlinear annotation and other invisible format characters, Unicode tag
# characters and backslash escaped (\u{hex} / \\), so untrusted path bytes can
# never reach a terminal or log raw. Only used on error paths. Falls back to
# printf %q if jq fails.
fmt_path() {
  jq -rn --arg s "$1" '
    def hex: [recurse(if . >= 16 then (. / 16 | floor) else empty end) | . % 16] | reverse | map("0123456789abcdef"[.:.+1]) | add;
    $s | explode | map(
      if (. < 32) or (. == 127) or (. >= 128 and . <= 159)
         or (. >= 8203 and . <= 8207) or (. >= 8232 and . <= 8238)
         or (. >= 8288 and . <= 8303) or (. == 65279)
         or . == 173 or . == 1564 or . == 6158
         or (. >= 65024 and . <= 65039)
         or (. >= 65529 and . <= 65531)
         or (. >= 917504 and . <= 917631)
      then "\\u{" + hex + "}"
      elif . == 92 then "\\\\"
      else [.] | implode
      end
    ) | add // ""
  ' 2> /dev/null || printf '%q' "$1"
}

# Requires a normalized absolute path (no "." / ".." / empty segments).
require_abs_path() {
  case "$1" in
    /*) ;;
    *)
      echo "path $(fmt_path "$1") is not absolute" >&2
      exit 2
      ;;
  esac
  case "$1/" in
    */./* | */../* | *//*)
      echo "path $(fmt_path "$1") is not normalized" >&2
      exit 2
      ;;
    *) ;;
  esac
}

lock_file=""
mode=""
targets=()
against=()
writable_peers=()
readonly_peers=()
allow_self_socket=""
req_owner=""
allow_shared_target=0
lease_dir=""
lease_tmp=""
lease_file=""
pin_mount=""
pin_mounted=0
exec_cmd=()
list=""
# Set by load_mounts / the mode checks (see there).
host_root_dev=""
host_root_fsroot=""
resolved_pi=""
resolved_ro=""
resolved_t=""
t_pairs=()
ro_paths=()
ro_opened=()
rw_paths=()
rw_opened=()
# Read-only daemons (and trusted leases) exporting a Windows piDir: a subset of
# ro_paths / ro_opened that --mode readonly is checked against.
tr_paths=()
tr_opened=()
# Pairs already recorded in the *_opened arrays (add_opened); several daemons
# or leases exporting one filesystem would otherwise repeat each pair.
declare -A ro_opened_seen=() rw_opened_seen=() tr_opened_seen=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --lock-file)
      if [ "$#" -lt 2 ] || [ -n "$lock_file" ]; then usage; fi
      lock_file="$2"
      list=""
      shift 2
      ;;
    --mode)
      if [ "$#" -lt 2 ] || [ -n "$mode" ]; then usage; fi
      mode="$2"
      list=""
      shift 2
      ;;
    --target)
      list="target"
      shift
      ;;
    --against)
      list="against"
      shift
      ;;
    --writable-peers)
      list="peers"
      shift
      ;;
    --readonly-peers)
      list="rpeers"
      shift
      ;;
    --allow-self-socket)
      if [ "$#" -lt 2 ] || [ -n "$allow_self_socket" ]; then usage; fi
      require_abs_path "$2"
      allow_self_socket="$2"
      list=""
      shift 2
      ;;
    --require-exclusive-owner)
      if [ "$#" -lt 2 ] || [ -n "$req_owner" ] || [[ ! "$2" =~ ^[0-9]+$ ]]; then usage; fi
      req_owner="$2"
      list=""
      shift 2
      ;;
    --allow-shared-target)
      if [ "$allow_shared_target" -eq 1 ]; then usage; fi
      allow_shared_target=1
      list=""
      shift
      ;;
    --pin-and-exec)
      # MOUNTPOINT -- CMD...: everything after "--" is the command, verbatim.
      if [ "$#" -lt 4 ] || [ -n "$pin_mount" ] || [ "$3" != "--" ]; then usage; fi
      require_abs_path "$2"
      pin_mount="$2"
      shift 3
      exec_cmd=("$@")
      shift "$#"
      ;;
    -*) usage ;;
    *)
      require_abs_path "$1"
      case "$list" in
        target) targets+=("$1") ;;
        against) against+=("$1") ;;
        peers) writable_peers+=("$1") ;;
        rpeers) readonly_peers+=("$1") ;;
        *) usage ;;
      esac
      shift
      ;;
  esac
done

# --allow-self-socket and --require-exclusive-owner only apply to --mode
# trusted; --readonly-peers to trusted and readonly; --writable-peers to
# writable. --allow-shared-target only applies to --mode writable with exactly
# one target.
if [ "$allow_shared_target" -eq 1 ] \
  && { [ "$mode" != "writable" ] || [ "${#targets[@]}" -ne 1 ]; }; then
  usage
fi
case "$mode" in
  trusted) [ "${#targets[@]}" -eq 1 ] && [ "${#writable_peers[@]}" -eq 0 ] || usage ;;
  readonly) [ "${#targets[@]}" -ge 1 ] && [ "${#writable_peers[@]}" -eq 0 ] \
    && [ -z "$allow_self_socket" ] && [ -z "$req_owner" ] || usage ;;
  writable) [ "${#targets[@]}" -ge 1 ] && [ "${#readonly_peers[@]}" -eq 0 ] \
    && [ -z "$allow_self_socket" ] && [ -z "$req_owner" ] || usage ;;
  *) usage ;;
esac
if [ -n "$lock_file" ]; then
  require_abs_path "$lock_file"
  # Leases of pinned daemons live next to the lock file.
  lease_dir="${lock_file%/*}/leases"
fi


# jq: prints NUL-terminated (MAJ:MIN, FSROOT, TARGET, FSTYPE) quadruples of
# findmnt --json output. All-or-nothing: errors (and prints nothing) on a missing,
# non-string or empty field.
mounts_jq='.filesystems
  | if type != "array" or length < 1 then error("no mounts")
    else map([."maj:min", .fsroot, .target, .fstype]
      | if all(.[]; type == "string" and . != "")
        then map(. + "\u0000") | add
        else error("bad mount field") end) | add end'

# The host mount table, one entry per mount, in parallel arrays indexed by the
# mount number k (unpacked once, by load_mounts, from the jq output):
#   mount_dev[k]     "MAJ:MIN"
#   mount_fsroot[k]  root of the mount within its filesystem
#   mount_target[k]  mountpoint
#   mount_fstype[k]  filesystem type
#   mount_by_target[T]  number k of the last (topmost) mount whose target is T
mount_dev=()
mount_fsroot=()
mount_target=()
mount_fstype=()
declare -A mount_by_target=()

# is_pseudo_or_autofs <fstype>: succeeds for kernel pseudo filesystems and
# autofs. They never back an export, and probing an autofs mount point can
# trigger an unrelated automount, so none of them is ever stat-ed or opened
# (matched by filesystem type, never by mountpoint name).
is_pseudo_or_autofs() {
  case "$1" in
    autofs | proc | sysfs | devtmpfs | devpts | cgroup | cgroup2 | mqueue | hugetlbfs | debugfs | tracefs | securityfs | pstore | bpf | fusectl | configfs) return 0 ;;
    *) return 1 ;;
  esac
}

# is_overlay_fs <fstype>: succeeds for OverlayFS. Its (MAJ:MIN, fsroot) is not
# a stable identity of the underlying files, so the backing-storage comparison
# cannot be trusted on it; every export that touches one is refused.
is_overlay_fs() {
  case "$1" in
    overlay | overlayfs) return 0 ;;
    *) return 1 ;;
  esac
}

# is_remote_or_fuse_fs <fstype>: succeeds for network, cluster and FUSE
# filesystems. Independent mounts of one remote export (or of one FUSE
# daemon) can present distinct local device IDs for the same underlying
# storage, so the (MAJ:MIN, fsroot) comparison proves nothing on them.
is_remote_or_fuse_fs() {
  case "$1" in
    nfs | nfs4 | cifs | smb3 | smbfs | 9p | virtiofs | ceph | glusterfs | lustre | afs | coda | ncpfs | ocfs2 | gfs2 | fuse | fuse.*) return 0 ;;
    *) return 1 ;;
  esac
}

# is_unsupported_share_fs <fstype>: succeeds for every filesystem whose backing
# identity cannot be trusted: OverlayFS and the remote/FUSE filesystems above.
# Every export (and every mount below one) on such a filesystem is refused.
is_unsupported_share_fs() {
  is_overlay_fs "$1" || is_remote_or_fuse_fs "$1"
}

# Succeeds if two normalized absolute paths are equal or nested.
paths_overlap() {
  [ "$1" = "/" ] || [ "$2" = "/" ] || [ "$1" = "$2" ] \
    || [[ "$1" == "$2/"* ]] || [[ "$2" == "$1/"* ]]
}

# Fails if any component of $1 (every prefix from the root down to $1 itself)
# is a symlink.
reject_symlink_components() {
  local rest="${1#/}" seg prefix=""
  while [ -n "$rest" ]; do
    seg="${rest%%/*}"
    if [ "$seg" = "$rest" ]; then
      rest=""
    else
      rest="${rest#*/}"
    fi
    prefix="$prefix/$seg"
    if [ -L "$prefix" ]; then
      echo "path $(fmt_path "$1") has symlink component $(fmt_path "$prefix")" >&2
      return 1
    fi
  done
}

# resolve_nul <-e|-m> <path> <out_var>: realpath into out_var, NUL-delimited
# so a trailing newline in the result is kept verbatim.
resolve_nul() {
  local -a res=()
  mapfile -d "" -t res < <(realpath -z "$1" -- "$2" 2> /dev/null)
  if [ "${#res[@]}" -ne 1 ] || [ -z "${res[0]}" ]; then
    echo "cannot resolve $(fmt_path "$2")" >&2
    return 1
  fi
  printf -v "$3" '%s' "${res[0]}"
}

# backing_id <path> <dev_var> <path_var>: sets dev_var to "MAJ:MIN" and
# path_var to the path inside that device's filesystem that $1 refers to (seen
# through bind mounts), from the already-parsed mount_*[] arrays (no per-path findmnt
# or jq). $1 may not exist yet: the deepest existing ancestor is looked up and
# the missing tail appended. The mount is the one with the longest target
# containing the path; of stacked mounts on one target the last (topmost)
# wins. Pure Bash string slicing so nothing is stripped. Fails closed if no
# mount contains the path or if that mount is an OverlayFS or a remote/FUSE
# filesystem.
backing_id() {
  local bi_probe="$1" bi_suffix="" bi_seg bi_cur bi_target bi_rel bi_fsroot bi_backing bi_fstype
  local bi_best=-1
  while [ ! -e "$bi_probe" ] && [ "$bi_probe" != "/" ]; do
    bi_seg="${bi_probe##*/}"
    bi_suffix="/${bi_seg}${bi_suffix}"
    bi_probe="${bi_probe%/*}"
    [ -n "$bi_probe" ] || bi_probe="/"
  done
  # Walk from the path up to "/": the first ancestor that is a mount target is
  # the longest one; mount_by_target already holds the topmost of stacked
  # mounts on it.
  bi_cur="$bi_probe"
  while :; do
    if [ -n "${mount_by_target["$bi_cur"]+set}" ]; then
      bi_best="${mount_by_target["$bi_cur"]}"
      break
    fi
    [ "$bi_cur" != "/" ] || break
    bi_cur="${bi_cur%/*}"
    [ -n "$bi_cur" ] || bi_cur="/"
  done
  if [ "$bi_best" -lt 0 ]; then
    echo "cannot determine mount of $(fmt_path "$bi_probe")" >&2
    return 1
  fi
  bi_target="${mount_target[bi_best]}"
  bi_fsroot="${mount_fsroot[bi_best]}"
  bi_fstype="${mount_fstype[bi_best]}"
  if is_unsupported_share_fs "$bi_fstype"; then
    echo "unsupported mount at $(fmt_path "$bi_target") ($(fmt_path "$bi_fstype")) backing $(fmt_path "$bi_probe"): overlay, remote and FUSE filesystems are not supported for sandboxvm share isolation" >&2
    return 1
  fi
  if [ "$bi_probe" = "$bi_target" ]; then
    bi_rel=""
  elif [ "$bi_target" = "/" ]; then
    bi_rel="$bi_probe"
  else
    bi_rel="${bi_probe#"$bi_target"}"
  fi
  if [ "$bi_fsroot" = "/" ]; then
    bi_backing="$bi_rel$bi_suffix"
    [ -n "$bi_backing" ] || bi_backing="/"
  else
    bi_backing="${bi_fsroot%/}$bi_rel$bi_suffix"
  fi
  printf -v "$2" '%s' "${mount_dev[bi_best]}"
  printf -v "$3" '%s' "$bi_backing"
}

# (st_dev, st_ino) of every mount target and of each of its ancestors, read
# once at start-up with a single batched stat so that nested mounts can be
# found by identity: on a case-folding filesystem a mount target spelled
# "/data/Pi/refs" lies below the directory spelled "/data/PI", which no string
# comparison sees, but both name directory inode N, which is on the mount
# target's ancestor chain.
#   path_id[P]        "DEV:INO" of P (only paths that could be stat-ed)
declare -A path_id=()

# load_mount_ancestors: fills path_id from mount_target[]. Kernel pseudo filesystems
# and autofs mounts are skipped by filesystem type before anything is probed
# (stat-ing an autofs mount point can trigger an unrelated automount while the
# lock is held); remote/network/FUSE mount targets themselves are not stat-ed
# either, only their ancestors (an unresponsive unrelated server must not stall
# the lock holder). Each path is listed, hence stat-ed, once. Targets that cannot
# be stat-ed (for example a FUSE mount root cannot access) simply have no
# identity; literal prefix matching still applies to them.
load_mount_ancestors() {
  local i cur
  local -A wanted=()
  local -a want_paths=() recs=()
  for ((i = 0; i < ${#mount_target[@]}; i++)); do
    if is_pseudo_or_autofs "${mount_fstype[i]}"; then
      continue
    fi
    cur="${mount_target[i]}"
    if is_remote_or_fuse_fs "${mount_fstype[i]}"; then
      # Never stat the mount itself (an unresponsive server would stall the
      # lock holder); its local ancestors are still identified.
      cur="${cur%/*}"
    fi
    while [ -n "$cur" ] && [ "$cur" != "/" ]; do
      # Already listed: so are all of its ancestors.
      [ -z "${wanted["$cur"]+set}" ] || break
      wanted["$cur"]=1
      want_paths+=("$cur")
      cur="${cur%/*}"
    done
  done
  if [ "${#want_paths[@]}" -gt 0 ]; then
    # %n echoes each name so records stay attributable even if some paths fail.
    mapfile -d "" -t recs < <(stat --printf '%d:%i\0%n\0' -- "${want_paths[@]}" 2> /dev/null)
    if [ "${#recs[@]}" -lt 2 ]; then
      echo "cannot identify the host mount targets" >&2
      return 1
    fi
    for ((i = 0; i + 1 < ${#recs[@]}; i += 2)); do
      path_id["${recs[i + 1]}"]="${recs[i]}"
    done
  fi
  index_mount_ancestors
}

# Inverted ancestor indexes, so that descendant_mounts is a lookup, not a scan
# of every mount per directory. Values are space-separated mount indices k.
#   desc_by_anc_path[P]  mounts whose target is P or literally below P
#   desc_by_anc_id[ID]   mounts with an ancestor (or the target itself) of
#                        identity ID (a case-folded spelling of P still matches)
declare -A desc_by_anc_path=()
declare -A desc_by_anc_id=()

# index_mount_ancestors: fills both indexes in one pass over the ancestor chain
# of every mount (O(mounts * depth), once per mount snapshot). Mounts whose
# chain has no stat-ed identity (autofs, pseudo or unstatable targets) are
# still indexed by literal path.
index_mount_ancestors() {
  local k cur anc_id
  local -A last_path=() last_id=()
  for ((k = 0; k < ${#mount_target[@]}; k++)); do
    cur="${mount_target[k]}"
    while [ -n "$cur" ]; do
      if [ "${last_path["$cur"]:-}" != "$k" ]; then
        last_path["$cur"]="$k"
        desc_by_anc_path["$cur"]="${desc_by_anc_path["$cur"]:-} $k"
      fi
      anc_id="${path_id["$cur"]:-}"
      if [ -n "$anc_id" ] && [ "${last_id["$anc_id"]:-}" != "$k" ]; then
        last_id["$anc_id"]="$k"
        desc_by_anc_id["$anc_id"]="${desc_by_anc_id["$anc_id"]:-} $k"
      fi
      cur="${cur%/*}"
    done
  done
}

# path_has_ancestor_id <path> <DEV:INO>: succeeds if <path> or one of its
# parents (except "/") has that identity in path_id.
path_has_ancestor_id() {
  local cur="$1"
  while [ -n "$cur" ] && [ "$cur" != "/" ]; do
    if [ "${path_id["$cur"]:-}" = "$2" ]; then
      return 0
    fi
    cur="${cur%/*}"
  done
  return 1
}

# Mount indices (into the mount_*[] arrays) at or below a directory, by path.
declare -A desc_cache=()

# descendant_mounts <dir> <out_var>: indices k of the mounts at or below <dir>
# into the array <out_var>. A mount is below <dir> if its target is <dir> or
# literally below it, or if <dir> exists and its (st_dev, st_ino) is on the
# mount target's ancestor chain (so a spelling of <dir> that differs only by
# case still finds its nested mounts). Two O(1) lookups in the indexes built by
# index_mount_ancestors; the result has no duplicates (in no particular order)
# and is cached per directory. Fails closed.
descendant_mounts() {
  local dm_dir="$1" dm_id="" dm_k
  local -a dm_ids=() dm_cand=() dm_cand_id=()
  local -A dm_seen=()
  local -n dm_out="$2"
  dm_out=()
  if [ -n "${desc_cache["$dm_dir"]+set}" ]; then
    read -r -a dm_out <<< "${desc_cache["$dm_dir"]}"
    return 0
  fi
  if [ -e "$dm_dir" ]; then
    stat_ids dm_ids "$dm_dir" || {
      echo "cannot identify $(fmt_path "$dm_dir")" >&2
      return 1
    }
    dm_id="${dm_ids[0]}"
  fi
  read -r -a dm_cand <<< "${desc_by_anc_path["$dm_dir"]:-}"
  if [ -n "$dm_id" ]; then
    read -r -a dm_cand_id <<< "${desc_by_anc_id["$dm_id"]:-}"
    dm_cand+=("${dm_cand_id[@]}")
  fi
  for dm_k in "${dm_cand[@]}"; do
    if [ -z "${dm_seen["$dm_k"]:-}" ]; then
      dm_seen["$dm_k"]=1
      dm_out+=("$dm_k")
    fi
  done
  desc_cache["$dm_dir"]="${dm_out[*]}"
}

# load_pairs <path> <out_var>: the "MAJ:MIN", "path" pairs exposed at or under
# <path>, back to back, into the array <out_var>: the directory's own backing
# plus the root of each mount below it. Fails closed, including on an OverlayFS
# below <path>.
load_pairs() {
  local lp_dev lp_path lp_k
  local -a lp_desc=()
  local -n pairs_out="$2"
  backing_id "$1" lp_dev lp_path || {
    echo "cannot determine backing storage of $(fmt_path "$1")" >&2
    return 1
  }
  pairs_out=("$lp_dev" "$lp_path")
  descendant_mounts "$1" lp_desc || return 1
  for lp_k in "${lp_desc[@]}"; do
    if is_unsupported_share_fs "${mount_fstype[lp_k]}"; then
      echo "nested unsupported mount at $(fmt_path "${mount_target[lp_k]}") ($(fmt_path "${mount_fstype[lp_k]}")) below $(fmt_path "$1"): overlay, remote and FUSE filesystems are not supported for sandboxvm share isolation" >&2
      return 1
    fi
    pairs_out+=("${mount_dev[lp_k]}" "${mount_fsroot[lp_k]}")
  done
}

# pairs_conflict <pairs_a> <pairs_b> (array names): succeeds if the same
# filesystem's backing paths are equal or nested. Sets conflict_detail.
conflict_detail=""
pairs_conflict() {
  local -n pairs_a="$1"
  local -n pairs_b="$2"
  local a b
  for ((a = 0; a < ${#pairs_a[@]}; a += 2)); do
    for ((b = 0; b < ${#pairs_b[@]}; b += 2)); do
      if [ "${pairs_a[a]}" = "${pairs_b[b]}" ] \
        && paths_overlap "${pairs_a[a + 1]}" "${pairs_b[b + 1]}"; then
        conflict_detail="$(fmt_path "${pairs_a[a]}:${pairs_a[a + 1]}") and $(fmt_path "${pairs_b[b]}:${pairs_b[b + 1]}")"
        return 0
      fi
    done
  done
  return 1
}

# (st_dev, st_ino) identities, keyed by resolved path. A case-folding
# filesystem (ext4 casefold, NTFS, ...) lets two spellings such as "Pi" and
# "pi" name one directory, which no string or mount-table comparison can see.
#   ids_self[P]  P itself plus the target of every mount at or below P: what
#                P exposes.
#   ids_anc[P]   P itself plus each of its existing ancestor directories (not
#                "/", which every path shares): what P is reached through.
# Two directories alias or nest iff something one exposes is on the other's
# ancestor chain. Siblings share an ancestor but expose different directories,
# so they never match. Values are space-separated "DEV:INO" words.
declare -A ids_self=()
declare -A ids_anc=()

# stat_ids <out_var> <path>...: one "DEV:INO" per path (all must be stat-able).
stat_ids() {
  local -n ids_out="$1"
  shift
  ids_out=()
  [ "$#" -gt 0 ] || return 0
  mapfile -d "" -t ids_out < <(stat --printf '%d:%i\0' -- "$@" 2> /dev/null)
  wait "$!" || return 1
  [ "${#ids_out[@]}" -eq "$#" ]
}

# load_inodes <resolved_path>: fill ids_self and ids_anc for it. Fails closed.
load_inodes() {
  local cur="$1" li_k
  local -a self_paths=() anc_paths=() self_ids=() anc_ids=() li_all=() li_desc=()
  while [ -n "$cur" ]; do
    if [ "$cur" != "/" ] && [ -e "$cur" ]; then
      anc_paths+=("$cur")
    fi
    cur="${cur%/*}"
  done
  if [ -e "$1" ]; then
    self_paths+=("$1")
    descendant_mounts "$1" li_desc || return 1
    for li_k in "${li_desc[@]}"; do
      if [ "${mount_target[li_k]}" != "$1" ]; then
        self_paths+=("${mount_target[li_k]}")
      fi
    done
  fi
  # One stat for both lists. If it fails, repeat per list so that the
  # diagnostic still names the list that could not be identified.
  if stat_ids li_all "${self_paths[@]}" "${anc_paths[@]}"; then
    self_ids=("${li_all[@]:0:${#self_paths[@]}}")
    anc_ids=("${li_all[@]:${#self_paths[@]}}")
  else
    stat_ids self_ids "${self_paths[@]}" || {
      echo "cannot identify directories exposed by $(fmt_path "$1")" >&2
      return 1
    }
    stat_ids anc_ids "${anc_paths[@]}" || {
      echo "cannot identify ancestors of $(fmt_path "$1")" >&2
      return 1
    }
  fi
  ids_self["$1"]="${self_ids[*]}"
  ids_anc["$1"]="${anc_ids[*]}"
}

# inodes_conflict <path_a> <path_b>: succeeds if what either exposes is on the
# other's ancestor chain (same directory under any spelling, or nested).
# Sets conflict_detail. Fails closed (succeeds) if an identity was not loaded.
inodes_conflict() {
  local x y
  local -a a_self b_self a_anc b_anc
  if [ -z "${ids_self["$1"]+set}" ] || [ -z "${ids_self["$2"]+set}" ]; then
    conflict_detail="directory identity not loaded"
    return 0
  fi
  read -r -a a_self <<< "${ids_self["$1"]}"
  read -r -a b_self <<< "${ids_self["$2"]}"
  read -r -a a_anc <<< "${ids_anc["$1"]}"
  read -r -a b_anc <<< "${ids_anc["$2"]}"
  for x in "${a_self[@]}"; do
    for y in "${b_anc[@]}"; do
      if [ "$x" = "$y" ]; then
        conflict_detail="device:inode $x"
        return 0
      fi
    done
  done
  for x in "${b_self[@]}"; do
    for y in "${a_anc[@]}"; do
      if [ "$x" = "$y" ]; then
        conflict_detail="device:inode $x"
        return 0
      fi
    done
  done
  return 1
}

# proc_root is the procfs mount; a variable only so it appears once.
# machines/sandboxvm/test-share-isolation.sh rewrites the exact line
# `proc_root="/proc"` (matched as ^proc_root="/proc"$) to inject a fake procfs,
# so keep this assignment alone on its own line, unindented.
proc_root="/proc"

# unescape_mountinfo <value> <out_var>: decodes the octal escapes that the
# kernel applies to mountinfo path fields (space, tab, newline, backslash).
# Backslash is decoded last so its output is never decoded again.
unescape_mountinfo() {
  local v="$1" tab=$'\t' nl=$'\n'
  v="${v//'\040'/ }"
  v="${v//'\011'/$tab}"
  v="${v//'\012'/$nl}"
  v="${v//'\134'/\\}"
  printf -v "$2" '%s' "$v"
}

# proc_starttime <pid> <out_var>: the kernel start time (field 22 of
# /proc/PID/stat, in clock ticks since boot) of a process. The command name
# (field 2) may contain spaces and parentheses, so everything up to the LAST ")"
# is dropped: field 3 (the state) is then the first word and field 22 the 20th.
# Together with the PID it identifies one process for good (PIDs are reused,
# start times of a reused PID differ). Fails if the process is gone.
proc_starttime() {
  local stat_line rest
  local -a stat_fields
  IFS= read -r stat_line 2> /dev/null < "$proc_root/$1/stat" || return 1
  rest="${stat_line##*) }"
  read -r -a stat_fields <<< "$rest"
  [ "${#stat_fields[@]}" -ge 20 ] || return 1
  [[ "${stat_fields[19]}" =~ ^[0-9]+$ ]] || return 1
  printf -v "$2" '%s' "${stat_fields[19]}"
}

# pinned_share_dir: the fixed mountpoint, in the private mount namespace of a
# unit that runs this script with --pin-and-exec, onto which the validated
# export is bind-mounted before virtiofsd (exec-ed here) opens it. It names a
# directory only inside that unit's namespace, so a running daemon whose
# --shared-dir is this path is identified by its live mountinfo only (see
# load_daemon_mountinfo), never by resolving the path here.
# share-isolation.nix substitutes @pinnedShareDir@ (its single source of truth);
# test-share-isolation.sh rewrites the exact line `pinned_share_dir="..."`
# (matched as ^pinned_share_dir=) of the built script in its pin test, so keep
# this assignment alone on its own line, unindented.
pinned_share_dir="@pinnedShareDir@"

# pi_share_socket_name: file name of the --socket-path of a Windows piDir's
# read-only virtiofsd (share-isolation.nix substitutes @piShareSocketName@, the
# single definition of the Windows share socket naming).
pi_share_socket_name="@piShareSocketName@"

# add_active_export <kind> <shared>: record a daemon's --shared-dir. <kind> is
# rw (writable daemon), ro (--readonly daemon) or trusted (--readonly daemon
# exporting a Windows piDir, which is also a ro one).
add_active_export() {
  case "$1" in
    rw) rw_paths+=("$2") ;;
    ro) ro_paths+=("$2") ;;
    trusted)
      ro_paths+=("$2")
      tr_paths+=("$2")
      ;;
    *) return 1 ;;
  esac
}

# add_opened <kind> <MAJ:MIN> <fsroot>: record one really opened pair of a
# daemon (or lease) of that kind (see add_active_export).
add_opened() {
  local ao_key="$2"$'\t'"$3"
  case "$1" in
    rw)
      if [ -z "${rw_opened_seen["$ao_key"]+set}" ]; then
        rw_opened_seen["$ao_key"]=1
        rw_opened+=("$2" "$3")
      fi
      ;;
    ro)
      if [ -z "${ro_opened_seen["$ao_key"]+set}" ]; then
        ro_opened_seen["$ao_key"]=1
        ro_opened+=("$2" "$3")
      fi
      ;;
    trusted)
      if [ -z "${ro_opened_seen["$ao_key"]+set}" ]; then
        ro_opened_seen["$ao_key"]=1
        ro_opened+=("$2" "$3")
      fi
      if [ -z "${tr_opened_seen["$ao_key"]+set}" ]; then
        tr_opened_seen["$ao_key"]=1
        tr_opened+=("$2" "$3")
      fi
      ;;
    *) return 1 ;;
  esac
}

# load_daemon_mountinfo <pid_dir> <kind> <shared>: records one virtiofsd's
# export (add_active_export) and the (MAJ:MIN, fsroot) pairs it really has open
# (add_opened), from its mountinfo:
#   * a daemon that pivoted into its own mount namespace (its "/" mount is
#     not the host's root: same MAJ:MIN and fsroot as
#     host_root_dev/host_root_fsroot; virtiofsd --sandbox=namespace pivots
#     onto the directory it opened) contributes EVERY mount of that
#     namespace except the host's own root pair and kernel pseudo
#     filesystems (skipped by the fstype after the " - " separator, never
#     by mountpoint name: a real filesystem mounted at /dev, /sys or /proc
#     still counts): the exported root and every submount below it, however
#     --shared-dir is spelled or renamed afterwards. A dedicated exported
#     filesystem root, even one whose fsroot is also "/", is another device
#     and so counts.
#   * a daemon in the host's mount namespace contributes the mounts of its
#     mountinfo that lie at or below its --shared-dir (by path, or by the
#     (st_dev, st_ino) of the directory so a case-folded spelling still
#     matches).
# A daemon exporting pinned_share_dir has that bind mount (and any below it) in
# its own mountinfo whether or not it pivoted yet (before pivot_root, and in
# the fork-and-wait parent of --sandbox=namespace, "/" is the host root); those
# mounts are its opened pairs. Its path is never recorded or resolved (it names
# a directory only in the namespace of the unit that owns it), and one that
# shows no such mount is refused fail-closed, because its export cannot be
# identified.
# mountinfo is streamed once, line by line, into parallel arrays of its still
# escaped fields; only the lines that are emitted are decoded.
# Fails closed if the export cannot be identified or any mount it exposes is
# an OverlayFS. A daemon whose mountinfo vanished is skipped.
load_daemon_mountinfo() {
  local pid_dir="$1" kind="$2" shared="$3"
  local mi_majmin mi_raw_root mi_raw_target mi_rest mi_root pivoted shared_id emit n_opened
  local decoded_root decoded_target after_dash fstype idx
  local -a mi_dev=() mi_roots=() mi_targets=() mi_fstypes=() sid
  # Single pass over mountinfo. The root is decoded only for the "/" mount, to
  # tell whether the daemon pivoted into its own mount namespace: only the
  # host's own root is not an export.
  pivoted=0
  # Unreadable (vanished) mountinfo: the argv export still applies.
  if ! {
    while IFS=' ' read -r _ _ mi_majmin mi_raw_root mi_raw_target mi_rest; do
      [ -n "$mi_raw_target" ] || continue
      # fstype follows the " - " separator (optional fields before it never
      # contain a raw space). Absent separator: empty, so nothing is skipped.
      fstype=""
      case "$mi_rest" in
        *" - "*)
          after_dash="${mi_rest#* - }"
          fstype="${after_dash%% *}"
          ;;
        *) ;;
      esac
      mi_dev+=("$mi_majmin")
      mi_roots+=("$mi_raw_root")
      mi_targets+=("$mi_raw_target")
      mi_fstypes+=("$fstype")
      if [ "$mi_raw_target" = "/" ]; then
        unescape_mountinfo "$mi_raw_root" mi_root
        if [ "$mi_majmin" != "$host_root_dev" ] || [ "$mi_root" != "$host_root_fsroot" ]; then
          pivoted=1
        fi
      fi
    done
    true
  } 2> /dev/null < "$pid_dir/mountinfo"; then
    if [ "$shared" != "$pinned_share_dir" ]; then
      add_active_export "$kind" "$shared"
    fi
    return 0
  fi
  if [ "$shared" != "$pinned_share_dir" ]; then
    add_active_export "$kind" "$shared"
  fi
  shared_id=""
  if [ "$pivoted" -eq 0 ] && [ "$shared" != "$pinned_share_dir" ] && [ -e "$shared" ]; then
    stat_ids sid "$shared" || {
      echo "cannot identify the export $(fmt_path "$shared") of a virtiofsd (from $(fmt_path "$pid_dir"))" >&2
      return 1
    }
    shared_id="${sid[0]}"
  fi
  n_opened=0
  for ((idx = 0; idx < ${#mi_dev[@]}; idx++)); do
    fstype="${mi_fstypes[idx]}"
    emit=0
    if [ "$pivoted" -eq 1 ]; then
      unescape_mountinfo "${mi_roots[idx]}" decoded_root
      if [ "${mi_dev[idx]}" = "$host_root_dev" ] && [ "$decoded_root" = "$host_root_fsroot" ]; then
        continue
      fi
      if is_pseudo_or_autofs "$fstype"; then
        continue
      fi
      emit=1
    else
      # Pinned export (no identity lookup): mountinfo only escapes space, tab,
      # newline and backslash, never "/", so a target outside the escape-free
      # pinned mountpoint is rejected by its raw spelling without decoding.
      if [ "$shared" = "$pinned_share_dir" ] && [[ "$pinned_share_dir" != *\\* ]] \
        && [ "${mi_targets[idx]}" != "$shared" ] && [[ "${mi_targets[idx]}" != "$shared/"* ]]; then
        continue
      fi
      unescape_mountinfo "${mi_targets[idx]}" decoded_target
      if [ "$decoded_target" = "$shared" ] || [[ "$decoded_target" == "$shared/"* ]]; then
        # Not pivoted (yet, or the fork-and-wait parent of --sandbox=namespace):
        # a pinned daemon's own mountinfo already holds the pinned bind mount
        # (and any mounts below it) at that path, whatever its "/" mount is.
        if [ "$shared" = "$pinned_share_dir" ] && is_pseudo_or_autofs "$fstype"; then
          continue
        fi
        emit=1
      elif [ -n "$shared_id" ] && path_has_ancestor_id "$decoded_target" "$shared_id"; then
        emit=1
      fi
      [ "$emit" -eq 1 ] || continue
      unescape_mountinfo "${mi_roots[idx]}" decoded_root
    fi
    if is_unsupported_share_fs "$fstype"; then
      unescape_mountinfo "${mi_targets[idx]}" decoded_target
      echo "active daemon unsupported (overlay, remote or FUSE) mount at $(fmt_path "$decoded_target") ($(fmt_path "$fstype"), from $(fmt_path "$pid_dir")) is not supported for sandboxvm share isolation" >&2
      return 1
    fi
    n_opened=$((n_opened + 1))
    add_opened "$kind" "${mi_dev[idx]}" "$decoded_root"
  done
  if [ "$shared" = "$pinned_share_dir" ] && [ "$n_opened" -eq 0 ]; then
    echo "virtiofsd (from $(fmt_path "$pid_dir")) exports the pinned mountpoint $(fmt_path "$shared") but its mountinfo shows no exported mount" >&2
    return 1
  fi
}

# load_leases: read every live lease (see --pin-and-exec) of pinned daemons that
# have released the lock but may not yet be recognizable in /proc, and record
# its pairs like a running daemon of its mode: writable -> rw_opened, readonly
# -> ro_opened, trusted -> ro_opened and tr_opened. Must run under the lock (a
# lease is written, and a stale one deleted, only under it). A lease whose
# process is gone (PID and kernel start time no longer match) is deleted and
# ignored; this process's own lease and the one whose socket is
# --allow-self-socket are ignored. A lease is NUL-delimited: mode, PID, start
# time, socket, then (MAJ:MIN, fsroot) pairs. Fails closed on a malformed one
# or an unsafe lease directory.
load_leases() {
  local lf l_mode l_pid l_start l_socket cur_start i kind
  local -a lease_fields
  [ -n "$lease_dir" ] || return 0
  if [ ! -e "$lease_dir" ] && [ ! -L "$lease_dir" ]; then
    return 0
  fi
  if [ -L "$lease_dir" ] || [ ! -d "$lease_dir" ] || [ ! -O "$lease_dir" ]; then
    echo "lease directory $(fmt_path "$lease_dir") is not a directory owned by us" >&2
    return 1
  fi
  for lf in "$lease_dir"/*.lease; do
    [ -e "$lf" ] || [ -L "$lf" ] || continue
    if [ -L "$lf" ]; then
      echo "lease $(fmt_path "$lf") is a symlink" >&2
      return 1
    fi
    if ! mapfile -d "" -t lease_fields 2> /dev/null < "$lf"; then
      # Removed meanwhile (a failed start-up deletes its own lease): nothing.
      [ ! -e "$lf" ] || {
        echo "cannot read lease $(fmt_path "$lf")" >&2
        return 1
      }
      continue
    fi
    if [ "${#lease_fields[@]}" -lt 6 ] || [ $((${#lease_fields[@]} % 2)) -ne 0 ]; then
      echo "malformed lease $(fmt_path "$lf")" >&2
      return 1
    fi
    l_mode="${lease_fields[0]}"
    l_pid="${lease_fields[1]}"
    l_start="${lease_fields[2]}"
    l_socket="${lease_fields[3]}"
    case "$l_mode" in
      writable) kind=rw ;;
      readonly) kind=ro ;;
      trusted) kind=trusted ;;
      *)
        echo "malformed lease $(fmt_path "$lf")" >&2
        return 1
        ;;
    esac
    if [[ ! "$l_pid" =~ ^[0-9]+$ ]] || [[ ! "$l_start" =~ ^[0-9]+$ ]]; then
      echo "malformed lease $(fmt_path "$lf")" >&2
      return 1
    fi
    if ! proc_starttime "$l_pid" cur_start || [ "$cur_start" != "$l_start" ]; then
      # Stale: the leased process exited (or its PID was reused).
      rm -f -- "$lf" 2> /dev/null || true
      continue
    fi
    if [ "$l_pid" = "$$" ] || { [ -n "$allow_self_socket" ] && [ "$l_socket" = "$allow_self_socket" ]; }; then
      continue
    fi
    for ((i = 4; i + 1 < ${#lease_fields[@]}; i += 2)); do
      add_opened "$kind" "${lease_fields[i]}" "${lease_fields[i + 1]}"
    done
  done
  return 0
}

# load_all_active: one scan of every running root-owned virtiofsd plus the
# leases of pinned ones about to start (load_leases). Fills, as flat arrays,
#   ro_paths / rw_paths    the --shared-dir argument of each --readonly (ro)
#                          or writable (rw) daemon (not those exporting
#                          pinned_share_dir, which has no meaning here);
#                          tr_paths is the subset of ro_paths whose
#                          --socket-path ends in pi_share_socket_name (a Windows
#                          piDir)
#   ro_opened / rw_opened  (MAJ:MIN, fsroot) pairs of what the daemon really
#                          has open (load_daemon_mountinfo); tr_opened as
#                          tr_paths
# The one --readonly daemon whose --socket-path is --allow-self-socket is
# ignored entirely. Only processes owned by this script's effective user are
# considered (root under systemd), so unprivileged users cannot register fake
# daemons; the real executable (/proc/PID/exe) must be named virtiofsd, so a
# forged argv[0] is ignored. Fails closed if a matching daemon's export cannot
# be identified or if any mount it exposes is an OverlayFS. Processes that
# vanish while being scanned are skipped. Pure Bash apart from one realpath per
# candidate virtiofsd.
load_all_active() {
  local pid_dir ro shared socket kind arg arg0 i exe_path
  local -a args
  ro_paths=()
  ro_opened=()
  rw_paths=()
  rw_opened=()
  tr_paths=()
  tr_opened=()
  ro_opened_seen=()
  rw_opened_seen=()
  tr_opened_seen=()
  for pid_dir in "$proc_root"/[0-9]*; do
    [ -O "$pid_dir" ] || continue
    mapfile -d "" -t args 2> /dev/null < "$pid_dir/cmdline" || continue
    [ "${#args[@]}" -gt 0 ] || continue
    arg0="${args[0]%/}"
    [[ "$arg0" == "virtiofsd" || "$arg0" == */virtiofsd ]] || continue
    # -m: a daemon whose binary was replaced or garbage-collected resolves
    # to ".../virtiofsd (deleted)" and must still be recognized.
    resolve_nul -m "$pid_dir/exe" exe_path 2> /dev/null || continue
    exe_path="${exe_path% (deleted)}"
    [[ "$exe_path" == */virtiofsd ]] || continue
    ro=0
    shared=""
    socket=""
    for ((i = 1; i < ${#args[@]}; i++)); do
      arg="${args[i]}"
      case "$arg" in
        --readonly) ro=1 ;;
        --shared-dir=*) shared="${arg#--shared-dir=}" ;;
        --shared-dir)
          i=$((i + 1))
          shared="${args[i]:-}"
          ;;
        --socket-path=*) socket="${arg#--socket-path=}" ;;
        --socket-path)
          i=$((i + 1))
          socket="${args[i]:-}"
          ;;
        *) ;;
      esac
    done
    # This VM's own running pi daemon (host-side check while the VM is up).
    if [ "$ro" -eq 1 ] && [ -n "$allow_self_socket" ] && [ "$socket" = "$allow_self_socket" ]; then
      continue
    fi
    case "$shared" in
      /*) ;;
      *)
        echo "cannot identify the absolute export path of a virtiofsd (from $(fmt_path "$pid_dir"))" >&2
        return 1
        ;;
    esac
    kind=rw
    if [ "$ro" -eq 1 ]; then
      kind=ro
      if [[ "$socket" == */"$pi_share_socket_name" ]]; then
        kind=trusted
      fi
    fi
    load_daemon_mountinfo "$pid_dir" "$kind" "$shared" || return 1
  done
  load_leases
}

# The paths every target is checked against, resolved and loaded once.
# other_pairs holds all (MAJ:MIN, path) pairs back to back; entry i owns
# the slice [other_starts[i], other_starts[i] + other_lens[i]).
other_paths=()
other_labels=()
other_pairs=()
other_starts=()
other_lens=()
# other_exact_ok[i] is 1 for an entry of the others list that is a running
# writable daemon's export, which --allow-shared-target lets be exactly the
# target (see check_against); every other entry is always strict.
other_exact_ok=()
others_exact_ok=0
declare -A seen=()

# register_other <label> <resolved_path> <pairs>...: add an already loaded path
# (load_pairs and load_inodes done) with its backing pairs to the others list,
# skipping a duplicate.
register_other() {
  local label="$1" path="$2"
  shift 2
  if [ -n "${seen["$path"]:-}" ]; then
    return 0
  fi
  seen["$path"]=1
  other_paths+=("$path")
  other_labels+=("$label")
  other_starts+=("${#other_pairs[@]}")
  other_lens+=("$#")
  other_exact_ok+=("$others_exact_ok")
  other_pairs+=("$@")
}

# add_others <label> <path>...: resolve each path once (even one that does not
# exist yet: realpath -m), skip duplicates, and load its backing pairs.
add_others() {
  local label="$1" p resolved
  local -a loaded
  shift
  for p in "$@"; do
    resolve_nul -m "$p" resolved || return 1
    if [ -n "${seen["$resolved"]:-}" ]; then
      continue
    fi
    load_pairs "$resolved" loaded || return 1
    load_inodes "$resolved" || return 1
    register_other "$label" "$resolved" "${loaded[@]}"
  done
}

# check_disjoint <label_a> <path_a> <pairs_a> <label_b> <path_b> <pairs_b>:
# fails if the resolved paths overlap, their (st_dev, st_ino) identities alias
# or nest, or the (array-named) backing pairs conflict. Both paths must have
# been through load_inodes.
check_disjoint() {
  if paths_overlap "$2" "$5"; then
    echo "$1 $(fmt_path "$2") overlaps $4 $(fmt_path "$5")" >&2
    return 1
  fi
  if inodes_conflict "$2" "$5"; then
    echo "$1 $(fmt_path "$2") is the same directory as, or nested with, $4 $(fmt_path "$5") ($conflict_detail)" >&2
    return 1
  fi
  if pairs_conflict "$3" "$6"; then
    echo "$1 $(fmt_path "$2") shares backing storage ($conflict_detail) with $4 $(fmt_path "$5")" >&2
    return 1
  fi
}

# check_against <label> <resolved_path> <pairs>: check_disjoint against every
# entry of the others list.
check_against() {
  local i s n
  local -a o_pairs
  local -n ca_target_pairs="$3"
  for ((i = 0; i < ${#other_paths[@]}; i++)); do
    s="${other_starts[i]}"
    n="${other_lens[i]}"
    o_pairs=("${other_pairs[@]:s:n}")
    [ "${#o_pairs[@]}" -ge 2 ] || return 1
    # --allow-shared-target: a running writable daemon exporting exactly the
    # target (same backing filesystem and path) is the sharing VM. Any other
    # relation (ancestor, descendant, alias) is still checked below.
    if [ "${other_exact_ok[i]:-0}" -eq 1 ] \
      && [ "${o_pairs[0]}" = "${ca_target_pairs[0]}" ] && [ "${o_pairs[1]}" = "${ca_target_pairs[1]}" ]; then
      continue
    fi
    check_disjoint "$1" "$2" "$3" "${other_labels[i]}" "${other_paths[i]}" o_pairs || return 1
  done
}

# check_opened <label> <path> <pairs> <opened_pairs>: fails if the backing
# pairs conflict with the live opened root of a running virtiofsd.
check_opened() {
  if pairs_conflict "$3" "$4"; then
    echo "$1 $(fmt_path "$2") shares backing storage ($conflict_detail) with the live opened root of a running virtiofsd" >&2
    return 1
  fi
}

# check_opened_rw <label> <path> <pairs>: check_opened against the live opened
# roots of running or leased writable virtiofsd daemons. With
# --allow-shared-target a pair that is exactly the target's own root pair (same
# MAJ:MIN and backing path) is the sharing VM and is skipped; an ancestor of
# the target or anything below it still conflicts.
check_opened_rw() {
  local cr_i
  local -a cr_others=()
  if [ "$allow_shared_target" -ne 1 ]; then
    check_opened "$1" "$2" "$3" rw_opened
    return
  fi
  for ((cr_i = 0; cr_i + 1 < ${#rw_opened[@]}; cr_i += 2)); do
    if [ "${rw_opened[cr_i]}" = "${t_pairs[0]}" ] && [ "${rw_opened[cr_i + 1]}" = "${t_pairs[1]}" ]; then
      continue
    fi
    cr_others+=("${rw_opened[cr_i]}" "${rw_opened[cr_i + 1]}")
  done
  [ "${#cr_others[@]}" -gt 0 ] || return 0
  check_opened "$1" "$2" "$3" cr_others
}

# load_readonly_others: scan the running virtiofsd daemons (and leases) and load
# every directory a read-only target must stay disjoint from once, for any
# number of targets: every guest-writable directory (configured or exported by
# a running writable virtiofsd) and, as --readonly-peers or exported by a
# running --readonly virtiofsd, in --mode trusted every other read-only export
# and in --mode readonly every trusted piDir (only the pi daemons: two read-only
# exports such as one shared gcloudDir may coexist).
load_readonly_others() {
  load_all_active || return 1
  add_others "guest-writable directory" "${against[@]}" "${rw_paths[@]}" || return 1
  if [ "$mode" = "trusted" ]; then
    add_others "read-only export" "${readonly_peers[@]}" "${ro_paths[@]}" || return 1
  else
    add_others "trusted piDir" "${readonly_peers[@]}" "${tr_paths[@]}" || return 1
  fi
}

# check_target_disjoint <label> <resolved_path>: the disjointness checks shared
# by every --mode (after the others list and the live opened roots are
# loaded): the resolved export must not be /, nor overlap, alias or share
# backing storage with any directory of the others list, nor the live opened
# root of a running (or leased) virtiofsd: writable ones in every mode, plus
# read-only ones in --mode trusted and writable, or just the pi ones in --mode
# readonly. Leaves the target's pairs in t_pairs.
check_target_disjoint() {
  if [ "$2" = "/" ]; then
    echo "$1 must not resolve to /" >&2
    return 1
  fi
  load_pairs "$2" t_pairs || return 1
  load_inodes "$2" || return 1
  check_against "$1" "$2" t_pairs || return 1
  check_opened_rw "$1" "$2" t_pairs || return 1
  if [ "$mode" = "readonly" ]; then
    check_opened "$1" "$2" t_pairs tr_opened || return 1
  else
    check_opened "$1" "$2" t_pairs ro_opened || return 1
  fi
}

# pair_inside <MAJ:MIN> <path> <pairs_array>: succeeds if <path> on that
# filesystem is equal to or nested under one of the (MAJ:MIN, path) pairs of the
# named array. Sets conflict_detail.
pair_inside() {
  local pin_dev="$1" pin_path="$2" pin_i
  local -n pin_pairs="$3"
  for ((pin_i = 0; pin_i + 1 < ${#pin_pairs[@]}; pin_i += 2)); do
    if [ "${pin_pairs[pin_i]}" = "$pin_dev" ] \
      && { [ "${pin_pairs[pin_i + 1]}" = "/" ] || [ "$pin_path" = "${pin_pairs[pin_i + 1]}" ] \
        || [[ "$pin_path" == "${pin_pairs[pin_i + 1]%/}/"* ]]; }; then
      conflict_detail="$(fmt_path "$pin_dev:$pin_path") is at or inside $(fmt_path "${pin_pairs[pin_i]}:${pin_pairs[pin_i + 1]}")"
      return 0
    fi
  done
  return 1
}

# check_ancestors_disjoint <path>: runs BEFORE <path> is resolved. Fails if
# any prefix of <path> (/a, /a/b, ... down to <path> itself) is a symlink, or,
# when it exists, has a (st_dev, st_ino) identity that is on a loaded export's
# exposed set, or has a backing (MAJ:MIN, path) at or inside what any loaded
# export or live opened virtiofsd root exposes. So an ancestor that is a
# guest-writable directory, or a bind mount of one, is rejected before the
# path is followed through it. The loaded exports are the guest-writable
# directories plus the read-only ones (every other read-only
# export in --mode trusted, the trusted piDirs in --mode readonly), and every
# other export (read-only, writable, peers, live roots of both kinds) in --mode
# writable. With --allow-shared-target the running writable daemons (their
# others entries and rw_opened) are only checked against the prefixes strictly
# above <path>, so one may export <path> itself; everything else is unchanged.
# Needs the others list and the live opened roots to be loaded.
check_ancestors_disjoint() {
  local rest="${1#/}" seg prefix="" cp_i cp_j cp_s cp_n cp_x cp_dev cp_backing cp_skip_rw
  local -a prefixes=() existing=() prefix_ids=() self_ids=() o_pairs=()
  reject_symlink_components "$1" || return 1
  while [ -n "$rest" ]; do
    seg="${rest%%/*}"
    if [ "$seg" = "$rest" ]; then
      rest=""
    else
      rest="${rest#*/}"
    fi
    prefix="$prefix/$seg"
    prefixes+=("$prefix")
    if [ -e "$prefix" ]; then
      existing+=("$prefix")
    fi
  done
  stat_ids prefix_ids "${existing[@]}" || {
    echo "cannot identify the ancestors of $(fmt_path "$1")" >&2
    return 1
  }
  for ((cp_i = 0; cp_i < ${#other_paths[@]}; cp_i++)); do
    read -r -a self_ids <<< "${ids_self["${other_paths[cp_i]}"]:-}"
    for cp_x in "${self_ids[@]}"; do
      for ((cp_j = 0; cp_j < ${#prefix_ids[@]}; cp_j++)); do
        if [ "$cp_x" = "${prefix_ids[cp_j]}" ]; then
          if [ "${other_exact_ok[cp_i]:-0}" -eq 1 ] && [ "${existing[cp_j]}" = "$1" ]; then
            continue
          fi
          echo "ancestor $(fmt_path "${existing[cp_j]}") of $(fmt_path "$1") overlaps ${other_labels[cp_i]} $(fmt_path "${other_paths[cp_i]}"): same directory as, or inside, it (device:inode $cp_x)" >&2
          return 1
        fi
      done
    done
  done
  for prefix in "${prefixes[@]}"; do
    backing_id "$prefix" cp_dev cp_backing || return 1
    for ((cp_i = 0; cp_i < ${#other_paths[@]}; cp_i++)); do
      if [ "${other_exact_ok[cp_i]:-0}" -eq 1 ] && [ "$prefix" = "$1" ]; then
        continue
      fi
      cp_s="${other_starts[cp_i]}"
      cp_n="${other_lens[cp_i]}"
      o_pairs=("${other_pairs[@]:cp_s:cp_n}")
      if pair_inside "$cp_dev" "$cp_backing" o_pairs; then
        echo "ancestor $(fmt_path "$prefix") of $(fmt_path "$1") shares backing storage ($conflict_detail) with ${other_labels[cp_i]} $(fmt_path "${other_paths[cp_i]}")" >&2
        return 1
      fi
    done
    cp_skip_rw=0
    if [ "$allow_shared_target" -eq 1 ] && [ "$prefix" = "$1" ]; then
      cp_skip_rw=1
    fi
    if { [ "$cp_skip_rw" -eq 0 ] && pair_inside "$cp_dev" "$cp_backing" rw_opened; } \
      || { [ "$mode" != "readonly" ] && pair_inside "$cp_dev" "$cp_backing" ro_opened; } \
      || { [ "$mode" = "readonly" ] && pair_inside "$cp_dev" "$cp_backing" tr_opened; }; then
      echo "ancestor $(fmt_path "$prefix") of $(fmt_path "$1") shares backing storage ($conflict_detail) with the live opened root of a running virtiofsd" >&2
      return 1
    fi
  done
}

# check_exclusive_ancestors <path>: --require-exclusive-owner. Every ancestor of
# <path> (from / down to its parent) must be owned by root or by the required
# UID and not group- or other-writable, so nobody else can replace or swap the
# piDir (or a parent) under the host. A root-owned sticky directory (such as
# /tmp, mode 1777) is accepted. <path> itself is checked with its tree by
# scan_trusted_tree. <path> has no symlink component (check_ancestors_disjoint),
# so the prefixes are its real ancestors. Fails closed.
check_exclusive_ancestors() {
  local rest="${1#/}" prefix="" ea_i ea_owner ea_perm
  local -a prefixes=("/") recs=()
  while [[ "$rest" == */* ]]; do
    prefix="$prefix/${rest%%/*}"
    rest="${rest#*/}"
    prefixes+=("$prefix")
  done
  mapfile -d "" -t recs < <(stat --printf '%u %a\0' -- "${prefixes[@]}" 2> /dev/null)
  wait "$!" || recs=()
  if [ "${#recs[@]}" -ne "${#prefixes[@]}" ]; then
    echo "cannot determine the owners of the ancestors of $(fmt_path "$1")" >&2
    return 1
  fi
  for ((ea_i = 0; ea_i < ${#recs[@]}; ea_i++)); do
    ea_owner="${recs[ea_i]%% *}"
    ea_perm="${recs[ea_i]#* }"
    if [[ ! "$ea_owner" =~ ^[0-9]+$ ]] || [[ ! "$ea_perm" =~ ^[0-7]+$ ]]; then
      echo "cannot determine the owner of $(fmt_path "${prefixes[ea_i]}")" >&2
      return 1
    fi
    if [ "$ea_owner" != "0" ] && [ "$ea_owner" != "$req_owner" ]; then
      echo "ancestor $(fmt_path "${prefixes[ea_i]}") of $(fmt_path "$1") is owned by uid $ea_owner, expected root or uid $req_owner" >&2
      return 1
    fi
    if (((8#$ea_perm & 8#022) != 0)) && { [ "$ea_owner" != "0" ] || (((8#$ea_perm & 8#1000) == 0)); }; then
      echo "ancestor $(fmt_path "${prefixes[ea_i]}") of $(fmt_path "$1") is group- or other-writable (mode $ea_perm)" >&2
      return 1
    fi
  done
}

# check_trusted_path <path>: --mode trusted checks of the trusted piDir (after
# load_mounts); sets resolved_pi. check_ancestors_disjoint rejects a symlink
# component first.
check_trusted_path() {
  load_readonly_others || return 1
  check_ancestors_disjoint "$1" || return 1
  if [ ! -d "$1" ]; then
    echo "piDir $(fmt_path "$1") missing or not a directory" >&2
    return 1
  fi
  if [ -n "$req_owner" ]; then
    check_exclusive_ancestors "$1" || return 1
  fi
  resolve_nul -e "$1" resolved_pi || return 1
  check_target_disjoint "piDir" "$resolved_pi"
}

# check_readonly_paths <path>...: --mode readonly checks (after load_mounts).
# Read-only exports that hold no Git repository (gcloud configuration, the
# staged host key). Like every export they may have no symlink component (a
# guest-writable symlink could otherwise redirect them), but they may not exist
# yet (realpath -m) and on-disk links are not a concern. The running-daemon scan
# and the configured writable directories are loaded once for all targets.
check_readonly_paths() {
  local ro_dir
  load_readonly_others || return 1
  for ro_dir in "$@"; do
    check_ancestors_disjoint "$ro_dir" || return 1
    resolve_nul -m "$ro_dir" resolved_ro || return 1
    check_target_disjoint "read-only export" "$resolved_ro" || return 1
  done
}

# check_writable_paths <path>...: --mode writable checks (after load_mounts).
# Nothing else may reach a writable export: not a trusted piDir, not a
# read-only export, not another running or configured writable export and not
# another target of this unit (this unit's own virtiofsd is not running yet, it
# starts after this check).
check_writable_paths() {
  local ti t
  load_all_active || return 1
  add_others "trusted/read-only export" "${against[@]}" "${ro_paths[@]}" || return 1
  if [ "$allow_shared_target" -eq 1 ]; then
    # Strict entries first: a running daemon whose path equals a configured
    # peer is covered by the unrelaxed entry (a duplicate path is registered
    # once).
    add_others "configured writable export" "${writable_peers[@]}" || return 1
    others_exact_ok=1
    add_others "running writable export" "${rw_paths[@]}" || return 1
    others_exact_ok=0
  else
    add_others "running writable export" "${rw_paths[@]}" || return 1
    add_others "configured writable export" "${writable_peers[@]}" || return 1
  fi
  for ((ti = 1; ti <= $#; ti++)); do
    t="${!ti}"
    # No guest-modifiable symlink may exist along an export path, nor may an
    # ancestor sit inside another export.
    check_ancestors_disjoint "$t" || return 1
    resolve_nul -m "$t" resolved_t || return 1
    check_target_disjoint "writable export" "$resolved_t" || return 1
    # Later targets are checked against this one: the others list now also
    # holds every target seen so far (a duplicate would already have failed
    # check_against above, so nothing is skipped). The last target has no
    # successor, so it is not added.
    if [ "$ti" -lt "$#" ]; then
      register_other "writable export" "$resolved_t" "${t_pairs[@]}"
    fi
  done
}

# run_checks <path>...: the disjointness checks of the selected --mode against a
# freshly loaded mount table (load_mounts).
run_checks() {
  case "$mode" in
    trusted) check_trusted_path "$1" ;;
    readonly) check_readonly_paths "$@" ;;
    writable) check_writable_paths "$@" ;;
    *) usage ;;
  esac
}

# scan_trusted_tree <resolved_path>: fails on an on-disk symlink or a
# hard-linked file anywhere below the trusted piDir. An on-disk symlink would
# let the guest-trusted tree redirect the host (for example a hooks/ or metadata
# path), and a hard link would let a file be reached from outside the export,
# so path and mount checks alone would not isolate them. Last, because it walks
# every file while the checks above reject a misplaced tree cheaply. With
# --require-exclusive-owner the same walk also fails on the piDir itself or any
# entry that is not owned by that UID or is group- or other-writable. Entries
# are NUL-delimited (type, link count, permission bits, path) so odd names are
# kept verbatim.
scan_trusted_tree() {
  local -a bad_entry=() bad_expr=(-type l -o -type f -links +1)
  if [ -n "$req_owner" ]; then
    bad_expr+=(-o ! -uid "$req_owner" -o -perm /022)
  fi
  mapfile -d "" -t bad_entry < <(find "$1" \( "${bad_expr[@]}" \) -printf '%y\0%n\0%m\0%p\0' -quit 2> /dev/null)
  wait "$!" || {
    echo "cannot scan piDir $(fmt_path "$1") for symlinks or hard links" >&2
    return 1
  }
  if [ "${#bad_entry[@]}" -eq 0 ]; then
    return 0
  fi
  if [ "${#bad_entry[@]}" -ne 4 ]; then
    echo "cannot scan piDir $(fmt_path "$1") for symlinks or hard links" >&2
  elif [ "${bad_entry[0]}" = "l" ]; then
    echo "piDir $(fmt_path "$1") contains on-disk symlink $(fmt_path "${bad_entry[3]}")" >&2
  elif [ "${bad_entry[0]}" = "f" ] && [ "${bad_entry[1]}" -gt 1 ]; then
    echo "piDir $(fmt_path "$1") contains hard-linked file $(fmt_path "${bad_entry[3]}") (st_nlink > 1)" >&2
  else
    echo "piDir $(fmt_path "$1") contains $(fmt_path "${bad_entry[3]}"), not owned by uid $req_owner or group/other-writable (mode ${bad_entry[2]})" >&2
  fi
  return 1
}

# load_mounts: (re)snapshot the host mount table and drop every cache derived
# from an earlier snapshot. One findmnt --json call, unpacked ONCE into the
# mount_*[] arrays (all-or-nothing, see mounts_jq); every backing-storage and
# nested-mount lookup afterwards works from those arrays without further
# findmnt or jq processes. Also records the host's own root, to tell it from a
# dedicated exported filesystem root in a virtiofsd's mountinfo (see
# load_daemon_mountinfo).
load_mounts() {
  local mount_json i
  local -a flat=()
  mount_dev=()
  mount_fsroot=()
  mount_target=()
  mount_fstype=()
  mount_by_target=()
  path_id=()
  desc_cache=()
  desc_by_anc_path=()
  desc_by_anc_id=()
  ids_self=()
  ids_anc=()
  other_paths=()
  other_labels=()
  other_pairs=()
  other_starts=()
  other_lens=()
  other_exact_ok=()
  seen=()
  ro_paths=()
  ro_opened=()
  rw_paths=()
  rw_opened=()
  tr_paths=()
  tr_opened=()
  ro_opened_seen=()
  rw_opened_seen=()
  tr_opened_seen=()
  mount_json="$(findmnt --json --list -o MAJ:MIN,FSROOT,TARGET,FSTYPE)" || {
    echo "cannot read the host mount table" >&2
    return 1
  }
  mapfile -d "" -t flat < <(jq -e -j "$mounts_jq" <<< "$mount_json")
  if [ "${#flat[@]}" -lt 4 ] || [ $((${#flat[@]} % 4)) -ne 0 ]; then
    echo "cannot parse the host mount table" >&2
    return 1
  fi
  for ((i = 0; i < ${#flat[@]}; i += 4)); do
    mount_dev+=("${flat[i]}")
    mount_fsroot+=("${flat[i + 1]}")
    mount_target+=("${flat[i + 2]}")
    mount_fstype+=("${flat[i + 3]}")
    # Later mounts on one target are stacked on top and win.
    mount_by_target["${flat[i + 2]}"]=$((i / 4))
  done
  load_mount_ancestors || return 1
  host_root_dev=""
  host_root_fsroot=""
  backing_id / host_root_dev host_root_fsroot || {
    echo "cannot determine the host root filesystem" >&2
    return 1
  }
}

# release_lock: drop the start-up lock (the checks are done).
release_lock() {
  if [ -n "$lock_file" ]; then
    exec 9>&-
  fi
}

# pin_cleanup: EXIT trap of --pin-and-exec; a failure after the bind mount
# detaches the pinned mountpoint again and one after the lease was written
# removes it (exec success replaces the shell, so the trap never runs for a
# started daemon).
pin_cleanup() {
  if [ -n "$lease_tmp" ]; then
    rm -f -- "$lease_tmp" 2> /dev/null || true
  fi
  if [ -n "$lease_file" ]; then
    rm -f -- "$lease_file" 2> /dev/null || true
  fi
  if [ "$pin_mounted" -eq 1 ]; then
    umount -l -- "$pin_mount" 2> /dev/null || true
  fi
}

# write_lease: --pin-and-exec with --lock-file: atomically (temporary file, then
# rename) record LEASEDIR/PID.lease for this process, which becomes the daemon
# on exec with the same PID and start time: mode, PID, start time, the daemon's
# --socket-path (from the command line to exec) and the pinned mount's
# (MAJ:MIN, fsroot) pairs, from the mount table loaded by the last load_mounts.
# Called with the lock held, before it is released (see load_leases).
write_lease() {
  local wl_i wl_socket="" wl_start wl_pair
  local -a wl_pairs=()
  [ -n "$lease_dir" ] || return 0
  for ((wl_i = 0; wl_i < ${#exec_cmd[@]}; wl_i++)); do
    case "${exec_cmd[wl_i]}" in
      --socket-path=*) wl_socket="${exec_cmd[wl_i]#--socket-path=}" ;;
      --socket-path) wl_socket="${exec_cmd[wl_i + 1]:-}" ;;
      *) ;;
    esac
  done
  proc_starttime "$$" wl_start || {
    echo "cannot read the start time of process $$" >&2
    return 1
  }
  load_pairs "$pin_mount" wl_pairs || return 1
  # Beside the lock file, whose directory exists: only the last component.
  if [ ! -e "$lease_dir" ] && [ ! -L "$lease_dir" ]; then
    mkdir -m 0700 -- "$lease_dir" || {
      echo "cannot create lease directory $(fmt_path "$lease_dir")" >&2
      return 1
    }
  fi
  if [ -L "$lease_dir" ] || [ ! -d "$lease_dir" ] || [ ! -O "$lease_dir" ]; then
    echo "lease directory $(fmt_path "$lease_dir") is not a directory owned by us" >&2
    return 1
  fi
  lease_tmp="$(mktemp -- "$lease_dir/.lease.XXXXXX")" || {
    echo "cannot create a lease in $(fmt_path "$lease_dir")" >&2
    return 1
  }
  {
    printf '%s\0' "$mode" "$$" "$wl_start" "$wl_socket"
    for wl_pair in "${wl_pairs[@]}"; do
      printf '%s\0' "$wl_pair"
    done
  } > "$lease_tmp" || {
    echo "cannot write the lease $(fmt_path "$lease_tmp")" >&2
    return 1
  }
  lease_file="$lease_dir/$$.lease"
  mv -f -- "$lease_tmp" "$lease_file" || {
    echo "cannot install the lease $(fmt_path "$lease_file")" >&2
    return 1
  }
  lease_tmp=""
}

# pin_and_exec: --pin-and-exec. In the unit's own (PrivateTmp) mount namespace,
# validate the single target, bind-mount that exact directory onto $pin_mount
# (read-only unless --mode writable), validate the pinned mount itself against a
# fresh mount table, then exec the command with the lock released. The daemon
# therefore opens the validated, pinned inode with nothing in between to race.
pin_and_exec() {
  local target="${targets[0]}" t resolved_target target_id dm_k want_dev want_root got_dev got_root
  local -a pre_ids=() post_ids=() dm_desc=()
  trap pin_cleanup EXIT
  # Its parent (the unit's private /tmp) exists; -m with -p would only apply to
  # the last component, so create just that one.
  if [ ! -e "$pin_mount" ] && [ ! -L "$pin_mount" ]; then
    mkdir -m 0700 -- "$pin_mount" || {
      echo "cannot create $(fmt_path "$pin_mount")" >&2
      return 1
    }
  fi
  if [ -L "$pin_mount" ] || [ ! -d "$pin_mount" ] || [ ! -O "$pin_mount" ]; then
    echo "pinned mountpoint $(fmt_path "$pin_mount") is not a directory owned by us" >&2
    return 1
  fi
  load_mounts || return 1
  for t in "${mount_target[@]}"; do
    if [ "$t" = "$pin_mount" ]; then
      echo "pinned mountpoint $(fmt_path "$pin_mount") is already a mount" >&2
      return 1
    fi
  done
  # Sample the identity first: run_checks proves $target has no symlink
  # component only at that instant, so a later swap of any ancestor for a
  # symlink (or an ABA swap) must change the identity that the bind mount
  # below is compared against.
  if [ ! -d "$target" ] || [ -L "$target" ]; then
    echo "export $(fmt_path "$target") missing or not a directory" >&2
    return 1
  fi
  stat_ids pre_ids "$target" || {
    echo "cannot identify $(fmt_path "$target")" >&2
    return 1
  }
  run_checks "$target" || return 1
  # A bind mount (no --rbind) exposes the underlying directory only: a strict
  # descendant mount would be masked and whatever lies beneath it exposed
  # instead. Refuse before binding. Mounts on the target itself (stacked, or a
  # differently spelled name of the same directory) are not descendants.
  # The target has no symlink component (run_checks), so it and its resolved
  # path are one directory: pre_ids is also the identity of resolved_target.
  resolve_nul -e "$target" resolved_target || return 1
  target_id="${pre_ids[0]}"
  descendant_mounts "$resolved_target" dm_desc || return 1
  for dm_k in "${dm_desc[@]}"; do
    if [ "${mount_target[dm_k]}" != "$resolved_target" ] \
      && { [ -z "$target_id" ] || [ "${path_id["${mount_target[dm_k]}"]:-}" != "$target_id" ]; }; then
      echo "refusing to pin $(fmt_path "$resolved_target"): nested mount at $(fmt_path "${mount_target[dm_k]}") would be bypassed by bind mount" >&2
      return 1
    fi
  done
  pin_mounted=1
  mount --bind -- "$target" "$pin_mount" || {
    echo "cannot bind-mount $(fmt_path "$target") onto $(fmt_path "$pin_mount")" >&2
    return 1
  }
  if [ "$mode" != "writable" ]; then
    mount -o remount,ro,bind -- "$pin_mount" || {
      echo "cannot remount $(fmt_path "$pin_mount") read-only" >&2
      return 1
    }
  fi
  stat_ids post_ids "$pin_mount" || {
    echo "cannot identify $(fmt_path "$pin_mount")" >&2
    return 1
  }
  if [ "${pre_ids[0]}" != "${post_ids[0]}" ]; then
    echo "$(fmt_path "$target") changed while being pinned" >&2
    return 1
  fi
  load_mounts || return 1
  # What the kernel really bound must be the directory $target names (no
  # symlink component): its mount entry must be exactly at the pinned
  # mountpoint (a containing mount would give the right derived identity
  # without proving anything) and have the (MAJ:MIN, fsroot) of $target.
  if [ -z "${mount_by_target["$pin_mount"]:-}" ]; then
    echo "pinned mountpoint $(fmt_path "$pin_mount") is not a mount after binding" >&2
    return 1
  fi
  backing_id "$target" want_dev want_root || return 1
  backing_id "$pin_mount" got_dev got_root || return 1
  if [ "$want_dev" != "$got_dev" ] || [ "$want_root" != "$got_root" ]; then
    echo "pinned mount of $(fmt_path "$target") is not the directory that was validated" >&2
    return 1
  fi
  run_checks "$pin_mount" || return 1
  # Still under the lock: leave the lease that stands for this process (soon
  # the daemon, same PID and start time) until it shows in /proc.
  write_lease || return 1
  # The checks are done: other units' start-up checks need not wait for the
  # tree walk.
  release_lock
  if [ "$mode" = "trusted" ]; then
    scan_trusted_tree "$pin_mount" || return 1
  fi
  exec "${exec_cmd[@]}"
}

# --pin-and-exec: a single target, at the fixed mountpoint other units
# recognize (pinned_share_dir), disjoint from the target.
if [ -n "$pin_mount" ]; then
  if [ "${#targets[@]}" -ne 1 ] || [ "$pin_mount" != "$pinned_share_dir" ] \
    || paths_overlap "$pin_mount" "${targets[0]}"; then
    usage
  fi
fi

# Serialize concurrent checks across units.
if [ -n "$lock_file" ]; then
  exec 9> "$lock_file" || {
    echo "cannot open lock file $(fmt_path "$lock_file")" >&2
    exit 1
  }
  flock 9 || {
    echo "cannot lock $(fmt_path "$lock_file")" >&2
    exit 1
  }
fi

if [ -n "$pin_mount" ]; then
  pin_and_exec || exit 1
fi

load_mounts || exit 1
run_checks "${targets[@]}" || exit 1
if [ "$mode" = "trusted" ]; then
  # The lock only serializes the checks above; release it before the tree walk
  # so that other units' start-up checks are not blocked by a large tree.
  release_lock
  scan_trusted_tree "$resolved_pi" || exit 1
fi
