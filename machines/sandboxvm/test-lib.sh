# shellcheck shell=bash
# Shared workspace and diagnostics for the sandboxvm Bash tests.
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }
skip() {
  printf 'SKIP: %s\n' "$*"
  # The suites run some checks in subshells, so record skips in the workspace.
  printf '  - %s\n' "$*" >> "$T/skipped"
}
report_skips() {
  if [[ -s $T/skipped ]]; then
    printf '%s\n' 'Not verified (skipped):'
    cat -- "$T/skipped"
  fi
}

require_non_root() {
  (( EUID != 0 )) || fail 'run as a non-root user so permission-boundary tests are meaningful'
}

validate_tmp_parent() {
  local base=$1 require_nix_abs=${2:-0} owner mode canonical
  [ ! -L "$base" ] && [ -d "$base" ] || fail 'TMPDIR must be a real directory, not a symlink'
  read -r owner mode < <(stat -c '%u %a' -- "$base") || fail 'could not determine TMPDIR owner/mode'
  [[ $owner == "$EUID" || $owner == 0 ]] || fail 'TMPDIR must be owned by the current user or root'
  [[ $owner != 0 ]] || [ -k "$base" ] || fail 'root-owned TMPDIR must have the sticky bit set'
  if [[ ! -k $base ]] && (( (8#$mode & 8#022) != 0 )); then
    fail 'TMPDIR writable by other users must have the sticky bit set'
  fi
  canonical=$(realpath -e -- "$base") || fail 'could not canonicalize TMPDIR'
  [[ ${base%/} == "$canonical" ]] || fail 'TMPDIR must be a canonical absolute path without symlink ancestors'
  # Both Nix paths and relocated README shell recipes need a simple alphabet.
  if ! [[ $canonical =~ ^(/[A-Za-z0-9._-]+)+$ ]]; then
    if [[ $require_nix_abs == 1 ]]; then
      fail 'TMPDIR must be a canonical absolute path accepted by the sandboxvm Nix options'
    fi
    fail 'TMPDIR must be a canonical absolute path using only letters, digits, dot, underscore, hyphen, and slash'
  fi
  case "$canonical/" in "$REPO_ROOT/"*) fail 'TMPDIR must be outside the repository' ;; esac
}

cleanup() (
  # Pin the original parent for relative operations; never resolve and delete
  # a replacement symlink or unrelated directory at the old workspace path.
  cd -P -- "${T%/*}" || return 0
  [[ $(pwd -P) == "${T%/*}" ]] || return 0
  local name=./${T##*/}
  if [[ ! -L $name && -d $name && -O $name \
    && $(stat -c '%d:%i' -- "$name") == "$temp_identity" ]]; then
    chmod -R u+w -- "$name"
    rm -rf -- "$name"
  fi
)

init_test_workspace() {
  local prefix=$1 base=${TMPDIR:-/tmp}
  validate_tmp_parent "$base" "${2:-0}"
  umask 077
  T=$(mktemp -d -- "${base%/}/$prefix.XXXXXX") || fail 'could not create temporary workspace'
  readonly T
  temp_identity=$(stat -c '%d:%i' -- "$T") || fail 'could not record temporary workspace identity'
  readonly temp_identity
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

test_tmpdir_validation() {
  local script=$1 tmp=$T/tmpdir i status
  local -a bad_paths=(symlink missing file)
  local -a reasons=('symlinked parent' 'non-existent directory' 'non-directory file')
  mkdir -- "$tmp"
  ln -s -- "$tmp" "$tmp/symlink"
  : > "$tmp/file"
  for i in "${!bad_paths[@]}"; do
    status=0
    TMPDIR="$tmp/${bad_paths[$i]}" bash "$script" > "$tmp/validation.log" 2>&1 || status=$?
    [[ $status == 1 ]] && grep -Fxq 'FAIL: TMPDIR must be a real directory, not a symlink' "$tmp/validation.log" \
      || fail "TMPDIR validation did not reject ${reasons[$i]} for the expected reason (exit $status)"
  done
  mkdir -- "$tmp/child"
  status=0
  TMPDIR="$tmp/symlink/child" bash "$script" > "$tmp/validation.log" 2>&1 || status=$?
  [[ $status == 1 ]] && grep -Fxq 'FAIL: TMPDIR must be a canonical absolute path without symlink ancestors' "$tmp/validation.log" \
    || fail "TMPDIR validation did not reject a symlinked ancestor (exit $status)"
  mkdir -- "$tmp/unsticky"
  chmod 0777 -- "$tmp/unsticky"
  status=0
  TMPDIR="$tmp/unsticky" bash "$script" > "$tmp/validation.log" 2>&1 || status=$?
  [[ $status == 1 ]] && grep -Fxq 'FAIL: TMPDIR writable by other users must have the sticky bit set' "$tmp/validation.log" \
    || fail "TMPDIR validation did not reject a world-writable non-sticky directory (exit $status)"
  pass 'temporary workspace rejects symlinks, symlink ancestors, missing paths, regular files, and world-writable non-sticky directories'
}
