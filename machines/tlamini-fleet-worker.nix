# Default-off Fleet canary worker on tlamini, imported by tlamini.nix.
# Provisioning, checks and rollback: machines/tlamini.md, section 7.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  enableFleetWorker = config.fleet.tlamini.enable;

  settings = inputs.nix-secrets.tlamini;
  ed25519KeyData = import ../lib/ed25519.nix;
  fleetWorkerKeyData = ed25519KeyData (settings.fleetWorkerAuthorizedKey or null);
  fleetWorkerUid = settings.fleetWorkerUid or 503;
  uidString = toString fleetWorkerUid;

  # `llmProxy` also stands for the hub's platform binding.
  piCompat = import ../lib/pi-config-compat.nix {
    inherit lib;
    piConfig = inputs.pi-config;
  };
  fleetRuntime = inputs.pi-config.packages.${pkgs.stdenv.hostPlatform.system}.fleet-runtime;

  # Exists while a reset runs and stays after a failed one.
  resetMarker = "/var/db/fleet-worker-resetting";

  # The only command the fleet-worker key can run. Stdin and stdout carry the
  # Fleet frame protocol, so nothing here may read or write them before exec.
  # SSH_ORIGINAL_COMMAND is never read.
  fleetWorkerShim = pkgs.writeShellScript "fleet-worker-shim" ''
    set -euo pipefail
    export LC_ALL=C
    refuse() {
      echo "fleet-worker: $1" >&2
      exit 1
    }
    [ $# -eq 0 ] || refuse "no arguments are accepted"

    marker=${resetMarker}
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      refuse "a reset is running or has failed; run fleet-worker-reset"
    fi

    # Check the account at every session, not only at activation.
    user=$(/usr/bin/id -un) || refuse "cannot determine the current user"
    [ "$user" = fleet-worker ] || refuse "must run as fleet-worker"
    uid=$(/usr/bin/id -u) || refuse "cannot determine the current uid"
    [ "$uid" = ${uidString} ] || refuse "unexpected uid"
    # By name: macOS truncates the group list of a process.
    groups=$(/usr/bin/id -Gn fleet-worker) || refuse "cannot determine the groups"
    [ -n "$groups" ] || refuse "cannot determine the groups"
    case " $groups " in
      *" admin "*) refuse "must not be in the admin group" ;;
    esac
    accounts=$(/usr/bin/dscl . -list /Users UniqueID </dev/null) || refuse "cannot list accounts"
    holders=$(printf '%s\n' "$accounts" | /usr/bin/awk '$NF == ${uidString} { print $1 }') \
      || refuse "cannot search accounts"
    [ "$holders" = fleet-worker ] || refuse "the uid must belong to exactly one account"

    home=/Users/fleet-worker
    if [ -L "$home" ] || [ ! -d "$home" ]; then
      refuse "$home is not a plain directory"
    fi
    info=$(/usr/bin/stat -f '%u %Lp' "$home") || refuse "cannot stat $home"
    [ "$info" = "$uid 700" ] || refuse "$home must be owned by this user with mode 0700"
    # With -e, each access control entry is printed on its own line.
    listing=$(/bin/ls -lde "$home") || refuse "cannot list $home"
    case $listing in
      *$'\n'*) refuse "$home has an access control list; run fleet-worker-reset" ;;
    esac

    for dir in "$home/.ipc" "$home/.tmp"; do
      if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        refuse "$dir is not a plain directory"
      fi
      info=$(/usr/bin/stat -f '%u %Lp' "$dir") || refuse "cannot stat $dir"
      [ "$info" = "$uid 700" ] || refuse "$dir must be owned by this user with mode 0700"
    done

    # Bun loads .env and bunfig.toml from the working directory, so start in a
    # root-owned one. The shim sets the working directory of pi itself.
    cd /var/empty || refuse "cannot enter /var/empty"

    exec /usr/bin/env -i \
      HOME=/Users/fleet-worker \
      USER=fleet-worker \
      LOGNAME=fleet-worker \
      LC_ALL=C \
      TMPDIR=/Users/fleet-worker/.tmp \
      PI_TELEMETRY=0 \
      PI_SKIP_VERSION_CHECK=1 \
      PATH=${pkgs.pi}/bin:/usr/bin:/bin:/usr/sbin:/sbin \
      ${fleetRuntime}/bin/pi-worker-shim --stdio --ipc-base-dir /Users/fleet-worker/.ipc
  '';

  # Root-only: return the worker to an empty home between tasks. The marker makes
  # the forced command refuse new sessions; it is removed only after every step
  # succeeds, so any failure keeps the worker out of service.
  fleetWorkerReset = pkgs.writeShellApplication {
    name = "fleet-worker-reset";
    runtimeInputs = [pkgs.coreutils pkgs.flock];
    text = ''
      if [ $# -ne 0 ]; then
        echo "usage: fleet-worker-reset (no arguments; run as root)" >&2
        exit 2
      fi
      fail() {
        echo "error: $1" >&2
        exit 1
      }
      euid=$(/usr/bin/id -u) || fail "cannot determine current uid"
      [ "$euid" = "0" ] || fail "must run as root"

      # One reset at a time: an exclusive kernel lock on fd 9, held until this
      # script exits. Never delete the file, because a new file is a new lock.
      # Mode 0600 stops other users from opening and locking it.
      mutex=/var/db/fleet-worker-reset.lock
      if [ ! -e "$mutex" ] && [ ! -L "$mutex" ]; then
        # Another reset may create it first; the checks below decide.
        (umask 077; set -C; : >"$mutex") 2>/dev/null || true
      fi
      if [ -L "$mutex" ] || [ ! -f "$mutex" ]; then
        fail "$mutex is missing or is not a regular file"
      fi
      mutex_owner=$(/usr/bin/stat -f '%u' "$mutex") || fail "cannot stat $mutex"
      [ "$mutex_owner" = "0" ] || fail "$mutex is not owned by root"
      exec 9<>"$mutex"
      flock_rc=0
      flock -n -x 9 || flock_rc=$?
      [ "$flock_rc" -eq 0 ] \
        || fail "cannot lock $mutex (flock status $flock_rc); another fleet-worker-reset is probably running. Nothing was changed."

      if /usr/sbin/dseditgroup -o checkmember -m fleet-worker admin </dev/null >/dev/null 2>&1; then
        fail "user 'fleet-worker' must not be in the admin group"
      fi

      uid=$(/usr/bin/id -u fleet-worker 2>/dev/null) || fail "user 'fleet-worker' not found"
      # dseditgroup also exits nonzero on lookup errors, so require a group
      # list that positively excludes admin.
      groups=$(/usr/bin/id -Gn fleet-worker) || fail "cannot determine the groups of 'fleet-worker'"
      [ -n "$groups" ] || fail "cannot determine the groups of 'fleet-worker'"
      case " $groups " in
        *" admin "*) fail "user 'fleet-worker' must not be in the admin group" ;;
      esac
      if ! { [[ $uid =~ ^[0-9]+$ ]] && [ "$uid" -ge 501 ] && [ "$uid" -eq ${uidString} ]; }; then
        fail "unexpected uid for 'fleet-worker'"
      fi
      # Processes are killed by uid, so it must not be the admin's.
      admin_uid=$(/usr/bin/id -u terrencelam) || fail "cannot determine the admin uid"
      [ "$uid" != "$admin_uid" ] || fail "'fleet-worker' shares its uid with the admin account"
      accounts=$(/usr/bin/dscl . -list /Users UniqueID </dev/null) || fail "cannot list accounts"
      holders=$(printf '%s\n' "$accounts" | /usr/bin/awk '$NF == ${uidString} { print $1 }') \
        || fail "cannot search accounts"
      [ "$holders" = fleet-worker ] || fail "uid $uid must belong to 'fleet-worker' and no other account"

      home=/Users/fleet-worker
      home_record=$(/usr/bin/dscl . -read /Users/fleet-worker NFSHomeDirectory </dev/null 2>/dev/null) \
        || fail "cannot read home directory of 'fleet-worker'"
      [ "$home_record" = "NFSHomeDirectory: /Users/fleet-worker" ] \
        || fail "home directory of 'fleet-worker' is not /Users/fleet-worker"

      # Validate /Users and the home. Called before anything destructive and
      # again right before the rm.
      check_home_paths() {
        if [ -L /Users ] || [ ! -d /Users ]; then
          fail "/Users is not a plain directory"
        fi
        users_real=$(realpath /Users) || fail "cannot resolve /Users"
        [ "$users_real" = /Users ] || fail "/Users does not resolve to itself"
        users_owner=$(/usr/bin/stat -f '%u' /Users) || fail "cannot stat /Users"
        [ "$users_owner" = "0" ] || fail "/Users is not owned by root"
        if [ -e "$home" ] || [ -L "$home" ]; then
          if [ -L "$home" ] || [ ! -d "$home" ]; then
            fail "$home is not a plain directory"
          fi
          home_real=$(realpath "$home") || fail "cannot resolve $home"
          [ "$home_real" = "$home" ] || fail "$home does not resolve to itself"
          owner=$(/usr/bin/stat -f '%u' "$home") || fail "cannot stat $home"
          [ "$owner" = "$uid" ] || [ "$owner" = "0" ] || fail "$home has an unexpected owner"
        fi
      }

      # With an argument, look up to that many times, 0.5 s apart, while a
      # process is found, because bootout ends processes asynchronously.
      require_no_processes() {
        checks_left=''${1:-1}
        while :; do
          pgrep_rc=0
          /usr/bin/pgrep -u "$uid" >/dev/null 2>&1 || pgrep_rc=$?
          checks_left=$((checks_left - 1))
          if [ "$pgrep_rc" -ne 0 ] || [ "$checks_left" -le 0 ]; then break; fi
          sleep 0.5
        done
        [ "$pgrep_rc" -eq 1 ] \
          || fail "processes of 'fleet-worker' are still running, or pgrep failed (status $pgrep_rc)"
      }

      kill_processes() {
        pkill_rc=0
        /usr/bin/pkill -9 -u "$uid" </dev/null || pkill_rc=$?
        # 1 means that no process matched.
        [ "$pkill_rc" -le 1 ] || echo "warning: pkill failed (status $pkill_rc)" >&2
      }

      require_no_mounts() {
        mounts=$(LC_ALL=C /sbin/mount) || fail "cannot read the mount table"
        [[ $mounts == *" on / ("* ]] || fail "unexpected mount table output"
        # /Users is a firmlink, so also match the data-volume spelling.
        for point in "$home" "/System/Volumes/Data$home"; do
          if [[ $mounts == *" on $point ("* || $mounts == *" on $point/"* ]]; then
            fail "something is mounted at or below $home; unmount it first"
          fi
        done
      }

      # Each of these removes and then verifies. The reset runs both before it
      # kills the processes, and again when none is left.
      remove_crontab() {
        no_crontab="crontab: no crontab for fleet-worker"
        removal_rc=0
        removal_out=$(LC_ALL=C /usr/bin/crontab -r -u fleet-worker </dev/null 2>&1) || removal_rc=$?
        if [ "$removal_rc" -ne 0 ] && [ "$removal_out" != "$no_crontab" ]; then
          echo "warning: crontab -r failed (status $removal_rc): $removal_out" >&2
        fi
        # Only an explicit "no crontab" answer counts; a listing error does not.
        # A listing is never printed, because the account wrote its content.
        crontab_rc=0
        crontab_out=$(LC_ALL=C /usr/bin/crontab -l -u fleet-worker </dev/null 2>&1) || crontab_rc=$?
        if [ "$crontab_rc" -eq 0 ] || [ "$crontab_out" != "$no_crontab" ]; then
          fail "the crontab of 'fleet-worker' could not be removed or verified (crontab -l status $crontab_rc)"
        fi
      }

      # Adds the PID of its launchctl to the list of remove_launchd_domain.
      bootout_domain() {
        bootout_rc=0
        /bin/launchctl bootout "user/$uid" </dev/null &
        launchctl_pids+="$! "
        wait "$!" || bootout_rc=$?
        [ "$bootout_rc" -eq 0 ] || echo "note: launchctl bootout exited $bootout_rc; later checks decide" >&2
      }

      remove_launchd_domain() {
        # bootout returns before the removal finishes, and both bootout and print
        # make an empty user domain when there is none, so the domain may never
        # be seen as gone. The old one is proven gone if print finds none (status
        # 112), or shows one made by root's launchctl with a PID that this call
        # started. Service labels prove nothing, because the account chooses
        # them. The output is never printed, because the account can influence it.
        launchctl_pids=" "
        for ((attempt = 1; ; attempt++)); do
          bootout_domain
          print_rc=0
          # exec keeps the PID, so the first line is the PID of launchctl.
          probe=$(echo "$BASHPID"; exec /bin/launchctl print "user/$uid" </dev/null 2>&1) || print_rc=$?
          [ "$print_rc" -ne 112 ] || break
          creator_lines=
          euid_lines=
          {
            IFS= read -r probe_pid
            while IFS= read -r line; do
              line=''${line#"''${line%%[![:space:]]*}"}
              case $line in
                "services = {") break ;;
                "creator = "*) creator_lines+="$line;" ;;
                "creator euid = "*) euid_lines+="$line;" ;;
              esac
            done
          } <<<"$probe"
          launchctl_pids+="$probe_pid "
          if [ "$print_rc" -eq 0 ] \
            && [[ $creator_lines =~ ^"creator = launchctl["([0-9]+)"];"$ ]] \
            && [[ $launchctl_pids == *" ''${BASH_REMATCH[1]} "* ]] \
            && [ "$euid_lines" = "creator euid = 0;" ]; then
            break
          fi
          if [ "$attempt" -ge 20 ]; then
            reason="last launchctl print status $print_rc"
            [ "$print_rc" -ne 0 ] || reason="$reason, and the domain was not proven to be created by this removal"
            fail "cannot prove that the old user domain of 'fleet-worker' is gone ($reason)"
          fi
          sleep 0.5
        done
        # Remove the new domain. Do not print after this, which would make it
        # again. The process check that follows judges the result.
        bootout_domain
      }

      check_home_paths

      marker=${resetMarker}
      if [ -e "$marker" ] || [ -L "$marker" ]; then
        echo "note: $marker already exists; resuming an unfinished reset" >&2
      else
        (set -C; : >"$marker") || fail "cannot create $marker"
      fi
      if [ -L "$marker" ] || [ ! -f "$marker" ]; then
        fail "$marker is missing or is not a regular file"
      fi
      marker_owner=$(/usr/bin/stat -f '%u' "$marker") || fail "cannot stat $marker"
      [ "$marker_owner" = "0" ] || fail "$marker is not owned by root"
      reset_done=0
      trap 'if [ "$reset_done" -ne 1 ]; then echo "error: reset did not finish; $marker stays and the worker refuses to start. Fix the cause and run fleet-worker-reset again." >&2; fi' EXIT

      # Scheduled jobs first, so nothing new starts while processes are stopped.
      remove_crontab
      # Then launchd's per-user domain, so launchd restarts nothing.
      remove_launchd_domain

      kill_processes
      sleep 1
      kill_processes
      require_no_processes 20

      check_home_paths
      require_no_mounts
      if [ -e "$home" ] || [ -L "$home" ]; then
        # Take the home itself away from the account before the delete: not
        # recursive, and without following a symlink.
        /usr/sbin/chown -h root:wheel "$home" || fail "cannot take ownership of $home"
        /bin/chmod -h 0700 "$home" || fail "cannot restrict $home"
        check_home_paths
        require_no_processes
        require_no_mounts
        # -x: never cross into a mounted filesystem.
        /bin/rm -rfx -- /Users/fleet-worker
      fi
      if [ -e "$home" ] || [ -L "$home" ]; then
        fail "$home still exists after removal"
      fi
      # Fill the new home while only root can enter it, then hand it over.
      /usr/bin/install -d -m 0700 -o root -g wheel "$home"
      /usr/bin/install -d -m 0700 -o "$uid" -g 20 "$home/.ipc" "$home/.tmp"
      /usr/sbin/chown -h "$uid:20" "$home"
      require_no_processes
      # A process that was alive after the first removal could have re-created
      # either one. Now that none is left, remove and verify both again, then
      # check the processes again.
      remove_crontab
      remove_launchd_domain
      require_no_processes 20

      /bin/rm -f -- "$marker"
      reset_done=1
      echo "fleet-worker reset: $home recreated, processes and crontab removed."
      echo "Now confirm the exact generation that canary_dispatch reported for"
      echo "worker 'tlamini' with worker_recycled, on the hub host."
    '';
  };
in {
  options.fleet.tlamini.enable = lib.mkEnableOption "Fleet canary worker on tlamini";

  config = lib.mkIf enableFleetWorker {
    users = {
      knownUsers = ["fleet-worker"];

      # Hidden non-admin account for supervised Fleet canary turns. No ~/.pi
      # and no credentials; the key can only run the forced command.
      users.fleet-worker = {
        uid = fleetWorkerUid;
        gid = 20; # staff
        home = "/Users/fleet-worker";
        createHome = true;
        isHidden = true;
        shell = "/bin/sh";
        description = "Fleet canary worker";
        # An invalid key yields no entry; the assertion below reports it.
        openssh.authorizedKeys.keys =
          lib.optional (fleetWorkerKeyData != null)
          ''restrict,command="${fleetWorkerShim}" ssh-ed25519 ${fleetWorkerKeyData}'';
      };
    };

    environment = {
      systemPackages = [fleetWorkerReset];

      etc = {
        # sshd accumulates repeated AllowUsers lines, so this adds to the list
        # in 050-tlamini.conf. It is outside any Match block because it sorts
        # before the other drop-ins.
        "ssh/sshd_config.d/051-fleet-worker.conf".text = ''
          AllowUsers fleet-worker
        '';

        # Match blocks must stay in a late file: one in an early file could
        # capture the settings of the later 100- and 101- files, including
        # AuthorizedKeysCommand, and lock out the admin.
        "ssh/sshd_config.d/900-fleet-worker.conf".text = ''
          Match User fleet-worker
            ForceCommand ${fleetWorkerShim}
            PermitTTY no
            PermitUserRC no
            DisableForwarding yes
            MaxSessions 1
          Match all
        '';
      };
    };

    system.activationScripts = {
      # nix-darwin runs this before it changes users, sshd or /etc, so a bad
      # account aborts the activation with SSH untouched. `dscl -list` succeeds
      # even before the account exists.
      preActivation.text = ''
        fleet_accounts=$(/usr/bin/dscl . -list /Users UniqueID </dev/null) || {
          echo "error: cannot list accounts" >&2
          exit 1
        }
        fleet_others=$(printf '%s\n' "$fleet_accounts" | /usr/bin/awk '$1 != "fleet-worker" && $NF == ${uidString} { print $1 }')
        if [ -n "$fleet_others" ]; then
          echo "error: another account already has uid ${uidString}; see tlamini.fleetWorkerUid" >&2
          exit 1
        fi
        fleet_uid=$(printf '%s\n' "$fleet_accounts" | /usr/bin/awk '$1 == "fleet-worker" { print $NF }')
        if [ -n "$fleet_uid" ]; then
          if [ "$fleet_uid" != ${uidString} ]; then
            echo "error: user 'fleet-worker' does not have uid ${uidString}" >&2
            exit 1
          fi
          fleet_groups=$(/usr/bin/id -Gn fleet-worker) || fleet_groups=
          if [ -z "$fleet_groups" ]; then
            echo "error: cannot determine the groups of 'fleet-worker'" >&2
            exit 1
          fi
          case " $fleet_groups " in
            *" admin "*)
              echo "error: user 'fleet-worker' must not be in the admin group" >&2
              exit 1
              ;;
          esac
        fi
        if [ -L /Users/fleet-worker ]; then
          echo "error: /Users/fleet-worker must not be a symlink" >&2
          exit 1
        fi
      '';

      # After the agent hardening in tlamini.nix, so a failure here skips none
      # of it.
      postActivation.text = lib.mkAfter ''

        # Fleet canary worker. Check the account and its home before granting anything.
        if /usr/sbin/dseditgroup -o checkmember -m fleet-worker admin >/dev/null 2>&1; then
          echo "error: user 'fleet-worker' must not be in the admin group" >&2
          exit 1
        fi
        groups=$(/usr/bin/id -Gn fleet-worker) || groups=
        if [ -z "$groups" ]; then
          echo "error: cannot determine the groups of 'fleet-worker'" >&2
          exit 1
        fi
        case " $groups " in
          *" admin "*)
            echo "error: user 'fleet-worker' must not be in the admin group" >&2
            exit 1
            ;;
        esac

        if [ -L /Users/fleet-worker ]; then
          echo "error: /Users/fleet-worker must not be a symlink" >&2
          exit 1
        fi

        if /usr/sbin/dseditgroup -o read com.apple.access_ssh >/dev/null 2>&1 \
          && ! /usr/sbin/dseditgroup -o checkmember -m fleet-worker com.apple.access_ssh >/dev/null 2>&1; then
          /usr/sbin/dseditgroup -o edit -a fleet-worker -t user com.apple.access_ssh
        fi

        /usr/bin/dscl . -passwd /Users/fleet-worker "$(/usr/bin/openssl rand -base64 33)" </dev/null

        # The account can rewrite its own home, so never create or chmod inside
        # it as root. Running as fleet-worker makes a swapped-in symlink useless.
        if [ ! -d /Users/fleet-worker ]; then
          echo "warning: /Users/fleet-worker is not a directory; run fleet-worker-reset" >&2
        else
          # /Users is root-owned, so the account cannot replace its home entry.
          /bin/chmod 0700 /Users/fleet-worker
          if [ -e ${resetMarker} ] || [ -L ${resetMarker} ]; then
            echo "warning: a reset is running or has failed; run fleet-worker-reset" >&2
          else
            for dir in /Users/fleet-worker/.ipc /Users/fleet-worker/.tmp; do
              if [ -L "$dir" ] || { [ -e "$dir" ] && [ ! -d "$dir" ]; }; then
                echo "warning: $dir is not a plain directory; run fleet-worker-reset" >&2
              elif ! /usr/bin/sudo -n -u fleet-worker -- /usr/bin/install -d -m 0700 "$dir" </dev/null; then
                echo "warning: could not prepare $dir; run fleet-worker-reset" >&2
              fi
            done
          fi
        fi
      '';
    };

    assertions = [
      {
        assertion = fleetWorkerKeyData != null;
        message = "tlamini.fleetWorkerAuthorizedKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion =
          fleetWorkerKeyData
          == null
          || !(builtins.elem fleetWorkerKeyData (map ed25519KeyData [settings.authorizedKey settings.adminAuthorizedKey]));
        message = "tlamini: the fleet-worker key must differ from the agent and admin keys.";
      }
      {
        assertion = builtins.isInt fleetWorkerUid && fleetWorkerUid >= 501 && fleetWorkerUid != config.users.users.agent.uid;
        message = "tlamini.fleetWorkerUid must be an integer >= 501 that differs from agentUid.";
      }
      {
        assertion = piCompat.llmProxy;
        message = "tlamini: enableFleetWorker needs a pi-config input with llmProxy support.";
      }
    ];
  };
}
