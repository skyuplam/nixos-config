#!/usr/bin/env bash
set -euo pipefail
export GIT_OPTIONAL_LOCKS=0 LC_ALL=C

if [[ -n ${CI:-} ]]; then : "${REQUIRE_PWSH=1}"; fi

cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
REPO_ROOT=$(pwd -P)
readonly REPO_ROOT
source "$REPO_ROOT/machines/sandboxvm/test-lib.sh"
require_non_root
init_test_workspace sandboxvm-win-pi-test
readonly provision=machines/sandboxvm/windows/provision.ps1
readonly readme=machines/sandboxvm/windows/README.md
# Split the retired name so the tree scan includes this very test.
readonly legacy_fn=sandboxvm_sync_''pi_config

test_provision_invariants() (
  local tmp=$T/provision status=0
  mkdir -- "$tmp"
  grep -rFn -- "$legacy_fn" machines/sandboxvm > "$tmp/legacy-hits" || status=$?
  [[ $status == 1 ]] || fail "retired sync name found or tree scan failed (grep exit $status)"
  grep -Eq '^[[:space:]]*\[Environment\]::SetEnvironmentVariable\([[:space:]]*'\''PI_CODING_AGENT_DIR'\'',[[:space:]]*'\''W:\\\.pi\\agent'\'',[[:space:]]*'\''Machine'\''[[:space:]]*\)' "$provision" \
    || fail 'machine PI_CODING_AGENT_DIR is not W:\.pi\agent'
  grep -Eq '^[[:space:]]*[^#[:space:]][^#]*config[[:space:]]+--system[[:space:]]+core\.symlinks[[:space:]]+true([[:space:]]|$)' "$provision" \
    || fail 'system core.symlinks is not enabled'
  status=0
  grep -Ei '^[[:space:]]*[^#[:space:]][^#]*(--system[^#]*core\.autocrlf|core\.autocrlf[^#]*--system)' "$provision" > "$tmp/autocrlf-hits" || status=$?
  [[ $status == 1 ]] || fail 'found a system core.autocrlf command or could not scan provisioning'

  # Match one call, not the scope of a later environment variable. Accept
  # multiline arguments, both PowerShell quote styles and enum notation.
  awk '
    /^[[:space:]]*#/ { next }
    { code = code " " tolower($0) }
    END {
      q = "[\047\042]"
      call = "\\[(system\\.)?environment\\] *:: *setenvironmentvariable *\\( *"
      value = "([^()]|\\([^()]*\\))*"
      scope = "(" q "machine" q "|\\[(system\\.)?environmentvariabletarget\\] *:: *machine)"
      gsub(/[[:space:]]+/, " ", code)
      exit (code ~ call q "git_config_global" q " *," value ", *" scope " *\\)")
    }
  ' "$provision" || fail 'provisioning must not set GIT_CONFIG_GLOBAL at Machine scope'

  awk '
    /^[[:space:]]*Set-Content[[:space:]]+-LiteralPath[[:space:]]+\$bootScript .* -Value[[:space:]]+@"\r?$/ { starts++; body = 1; next }
    body && /^"@\r?$/ { ends++; body = 0; next }
    body && !/^[[:space:]]*#/ { sub(/\r$/, ""); print }
    END { if (starts != 1 || ends != 1 || body) exit 1 }
  ' "$provision" > "$tmp/boot-template.ps1" || fail 'cannot extract generated boot.ps1'
  # Decode guest variables and replace host-only path interpolations with
  # inert strings; the provisioning script itself is never executed here.
  sed -e 's/`\$/\$/g' -e 's/\$(Join-Path [^)]*)/fixture-path/g' \
    "$tmp/boot-template.ps1" > "$tmp/boot.ps1"
  # Fallback contract when pwsh is absent. Flatten whitespace and delimit blocks
  # by balanced braces outside quoted strings, not indentation or line breaks.
  awk '
    function count(s, re,  n) {
      for (n = 0; match(s, re); n++) s = substr(s, RSTART + RLENGTH)
      return n
    }
    function closing(s, start,  i,c,d,q) {
      for (i = start; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q) {
          if (q == "\042" && c == "`") i++
          else if (c == q && substr(s, i + 1, 1) == q) i++
          else if (c == q) q = ""
        } else if (c == "\047" || c == "\042") q = c
        else if (c == "{") d++
        else if (c == "}" && --d == 0) return i
      }
      exit 1
    }
    function block(s, re,  start) {
      if (count(s, re) != 1 || !match(s, re)) exit 1
      start = RSTART + RLENGTH - 1
      end = closing(s, start)
      return substr(s, start + 1, end - start - 1)
    }
    { code = code " " tolower($0) }
    END {
      gsub(/[[:space:]]+/, " ", code)
      disk = block(code, "if *\\( *\\$[a-z0-9_]+\\.count -eq 1 *\\) *\\{")
      raw = block(disk, "if *\\( *\\$[a-z0-9_]+\\.partitionstyle -eq \047raw\047 *\\) *\\{")
      existing = block(substr(disk, end + 1), "^ *else *\\{")
      write = "set-acl +-literalpath +\047w:\\\\\047"
      if (count(code, write) != 1 || count(raw, "format-volume ") != 1 ||
          count(disk, "set-acl ") != 1 || !match(raw, "format-volume ") ||
          substr(raw, RSTART + RLENGTH) !~ write) exit 1
      if (existing !~ /get-acl +-literalpath +\047w:\\\047/ ||
          existing !~ /\.getowner *\(/ || existing !~ /\.getaccessrules *\(/ ||
          existing !~ /\.areaccessrulesprotected/ || existing !~ /\{ *throw / ||
          code ~ /s-1-5-32-545/) exit 1
    }
  ' "$tmp/boot.ps1" || fail 'boot.ps1 must set the private W:\ ACL only after RAW formatting and refuse unsafe existing ACLs without writing'

  # Extract the trust section by Git operations, not the local PowerShell
  # variables or the comments. The final allowlist write is in a top-level block.
  awk '
    /^[[:space:]]*#/ { next }
    /config[[:space:]]+--system[[:space:]]+.*--unset-all[[:space:]]+safe[.]directory[[:space:]]+\047P:\/\*\047/ { starts++; body = 1 }
    body { sub(/\r$/, ""); print }
    body && /--add[[:space:]]+safe[.]directory/ { add = 1 }
    body && add && /^}/ { ends++; body = 0 }
    END { if (starts != 1 || ends != 1 || body) exit 1 }
  ' "$provision" > "$tmp/safe-directory.ps1" || fail 'cannot extract legacy removal and safe.directory registration'
  grep -Eq -- '--system[[:space:]]+--includes[[:space:]]+--get-all[[:space:]]+safe\.directory' "$tmp/safe-directory.ps1" \
    || fail 'safe.directory validation does not inspect included system config'
  grep -Fq -- "--get-regexp '^include(if)?\\.'" "$tmp/safe-directory.ps1" \
    && grep -Eq '^[[:space:]]*throw .*system Git include/includeIf directives' "$tmp/safe-directory.ps1" \
    || fail 'provisioning must reject system include and includeIf directives'
  awk '
    /^[[:space:]]*#/ { next }
    index($0, "\047*\047") || index($0, "\"*\"") { exit 1 }
    /@[[:space:]]*\([[:space:]]*(\047I:\/\*\047[[:space:]]*,[[:space:]]*\047P:\/\047|\047P:\/\047[[:space:]]*,[[:space:]]*\047I:\/\*\047)[[:space:]]*\)/ { allowlist++ }
    /-notin|-notcontains/ { compares = 1 }
    compares && /^[[:space:]]*throw([[:space:]]|$)/ { rejects = 1 }
    END { if (allowlist != 1 || !rejects) exit 1 }
  ' "$tmp/safe-directory.ps1" || fail 'safe.directory must allow exactly I:/* and P:/ and throw on unexpected entries'
  awk '
    BEGIN { takeown = "(^|[^[:alnum:]_])takeown(\\.exe)?([^[:alnum:]_]|$)" }
    /^[[:space:]]*throw .*legacy BUILTIN\\Users/ {
      rejects++
      if ($0 !~ /[Nn]o in-place repair: run \047sudo sandboxvm-win-reset-work --snapshot <id>\047 on the host/ ||
          tolower($0) ~ takeown || tolower($0) ~ /as administrator|icacls|set-acl|setowner/) exit 1
    }
    tolower($0) ~ takeown || tolower($0) ~ /icacls(\.exe)?[^[:alnum:]]+.*(\/setowner|\/reset)/ { exit 1 }
    END { if (rejects != 1) exit 1 }
  ' "$tmp/boot.ps1" || fail 'existing unsafe W: diagnostic must direct users to host reset only, not in-place Administrator repair'
  # Static fallback is a structural tripwire, not a substitute for the SID
  # and effective-rights matrix below. Exact masks can reject unwanted rights
  # without naming each forbidden bit, and an Allow-only predicate rejects Deny.
  local acl_failed=0
  if ! awk '
    /^function New-WorkRootAcl[[:space:]]*\{/ { body = 1 }
    body && /^}/ { body = 0 }
    body && /\047Modify\047|::Modify([^[:alnum:]_]|$)/ { modify = 1 }
    END { exit !modify }
  ' "$tmp/boot.ps1"; then
    printf '%s\n' 'FAIL: New-WorkRootAcl lacks an agent Modify grant' >&2
    acl_failed=1
  fi
  if ! awk '
    /\.FileSystemRights/ { rights = 1 }
    /\.AccessControlType/ && /(-ne.*Allow|::Deny|\047Deny\047)/ { rejects_deny = 1 }
    END { exit !(rights && rejects_deny) }
  ' "$tmp/boot.ps1"; then
    printf '%s\n' 'FAIL: existing W: verification lacks access-mask comparison or Deny-rule rejection' >&2
    acl_failed=1
  fi
  if ! awk '
    /Get-Acl[[:space:]]+-LiteralPath[[:space:]]+\047W:\\\047/ { existing = 1 }
    existing && /refusing to start sshd/ { existing = 0 }
    existing { code = code " " tolower($0) }
    END {
      gsub(/[[:space:]]+/, " ", code)
      # An explicit Synchronize allowance and Modify comparison are needed:
      # a Modify subset plus a short denylist of privileged bits is not exact.
      exit !(code ~ /(-eq|-ne|-bor)[^{};]*::modify([^[:alnum:]_]|$)/ &&
             code ~ /-(bor|bnot|band)[^{};]*::synchronize([^[:alnum:]_]|$)/)
    }
  ' "$tmp/boot.ps1"; then
    printf '%s\n' 'FAIL: existing W: verification must compare exact agent Modify rights, modulo Synchronize' >&2
    acl_failed=1
  fi
  if ! command -v pwsh >/dev/null 2>&1; then
    [[ ${REQUIRE_PWSH:-0} != 1 ]] || fail 'REQUIRE_PWSH=1 but pwsh is not available'
    skip 'PowerShell ACL and safe.directory behavior (pwsh unavailable)'
    return "$acl_failed"
  fi

  local config=$tmp/gitconfig included=$tmp/included.gitconfig real_git
  real_git=$(command -v git)
  cd -- "$tmp"
  mkdir -- "$tmp/home"
  provision_env() {
    env -i "PATH=$PATH" "HOME=$tmp/home" "TMPDIR=$tmp" LC_ALL=C GIT_OPTIONAL_LOCKS=0 \
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null "$@"
  }
  provision_env pwsh -NoLogo -NoProfile -NonInteractive -File \
    "$REPO_ROOT/machines/sandboxvm/windows/test-workspace-acl.ps1" -BootPath "$tmp/boot.ps1" \
    || fail 'PowerShell workspace ACL behavior failed'
  pass 'PowerShell workspace ACL (RAW format/write order, exact protected DACL, existing-W: refusals without writes, and trusted owners accepted)'
  (( acl_failed == 0 )) || fail 'provisioning ACL structural checks failed'

  fixture_config() { provision_env "$real_git" config --file "$@"; }
  cat > "$tmp/git-stub" <<'SH'
#!/usr/bin/env bash
set -eu
[[ $1 == config && $2 == --system ]] || exit 98
shift 2
exec "$REAL_GIT" config --file "$TEST_GIT_CONFIG" "$@"
SH
  chmod u+x -- "$tmp/git-stub"
  cat > "$tmp/run.ps1" <<'PS'
$ErrorActionPreference = 'Stop'
$gitExe = Join-Path $PSScriptRoot 'git-stub'
& (Join-Path $PSScriptRoot 'safe-directory.ps1')
PS
  run_safe_directory() {
    provision_env "REAL_GIT=$real_git" "TEST_GIT_CONFIG=$config" \
      pwsh -NoLogo -NoProfile -NonInteractive -File "$tmp/run.ps1" > "$tmp/pwsh.log" 2>&1
  }
  fixture_config "$config" --add safe.directory 'P:/*'
  fixture_config "$config" --add safe.directory 'I:/*'
  run_safe_directory || fail 'PowerShell legacy safe.directory migration failed'
  [[ $(fixture_config "$config" --includes --get-all safe.directory | sort) == $'I:/*\nP:/' ]] \
    || fail 'PowerShell migration did not install exactly the I:/* and P:/ allowlist'
  cp -- "$config" "$tmp/before-rerun"
  run_safe_directory || fail 'PowerShell safe.directory idempotent rerun failed'
  cmp -s -- "$config" "$tmp/before-rerun" || fail 'PowerShell rerun changed the effective allowlist configuration'

  local case_name wildcard_config expected_error status
  for case_name in direct included conditional; do
    : > "$config"
    wildcard_config=$config
    expected_error='unexpected Git safe.directory entries: *'
    case $case_name in
      included|conditional)
        wildcard_config=$included
        : > "$included"
        expected_error='system Git include/includeIf directives:'
        if [[ $case_name == included ]]; then
          fixture_config "$config" --add include.path "$included"
        else
          fixture_config "$config" --add 'includeIf.gitdir:C:/other/.path' "$included"
        fi ;;
    esac
    fixture_config "$wildcard_config" --add safe.directory '*'
    [[ $(fixture_config "$wildcard_config" --get-all safe.directory) == '*' ]] \
      || fail "$case_name wildcard fixture does not contain a wildcard"
    if [[ $case_name == conditional ]]; then
      # An effective-value check alone cannot see this currently inactive include.
      status=0
      fixture_config "$config" --includes --get-all safe.directory > "$tmp/conditional-values" || status=$?
      [[ $status == 1 && ! -s $tmp/conditional-values ]] || fail 'conditional wildcard fixture is unexpectedly active'
    else
      [[ $(fixture_config "$config" --includes --get-all safe.directory) == '*' ]] \
        || fail "$case_name wildcard fixture is not effective"
    fi
    cp -- "$config" "$tmp/before-wildcard"
    cp -- "$wildcard_config" "$tmp/before-effective-wildcard"
    status=0
    run_safe_directory || status=$?
    [[ $status == 1 ]] && grep -Fq -- "$expected_error" "$tmp/pwsh.log" \
      || fail "PowerShell did not throw as expected for the $case_name wildcard (exit $status)"
    cmp -s -- "$config" "$tmp/before-wildcard" && cmp -s -- "$wildcard_config" "$tmp/before-effective-wildcard" \
      || fail "PowerShell changed trust configuration on $case_name wildcard refusal"
  done
  pass 'PowerShell provisioning invariants (migration, idempotency, direct wildcard and include/includeIf refusal)'
)

test_shell_hook() (
  local tmp=$T/shell-hook template=$T/shell-hook/template.sh hook=$T/shell-hook/99-sandboxvm.sh
  local expected_git_config='W:\.config\git\windows.gitconfig' failed=0 status=0
  mkdir -p -- "$tmp/home" "$tmp/bin"
  awk '
    /^\$sandboxShellHookContent = @\047\r?$/ { starts++; body = 1; next }
    body && /^\047@\r?$/ { ends++; body = 0; next }
    body { sub(/\r$/, ""); print }
    END { if (starts != 1 || ends != 1 || body) exit 1 }
  ' "$provision" > "$template" || fail 'cannot extract the Git Bash profile hook'
  # Exercise the actual template with its mount path relocated to each
  # fixture cwd. Do not rewrite the Windows value asserted below.
  render_hook() {
    sed -E -e "s/__AGENT_USER__/$1/g" \
      -e "s@(^|[[:space:]\"='(])/w([^[:alnum:]_.-]|$)@\1./w\2@g" "$template" > "$hook"
    bash -n "$hook"
  }
  render_hook pi-agent
  cat > "$tmp/bin/id" <<'SH'
#!/usr/bin/env bash
[[ $# == 1 && $1 == -un ]] || exit 98
printf '%s\n' "$TEST_ID_USER"
exit "$TEST_ID_STATUS"
SH
  chmod u+x -- "$tmp/bin/id"
  clean_bash() { env -i "PATH=$tmp/bin:$PATH" "HOME=$tmp/home" LC_ALL=C GIT_OPTIONAL_LOCKS=0 "$@"; }

  mkdir -p -- "$tmp/regular/w/.config/git"
  printf '[core]\n' > "$tmp/regular/w/.config/git/windows.gitconfig"
  cd -- "$tmp/regular"
  clean_bash TEST_ID_USER=pi-agent TEST_ID_STATUS=0 bash --noprofile --norc -c '
    source "$1" || exit 10
    for name in "$2" sandboxvm_init_rustup _sandboxvm_reset_tty sandboxvm_init_git_config; do
      if declare -F "$name" > /dev/null; then exit 11; fi
    done
    [[ -z ${PROMPT_COMMAND[*]-} && ! -v GIT_CONFIG_GLOBAL ]] || exit 12
  ' bash "$hook" "$legacy_fn" > "$tmp/noninteractive.log" 2>&1 || fail 'non-interactive hook state changed'
  [[ ! -s $tmp/noninteractive.log ]] || fail 'non-interactive hook emitted output'
  # -i forces interactive mode even in CI without a TTY. Ignore startup
  # job-control messages; the command checks state through its exit status.
  clean_bash TEST_ID_USER=pi-agent TEST_ID_STATUS=0 bash --noprofile --norc -ic '
    { source "$1" && source "$1"; } > "$3" 2> "$4" || exit 10
    if declare -F "$2" > /dev/null; then exit 11; fi
    declare -F sandboxvm_init_rustup _sandboxvm_reset_tty > /dev/null || exit 12
    count=0
    for entry in "${PROMPT_COMMAND[@]}"; do
      IFS=";" read -r -a commands <<< "$entry"
      for cmd in "${commands[@]}"; do
        if [[ $cmd =~ ^[[:space:]]*_sandboxvm_reset_tty[[:space:]]*$ ]]; then ((count+=1)); fi
      done
    done
    (( count == 1 )) || exit 13
    declare -F sandboxvm_init_git_config > /dev/null || exit 14
    [[ ${GIT_CONFIG_GLOBAL-} == "$5" && $(printenv GIT_CONFIG_GLOBAL) == "$5" ]] || exit 15
  ' bash "$hook" "$legacy_fn" "$tmp/source.out" "$tmp/source.err" "$expected_git_config" \
    > "$tmp/interactive.log" 2>&1 || status=$?
  case $status in
    0) ;;
    14) printf '%s\n' 'FAIL: interactive double-sourcing did not define sandboxvm_init_git_config' >&2; failed=1 ;;
    15) printf '%s\n' 'FAIL: interactive double-sourcing did not retain the exported Git config path' >&2; failed=1 ;;
    *) fail "interactive hook functions or prompt registration are wrong (exit $status)" ;;
  esac
  [[ ! -s $tmp/source.out && ! -s $tmp/source.err ]] || fail 'interactive double-sourcing emitted output'

  check_git_config() (
    local label=$1 fixture=$2 username=$3 id_status=$4 expected=$5 status=0
    shift 5
    cd -- "$fixture" || fail "$label: cannot enter Git config fixture"
    clean_bash "TEST_ID_USER=$username" "TEST_ID_STATUS=$id_status" "$@" bash --noprofile --norc -ic '
      source "$1" > "$3" 2> "$4" || exit 10
      if [[ $2 == unset ]]; then
        [[ ! -v GIT_CONFIG_GLOBAL ]] || exit 11
      else
        [[ ${GIT_CONFIG_GLOBAL-} == "$2" && $(printenv GIT_CONFIG_GLOBAL) == "$2" ]] || exit 12
      fi
    ' bash "$hook" "$expected" "$tmp/source.out" "$tmp/source.err" > "$tmp/interactive.log" 2>&1 || status=$?
    case $status in
      0) ;;
      11) fail "$label: GIT_CONFIG_GLOBAL was set but must remain unset" ;;
      12) fail "$label: GIT_CONFIG_GLOBAL was not exported as $expected" ;;
      *) fail "$label: interactive hook failed before the Git config assertion (exit $status)" ;;
    esac
    if [[ $expected == "$expected_git_config" ]]; then
      [[ ! -s $tmp/source.out && ! -s $tmp/source.err ]] || fail "$label: interactive hook emitted output"
    fi
  )
  run_git_config_case() { check_git_config "$@" || failed=1; }
  run_git_config_case 'agent username' "$tmp/regular" pi-agent 0 "$expected_git_config"
  run_git_config_case 'mixed-case agent username' "$tmp/regular" PI-Agent 0 "$expected_git_config"
  run_git_config_case 'empty caller value' "$tmp/regular" pi-agent 0 "$expected_git_config" GIT_CONFIG_GLOBAL=
  run_git_config_case 'caller override' "$tmp/regular" pi-agent 0 /dev/null GIT_CONFIG_GLOBAL=/dev/null
  run_git_config_case Administrator "$tmp/regular" Administrator 0 unset
  run_git_config_case SYSTEM "$tmp/regular" SYSTEM 0 unset
  # Failed identity lookup must not trust an apparent match on stdout.
  run_git_config_case 'failed id -un' "$tmp/regular" pi-agent 1 unset

  local fixture component label
  mkdir -p -- "$tmp/missing/w/.config/git" "$tmp/directory/w/.config/git/windows.gitconfig"
  run_git_config_case 'missing Git config' "$tmp/missing" pi-agent 0 unset
  run_git_config_case 'Git config is a directory' "$tmp/directory" pi-agent 0 unset
  for component in w w/.config w/.config/git w/.config/git/windows.gitconfig; do
    label="symlink at $component"
    fixture=$tmp/link-${component//\//_}
    mkdir -p -- "$fixture/w/.config/git"
    printf '[core]\n' > "$fixture/w/.config/git/windows.gitconfig"
    # Keep the entire chain readable via the link. A mere -f check still
    # succeeds, so each case actually exercises that link rejection.
    mv -- "$fixture/$component" "$fixture/target"
    ln -s -- "$fixture/target" "$fixture/$component"
    run_git_config_case "$label" "$fixture" pi-agent 0 unset
  done

  render_hook custom-agent
  run_git_config_case 'configured non-default agent' "$tmp/regular" custom-agent 0 "$expected_git_config"
  run_git_config_case 'default agent not configured' "$tmp/regular" pi-agent 0 unset

  cd -- "$REPO_ROOT"
  # Verify the provisioning write too: rendering the extracted copy for the
  # Bash tests would otherwise conceal a missing PowerShell replacement.
  if ! awk '
    /^[[:space:]]*#/ { next }
    /^\$sandboxShellHook[[:space:]]*=[[:space:]]*Join-Path[[:space:]]+\$bashProfileD[[:space:]]+[\047\042]99-sandboxvm\.sh[\047\042][[:space:]]*\r?$/ { target++ }
    /^\$sandboxShellHookContent = @\047\r?$/ { body = 1; next }
    body && /^\047@\r?$/ { body = 0; after = 1; next }
    after && /^\$gitBashrc[[:space:]]*=/ { after = 0 }
    after { code = code " " $0 }
    END {
      gsub(/[[:space:]]+/, " ", code)
      gsub(/__AGENT_USER__/, "\001", code)
      code = tolower(code)
      marker = "[\047\042]\001[\047\042] *, *\\$agentuser"
      replace = "( +-(i|c)?replace +" marker "| *\\.replace *\\( *" marker " *\\))"
      template = "\\$sandboxshellhookcontent"
      normalize = " +-(i|c)?replace +\042`r`n\042 *, *\042`n\042"
      rendered = "\\(* *" template "(" normalize ")?" replace
      write = "writealltext *\\( *\\$sandboxshellhook *, *"
      if (target != 1) exit 1
      if (code ~ write rendered) exit 0
      # Also accept replacement in an assignment before writing its result.
      while (match(code, /\$[a-z_][a-z0-9_]* *= */)) {
        lhs = substr(code, RSTART, RLENGTH)
        sub(/ *= *$/, "", lhs)
        code = substr(code, RSTART + RLENGTH)
        if (match(code, "^" rendered) &&
            substr(code, RLENGTH + 1) ~ write "\\(* *\\" lhs "([^a-z0-9_]|$)") exit 0
      }
      exit 1
    }
  ' "$provision"; then
    printf '%s\n' 'FAIL: provisioning must replace __AGENT_USER__ with $AgentUser when writing 99-sandboxvm.sh' >&2
    failed=1
  fi
  (( failed == 0 )) || return 1
  pass 'Git Bash hook (syntax, silent non-interactive startup, idempotent interactive startup, agent-only Git config and symlink refusals)'
)

test_readme_workflows() (
  local tmp=$T/git
  local seed=$tmp/config bare=$tmp/pi.git clone=$tmp/workspace/.pi
  local real_git
  real_git=$(command -v git)
  local -a unsafe_paths=(agent/auth.json AGENT/Auth.JSON agent/models.json AGENT/Models.JSON agent/sessions agent)
  mkdir -p -- "$tmp/home"
  git_fixture_env() {
    local path=$1
    shift
    local -a config_env=(GIT_CONFIG_GLOBAL=/dev/null)
    if [[ ${GIT_FIXTURE_USE_HOME:-0} == 1 ]]; then config_env=(); fi
    env -i "PATH=$path" "HOME=${GIT_FIXTURE_HOME:-$tmp/home}" "TMPDIR=$tmp" LC_ALL=C GIT_OPTIONAL_LOCKS=0 \
      GIT_CONFIG_NOSYSTEM=1 "${config_env[@]}" GIT_ALLOW_PROTOCOL=file "$@"
  }
  git_local() { git_fixture_env "$PATH" git "$@"; }
  # Select one fenced example by an anchor line (exact unless marked as a prefix).
  read_recipe() {
    awk -v language="$1" -v anchor="$2" -v prefix="${4:-}" '
      /^```/ {
        if (inside) {
          if (matched) { printf "%s", body; count++ }
          inside = matched = 0
          body = ""
        } else if ($0 == "```" language) inside = 1
        next
      }
      inside { body = body $0 "\n"; if (prefix ? index($0, anchor) == 1 : $0 == anchor) matched = 1 }
      END { if (count != 1 || inside) exit 1 }
    ' "$readme" > "$3" || fail "cannot extract README recipe: $2"
  }
  command -v fish >/dev/null 2>&1 || fail 'fish is required to run the README host setup and pre-push audit'
  read_recipe fish 'and git init --bare -b main $dest' "$tmp/host-setup.fish"
  read_recipe fish '  and set -l tip ' "$tmp/audit.fish" prefix
  read_recipe sh '  git clone --no-local -c core.autocrlf=false /p /w/.pi.new || exit 1' "$tmp/restore.sh"
  read_recipe sh '  git clone --no-local -c core.autocrlf=false /p /w/.pi || exit 1' "$tmp/clone.sh"
  read_recipe sh 'git -C /w/.pi fetch origin' "$tmp/update.sh" prefix
  # Check the legacy reset guidance without executing the destructive command.
  awk '
    BEGIN { RS = "" }
    legacy && /^```sh\n/ {
      if ($0 ~ /\nsudo sandboxvm-win-reset-work --snapshot win-agent\n/) reset++
    }
    {
      legacy = /writable by `BUILTIN\\Users`/ && /legacy/ && /copy nothing/
      if (legacy) legacy_sections++
      if (/^Recovery after .* force-push/ && /applies only to an \*\*already-private\*\*/) private++
    }
    END { if (legacy_sections != 1 || reset != 1 || private != 1) exit 1 }
  ' "$readme" || fail 'README must direct legacy BUILTIN\Users W: disks to reset and reserve staged recovery for private clones'
  local owner_repair_status=0
  grep -Ei 'icacls(\.exe)?([^[:alnum:]]|$).*(/setowner\b.*/T\b|/T\b.*/setowner\b)' "$readme" > "$tmp/owner-repair" || owner_repair_status=$?
  [[ $owner_repair_status == 1 ]] || fail 'README contains recursive icacls /setowner repair or could not be scanned'
  pass 'README separates legacy W: reset from private-clone force-push recovery'
  # Run the documented Git Bash commands on Linux. Only Unix fixture paths
  # are relocated; icacls receives the actual documented Windows arguments.
  local -a runtime_entries=(auth.json trust.json models.json sessions git npm state)
  local recipe_shims=$tmp/recipe-shims grep_error=$tmp/grep-error
  mkdir -- "$recipe_shims" "$grep_error"
  cat > "$recipe_shims/icacls.exe" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\0' "${MSYS_NO_PATHCONV-}" "$@" >> "$TMPDIR/icacls.argv"
printf '%s\n' icacls >> "$TMPDIR/recipe-events"
if [[ ! -d $ACL_STAGE || -L $ACL_STAGE ]]; then
  printf '%s\n' 'ACL target was not a real directory' >> "$TMPDIR/icacls.early-state"
elif ! stage_contents=$(find "$ACL_STAGE" -mindepth 1 -maxdepth 1 -printf x -quit); then
  printf '%s\n' 'ACL target could not be inspected' >> "$TMPDIR/icacls.early-state"
elif [[ -n $stage_contents ]]; then
  printf '%s\n' 'ACL target was not empty' >> "$TMPDIR/icacls.early-state"
fi
exit "$ICACLS_EXIT"
SH
  cat > "$recipe_shims/git" <<'SH'
#!/usr/bin/env bash
set -eu
for arg; do
  case $arg in
    clone) printf '%s\n' clone >> "$TMPDIR/recipe-events"; break ;;
    -*) ;;
    *) break ;;
  esac
done
exec "$REAL_GIT" "$@"
SH
  cat > "$grep_error/grep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$TMPDIR/grep-ran"
exit 2
SH
  chmod u+x -- "$recipe_shims/icacls.exe" "$recipe_shims/git" "$grep_error/grep"
  run_guest_recipe() {
    local recipe=$1 log=$2 code=$3 stage=$4 path=$recipe_shims:$PATH
    if [[ ${5:-} == grep-error ]]; then path=$grep_error:$path; fi
    : > "$tmp/icacls.argv"
    : > "$tmp/icacls.early-state"
    : > "$tmp/recipe-events"
    : > "$tmp/grep-ran"
    # The README recipe must handle its own errors in an ordinary Git Bash shell.
    git_fixture_env "$path" env USERNAME=pi-agent "REAL_GIT=$real_git" "ICACLS_EXIT=$code" \
      "ACL_STAGE=$stage" bash --noprofile --norc +e "$recipe" > "$log" 2>&1
  }
  assert_recipe_events() {
    printf '%s' "$1" > "$tmp/expected-events"
    cmp -s -- "$tmp/expected-events" "$tmp/recipe-events" || fail "unexpected icacls/clone invocation order for $2"
  }
  assert_icacls() {
    local windows_path=$1
    printf '%s\0' 1 "$windows_path" /inheritance:r /grant:r 'pi-agent:(OI)(CI)F' \
      'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' > "$tmp/icacls.expected"
    cmp -s -- "$tmp/icacls.expected" "$tmp/icacls.argv" \
      || fail "README icacls for $windows_path did not use the exact DACL arguments and MSYS_NO_PATHCONV=1 once"
    [[ ! -s $tmp/icacls.early-state ]] || fail "README did not apply the DACL to an empty real directory at $windows_path"
  }
  update_from_readme() {
    local checkout=$1
    sed -e "s|/w/\.pi|$checkout|g" "$tmp/update.sh" > "$tmp/update-run.sh" || return 1
    git_fixture_env "$PATH" bash --noprofile --norc +e "$tmp/update-run.sh"
  }
  mkdir -p -- "$seed/agent/scripts" "$tmp/workspace"
  init_config() {
    git_local -C "$1" init -q -b main
    git_local -C "$1" config user.name 'Pi workflow test'
    git_local -C "$1" config user.email 'pi-workflow@example.invalid'
  }
  local host_bin=$tmp/host-bin
  mkdir -- "$host_bin"
  cat > "$host_bin/sudo" <<'SH'
#!/usr/bin/env bash
[[ $# == 3 && $1 == sandboxvm-win-check-pi ]] || exit 98
VIA_TEST_SUDO=1 exec "$@"
SH
  cat > "$host_bin/sandboxvm-win-check-pi" <<'SH'
#!/usr/bin/env bash
[[ ${VIA_TEST_SUDO:-} == 1 && $# == 2 && $1 == win-agent ]] || exit 98
printf 'guard\n' >> "$TMPDIR/host-events"
printf '%s\0' "$@" > "$TMPDIR/guard.argv"
[[ $2 == "$GUARD_DEST" ]] || exit 1
[[ $GUARD_EXIT == 0 ]] || exit "$GUARD_EXIT"
# The real host guard rejects symlinks before the README may use the target.
links=$(find "$2" -type l -printf x -quit) || exit 98
[[ -z $links ]]
SH
  cat > "$host_bin/git" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\0' "$@" >> "$TMPDIR/host-git.argv"
args=("$@")
source_dir= no_replace=0 unknown_global=0
while [[ ${args[0]:-} == -C || ${args[0]:-} == -c || ${args[0]:-} == --no-replace-objects ]]; do
  case ${args[0]} in
    -C) source_dir=${args[1]}; args=("${args[@]:2}") ;;
    -c)
      case ${args[1]} in protocol.allow=never|protocol.file.allow=always) ;; *) unknown_global=1 ;; esac
      args=("${args[@]:2}") ;;
    --no-replace-objects) no_replace=1; args=("${args[@]:1}") ;;
  esac
done
if [[ ${CHECK_AUDIT_ENV:-0} == 1 ]]; then
  # Observe Git calls in the recipe, not subprocesses started by Git itself
  # (which intentionally export repository variables such as GIT_DIR).
  unset CHECK_AUDIT_ENV
  for name in GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_COMMON_DIR GIT_CONFIG GIT_CONFIG_SYSTEM GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT; do
    if [[ -v $name ]]; then printf '%s: %s still set\n' "${args[0]}" "$name" >> "$TMPDIR/audit-env-errors"; fi
  done
  if [[ ${GIT_CONFIG_NOSYSTEM-} != 1 || ${GIT_CONFIG_GLOBAL-} != /dev/null || ${GIT_ALLOW_PROTOCOL-} != file ]]; then
    printf '%s: missing hardened config or protocol defaults\n' "${args[0]}" >> "$TMPDIR/audit-env-errors"
  fi
fi
case ${args[0]:-} in
  config)
    if [[ ${CHECK_PUBLISH_POLICY:-0} == 1 ]]; then
      for arg in "${args[@]:1}"; do
        if [[ $arg == --list ]]; then printf '%s\n' "${GIT_CONFIG+present}" >> "$TMPDIR/config-env"; fi
      done
    fi ;;
  cat-file)
    if [[ -n ${BATCH_FAULT:-} && ( ${args[1]:-} == --batch || ${args[1]:-} == --batch=* ) ]]; then
      # This fixture has exactly one blob. Preserve everything up to its
      # final LF, or pass through the complete stream with a bad exit status.
      "$REAL_GIT" "$@" > "$TMPDIR/batch-output" || exit 98
      printf '%s\n' "$BATCH_FAULT" >> "$TMPDIR/batch-fault-ran"
      case $BATCH_FAULT in
        bad-separator) head -c -1 -- "$TMPDIR/batch-output" && printf X ;;
        trailing-byte) cat -- "$TMPDIR/batch-output" && printf X ;;
        trailing-record) cat -- "$TMPDIR/batch-output" "$TMPDIR/batch-output" ;;
        producer-failure) cat -- "$TMPDIR/batch-output" && exit 42 ;;
        *) exit 98 ;;
      esac
      exit "$?"
    fi ;;
esac
case ${1:-}:${2:-}:${3:-}:${4:-} in
  init:--bare:*) printf 'init\n' >> "$TMPDIR/host-events" ;;
  -c:core.hooksPath=/dev/null:receive-pack:*) printf 'receive-pack\n' >> "$TMPDIR/host-events" ;;
esac
if [[ ${args[0]:-} == push ]]; then
  printf '%s\0' "$source_dir" "$no_replace" "$unknown_global" > "$TMPDIR/push.globals"
  printf 'push\n' >> "$TMPDIR/host-events"
  printf '%s\0' "${args[@]}" >> "$TMPDIR/push.argv"
  if [[ ${CHECK_PUBLISH_POLICY:-0} == 1 ]]; then
    # Record the recipe's environment before the shim limits the real Git
    # subprocess to local transport. Only the recipe can override inheritance.
    printf '%s\n' "${GIT_CONFIG+present}" > "$TMPDIR/push-config-env"
    printf '%s\n' "${GIT_ALLOW_PROTOCOL-}" > "$TMPDIR/push-allow-protocol"
  fi
  if [[ -n ${LATER_TIP:-} ]]; then
    "$REAL_GIT" -C "$source_dir" update-ref refs/heads/main "$LATER_TIP" "$PINNED_TIP" || exit 99
  fi
fi
export GIT_ALLOW_PROTOCOL=file
exec "$REAL_GIT" "$@"
SH
  chmod u+x -- "$host_bin/"*
  run_host_recipe() {
    local recipe=$1 guard_exit=$2 path=$3; shift 3
    : > "$tmp/host-events"; : > "$tmp/host-git.argv"; : > "$tmp/guard.argv"
    git_fixture_env "$path:$PATH" env "REAL_GIT=$real_git" "GUARD_EXIT=$guard_exit" "GIT_EXEC_PATH=$host_bin" "$@" fish --no-config "$recipe"
  }
  host_setup() {
    sed -e 's|"$HOME/sandbox/win-pi"|"'"$1"'"|g' "$tmp/host-setup.fish" > "$tmp/host-setup-run.fish" \
      || fail 'cannot relocate host setup'
    run_host_recipe "$tmp/host-setup-run.fish" "$2" "$host_bin" "GUARD_DEST=${3:-$1}" > "$tmp/host-setup.log" 2>&1
  }
  assert_guard_destination() {
    printf '%s\0' win-agent "$1" > "$tmp/guard.expected"
    cmp -s -- "$tmp/guard.expected" "$tmp/guard.argv" || fail 'README did not pass the VM ID and exact destination to the host guard'
  }
  init_bare() {
    host_setup "$1" 0 || fail 'README host bare repository setup failed'
    assert_guard_destination "$1"
    [[ $(< "$tmp/host-events") == $'guard\ninit' ]] || fail 'README host setup did not run sudo guard before git init --bare'
    [[ $(git_local -C "$1" config --local --get core.hooksPath) == /dev/null &&
       $(git_local -C "$1" config --local --get receive.unpackLimit) == 1 &&
       $(git_local -C "$1" config --local --get gc.autoPackLimit) == 8 &&
       $(git_local -C "$1" config --local --get core.sharedRepository) == false ]] \
      || fail 'README host setup did not set hooksPath, receive.unpackLimit, gc.autoPackLimit and core.sharedRepository to the expected values'
  }
  if host_setup "$tmp/denied-setup.git" 1; then fail 'README host setup accepted guard failure'; fi
  assert_guard_destination "$tmp/denied-setup.git"
  local remaining
  remaining=$(find "$tmp/denied-setup.git" -mindepth 1 -printf x -quit) || fail 'could not inspect refused setup destination'
  [[ $(< "$tmp/host-events") == guard && ! -s $tmp/host-git.argv && -z $remaining ]] \
    || fail 'guard refusal did not leave the setup destination empty without Git'
  if host_setup "$tmp/mismatched-setup.git" 0 "$bare"; then fail 'README host setup accepted a mismatched destination'; fi
  assert_guard_destination "$tmp/mismatched-setup.git"
  remaining=$(find "$tmp/mismatched-setup.git" -mindepth 1 -printf x -quit) || fail 'could not inspect mismatched setup destination'
  [[ $(< "$tmp/host-events") == guard && ! -s $tmp/host-git.argv && -z $remaining ]] \
    || fail 'mismatched setup ran destination Git or wrote files'
  init_config "$seed"
  init_bare "$bare"
  printf '# Initial config\n' > "$seed/agent/AGENTS.md"
  printf '{"fixture":"initial"}\n' > "$seed/agent/settings.json"
  printf '#!/usr/bin/env sh\nprintf "ok\\n"\n' > "$tmp/check.expected"
  cp -- "$tmp/check.expected" "$seed/agent/scripts/check.sh"
  cat > "$seed/.gitignore" <<'IGNORE'
/agent/auth.json
/agent/trust.json
/agent/models.json
/agent/sessions/
/agent/git/
/agent/npm/
/agent/state/
IGNORE
  git_local -C "$seed" add .
  git_local -C "$seed" commit -qm 'Initial config'

  printf '{"fixture":"local-auth"}\n' > "$tmp/auth.expected"
  printf '{"fixture":"local-session"}\n' > "$tmp/session.expected"
  # Use distinct local bytes with CRLF and no trailing newline to catch rewriting.
  printf '{\r\n  "models": []\r\n}' > "$tmp/models.expected"
  write_local_state() {
    mkdir -p -- "$1/agent/sessions"
    cp -- "$tmp/auth.expected" "$1/agent/auth.json"
    cp -- "$tmp/models.expected" "$1/agent/models.json"
    cp -- "$tmp/session.expected" "$1/agent/sessions/s1.jsonl"
  }
  assert_local_state() {
    cmp -s -- "$tmp/auth.expected" "$1/agent/auth.json" || fail 'local auth fixture was changed'
    cmp -s -- "$tmp/models.expected" "$1/agent/models.json" || fail 'local models.json fixture was changed'
    cmp -s -- "$tmp/session.expected" "$1/agent/sessions/s1.jsonl" || fail 'local session fixture was changed'
  }
  assert_bytes() { cmp -s -- "$1" "$2" || fail "$3"; }
  assert_same_tree() {
    local expected=$1 actual=$2
    # Do not dereference symlinks. Check entries, bytes, modes, and Git data,
    # not just HEAD and the two runtime files.
    diff --no-dereference -qr -- "$expected" "$actual" > "$tmp/tree-diff.log" \
      && cmp -s -- <(find "$expected" -printf '%m %y %P\0' | sort -z) \
        <(find "$actual" -printf '%m %y %P\0' | sort -z) \
      || fail "$3"
  }
  test_prepush_audit() {
    local i seed_tip audit_bin=$tmp/audit-bin
    mkdir -- "$audit_bin"
    # Record the public scanner and transport invocations; source and destination
    # are real local Git repositories. The synthetic marker is not a credential.
    cat > "$audit_bin/gitleaks" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\0' "${GIT_NO_REPLACE_OBJECTS-}" "$@" >> "$TMPDIR/gitleaks.argv"
finish() { printf '%s\n' "$1" >> "$TMPDIR/gitleaks.status"; exit "$1"; }
[[ $# == 11 && $5 == --config && $6 == "$TMPDIR/"* && -f $6 && ! -L $6 &&
   $(< "$6") == $'[extend]\nuseDefault = true' ]] || finish 98
case $1 in
  git)
    [[ ${10} == '-m '* ]] || finish 98
    if [[ $SCAN_MODE == error ]]; then finish 2; fi
    status=0
    "$REAL_GIT" -C "${11}" grep -Fq 'TEST-ONLY-SECRET-MARKER' "${10#-m }" -- agent/settings.json || status=$?
    case $status in
      0) finish 1 ;; # finding
      1) finish 0 ;; # clean
      *) finish 98 ;;
    esac ;;
  dir)
    [[ ${11} == "$TMPDIR/"* && -d ${11} ]] && compgen -G "${11}/*" > /dev/null || finish 98
    finish 0 ;;
  *) finish 98 ;;
esac
SH
    cat > "$audit_bin/head" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ ${HEAD_FAULT:-} == eof && $# == 2 && $1 == -c && $2 == 1 ]]; then
  # The one-blob fixture has a body larger than one byte. Its first
  # one-byte read must consume the LF; the second must find clean EOF.
  "$REAL_HEAD" "$@" > "$TMPDIR/head-byte" || exit 98
  case $(< "$TMPDIR/head-fault-ran") in
    '')
      printf '\n' | cmp -s - "$TMPDIR/head-byte" || exit 98
      printf 'separator\n' >> "$TMPDIR/head-fault-ran"
      cat -- "$TMPDIR/head-byte"
      exit
      ;;
    separator)
      [[ ! -s $TMPDIR/head-byte ]] || exit 98
      printf 'eof: exit 1\n' >> "$TMPDIR/head-fault-ran"
      exit 1
      ;;
    *) exit 98 ;;
  esac
fi
exec "$REAL_HEAD" "$@"
SH
    local real_head
    real_head=$(command -v head)
    chmod u+x -- "$audit_bin/gitleaks" "$audit_bin/head"
    # Run the entire README block as-is, relocating only its two fixture paths.
    audit_and_push() {
      local src=$1 target=$2 mode=$3
      shift 3
      : > "$tmp/gitleaks.argv"
      : > "$tmp/gitleaks.status"
      : > "$tmp/push.argv"
      sed -e "s|~/pi-config|$src|g" -e 's|"$HOME/sandbox/win-pi"|"'"$target"'"|g' "$tmp/audit.fish" > "$tmp/audit-run.fish" \
        || fail 'cannot substitute audit fixture paths'
      run_host_recipe "$tmp/audit-run.fish" "${TEST_GUARD_EXIT:-0}" "$audit_bin:$host_bin" \
        "SCAN_MODE=$mode" "REAL_HEAD=$real_head" "GUARD_DEST=${TEST_GUARD_DEST:-$target}" "$@" > "$tmp/audit.log" 2>&1
    }
    assert_scanned_tip() {
      local expected_status=${3:-0} config
      local -a args
      mapfile -d '' -t args < "$tmp/gitleaks.argv"
      config=${args[6]:-}
      printf '%s\0' 1 git --no-banner --redact --ignore-gitleaks-allow --config "$config" \
        --gitleaks-ignore-path /dev/null --log-opts "-m $2" "$1/.git" > "$tmp/gitleaks.expected"
      if [[ $expected_status == 0 ]]; then
        printf '%s\0' '' dir --no-banner --redact --ignore-gitleaks-allow --config "$config" \
          --gitleaks-ignore-path /dev/null --max-target-megabytes 2 "${args[23]:-}" >> "$tmp/gitleaks.expected"
        expected_status=$'0\n0'
      fi
      cmp -s -- "$tmp/gitleaks.expected" "$tmp/gitleaks.argv" \
        || fail 'README used the wrong Git or raw-blob scanner arguments or scanned the wrong tip'
      [[ $(< "$tmp/gitleaks.status") == "$expected_status" ]] || fail 'scanner shim did not return the intended fixture outcome'
    }
    make_unsafe_tip() {
      local dir=$1 path=$2
      mkdir -p -- "$dir"
      init_config "$dir"
      mkdir -p -- "$dir/$(dirname -- "$path")"
      printf '%s\n' 'synthetic tracked file' > "$dir/$path"
      git_local -C "$dir" add -- "$path"
      git_local -C "$dir" commit -qm 'Track synthetic collision fixture'
    }
    local history_bare=$tmp/audit-target.git
    assert_audit_refuses() {
      local src=$1 name=$2 target=${3:-$history_bare} mode=${4:-clean} expected_scan_status=${5:-}
      local before after refs objects tip status=0
      tip=$(git_local -C "$src" --no-replace-objects rev-parse --verify 'HEAD^{commit}') || fail 'cannot resolve audit fixture tip'
      before=$(git_local -C "$target" count-objects -v) || fail 'cannot count initial destination objects'
      audit_and_push "$src" "$target" "$mode" || status=$?
      (( status != 0 )) || fail "pre-push audit accepted $name"
      if [[ -n $expected_scan_status ]]; then
        assert_scanned_tip "$src" "$tip" "$expected_scan_status"
      else
        [[ ! -s $tmp/gitleaks.argv ]] || fail "pre-push audit scanned despite earlier refusal for $name"
      fi
      [[ ! -s $tmp/push.argv ]] || fail "pre-push audit attempted git push for $name"
      after=$(git_local -C "$target" count-objects -v) || fail 'cannot count destination objects after refusal'
      refs=$(git_local -C "$target" for-each-ref) || fail 'cannot enumerate destination refs after refusal'
      objects=$(git_local -C "$target" cat-file --batch-check --batch-all-objects) || fail 'cannot enumerate destination objects after refusal'
      [[ $before == "$after" && -z $refs && -z $objects ]] || fail "audit published refs or objects for $name"
    }
    init_bare "$history_bare"
    cp -a -- "$history_bare" "$tmp/guard-denied-before"
    TEST_GUARD_EXIT=1 assert_audit_refuses "$seed" 'host guard failure'
    assert_guard_destination "$history_bare"
    [[ $(< "$tmp/host-events") == guard && ! -s $tmp/host-git.argv ]] \
      || fail 'guard refusal attempted Git before validation'
    assert_same_tree "$tmp/guard-denied-before" "$history_bare" 'guard refusal modified the bare target'
    TEST_GUARD_DEST=$bare assert_audit_refuses "$seed" 'configured repo A, publication directed to repo B'
    assert_guard_destination "$history_bare"
    [[ $(< "$tmp/host-events") == guard && ! -s $tmp/host-git.argv ]] \
      || fail 'mismatched publication attempted Git before validation'
    assert_same_tree "$tmp/guard-denied-before" "$history_bare" 'mismatched publication modified repo B'

    # The scanner must not consume ignore metadata from its Git-directory target.
    local scanner_ignore=$seed/.git/.gitleaksignore
    : > "$scanner_ignore"
    assert_audit_refuses "$seed" 'a .gitleaksignore file in the Git directory'
    rm -- "$scanner_ignore"
    ln -s -- "$tmp/missing-gitleaksignore" "$scanner_ignore"
    assert_audit_refuses "$seed" 'a dangling .gitleaksignore symlink in the Git directory'
    rm -- "$scanner_ignore"
    pass 'README refuses Git-directory .gitleaksignore files and dangling symlinks before scanning or pushing'
    make_deleted_history() {
      local dir=$1 type=$2 config_blob auth_blob
      mkdir -p -- "$dir/agent"
      init_config "$dir"
      cp -- "$seed/agent/AGENTS.md" "$dir/agent/AGENTS.md"
      if [[ $type == reused ]]; then
        cp -- "$dir/agent/AGENTS.md" "$dir/agent/auth.json"
      else
        printf '%s\n' 'synthetic previously tracked file' > "$dir/agent/auth.json"
      fi
      git_local -C "$dir" add -- agent/AGENTS.md agent/auth.json
      git_local -C "$dir" commit -qm 'Track config and dummy auth'
      config_blob=$(git_local -C "$dir" rev-parse HEAD:agent/AGENTS.md)
      auth_blob=$(git_local -C "$dir" rev-parse HEAD:agent/auth.json)
      if [[ $type == reused ]]; then
        [[ $config_blob == "$auth_blob" ]] || fail 'audit fixture does not reuse the auth blob'
      else
        [[ $config_blob != "$auth_blob" ]] || fail 'audit fixture does not have a distinct auth blob'
      fi
      git_local -C "$dir" rm -q -- agent/auth.json
      cp -- "$seed/.gitignore" "$dir/.gitignore"
      git_local -C "$dir" add .gitignore
      git_local -C "$dir" commit -qm 'Delete and ignore dummy auth file'
      [[ $(git_local -C "$dir" ls-tree -r --name-only HEAD) == $'.gitignore\nagent/AGENTS.md' ]] \
        || fail 'audit fixture tracks runtime state at tip'
      git_local -C "$dir" check-ignore -q agent/auth.json
    }
    make_deleted_history "$tmp/deleted-history" distinct
    assert_audit_refuses "$tmp/deleted-history" 'a distinct credential blob deleted at tip'
    make_deleted_history "$tmp/reused-history" reused
    assert_audit_refuses "$tmp/reused-history" 'a reused credential blob deleted at tip'
    for i in "${!unsafe_paths[@]}"; do
      make_unsafe_tip "$tmp/unsafe-$i" "${unsafe_paths[i]}"
      assert_audit_refuses "$tmp/unsafe-$i" "${unsafe_paths[i]}"
    done

    local replace_src=$tmp/replace-history replace_tip clean_tree replacement
    make_unsafe_tip "$replace_src" agent/auth.json
    replace_tip=$(git_local -C "$replace_src" rev-parse HEAD)
    clean_tree=$(git_local -C "$replace_src" mktree </dev/null)
    replacement=$(git_local -C "$replace_src" commit-tree "$clean_tree" -m 'Clean replacement tree')
    git_local -C "$replace_src" replace "$replace_tip" "$replacement"
    [[ -z $(git_local -C "$replace_src" ls-tree -r --name-only HEAD) \
      && $(git_local -C "$replace_src" --no-replace-objects ls-tree -r --name-only HEAD) == agent/auth.json ]] \
      || fail 'replace-ref fixture does not hide an auth path'
    assert_audit_refuses "$replace_src" 'auth path hidden by git replace'

    # Move HEAD just before invoking push. A recipe that pushes HEAD instead of
    # the audited commit now publishes the wrong revision or publishes nothing.
    local pin_src=$tmp/pin-source later_tip
    git_local clone -q --no-local "$seed" "$pin_src"
    git_local -C "$pin_src" config user.name 'Pi workflow test'
    git_local -C "$pin_src" config user.email 'pi-workflow@example.invalid'
    seed_tip=$(git_local -C "$pin_src" rev-parse HEAD)
    later_tip=$(git_local -C "$pin_src" commit-tree 'HEAD^{tree}' -p "$seed_tip" -m 'Concurrent commit')
    audit_and_push "$pin_src" "$bare" clean "LATER_TIP=$later_tip" "PINNED_TIP=$seed_tip" \
      || fail 'clean pre-push audit/push failed'
    assert_guard_destination "$bare"
    assert_scanned_tip "$pin_src" "$seed_tip"
    [[ $(< "$tmp/host-events") == $'guard\npush\nreceive-pack' ]] || fail "README publication order (expected guard, push, receive-pack): $(< "$tmp/host-events")"
    pass 'README host setup and publication gate destination Git operations on sudo guard success'
    [[ $(git_local -C "$pin_src" rev-parse HEAD) == "$later_tip" ]] || fail 'fixture did not advance HEAD before push'
    [[ $(git_local -C "$bare" rev-parse refs/heads/main) == "$seed_tip" ]] || fail 'clean audit did not publish the exact pinned commit'
    if git_local -C "$bare" cat-file -e "$later_tip^{commit}" 2>/dev/null; then
      fail 'clean audit published an unaudited commit object'
    fi
    compgen -G "$bare/objects/pack/*.pack" > /dev/null || fail 'host bare repo did not retain a packfile from its first push'
    pass 'README pre-push audit (exact pinned commit despite a moving HEAD; nine unsafe histories refused without publication, including both models.json case variants)'

    local finding_src=$tmp/content-finding
    make_unsafe_tip "$finding_src" agent/settings.json
    printf '%s\n' 'TEST-ONLY-SECRET-MARKER' > "$finding_src/agent/settings.json"
    git_local -C "$finding_src" add -- agent/settings.json
    git_local -C "$finding_src" commit -qm 'Track synthetic scanner marker at an allowed path'
    assert_audit_refuses "$finding_src" 'scanner finding in allowed agent/settings.json' "$history_bare" clean 1
    assert_audit_refuses "$seed" 'scanner error' "$history_bare" error 2

    local fixture_hooks=$tmp/writable-hooks marker=$tmp/hook-ran hook_target shape
    mkdir -- "$fixture_hooks"
    cat > "$fixture_hooks/pre-receive" <<'SH'
#!/usr/bin/env bash
set -eu
: > "$TMPDIR/hook-ran"
SH
    chmod u+x -- "$fixture_hooks/pre-receive"
    for shape in directory file; do
      hook_target=$tmp/symlinked-$shape.git
      init_bare "$hook_target"
      # Isolate symlink refusal from hook suppression: a push must not even be
      # attempted, regardless of which hooks are configured to run.
      if [[ $shape == directory ]]; then
        mv -- "$hook_target/hooks" "$tmp/original-hooks"
        ln -s -- "$fixture_hooks" "$hook_target/hooks"
      else
        ln -s -- "$fixture_hooks/pre-receive" "$hook_target/hooks/pre-receive"
      fi
      assert_audit_refuses "$seed" "symlinked hook $shape" "$hook_target"
      [[ ! -e $marker ]] || fail "symlinked hook $shape executed"
    done

    hook_target=$tmp/regular-hook.git
    init_bare "$hook_target"
    git_local -C "$hook_target" config --local --unset core.hooksPath
    cp --preserve=mode -- "$fixture_hooks/pre-receive" "$hook_target/hooks/pre-receive"
    [[ -x $hook_target/hooks/pre-receive && ! -L $hook_target/hooks/pre-receive ]] || fail 'regular hook fixture is not executable'
    audit_and_push "$seed" "$hook_target" clean || fail 'README push with an executable regular hook failed'
    assert_scanned_tip "$seed" "$seed_tip"
    printf '%s\0' push --no-follow-tags \
      '--receive-pack=git -c core.hooksPath=/dev/null receive-pack' "$hook_target" "$seed_tip:refs/heads/main" > "$tmp/push.expected"
    local -a push_args=() baseline_args=() push_globals=()
    local arg
    mapfile -d '' -t push_globals < "$tmp/push.globals"
    [[ ${#push_globals[@]} == 3 && ${push_globals[0]} == "$seed" &&
       ${push_globals[1]} == 1 && ${push_globals[2]} == 0 ]] \
      || fail 'README must push from the audited source with replace objects disabled and no unexpected global options'
    mapfile -d '' -t push_args < "$tmp/push.argv"
    for arg in "${push_args[@]}"; do
      [[ $arg == --recurse-submodules=no ]] || baseline_args+=("$arg")
    done
    printf '%s\0' "${baseline_args[@]}" > "$tmp/push-baseline.argv"
    cmp -s -- "$tmp/push.expected" "$tmp/push-baseline.argv" || fail 'README push did not use the documented receive-pack override'
    [[ $(git_local -C "$hook_target" rev-parse refs/heads/main) == "$seed_tip" && ! -e $marker ]] \
      || fail 'regular hook executed or exact scanned tip was not published'
    pass 'README publication rejects scanner finding/error and hook symlinks before push; regular receive hook suppressed without hooksPath config'

    # An annotated tag on main must not follow the audited commit even when
    # the source config sets push.followTags.
    local tag_target=$tmp/tag-target.git tag_types tag_status=0
    init_bare "$tag_target"
    git_local -C "$seed" config push.followTags true
    git_local -C "$seed" tag -a v1 -m 'tag secret' main
    audit_and_push "$seed" "$tag_target" clean || fail 'README audit/push failed with push.followTags=true'
    [[ $(git_local -C "$tag_target" rev-parse refs/heads/main) == "$seed_tip" ]] \
      || fail 'audit with push.followTags=true did not publish main'
    local tag_refs
    tag_refs=$(git_local -C "$tag_target" tag -l) || fail 'could not enumerate destination tag refs'
    [[ -z $tag_refs ]] || fail 'README audit published an unaudited tag ref'
    tag_types=$(git_local -C "$tag_target" cat-file --batch-check='%(objecttype)' --batch-all-objects) \
      || fail 'could not enumerate destination objects'
    grep -Fxq tag <<< "$tag_types" || tag_status=$?
    [[ $tag_status == 1 ]] || fail "destination tag-object check did not prove absence (grep exit $tag_status)"
    git_local -C "$seed" config --unset push.followTags
    pass 'README audit overrides push.followTags (main published; no tag refs or objects)'

    assert_empty_transport() {
      local repo=$1 label=$2 refs objects
      refs=$(git_local -C "$repo" for-each-ref) || fail "cannot enumerate refs for $label"
      objects=$(git_local -C "$repo" cat-file --batch-check --batch-all-objects) || fail "cannot enumerate objects for $label"
      [[ -z $refs && -z $objects ]] || fail "$label received refs or objects"
    }
    test_history_view_refusal() {
      local scenario=$1 area=$tmp/history-view-$1 status=0 tip
      local src=$tmp/deleted-history shallow=$area/shallow target=$area/dest.git
      local -a inherited_env=()
      mkdir -- "$area"
      tip=$(git_local -C "$src" rev-parse --verify HEAD)
      [[ $(git_local -C "$src" show HEAD^:agent/auth.json) == 'synthetic previously tracked file' ]] \
        || fail 'full-history parent does not contain the prohibited fixture'
      case $scenario in
        inherited-git-dir|shallow-source)
          git_local clone -q --depth 1 "file://$src" "$shallow"
          [[ $(git_local -C "$shallow" rev-parse --is-shallow-repository) == true &&
             $(git_local -C "$shallow" rev-list HEAD) == "$tip" ]] \
            || fail 'depth-one fixture must show only the identical clean tip'
          if [[ $scenario == inherited-git-dir ]]; then
            inherited_env=("GIT_DIR=$shallow/.git")
            [[ $(git_fixture_env "$PATH" env "${inherited_env[@]}" git -C "$src" rev-list HEAD) == "$tip" ]] \
              || fail 'inherited GIT_DIR fixture did not hide the prohibited parent'
          else
            src=$shallow
          fi
          ;;
        grafted-source)
          git_local clone -q --no-local "$src" "$area/grafted"
          src=$area/grafted
          printf '%s\n' "$tip" > "$src/.git/info/grafts"
          [[ $(git_local -C "$src" rev-parse --is-shallow-repository) == false &&
             $(git_local -C "$src" --no-replace-objects rev-list HEAD 2> "$area/graft-hint") == "$tip" ]] \
            || fail 'grafted fixture did not hide the prohibited parent'
          ;;
        *) fail "unknown history fixture: $scenario" ;;
      esac
      init_bare "$target"
      if [[ $scenario == shallow-source ]]; then
        # A receiver capable of accepting a shallow update makes this a test
        # of the publish recipe, not of Git's default receive policy.
        git_local -C "$target" config --local receive.shallowUpdate true
      fi
      audit_and_push "$src" "$target" clean "${inherited_env[@]}" || status=$?
      assert_empty_transport "$target" "$scenario destination (recipe exit $status)"
      (( status != 0 )) || fail "README accepted $scenario despite incomplete or shadowed history"
      [[ ! -s $tmp/push.argv && ! -s $tmp/gitleaks.argv ]] \
        || fail "README reached scanning or push for $scenario despite incomplete or shadowed history (exit $status)"
      pass "README refused $scenario before scanning or transport (zero refs and objects)"
    }
    test_all_audit_git_environment() {
      local src=$seed target=$tmp/audit-env.git config=$tmp/empty-audit.gitconfig
      : > "$config"
      : > "$tmp/audit-env-errors"
      init_bare "$target"
      audit_and_push "$src" "$target" clean CHECK_AUDIT_ENV=1 \
        "GIT_DIR=$src/.git" "GIT_WORK_TREE=$src" "GIT_COMMON_DIR=$src/.git" \
        "GIT_OBJECT_DIRECTORY=$src/.git/objects" "GIT_ALTERNATE_OBJECT_DIRECTORIES=$bare/objects" \
        "GIT_CONFIG=$config" "GIT_CONFIG_SYSTEM=$config" "GIT_CONFIG_GLOBAL=$config" \
        "GIT_CONFIG_PARAMETERS='core.abbrev=12'" GIT_CONFIG_COUNT=0 GIT_CONFIG_NOSYSTEM=0 GIT_ALLOW_PROTOCOL=file:https \
        || fail 'README refused a clean full history with benign inherited Git settings'
      [[ $(git_local -C "$target" rev-parse --verify refs/heads/main) == "$seed_tip" ]] \
        || fail 'clean Git-environment fixture did not publish the exact tip'
      if [[ -s $tmp/audit-env-errors ]]; then
        sort -u -- "$tmp/audit-env-errors" >&2
        fail 'README did not sanitize all Git commands in the publication recipe'
      fi
      pass 'README sanitizes every Git command used to publish the clean history'
    }
    test_url_rewrite() {
      local scope=$1 key=$2 area=$tmp/rewrite-$1-$2 status=0
      local src=$area/src target=$area/validated.git scratch=$area/scratch.git
      mkdir -p -- "$area/home"
      git_local clone -q --no-local "$seed" "$src" || fail "cannot clone $scope $key fixture"
      init_bare "$target"
      init_bare "$scratch"
      assert_empty_transport "$scratch" "$scope $key initial scratch"
      git_local -C "$src" remote add rewrite-probe "$target"
      case $scope in
        global) git_local config --file "$area/home/.gitconfig" --add "url.$scratch.$key" "$target" ;;
        local) git_local -C "$src" config --local --add "url.$scratch.$key" "$target" ;;
        worktree)
          git_local -C "$src" config --local extensions.worktreeConfig true
          git_local -C "$src" config --worktree --add "url.$scratch.$key" "$target"
          ;;
      esac
      [[ $(GIT_FIXTURE_USE_HOME=1 GIT_FIXTURE_HOME=$area/home git_local -C "$src" remote get-url --push rewrite-probe) == "$scratch" ]] \
        || fail "$scope $key fixture did not activate its Git push rewrite"
      GIT_FIXTURE_USE_HOME=1 GIT_FIXTURE_HOME=$area/home audit_and_push "$src" "$target" clean || status=$?
      if [[ $status == 0 || -s $tmp/guard.argv ]]; then assert_guard_destination "$target"; fi
      assert_empty_transport "$scratch" "$scope $key scratch repository (recipe exit $status)"
      if [[ $scope != global ]]; then
        (( status != 0 )) || fail "README accepted $scope $key instead of refusing it"
        assert_empty_transport "$target" "$scope $key validated repository after refusal"
      elif (( status == 0 )); then
        [[ $(git_local -C "$target" for-each-ref --format='%(objectname) %(refname)') == "$seed_tip refs/heads/main" ]] \
        || fail "README reported success without publishing the audited tip to the validated repository under global $key"
      fi
    }
    test_inherited_config_rewrite() {
      local area=$tmp/inherited-config status=0
      local src=$area/src target=$area/validated.git scratch=$area/scratch.git empty_config=$area/empty.gitconfig
      mkdir -- "$area"
      git_local clone -q --no-local "$seed" "$src"
      init_bare "$target"
      init_bare "$scratch"
      : > "$empty_config"
      git_local -C "$src" config --local --add "url.$scratch.insteadOf" "$target"

      audit_and_push "$src" "$target" clean "GIT_CONFIG=$empty_config" || status=$?
      assert_empty_transport "$scratch" "GIT_CONFIG rewrite scratch repository (recipe exit $status)"
      (( status != 0 )) || fail 'README accepted a local insteadOf with an inherited empty GIT_CONFIG'
      assert_empty_transport "$target" 'GIT_CONFIG rewrite validated repository after refusal'

      # An ordinary Git push with the same environment must reach scratch,
      # proving this config and destination can really redirect a publication.
      git_fixture_env "$PATH" env "GIT_CONFIG=$empty_config" git -C "$src" push -q "$target" HEAD:refs/heads/main \
        || fail 'GIT_CONFIG rewrite positive control could not push'
      [[ $(git_local --no-optional-locks -C "$scratch" for-each-ref --format='%(objectname) %(refname)') == "$seed_tip refs/heads/main" ]] \
        || fail 'GIT_CONFIG rewrite positive control did not reach scratch'
      pass 'README refuses a local insteadOf with an inherited empty GIT_CONFIG (zero refs and objects at both destinations)'
    }
    test_submodule_push() {
      local area=$tmp/submodule-push tip child_tip
      local src=$area/src target=$area/validated.git remote=$area/submodule.git control=$area/control.git
      mkdir -p -- "$src"
      init_config "$src"
      init_bare "$target"
      init_bare "$remote"
      init_bare "$control"
      # Introduce the gitlink after the root commit so on-demand sees a change.
      git_local -C "$src" commit -qm 'Initialize superproject' --allow-empty
      git_local -C "$src" submodule add -q -- "$seed" child
      git_local -C "$src" submodule set-url -- child "$remote" > "$area/submodule.log" 2>&1 \
        || fail 'could not set the submodule remote to the empty bare fixture'
      git_local -C "$src/child" -c user.name='Pi workflow test' -c user.email=pi-workflow@example.invalid \
        commit -qm 'Unpublished submodule commit' --allow-empty
      child_tip=$(git_local --no-optional-locks -C "$src/child" rev-parse --verify HEAD)
      git_local -C "$src" add -- .gitmodules child
      git_local -C "$src" commit -qm 'Reference unpublished submodule commit'
      tip=$(git_local --no-optional-locks -C "$src" rev-parse --verify HEAD)
      git_local -C "$src" config --local push.recurseSubmodules on-demand

      audit_and_push "$src" "$target" clean \
        || fail "README did not publish with push.recurseSubmodules=on-demand (exit $?)"
      [[ $(git_local --no-optional-locks -C "$target" for-each-ref --format='%(objectname) %(refname)') == "$tip refs/heads/main" ]] \
        || fail 'README did not publish the exact superproject commit'
      assert_empty_transport "$remote" 'submodule remote after README publication'

      # Keep the superproject destination fresh so Git must consider the same
      # gitlink again. Without the recipe's recursion override, Git pushes it.
      git_local -C "$src" push -q "$control" "$tip:refs/heads/main" > "$area/control.log" 2>&1 \
        || fail "recursive push positive control failed (exit $?)"
      [[ $(git_local --no-optional-locks -C "$remote" for-each-ref --format='%(objectname) %(refname)') == "$child_tip refs/heads/main" ]] \
        || fail 'recursive push positive control did not publish the submodule commit'
      pass 'README publishes only the superproject despite push.recurseSubmodules=on-demand (zero submodule refs and objects)'
    }
    test_publish_policy() {
      local src=$tmp/publish-policy-src target=$tmp/publish-policy.git arg recursion=0 failed=0
      local -a args
      git_local clone -q --no-local "$seed" "$src"
      git_local -C "$src" config --local protocol.http.allow always
      init_bare "$target"
      rm -f -- "$tmp/config-env" "$tmp/push-config-env" "$tmp/push-allow-protocol"
      : > "$tmp/inherited-empty-gitconfig"
      audit_and_push "$src" "$target" clean 'CHECK_PUBLISH_POLICY=1' \
        'GIT_ALLOW_PROTOCOL=file:http:https' "GIT_CONFIG=$tmp/inherited-empty-gitconfig" \
        || fail 'clean publication with a benign inherited config failed'
      [[ $(git_local -C "$target" rev-parse --verify refs/heads/main) == "$seed_tip" ]] \
        || fail 'publish-policy fixture did not publish the exact audited commit'
      if [[ ! -f $tmp/config-env || ! -f $tmp/push-config-env ||
            $(< "$tmp/config-env") != '' || $(< "$tmp/push-config-env") != '' ]]; then
        printf '%s\n' 'FAIL: README must scrub inherited GIT_CONFIG for both config inspection and push' >&2
        failed=1
      fi
      mapfile -d '' -t args < "$tmp/push.argv"
      for arg in "${args[@]}"; do
        if [[ $arg == --recurse-submodules=* ]]; then
          [[ $arg == --recurse-submodules=no ]] || fail 'README permits submodule recursion on push'
          recursion=$((recursion+1))
        fi
      done
      if (( recursion != 1 )); then
        printf '%s\n' 'FAIL: README push must explicitly disable submodule recursion' >&2
        failed=1
      fi
      if [[ ! -f $tmp/push-allow-protocol || $(< "$tmp/push-allow-protocol") != file ]]; then
        printf '%s\n' 'FAIL: README push did not set GIT_ALLOW_PROTOCOL=file over inherited file:http:https' >&2
        failed=1
      fi
      (( failed == 0 ))
    }
    test_blob_count_cap() {
      local src=$tmp/count-blobs max=$tmp/count-max.git over=$tmp/count-over.git tip status=0 before after
      mkdir -- "$src"
      init_config "$src"
      # Fixed-size synthetic blobs; move the first blob out of the tip tree
      # when adding the last to require counting distinct *reachable* blobs.
      awk 'BEGIN {
        for (i=1; i<=4097; i++) printf "blob\nmark :%d\ndata 10\n%010d\n", i, i
        printf "commit refs/heads/main\ncommitter Fixture <fixture@example.invalid> 1 +0000\ndata 0\n"
        for (i=1; i<=4096; i++) printf "M 100644 :%d blob-%04d\n", i, i
        printf "\ncommit refs/heads/main\ncommitter Fixture <fixture@example.invalid> 2 +0000\ndata 0\n"
        printf "D blob-0001\nM 100644 :4097 blob-4097\n\ndone\n"
      }' | git_local -C "$src" fast-import --quiet || fail 'could not generate blob-count fixture'
      { git_local -C "$src" ls-tree -rl HEAD^ && git_local -C "$src" ls-tree -rl HEAD; } | awk '
        $2 != "blob" || $4 != 10 { bad = 1 }
        !seen[$3]++ { distinct++; total += $4 }
        END { exit (bad || NR != 8192 || distinct != 4097 || total != 40970) }
      ' || fail 'count-cap fixture does not have 4097 distinct ten-byte reachable blobs'
      tip=$(git_local -C "$src" rev-parse --verify HEAD)
      git_local -C "$src" update-ref refs/heads/main HEAD^
      init_bare "$max"
      audit_and_push "$src" "$max" clean || fail 'README refused exactly 4096 reachable blobs'
      [[ $(git_local -C "$max" rev-parse --verify refs/heads/main) == "$(git_local -C "$src" rev-parse --verify HEAD)" ]] \
        || fail 'README did not publish the exact blob-count boundary control'
      git_local -C "$src" update-ref refs/heads/main "$tip"
      init_bare "$over"
      before=$(find "$tmp" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort) || fail 'could not inventory scan workspace'
      audit_and_push "$src" "$over" clean || status=$?
      after=$(find "$tmp" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort) || fail 'could not inventory post-scan workspace'
      [[ $before == "$after" ]] || fail 'README left temporary scan artifacts behind after exceeding the blob-count cap'
      (( status != 0 )) || fail 'README accepted 4097 distinct reachable blobs totaling 40970 bytes (exit 0)'
      [[ ! -s $tmp/push.argv && ! -s $tmp/gitleaks.argv ]] || fail 'README scanned or attempted transport after exceeding the blob-count cap'
      assert_empty_transport "$over" 'blob-count-cap validated repository after refusal'
    }
    test_aggregate_blob_cap() {
      local src=$tmp/aggregate-blobs within=$tmp/within-total.git over=$tmp/over-total.git file n status=0
      mkdir -- "$src"
      init_config "$src"
      # Sparse zero padding is cheap to create and compress; the prefix makes
      # all 34 uncompressed blobs distinct, so Git cannot deduplicate them.
      for ((n=1; n<=34; n++)); do
        printf -v file 'blob-%02d.dat' "$n"
        printf 'fixture-blob-%02d\n' "$n" > "$src/$file"
        truncate -s 1000000 -- "$src/$file"
      done
      git_local -C "$src" add -- blob-{01..33}.dat
      git_local -C "$src" commit -qm 'Synthetic blobs below aggregate limit'
      init_bare "$within"
      audit_and_push "$src" "$within" clean || fail 'README refused 33 distinct blobs totaling 33000000 bytes below the aggregate cap'
      [[ $(git_local -C "$within" rev-parse --verify refs/heads/main) == "$(git_local -C "$src" rev-parse --verify HEAD)" ]] \
        || fail 'README did not publish the below-cap positive control'
      # Keep only blob 34 at HEAD so counting tip blobs instead of reachable
      # history would miss the aggregate limit.
      rm -- "$src"/blob-{01..33}.dat
      git_local -C "$src" add -u
      git_local -C "$src" add -- blob-34.dat
      git_local -C "$src" commit -qm 'Synthetic history above aggregate limit'
      { git_local -C "$src" ls-tree -rl HEAD^ && git_local -C "$src" ls-tree -rl HEAD; } | awk '
        $2 != "blob" || $4 != 1000000 || seen[$3]++ { bad = 1 }
        { total += $4 }
        END { exit (bad || NR != 34 || total != 34000000) }
      ' || fail 'aggregate fixture does not have 34 distinct 1000000-byte Git blobs'
      init_bare "$over"
      audit_and_push "$src" "$over" clean || status=$?
      (( status != 0 )) || fail 'README accepted 34000000 reachable blob bytes above the 33554432-byte cap (exit 0)'
      [[ ! -s $tmp/push.argv ]] || fail 'README attempted transport after exceeding the aggregate blob cap'
      assert_empty_transport "$over" 'aggregate-cap validated repository after refusal'
    }
    test_batch_streaming() {
      local target=$tmp/batch-streaming.git i batch=0
      local -a args
      init_bare "$target"
      audit_and_push "$seed" "$target" clean || fail 'clean audit did not run for the cat-file streaming check'
      mapfile -d '' -t args < "$tmp/host-git.argv"
      for i in "${!args[@]}"; do
        if [[ ${args[i]} == cat-file ]]; then
          case ${args[i+1]:-} in
            --batch|--batch=*) batch=$((batch+1)) ;;
            blob) fail 'README invoked a per-blob git cat-file blob process instead of batch streaming' ;;
          esac
        fi
      done
      (( batch == 1 )) || fail "README did not stream blobs via one git cat-file --batch process (saw $batch)"
    }
    test_batch_refusal() {
      local fault=$1 src=$tmp/batch-single-blob target=$tmp/batch-$1.git status=0
      init_bare "$target"
      : > "$tmp/batch-fault-ran"
      audit_and_push "$src" "$target" clean "BATCH_FAULT=$fault" || status=$?
      [[ $(< "$tmp/batch-fault-ran") == "$fault" ]] || fail "batch fixture did not inject $fault"
      assert_empty_transport "$target" "batch $fault destination (recipe exit $status)"
      (( status != 0 )) || fail "README accepted batch $fault"
      [[ ! -s $tmp/push.argv ]] || fail "README attempted push after batch $fault"
      pass "README refused batch $fault without attempting push"
    }
    test_batch_eof_read_failure() {
      local src=$tmp/batch-single-blob target=$tmp/batch-eof-failure.git status=0
      init_bare "$target"
      : > "$tmp/head-fault-ran"
      audit_and_push "$src" "$target" clean HEAD_FAULT=eof || status=$?
      [[ $(< "$tmp/head-fault-ran") == $'separator\neof: exit 1' ]] \
        || fail 'head fault fixture did not reach clean EOF after the valid LF separator'
      assert_empty_transport "$target" "batch EOF read failure destination (recipe exit $status)"
      (( status != 0 )) || fail 'README treated a failed EOF read with zero stdout as success'
      [[ ! -s $tmp/gitleaks.argv && ! -s $tmp/push.argv ]] \
        || fail "README scanned or attempted push after the failed EOF read (recipe exit $status)"
      pass 'README refused the failed EOF read before scanning or transport'
    }
    run_audit_contract() {
      ( "$@" ) &
      local child=$!
      if ! wait "$child"; then audit_contract_failed=1; fi
    }
    local scope key scenario audit_contract_failed=0
    for scenario in inherited-git-dir shallow-source grafted-source; do
      run_audit_contract test_history_view_refusal "$scenario"
    done
    run_audit_contract test_all_audit_git_environment
    for scope in global local; do
      for key in insteadOf pushInsteadOf; do
        run_audit_contract test_url_rewrite "$scope" "$key"
      done
    done
    run_audit_contract test_url_rewrite worktree insteadOf
    run_audit_contract test_aggregate_blob_cap
    run_audit_contract test_publish_policy
    run_audit_contract test_inherited_config_rewrite
    run_audit_contract test_submodule_push
    run_audit_contract test_blob_count_cap
    run_audit_contract test_batch_streaming
    local batch_src=$tmp/batch-single-blob batch_tip batch_target=$tmp/batch-valid.git fault
    mkdir -- "$batch_src"
    init_config "$batch_src"
    printf 'synthetic blob payload\n' > "$batch_src/fixture.txt"
    git_local -C "$batch_src" add -- fixture.txt
    git_local -C "$batch_src" commit -qm 'One blob for batch framing tests'
    batch_tip=$(git_local -C "$batch_src" rev-parse --verify HEAD)
    init_bare "$batch_target"
    audit_and_push "$batch_src" "$batch_target" clean || fail 'README refused the valid batch framing control'
    [[ $(git_local -C "$batch_target" rev-parse --verify refs/heads/main) == "$batch_tip" ]] \
      || fail 'valid batch framing control did not publish the exact commit'
    assert_scanned_tip "$batch_src" "$batch_tip"
    run_audit_contract test_batch_eof_read_failure
    for fault in bad-separator trailing-byte trailing-record producer-failure; do
      run_audit_contract test_batch_refusal "$fault"
    done
    (( audit_contract_failed == 0 )) || fail 'one or more README pre-push contracts failed'
    pass 'README pre-push rejects local URL rewrites, never writes to redirected remotes, and bounds aggregate bytes using batch streaming'
  }
  test_real_gitleaks() {
    local pin out
    # Fetch only the public nixpkgs input by revision and NAR hash. Do not
    # evaluate the host flake or its private inputs, and do not use a registry pin.
    pin=$(jq -ce '.nodes[.nodes[.root].inputs.nixpkgs].locked
      | select(.type == "github" and .owner == "nixos" and .repo == "nixpkgs"
          and (.rev | test("\\A[0-9a-f]{40}\\z")) and (.narHash | test("\\Asha256-[A-Za-z0-9+/]{43}=\\z")))
      | {type, owner, repo, rev, narHash}' "$REPO_ROOT/flake.lock") || fail 'cannot read pinned nixpkgs source for gitleaks'
    out=$(SANDBOXVM_TEST_NIXPKGS=$pin NIX_PATH='' nix --extra-experimental-features 'nix-command flakes' \
      build --impure --no-link --print-out-paths --expr '
        let source = builtins.fetchTree (builtins.fromJSON (builtins.getEnv "SANDBOXVM_TEST_NIXPKGS"));
        in (import source.outPath { system = builtins.currentSystem; config = {}; overlays = []; }).gitleaks
      ') || fail 'cannot build pinned pkgs.gitleaks'
    [[ $out =~ ^/nix/store/[A-Za-z0-9._+-]+$ && -x $out/bin/gitleaks ]] || fail 'missing pinned gitleaks executable'

    # Record only scanner subcommand and status; forward the invocation and
    # output unchanged to the pinned binary (no credentials in test logs).
    local recorder=$tmp/real-scanner-bin
    mkdir -- "$recorder"
    cat > "$recorder/gitleaks" <<'SH'
#!/usr/bin/env bash
set -eu
case $1 in git|dir) ;; *) exit 98 ;; esac
status=0
"$PINNED_GITLEAKS" "$@" || status=$?
printf '%s:%s\n' "$1" "$status" >> "$TMPDIR/real-scanner.status"
exit "$status"
SH
    chmod u+x -- "$recorder/gitleaks"
    local fixture home src target tip later clean_blob status refs objects suffix synthetic expected_scans bytes
    local -a race
    # Synthetic test fixture, never issued or valid. Do not log its value.
    printf -v synthetic '%s_%018x%018x' ghp 717827364531928374 693514672583951637
    for fixture in clean suppressions git-ignore-file git-ignore-link merge-only binary oversized; do
      home=$tmp/real-gitleaks-$fixture
      src=$home/pi-config
      target=$home/sandbox/win-pi
      mkdir -- "$home"
      git_local clone -q --no-local "$seed" "$src" || fail "cannot clone $fixture fixture"
      git_local -C "$src" config user.name 'Pi workflow test' || fail 'cannot configure fixture author'
      git_local -C "$src" config user.email 'pi-workflow@example.invalid' || fail 'cannot configure fixture email'
      run_host_recipe "$tmp/host-setup.fish" 0 "$host_bin" "HOME=$home" "GUARD_DEST=$target" > "$home/setup.log" 2>&1 \
        || fail "cannot set up bare destination for $fixture"
      assert_guard_destination "$target"
      if [[ $fixture == merge-only ]]; then
        clean_blob=$(git_local -C "$src" rev-parse HEAD:agent/settings.json) || fail 'cannot resolve clean settings blob'
        git_local -C "$src" switch -qc side || fail 'cannot branch merge fixture'
        git_local -C "$src" commit -qm 'Clean side parent' --allow-empty || fail 'cannot commit side parent'
        git_local -C "$src" switch -q main || fail 'cannot return to main'
        git_local -C "$src" commit -qm 'Clean main parent' --allow-empty || fail 'cannot commit main parent'
        git_local -C "$src" merge --no-ff --no-commit side > "$home/merge.log" 2>&1 || fail 'cannot stage merge fixture'
      fi
      case $fixture in
        suppressions|merge-only)
          suffix=
          [[ $fixture != suppressions ]] || suffix=' # gitleaks:allow'
          printf '{"synthetic_test_fixture":"%s"}%s\n' "$synthetic" "$suffix" > "$src/agent/settings.json"
          git_local -C "$src" add -- agent/settings.json || fail 'cannot stage synthetic fixture'
          git_local -C "$src" commit -qm 'Add synthetic fixture' || fail 'cannot commit synthetic fixture' ;;
        binary)
          printf '\000\001\002%s\000' "$synthetic" > "$src/agent/blob.bin"
          git_local -C "$src" add -- agent/blob.bin || fail 'cannot stage binary fixture'
          git_local -C "$src" commit -qm 'Add binary fixture' || fail 'cannot commit binary fixture'
          [[ $(git_local -C "$src" diff --numstat HEAD^ HEAD -- agent/blob.bin) == $'-\t-\tagent/blob.bin' ]] \
              || fail 'Git did not classify the credential fixture as binary' ;;
        clean|oversized)
          bytes=1048576
          [[ $fixture != oversized ]] || bytes=1048577
          truncate -s "$bytes" -- "$src/agent/big.dat" || fail "cannot create $fixture size fixture"
          git_local -C "$src" add -- agent/big.dat || fail "cannot stage $fixture size fixture"
          git_local -C "$src" commit -qm 'Add clean blob at size boundary' || fail "cannot commit $fixture size fixture"
          [[ $(git_local -C "$src" cat-file -s HEAD:agent/big.dat) == "$bytes" ]] \
              || fail "tracked $fixture blob has the wrong size" ;;
      esac
      tip=$(git_local -C "$src" rev-parse --verify 'HEAD^{commit}') || fail "cannot resolve $fixture fixture tip"
      race=()
      case $fixture in
        clean)
          later=$(git_local -C "$src" commit-tree 'HEAD^{tree}' -p "$tip" -m 'Concurrent commit') || fail 'cannot create racing tip'
          race=("LATER_TIP=$later" "PINNED_TIP=$tip") ;;
        suppressions)
          printf '[extend]\nuseDefault = true\n\n[allowlist]\npaths = [".*"]\n' > "$src/.gitleaks.toml"
          printf '%s:agent/settings.json:github-pat:1\n' "$tip" > "$src/.gitleaksignore" ;;
        git-ignore-file) : > "$src/.git/.gitleaksignore" ;;
        git-ignore-link) ln -s -- "$home/no-such-ignore-file" "$src/.git/.gitleaksignore" ;;
        merge-only)
          [[ $(git_local -C "$src" rev-parse "$tip^1:agent/settings.json") == "$clean_blob" &&
             $(git_local -C "$src" rev-parse "$tip^2:agent/settings.json") == "$clean_blob" &&
             $(git_local -C "$src" rev-parse "$tip:agent/settings.json") != "$clean_blob" ]] \
              || fail 'merge fixture does not introduce new settings relative to two clean parents' ;;
      esac
      cp -a -- "$target" "$home/before"
      status=0
      : > "$tmp/real-scanner.status"
      # Run the extracted block byte-for-byte with a private HOME matching its
      # documented paths. The recorder always delegates to pinned gitleaks.
      (cd -- "$src" && run_host_recipe "$tmp/audit.fish" 0 "$recorder:$host_bin" \
        "PINNED_GITLEAKS=$out/bin/gitleaks" "HOME=$home" "GUARD_DEST=$target" "${race[@]}") > "$home/audit.log" 2>&1 || status=$?
      assert_guard_destination "$target"
      case $fixture in
        clean) expected_scans=$'git:0\ndir:0' ;;
        suppressions|merge-only) expected_scans='git:1' ;;
        binary) expected_scans=$'git:0\ndir:1' ;;
        git-ignore-file|git-ignore-link|oversized) expected_scans= ;;
      esac
      [[ $(< "$tmp/real-scanner.status") == "$expected_scans" ]] \
        || fail "real scanner: $fixture had the wrong scanner subcommand(s) or result(s) (recipe exit $status)"
      if [[ $fixture == clean ]]; then
        [[ $status == 0 && $(< "$tmp/host-events") == $'guard\npush\nreceive-pack' &&
           $(git_local -C "$target" for-each-ref --format='%(objectname) %(refname)') == "$tip refs/heads/main" &&
           $(git_local -C "$src" rev-parse HEAD) == "$later" ]] || fail "real scanner: clean pinned publication failed (exit $status)"
        if git_local -C "$target" cat-file -e "$later^{commit}" 2>/dev/null; then
          fail 'real scanner: unaudited commit object published'
        fi
      else
        [[ $status != 0 && $(< "$tmp/host-events") == guard ]] \
            || fail "real scanner: $fixture did not stop before transport (exit $status)"
        if [[ -n $expected_scans ]]; then
          grep -Eq 'leaks found: [1-9][0-9]*' "$home/audit.log" \
              || fail "real scanner: $fixture stopped without reporting a finding"
        fi
        refs=$(git_local -C "$target" for-each-ref) || fail 'cannot enumerate refused destination refs'
        objects=$(git_local -C "$target" cat-file --batch-check --batch-all-objects) || fail 'cannot enumerate refused destination objects'
        [[ -z $refs && -z $objects ]] || fail "real scanner: $fixture published refs or objects"
        assert_same_tree "$home/before" "$target" "real scanner: $fixture changed the bare repository"
      fi
    done
    pass 'exact README publication with pinned real gitleaks (clean 1 MiB accepted; suppressions, Git-dir ignore file/link, merge-only and raw-binary findings, and 1 MiB + 1 byte refused; zero refs and objects on refusal)'
  }
  test_clone_and_updates() {
    local old_tip initial_tip status=0 stale=$tmp/stale-clone rewrite_oid stale_tip
    chmod -R a-w -- "$bare"

    sed -e "s|/w/\.pi|$clone|g" -e "s| /p | $bare |g" "$tmp/clone.sh" > "$tmp/clone-run.sh"
    mkdir -- "$clone"
    printf '%s\n' 'pre-existing fixture' > "$clone/keep"
    cp -a -- "$clone" "$tmp/fresh-before"
    run_guest_recipe "$tmp/clone-run.sh" "$tmp/clone.log" 0 "$clone" || status=$?
    [[ $status == 1 ]] && grep -Fq 'File exists' "$tmp/clone.log" \
      || fail "README fresh clone did not refuse pre-existing .pi at mkdir (exit $status)"
    assert_recipe_events '' 'pre-existing .pi'
    assert_same_tree "$tmp/fresh-before" "$clone" 'README fresh clone changed pre-existing .pi'
    rm -- "$clone/keep"
    rmdir -- "$clone"

    run_guest_recipe "$tmp/clone-run.sh" "$tmp/clone.log" 0 "$clone" || fail 'README fresh clone or DACL hardening failed'
    assert_recipe_events $'icacls\nclone\n' 'fresh clone'
    assert_icacls 'W:\.pi'
    [[ $(git_local -C "$clone" symbolic-ref --short HEAD) == main ]] || fail 'clone did not check out main'
    cmp -s -- "$tmp/check.expected" "$clone/agent/scripts/check.sh" || fail 'clone did not preserve exact LF script bytes'
    compgen -G "$clone/.git/objects/pack/*.pack" > /dev/null || fail 'clone did not receive a packfile'

    # A no-op push could pass without testing the read-only boundary. Send a
    # real commit, then check both rejection and an unchanged remote ref.
    initial_tip=$(git_local -C "$bare" rev-parse refs/heads/main)
    git_local -C "$clone" switch -qc outgoing
    git_local -C "$clone" -c user.name='Pi workflow test' -c user.email=pi-workflow@example.invalid \
      commit -qm 'Guest write attempt' --allow-empty
    if git_local -C "$clone" push origin HEAD:refs/heads/main > "$tmp/push.log" 2>&1; then
      fail 'guest push unexpectedly wrote to the read-only bare repository'
    fi
    [[ $(git_local -C "$bare" rev-parse refs/heads/main) == "$initial_tip" ]] || fail 'guest push changed the remote ref'
    git_local -C "$clone" switch -q main
    pass 'read-only bare clone (main, exact LF bytes, packfile, push refused; exact private DACL command)'

    host_push() {
      chmod -R u+w -- "$bare"
      git_local -C "$seed" push -q "${@:2}" "$bare" "${1:-HEAD:refs/heads/main}"
      chmod -R a-w -- "$bare"
    }
    git_local -C "$seed" commit -qm 'Prepare published tip for rewrite test' --allow-empty
    host_push
    git_local clone -q --no-local -c core.autocrlf=false "$bare" "$stale"
    stale_tip=$(git_local -C "$stale" rev-parse HEAD)
    write_local_state "$stale"
    cp -a -- "$stale/agent/sessions" "$tmp/sessions-before"
    assert_bytes "$tmp/check.expected" "$stale/agent/scripts/check.sh" 'rewrite fixture did not start with the expected tracked script bytes'
    write_local_state "$clone"
    git_local -C "$clone" check-ignore -q agent/auth.json
    git_local -C "$clone" check-ignore -q agent/sessions/s1.jsonl
    printf '# Updated config\n' > "$tmp/agents.expected"
    cp -- "$tmp/agents.expected" "$seed/agent/AGENTS.md"
    git_local -C "$seed" rm -q -- agent/scripts/check.sh
    git_local -C "$seed" commit -qam 'Update config and remove obsolete script'
    host_push
    update_from_readme "$clone" > "$tmp/update.log" 2>&1 || fail 'README configuration update failed'
    assert_bytes "$tmp/agents.expected" "$clone/agent/AGENTS.md" 'updated AGENTS.md was not applied'
    [[ ! -e $clone/agent/scripts/check.sh && ! -L $clone/agent/scripts/check.sh ]] || fail 'upstream deletion was not applied'
    assert_local_state "$clone"
    pass 'fast-forward update applies edits and deletions without changing ignored state'
    printf '{"fixture":"local-edit"}\n' > "$tmp/local-settings.expected"
    printf '{"fixture":"upstream-edit"}\n' > "$tmp/upstream-settings.expected"
    cp -- "$tmp/local-settings.expected" "$clone/agent/settings.json"
    cp -- "$tmp/upstream-settings.expected" "$seed/agent/settings.json"
    git_local -C "$seed" commit -qam 'Update tracked settings'
    host_push
    old_tip=$(git_local -C "$clone" rev-parse HEAD)
    if update_from_readme "$clone" > "$tmp/conflict.log" 2>&1; then fail 'fast-forward overwrote dirty tracked settings'; fi
    grep -Fq 'Your local changes to the following files would be overwritten by merge' "$tmp/conflict.log" \
      || fail 'dirty-settings merge did not report a tracked-file conflict'
    [[ $(git_local -C "$clone" rev-parse HEAD) == "$old_tip" ]] || fail 'conflicting update moved HEAD'
    assert_bytes "$tmp/local-settings.expected" "$clone/agent/settings.json" 'dirty settings were changed on rejection'
    git_local -C "$clone" checkout -- agent/settings.json
    update_from_readme "$clone" > "$tmp/update.log" 2>&1 || fail 'fast-forward did not recover after restoring tracked settings'
    assert_bytes "$tmp/upstream-settings.expected" "$clone/agent/settings.json" 'recovered update did not install upstream settings'
    pass 'dirty tracked update is rejected and succeeds after checkout recovery'
    # Use only a separate local fixture to introduce an unsafe tracked file.
    local unsafe_seed=$tmp/unsafe-update
    mkdir -- "$unsafe_seed"
    git_local clone -q --no-local "$bare" "$unsafe_seed"
    git_local -C "$unsafe_seed" config user.name 'Pi workflow test'
    git_local -C "$unsafe_seed" config user.email 'pi-workflow@example.invalid'
    printf '%s\n' 'synthetic tracked file' > "$unsafe_seed/agent/auth.json"
    git_local -C "$unsafe_seed" add -f -- agent/auth.json
    git_local -C "$unsafe_seed" commit -qm 'Accidentally track dummy auth file'
    git_local -C "$clone" remote set-url origin "$unsafe_seed"
    old_tip=$(git_local -C "$clone" rev-parse HEAD)
    if update_from_readme "$clone" > "$tmp/overwrite.log" 2>&1; then fail 'fast-forward overwrote the ignored auth fixture'; fi
    grep -Fq 'agent/auth.json' "$tmp/overwrite.log" || fail 'unsafe update did not identify the auth path'
    [[ $(git_local -C "$clone" rev-parse HEAD) == "$old_tip" ]] || fail 'unsafe update moved HEAD'
    assert_local_state "$clone"
    pass 'fast-forward refuses to overwrite an ignored auth file'
    rewrite_oid=$(git_local -C "$seed" commit-tree 'HEAD^{tree}' -p "$initial_tip" -m 'Rewritten commit')
    host_push "$rewrite_oid:refs/heads/main" --force
    if update_from_readme "$stale" > "$tmp/rewrite.log" 2>&1; then fail 'README update accepted a non-fast-forward rewrite'; fi
    [[ $(git_local -C "$stale" rev-parse '@{u}') == "$rewrite_oid" && $(git_local -C "$stale" rev-parse HEAD) == "$stale_tip" ]] \
      || fail 'rewrite refusal did not fetch the replacement tip or moved local HEAD'
    grep -Fq 'Not possible to fast-forward' "$tmp/rewrite.log" || fail 'rewrite was not refused by ff-only merge'
    assert_bytes "$tmp/check.expected" "$stale/agent/scripts/check.sh" 'rewrite refusal changed tracked script bytes'
    assert_local_state "$stale"
    assert_same_tree "$tmp/sessions-before" "$stale/agent/sessions" 'rewrite refusal modified the ignored sessions tree'
    pass 'force-pushed divergent update fetched the rewritten tip but preserved HEAD, script bytes and ignored state'
  }
  test_staged_recovery() {
    local scenario workspace rewritten checkout remote old_snapshot old_tip status leftover
    local outside acl_code entry i collision stage_contents
    local -a scenarios=(private-reclone recovery precreated-stage leftover-backup pi-link agent-link runtime-link
      acl-failure clone-failure dangling-symlink grep-error)
    for i in "${!unsafe_paths[@]}"; do scenarios+=("tracked-$i"); done
    for scenario in "${scenarios[@]}"; do
      workspace=$tmp/staged-$scenario
      rewritten=$workspace/source
      checkout=$workspace/.pi
      remote=$rewritten
      old_snapshot=$workspace/pi-before
      outside=$workspace/outside
      mkdir -- "$workspace"

      if [[ $scenario == recovery ]]; then
        remote=$workspace/pi.git
        init_bare "$remote"
        git_local -C "$seed" push -q "$remote" HEAD:refs/heads/main
        git_local clone -q --no-local -c core.autocrlf=false "$remote" "$checkout"
        old_tip=$(git_local -C "$checkout" rev-parse HEAD)
      else
        # Recovery is only documented for an existing private clone.
        git_local clone -q --no-local -c core.autocrlf=false "$seed" "$checkout"
      fi
      write_local_state "$checkout"
      if [[ $scenario == acl-failure || $scenario == recovery || $scenario == private-reclone ]]; then
        printf '%s\n' 'synthetic trust fixture' > "$checkout/agent/trust.json"
        for entry in git npm state; do
          mkdir -- "$checkout/agent/$entry"
          printf '%s\n' 'synthetic runtime placeholder' > "$checkout/agent/$entry/keep"
        done
      fi

      case $scenario in
        tracked-*) remote=$tmp/unsafe-${scenario#tracked-} ;;
        *)
          mkdir -p -- "$rewritten/agent"
          init_config "$rewritten"
          cp -- "$seed/.gitignore" "$rewritten/.gitignore"
          printf '# Replacement config\n' > "$rewritten/agent/AGENTS.md"
          printf '%s\n' 'synthetic new config file' > "$rewritten/agent/new-config.txt"
          git_local -C "$rewritten" add .
          if [[ $scenario == dangling-symlink ]]; then
            ln -s -- nonexistent-auth-target "$rewritten/agent/auth.json"
            git_local -C "$rewritten" add -f -- agent/auth.json
          fi
          git_local -C "$rewritten" commit -qm 'Replacement root commit' ;;
      esac
      case $scenario in
        recovery)
          # Force-push only to this case's private scratch remote.
          git_local -C "$rewritten" push -q --force-with-lease="refs/heads/main:$old_tip" "$remote" HEAD:refs/heads/main
          status=0
          update_from_readme "$checkout" > "$tmp/rewrite-merge.log" 2>&1 || status=$?
          [[ $status != 0 ]] || fail 'README update accepted rewritten history'
          [[ $(git_local -C "$checkout" rev-parse '@{u}') == "$(git_local -C "$rewritten" rev-parse HEAD)" ]] \
              || fail 'README update did not fetch the replacement tip'
          status=0
          git_local -C "$checkout" merge-base --is-ancestor HEAD '@{u}' || status=$?
          [[ $status == 1 ]] || fail "force-push fixture did not produce non-fast-forward history (exit $status)"
          [[ $(git_local -C "$checkout" rev-parse HEAD) == "$old_tip" ]] || fail 'failed merge moved HEAD'
          assert_local_state "$checkout"
          printf '%s\n' 'synthetic local edit' >> "$checkout/agent/AGENTS.md"
          printf '%s\n' 'synthetic local-only file' > "$checkout/local-only" ;;
        pi-link)
          mv -- "$checkout" "$outside"
          ln -s -- "$outside" "$checkout" ;;
        agent-link)
          mv -- "$checkout/agent" "$outside"
          ln -s -- "$outside" "$checkout/agent" ;;
        runtime-link)
          mkdir -- "$outside"
          mv -- "$checkout/agent/auth.json" "$outside/auth.json"
          ln -s -- "$outside/auth.json" "$checkout/agent/auth.json" ;;
        precreated-stage|leftover-backup)
          if [[ $scenario == precreated-stage ]]; then leftover=$checkout.new; else leftover=$checkout.old; fi
          mkdir -- "$leftover"
          printf '%s\n' 'synthetic existing file' > "$leftover/keep"
          cp -a -- "$leftover" "$workspace/leftover-before" ;;
        clone-failure) remote=$workspace/nonexistent-p.git ;;
      esac
      if [[ -d $outside ]]; then cp -a -- "$outside" "$workspace/outside-before"; fi
      cp -a -- "$checkout" "$old_snapshot"
      sed -e "s|/w/\.pi|$checkout|g" -e "s| /p | $remote |g" "$tmp/restore.sh" > "$tmp/restore-run.sh"
      status=0 acl_code=0
      if [[ $scenario == acl-failure ]]; then acl_code=17; fi
      run_guest_recipe "$tmp/restore-run.sh" "$tmp/restore.log" "$acl_code" "$checkout.new" "$scenario" || status=$?
      case $scenario in
        precreated-stage|leftover-backup|pi-link|agent-link)
          assert_recipe_events '' "$scenario" ;;
        acl-failure)
          assert_recipe_events $'icacls\n' "$scenario"
          assert_icacls 'W:\.pi.new' ;;
        *)
          assert_recipe_events $'icacls\nclone\n' "$scenario"
          assert_icacls 'W:\.pi.new' ;;
      esac
      if [[ $scenario == private-reclone || $scenario == recovery ]]; then
        [[ $status == 0 ]] || fail "clean README $scenario failed (exit $status)"
        [[ $(git_local -C "$checkout" rev-parse HEAD) == "$(git_local -C "$rewritten" rev-parse HEAD)" ]] \
            || fail "README $scenario did not install the new tip"
        [[ $(git_local -C "$checkout" rev-parse --symbolic-full-name '@{u}') == refs/remotes/origin/main ]] \
            || fail "README $scenario did not check out a branch tracking origin/main"
        assert_bytes "$rewritten/agent/AGENTS.md" "$checkout/agent/AGENTS.md" 'staged clone did not install replacement config'
        assert_local_state "$checkout"
        assert_bytes "$old_snapshot/agent/trust.json" "$checkout/agent/trust.json" 'staging did not preserve trust.json'
        for entry in git npm state; do
          assert_same_tree "$old_snapshot/agent/$entry" "$checkout/agent/$entry" "staging did not preserve $entry"
        done
        assert_bytes "$rewritten/agent/new-config.txt" "$checkout/agent/new-config.txt" 'staged clone did not install the added tracked file'
        [[ ! -e $checkout/agent/settings.json && ! -L $checkout/agent/settings.json \
          && ! -e $checkout/local-only && ! -L $checkout/local-only ]] \
            || fail "$scenario carried over obsolete tracked files or unrelated local state"
        [[ ! -e $checkout.new && ! -L $checkout.new ]] || fail "$scenario left a staging path"
        [[ -d $checkout.old && ! -L $checkout.old ]] || fail "$scenario did not retain the old checkout as a backup"
        assert_same_tree "$old_snapshot" "$checkout.old" "backup differs from the original pre-$scenario .pi"
        continue
      fi

      [[ $status == 1 ]] || fail "README staged recipe did not refuse $scenario (exit $status)"
      assert_same_tree "$old_snapshot" "$checkout" "README staged recipe changed .pi after $scenario"
      if [[ $scenario != leftover-backup ]]; then
        [[ ! -e $checkout.old && ! -L $checkout.old ]] || fail "README staged recipe moved .pi after $scenario"
      fi
      case $scenario in
        tracked-*)
          collision=${unsafe_paths[${scenario#tracked-}]}
          grep -Fq 'refusing: fresh clone tracks protected runtime paths' "$tmp/restore.log" \
              || fail "staging did not identify $collision as a protected path"
          assert_bytes "$remote/$collision" "$checkout.new/$collision" "staging overwrote $collision" ;;
        dangling-symlink)
          [[ -L $checkout.new/agent/auth.json && ! -e $checkout.new/agent/auth.json ]] \
              || fail 'dangling symlink collision was not staged intact' ;;
        acl-failure)
          stage_contents=$(find "$checkout.new" -mindepth 1 -maxdepth 1 -printf x -quit) \
              || fail 'cannot inspect the staging directory after DACL failure'
          [[ -d $checkout.new && ! -L $checkout.new && -z $stage_contents ]] \
              || fail 'README cloned or copied state despite the staged DACL failure' ;;
        clone-failure)
          grep -Fq 'does not exist' "$tmp/restore.log" || fail 'staged clone did not report the missing remote' ;;
        pi-link|agent-link|runtime-link)
          grep -Fq 'is a symlink/junction' "$tmp/restore.log" || fail "staging did not identify $scenario"
          assert_same_tree "$workspace/outside-before" "$outside" 'staging moved or changed files outside .pi' ;;
        precreated-stage|leftover-backup)
          grep -Fq 'refusing: remove leftover' "$tmp/restore.log" || fail "staging did not identify $scenario"
          assert_same_tree "$workspace/leftover-before" "$leftover" 'staging changed a pre-existing staging or backup path' ;;
        grep-error)
          grep -Fxq -- '-z' "$tmp/grep-ran" && grep -Fq 'fresh clone tracks protected runtime paths' "$tmp/restore.log" \
              || fail 'README did not stop at the injected grep exit 2'
          [[ $(git_local -C "$checkout.new" rev-parse HEAD) == "$(git_local -C "$rewritten" rev-parse HEAD)" ]] \
              || fail 'grep failure did not occur on the freshly staged clone' ;;
      esac
      case $scenario in
        leftover-backup|pi-link|agent-link)
          [[ ! -e $checkout.new && ! -L $checkout.new ]] || fail "README staged files after $scenario" ;;
        clone-failure|grep-error|runtime-link)
          for entry in "${runtime_entries[@]}"; do
            [[ ! -e $checkout.new/agent/$entry && ! -L $checkout.new/agent/$entry ]] \
                || fail "README copied $entry after $scenario"
          done ;;
      esac
    done
    pass 'README staged private reclone and force-push recovery (private DACL before clone, byte-exact state and backup; 15 refusal cases preserved .pi, including both tracked models.json case variants)'
  }
  test_prepush_audit
  test_real_gitleaks
  test_clone_and_updates
  test_staged_recovery
)

main() {
  local only_windows=0
  case $#:${1:-} in
    0:) ;;
    1:--only-windows) only_windows=1 ;;
    *) printf 'usage: %s [--only-windows]\n' "$0" >&2; return 2 ;;
  esac
  test_tmpdir_validation "$REPO_ROOT/machines/sandboxvm/windows/test-pi-bare-repo.sh"
  # Provisioning and publication are independent; collect both diagnostics
  # without disabling errexit inside either suite.
  local failed=0 child
  test_provision_invariants &
  child=$!
  wait "$child" || failed=1
  test_shell_hook
  test_readme_workflows &
  child=$!
  wait "$child" || failed=1
  if (( ! only_windows && ! failed )); then
    "$REPO_ROOT/machines/sandboxvm/test-share-isolation.sh"
  fi
  report_skips
  (( failed == 0 )) || fail 'one or more Windows workspace or publication checks failed'
}

main "$@"
