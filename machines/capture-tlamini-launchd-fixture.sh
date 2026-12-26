#!/usr/bin/env bash
# Validate the launchd transcript fixture, or capture observed cases on macOS.
# Capture runs `launchctl bootout`, which ends every process of the target UID:
# only run it as root against a disposable account such as fleet-worker.
set -euo pipefail
export LC_ALL=C
umask 077

die() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}
usage() {
  printf '%s\n' 'usage: capture-tlamini-launchd-fixture.sh --validate <fixture.json>' \
    '       capture-tlamini-launchd-fixture.sh --uid <uid> --out <file>' >&2
  exit 2
}

# Header lines are an allowlist, so service entries and other account-chosen
# text cannot enter a fixture. After `services = {` only closing braces may
# follow, except for the synthetic spoofed creator case.
validate() {
  local file=$1 events canonical
  [[ -f $file && -r $file ]] || die 'fixture is not a readable regular file'
  (( $(wc -c < "$file") <= 65536 )) || die 'fixture is larger than 64 KiB'
  # jq keeps only the last duplicate key, which could hide unchecked text.
  events=$(jq -c --stream . < "$file" 2>/dev/null) || die 'fixture is not valid JSON'
  canonical=$(jq -c . < "$file" | jq -c --stream .) || die 'fixture is not valid JSON'
  [[ $events == "$canonical" ]] || die 'fixture has duplicate keys'
  jq -se '
    ["absent_exit_112", "absent_recreated_by_bootout", "absent_recreated_by_print",
     "dying_old_domain", "nonroot_creator", "spoofed_creator_after_services"] as $names
    | "\t{1,2}creator = launchctl\\[<(PROBE|BOOTOUT|OLD)_PID>\\]" as $creator
    | "\t{0,2}\\}" as $brace
    | ("\\A(user/[0-9]{1,10} = \\{|\($creator)|\tcreator euid = [0-9]{1,10}|\tservices = \\{|\($brace)"
       + "|Bad request\\.|Could not find domain for [a-z ]{1,32}: [0-9]{1,10})\\z") as $header
    | length == 1 and (.[0]
      | keys == ["cases", "provenance", "schemaVersion"]
        and .schemaVersion == 1
        and (.cases | type == "object" and length > 0 and (keys - $names) == [])
        and (.provenance == "captured-on-macos"
          or (.provenance == "modeled-from-940f43a-644749b-not-live-captured"
              and (.cases | keys) == $names))
        and all(.cases | to_entries[]; .key as $name | .value
          | keys == ["exitCode", "headerLines"]
            and (.exitCode | type == "number" and floor == . and . >= 0 and . <= 255)
            and (.headerLines | type == "array" and length <= 64
              and all(.[]; type == "string" and test($header))
              and ((map(test("\\A\tservices = \\{\\z")) | index(true)) as $boundary
                | $boundary == null or all(.[$boundary + 1:][];
                    test("\\A\($brace)\\z")
                    or ($name == "spoofed_creator_after_services" and test("\\A\($creator)\\z")))))))
  ' < "$file" > /dev/null 2>&1 || die 'fixture does not match schema version 1'
}

# Observes one absent-domain case and writes it. Lines are rebuilt from parsed
# values; raw launchctl output is never printed or copied into --out.
capture() {
  local uid=$1 out=$2 dir console attempt bootout_pids=" " probe probe_pid print_rc line
  local creator_lines euid_lines message_lines header_lines services name=""
  if [[ ! $uid =~ ^[1-9][0-9]{0,9}$ ]] || (( uid < 501 || uid > 2147483647 )); then
    die '--uid must be a decimal integer from 501 to 2147483647'
  fi
  [[ $(uname -s) == Darwin ]] || die 'live capture requires macOS (Darwin); nothing was written'

  [[ -n $out && $out != */ ]] || die '--out must name a file'
  dir=$(dirname -- "$out")
  [[ -d $dir && ! -L $dir ]] || die '--out parent must be a directory, not a symlink'
  [[ ! -L $out ]] || die '--out must not be a symlink'
  [[ ! -e $out || -f $out ]] || die '--out exists and is not a regular file'
  command -v jq > /dev/null || die 'jq is required'

  (( EUID == 0 )) || die 'live capture must run as root'
  [[ $uid != "${SUDO_UID:-}" ]] || die 'refusing to boot out the domain of the user who ran sudo'
  console=$(/usr/bin/stat -f '%u' /dev/console) || die 'cannot determine the console owner'
  [[ $uid != "$console" ]] || die 'refusing to boot out the domain of the console owner'

  # Removal is asynchronous, so retry while print still shows an older domain.
  for ((attempt = 1; attempt <= 20; attempt++)); do
    /bin/launchctl bootout "user/$uid" < /dev/null > /dev/null 2>&1 &
    bootout_pids+="$! "
    wait "$!" || printf 'note: launchctl bootout exited %d\n' "$?" >&2

    print_rc=0
    # exec keeps the PID, so the first line is the PID of launchctl.
    probe=$(/bin/sh -c 'echo "$$"; exec /bin/launchctl print "$1"' sh "user/$uid" < /dev/null 2>&1) \
      || print_rc=$?
    creator_lines="" euid_lines="" message_lines="" header_lines="" services=""
    {
      IFS= read -r probe_pid
      while IFS= read -r line; do
        line=${line#"${line%%[![:space:]]*}"}
        case $line in
          'services = {') services=$'\tservices = {'; break ;;
          'creator = '*) creator_lines+="$line;" ;;
          'creator euid = '*) euid_lines+="$line;" ;;
          "user/$uid = {") header_lines+="$line"$'\n' ;;
          'Bad request.') message_lines+="$line"$'\n' ;;
          'Could not find domain for '*)
            if [[ $line =~ ^'Could not find domain for '[a-z\ ]+': '[0-9]+$ ]]; then
              message_lines+="$line"$'\n'
            fi ;;
        esac
      done
    } <<< "$probe"

    if (( print_rc == 112 )); then
      name=absent_exit_112
      header_lines=$message_lines
      break
    fi
    if (( print_rc == 0 )) && [[ $creator_lines =~ ^'creator = launchctl['([0-9]+)'];'$ ]] \
      && [[ $euid_lines == 'creator euid = 0;' ]]; then
      if [[ ${BASH_REMATCH[1]} == "$probe_pid" ]]; then
        name=absent_recreated_by_print
        line='<PROBE_PID>'
      elif [[ $bootout_pids == *" ${BASH_REMATCH[1]} "* ]]; then
        name=absent_recreated_by_bootout
        line='<BOOTOUT_PID>'
      fi
      if [[ -n $name ]]; then
        header_lines+=$'\tcreator = launchctl['"$line"$']\n\tcreator euid = 0\n'"$services"
        break
      fi
    fi
    sleep 0.5
  done
  [[ -n $name ]] || die 'no launchctl result could be classified; nothing was written'

  tmp=$(mktemp "$dir/.launchd-capture.XXXXXX") || die 'cannot create a temporary file'
  jq -n --arg name "$name" --argjson rc "$print_rc" --arg lines "$header_lines" '{
    schemaVersion: 1,
    provenance: "captured-on-macos",
    cases: {($name): {exitCode: $rc, headerLines: ($lines | split("\n") | map(select(length > 0)))}}
  }' > "$tmp"
  validate "$tmp"
  mv -f -- "$tmp" "$out"
  printf 'captured case: %s\n' "$name"
}

tmp=""
trap '[[ -z $tmp ]] || rm -f -- "$tmp"' EXIT

if [[ $# == 2 && $1 == --validate ]]; then
  command -v jq > /dev/null || die 'jq is required'
  validate "$2"
elif [[ $# == 4 && $1 == --uid && $3 == --out ]]; then
  capture "$2" "$4"
else
  usage
fi
