# Lifecycle and relay proxy for the Fleet Darwin worker, a Tart VM on `tlamini`.
#
# `sandboxvm-fleet-darwin.service` holds a pinned SSH control session to the
# `vmctlUser` account: the session starts the VM, which reports a fresh guest
# host key. `/run/fleet-darwin-vm/vsock.sock` then relays each connection to the
# guest's sshd through the `relayUser` account. `known_hosts` is published, and
# the unit becomes ready, only after that host key verifies through the relay.
# If the control session or the listener exits, the unit fails; stopping it
# drops the session and removes both files.
#
# The VM control and relay keys reach only this unit (`LoadCredential=`), never
# the hub. Members of `fleet-hub-darwin` can use the socket.
#
# Opt-in: nothing is created unless `services.fleetDarwinProxy.enable`.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (import ../../lib/fleet-common.nix {inherit lib;}) absPathType credentialPathType;
  cfg = config.services.fleetDarwinProxy;

  knownHostsPath = "${cfg.runtimeDir}/known_hosts";
  vsockSocketPath = "${cfg.runtimeDir}/vsock.sock";
  hubGroup = "fleet-hub-darwin";
  # The name of the guest behind the socket, in `knownHostsPath`.
  guestAlias = "fleet-darwin";

  hostAliasValid = builtins.match "[A-Za-z0-9][A-Za-z0-9._-]{0,127}" cfg.hostAlias != null;
  userValid = user: builtins.match "[a-z_][a-z0-9_.-]{0,31}" user != null && user != "root";
  ed25519KeyData = import ../../lib/ed25519.nix;
  hostKey = ed25519KeyData cfg.hostPublicKey;
  workerKey =
    if cfg.workerPublicKey == null
    then null
    else ed25519KeyData cfg.workerPublicKey;

  # Only validated values reach the file; the assertions report the others.
  tlaminiKnownHosts = pkgs.writeText "fleet-darwin-tlamini-known-hosts" ''
    ${lib.optionalString (hostAliasValid && hostKey != null) "${cfg.hostAlias} ssh-ed25519 ${hostKey}"}
  '';

  ssh = "${pkgs.openssh}/bin/ssh";
  socat = "${pkgs.socat}/bin/socat";
  sshKeygen = "${pkgs.openssh}/bin/ssh-keygen";
  coreutils = "${pkgs.coreutils}/bin";
  rm = "${coreutils}/rm";

  # A session on `tlamini` with one of the two credentials and no remote command:
  # the account's forced command decides what it does.
  tlaminiSsh = credential: user:
    lib.concatStringsSep " " [
      "${ssh} -F /dev/null -T"
      "-o BatchMode=yes"
      "-o StrictHostKeyChecking=yes"
      "-o UserKnownHostsFile=${tlaminiKnownHosts}"
      "-o GlobalKnownHostsFile=/dev/null"
      "-o HostKeyAlgorithms=ssh-ed25519"
      "-o UpdateHostKeys=no"
      "-o ForwardAgent=no"
      "-o IdentityAgent=none"
      "-o ClearAllForwardings=yes"
      "-o PermitLocalCommand=no"
      "-o IdentitiesOnly=yes"
      ''-i "$CREDENTIALS_DIRECTORY/${credential}"''
      "-o ServerAliveInterval=15"
      "-o ServerAliveCountMax=3"
      "-o ConnectTimeout=10"
      "-l ${lib.escapeShellArg user} -- ${lib.escapeShellArg cfg.hostAlias}"
    ];

  # The hub's `sshBin`: its usual argv, carried over the relay socket. ssh runs
  # ProxyCommand with $SHELL, which is `nologin` for a service account.
  sshWrapper = pkgs.writeShellScript "fleet-darwin-ssh" ''
    export SHELL=${pkgs.runtimeShell}
    exec ${ssh} -F /dev/null -o "ProxyCommand=${socat} -b 65536 STDIO UNIX-CONNECT:${vsockSocketPath}" "$@"
  '';

  # One per accepted connection; socat carries the bytes between the two.
  relayScript = pkgs.writeShellScript "fleet-darwin-relay" ''
    exec ${tlaminiSsh "relay-key" cfg.relayUser}
  '';

  # The main process once the unit is ready. fd 7 is the control session's
  # stdin, and fd 8 gets a line when a child of the start script exits. bash
  # cannot `wait` for children it did not fork itself (this script is exec'd),
  # so the control watcher's line on fd 8 stands for waiting on `control_pid`.
  monitorScript = pkgs.writeShellScript "fleet-darwin-monitor" ''
    set -u
    control_pid=$1
    relay_pid=$2
    control_done=

    stop() {
      trap "" TERM INT
      kill -TERM "$relay_pid" 2>/dev/null || true
      ${rm} -f -- ${knownHostsPath} ${vsockSocketPath}
      # End of input makes the host tear the VM down and drop its lock before
      # the session ends. Timeout budget: the host's teardown takes at most
      # 15 s, within this 17 s and the unit's TimeoutStopSec of 20 s.
      exec 7>&-
      local event remaining deadline=$((SECONDS + 17))
      while [[ -z $control_done ]]; do
        remaining=$((deadline - SECONDS))
        if ((remaining <= 0)) || ! IFS= read -r -t "$remaining" event <&8; then
          echo "fleet-darwin-proxy: the control session did not end in time" >&2
          kill -TERM "$control_pid" 2>/dev/null || true
          break
        fi
        [[ $event != "control session" ]] || control_done=1
      done
    }
    trap 'stop; exit 0' TERM INT
    exited="a child"
    read -r exited <&8 || true
    [[ $exited != "control session" ]] || control_done=1
    stop
    echo "fleet-darwin-proxy: $exited exited unexpectedly" >&2
    exit 1
  '';

  # A stopped (inactive) proxy stays stopped; only a failed one is restarted.
  recoveryScript = pkgs.writeShellScript "fleet-darwin-recovery" ''
    set -eu
    systemctl=${pkgs.systemd}/bin/systemctl
    "$systemctl" is-failed --quiet sandboxvm-fleet-darwin.service || exit 0
    "$systemctl" start sandboxvm-fleet-darwin.service
    if "$systemctl" is-failed --quiet fleet-recycler-darwin.service; then
      "$systemctl" start fleet-recycler-darwin.service
    fi
  '';

  proxyScript = pkgs.writeShellScript "fleet-darwin-proxy-run" ''
    set -euo pipefail
    export LC_ALL=C
    # ssh runs ProxyCommand with $SHELL, which is `nologin` for this account.
    export SHELL=${pkgs.runtimeShell}
    umask 0077

    fail() {
      echo "fleet-darwin-proxy: $1" >&2
      exit 1
    }

    [[ ''${INVOCATION_ID-} =~ ^[0-9a-f]{32}$ ]] || fail "INVOCATION_ID is not 32 hex digits"
    for credential in vmctl-key relay-key; do
      [[ -f ''${CREDENTIALS_DIRECTORY:?}/$credential ]] || fail "missing credential $credential"
    done

    # Prints the public key blob of one ssh-ed25519 credential.
    public_key_of() {
      local public type blob
      public=$(${sshKeygen} -y -P "" -f "$CREDENTIALS_DIRECTORY/$1" </dev/null) || fail "cannot read the private key $1"
      read -r type blob _ <<<"$public"
      [[ $type == ssh-ed25519 && -n $blob ]] || fail "$1 is not an ssh-ed25519 key"
      printf '%s\n' "$blob"
    }
    # Compared by content: two different files may hold one key.
    vmctl_public=$(public_key_of vmctl-key)
    relay_public=$(public_key_of relay-key)
    [[ $vmctl_public != "$relay_public" ]] || fail "vmctl-key and relay-key are the same key"
    for public in "$vmctl_public" "$relay_public"; do
      [[ $public != ${lib.escapeShellArg (toString workerKey)} ]] || fail "a VM control or relay key is the guest worker key"
    done

    ${rm} -f -- ${knownHostsPath} ${knownHostsPath}.tmp.* ${vsockSocketPath}
    scratch=$(${coreutils}/mktemp -d ${cfg.runtimeDir}/scratch.XXXXXXXX)
    ${coreutils}/mkfifo -- "$scratch/request" "$scratch/response" "$scratch/events"
    # Opened read-write, so it never blocks.
    exec 8<>"$scratch/events"

    # Each long-running child has a watcher, which forwards TERM to it and
    # reports its exit on fd 8.
    (
      trap 'kill -TERM "''${control_child-}" 2>/dev/null || true' TERM
      ${tlaminiSsh "vmctl-key" cfg.vmctlUser} <"$scratch/request" >"$scratch/response" 8>&- &
      control_child=$!
      wait "$control_child" || true
      echo "control session" >&8
    ) &
    control_pid=$!
    exec 7>"$scratch/request"
    exec 6<"$scratch/response"

    printf 'start %s\n' "$INVOCATION_ID" >&7

    # One line, read byte by byte: bounded, newline-terminated, without NUL.
    # Timeout budget: the host's 40 s lock wait and 150 s boot fit inside
    # readyTimeoutSec. A recycle is at most 20 s stop, readyTimeoutSec + 30 s
    # start and 20 s stop after a failed start: 290 s, under the 320 s helper.
    line=
    deadline=$((SECONDS + ${toString cfg.readyTimeoutSec}))
    while :; do
      remaining=$((deadline - SECONDS))
      ((remaining > 0)) || fail "timed out waiting for READY"
      IFS= read -r -d "" -n 1 -t "$remaining" char <&6 || fail "control session ended or timed out before READY"
      [[ $char == $'\n' ]] && break
      [[ -n $char ]] || fail "NUL byte in the control response"
      line+=$char
      ((''${#line} <= 256)) || fail "control response too long"
    done
    ready_re="^READY $INVOCATION_ID (ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42})\$"
    [[ $line =~ $ready_re ]] || fail "unexpected control response"
    guest_key=''${BASH_REMATCH[1]}

    (
      trap 'kill -TERM "''${relay_child-}" 2>/dev/null || true' TERM
      # socat itself carries the data (no `nofork`), so that -T frees the slot of
      # a stalled relay after 330 s without traffic. -t: half-close grace.
      ${socat} -b 65536 -T 330 -t 30 \
        UNIX-LISTEN:${vsockSocketPath},mode=0660,group=${hubGroup},unlink-early,fork,max-children=4 \
        EXEC:${relayScript} 6<&- 7>&- 8>&- &
      relay_child=$!
      wait "$relay_child" || true
      echo "relay listener" >&8
    ) 6<&- 7>&- &
    relay_pid=$!

    staged=$(${coreutils}/mktemp ${knownHostsPath}.tmp.XXXXXXXX)
    printf '${guestAlias} %s\n' "$guest_key" >"$staged"
    ${coreutils}/chmod 0440 "$staged"

    for ((i = 0; i < 50; i++)); do
      [[ -S ${vsockSocketPath} ]] && break
      ${coreutils}/sleep 0.1
    done
    [[ -S ${vsockSocketPath} ]] || fail "the relay socket did not appear"

    # No credential: authentication fails, after the host key has been checked.
    # ssh reports the known key before it checks the key exchange signature, so
    # only the later lines show that the server holds the private key.
    expected="debug1: Host '${guestAlias}' is known and matches the ED25519 host key."
    probe_verified() {
      local line stage=0
      while IFS= read -r line; do
        case $stage in
          0) [[ $line != "$expected" ]] || stage=1 ;;
          1) [[ $line != "debug1: SSH2_MSG_NEWKEYS received" ]] || stage=2 ;;
          2) [[ $line != "debug1: SSH2_MSG_SERVICE_ACCEPT received" ]] || stage=3 ;;
          3) [[ $line != "debug1: Authentications that can continue:"* ]] || stage=4 ;;
          *) [[ $line != *"Permission denied ("* ]] || return 0 ;;
        esac
      done <<<"$1"
      return 1
    }

    verified=
    reason=
    for _ in 1 2; do
      probe_rc=0
      probe_log=$(${coreutils}/timeout 12 ${ssh} -F /dev/null -T \
        -o BatchMode=yes \
        -o PreferredAuthentications=none \
        -o PubkeyAuthentication=no \
        -o PasswordAuthentication=no \
        -o KbdInteractiveAuthentication=no \
        -o GSSAPIAuthentication=no \
        -o IdentityAgent=none \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="$staged" \
        -o GlobalKnownHostsFile=/dev/null \
        -o HostKeyAlias=${guestAlias} \
        -o HostKeyAlgorithms=ssh-ed25519 \
        -o UpdateHostKeys=no \
        -o ForwardAgent=no \
        -o ClearAllForwardings=yes \
        -o PermitLocalCommand=no \
        -o ProxyCommand="${socat} STDIO UNIX-CONNECT:${vsockSocketPath}" \
        -o ConnectTimeout=10 \
        -o LogLevel=DEBUG1 \
        -l ${lib.escapeShellArg cfg.guestUser} -- ${guestAlias} </dev/null 2>&1) || probe_rc=$?
      probe_log=''${probe_log//$'\r'/}
      # Text a server sends before authentication could forge the lines below.
      case $probe_log in
        *"Host key verification failed"* | *"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
          reason="the guest host key does not match"
          break
          ;;
        *"incorrect signature"* | *"bad signature"*)
          reason="the key exchange signature is wrong"
          break
          ;;
        *"debug1: Remote: "* | *"Received disconnect"*)
          reason="the server sent a message before authentication"
          break
          ;;
      esac
      if ((probe_rc == 255)) && probe_verified "$probe_log"; then
        verified=1
        break
      fi
      if [[ $probe_log == *"$expected"* ]]; then
        reason="the key exchange did not complete"
      else
        reason="the connection failed or timed out"
      fi
      ${coreutils}/sleep 1
    done
    if [[ -z $verified ]]; then
      snippet=$(printf '%s' "$probe_log" | ${coreutils}/tail -n 3 | ${coreutils}/tr '\n' ' ' \
        | ${coreutils}/tr -cd '[:print:]' | ${coreutils}/cut -c1-200)
      echo "fleet-darwin-proxy: probe ssh status $probe_rc: $snippet" >&2
      fail "the guest host key did not verify through the relay: $reason"
    fi

    ${coreutils}/mv -f -- "$staged" ${knownHostsPath}
    # systemd ignores READY from a child of an unprivileged main process, so this
    # process sends it and then becomes the monitor.
    exec ${pkgs.systemd}/bin/systemd-notify --ready --status="fleet-darwin ready ($INVOCATION_ID)" \
      --exec \; -- ${monitorScript} "$control_pid" "$relay_pid"
  '';

  cleanupScript = pkgs.writeShellScript "fleet-darwin-proxy-cleanup" ''
    exec ${rm} -f -- ${knownHostsPath} ${knownHostsPath}.tmp.* ${vsockSocketPath}
  '';
in {
  options.services.fleetDarwinProxy = {
    enable = lib.mkEnableOption "the lifecycle and relay proxy for the Fleet Darwin VM on tlamini";

    runtimeDir = mkOption {
      type = types.addCheck absPathType (p: !(lib.hasPrefix "${builtins.storeDir}/" "${p}/"));
      default = "/run/fleet-darwin-vm";
      internal = true;
      description = "Directory of the published files. Only tests override it: the unit's `RuntimeDirectory=` is fixed.";
    };

    hostAlias = mkOption {
      type = types.str;
      default = "";
      description = "Host name of `tlamini`, matching `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`. Required when enabled.";
    };

    hostPublicKey = mkOption {
      type = types.str;
      default = "";
      description = "Pinned single-line `ssh-ed25519` host public key of `tlamini`. Required when enabled.";
    };

    vmctlUser = mkOption {
      type = types.str;
      default = "fleet-darwin-vmctl";
      description = "Account on `tlamini` that controls the VM's lifecycle.";
    };

    relayUser = mkOption {
      type = types.str;
      default = "fleet-darwin-relay";
      description = "Account on `tlamini` that relays to the guest's sshd. Must differ from `vmctlUser`.";
    };

    guestUser = mkOption {
      type = types.str;
      default = "fleet-worker";
      description = "Worker account inside the guest.";
    };

    workerPublicKey = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "`ssh-ed25519` public key of the guest worker; the VM control and relay keys must differ from it. Required when enabled.";
    };

    vmctlKeyFile = mkOption {
      type = types.nullOr credentialPathType;
      default = null;
      description = "Host file with the SSH private key for `vmctlUser`. Required when enabled.";
    };

    relayKeyFile = mkOption {
      type = types.nullOr credentialPathType;
      default = null;
      description = "Host file with the SSH private key for `relayUser`, a different file from `vmctlKeyFile`. Required when enabled.";
    };

    readyTimeoutSec = mkOption {
      type = types.int;
      default = 210;
      description = ''
        Seconds to wait for the VM to report ready, from 10 to 220: a restart
        must fit inside the 320 s recycler helper timeout.
      '';
    };

    knownHostsPath = mkOption {
      type = types.str;
      default = knownHostsPath;
      defaultText = lib.literalMD "`known_hosts` in `runtimeDir`";
      readOnly = true;
      description = "`known_hosts` of the running guest, under the host name `${guestAlias}`.";
    };

    vsockSocketPath = mkOption {
      type = types.str;
      default = vsockSocketPath;
      defaultText = lib.literalMD "`vsock.sock` in `runtimeDir`";
      readOnly = true;
      description = "Unix socket that relays to the guest's sshd.";
    };

    sshBin = mkOption {
      type = types.str;
      default = "${sshWrapper}";
      defaultText = lib.literalMD "a `fleet-darwin-ssh` script in the Nix store";
      readOnly = true;
      description = "`ssh` that connects through `vsockSocketPath`, for the hub's `sshBin`.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = hostAliasValid;
        message = "services.fleetDarwinProxy: hostAlias must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}.";
      }
      {
        assertion = hostKey != null;
        message = "services.fleetDarwinProxy: hostPublicKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = workerKey != null;
        message = "services.fleetDarwinProxy: workerPublicKey must be set to a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = userValid cfg.vmctlUser;
        message = "services.fleetDarwinProxy: vmctlUser must match [a-z_][a-z0-9_.-]{0,31} and not be root.";
      }
      {
        assertion = userValid cfg.relayUser;
        message = "services.fleetDarwinProxy: relayUser must match [a-z_][a-z0-9_.-]{0,31} and not be root.";
      }
      {
        assertion = userValid cfg.guestUser;
        message = "services.fleetDarwinProxy: guestUser must match [a-z_][a-z0-9_.-]{0,31} and not be root.";
      }
      {
        assertion = cfg.vmctlUser != cfg.relayUser;
        message = "services.fleetDarwinProxy: vmctlUser and relayUser must differ.";
      }
      {
        assertion = cfg.vmctlKeyFile != null;
        message = "services.fleetDarwinProxy: vmctlKeyFile must be set.";
      }
      {
        assertion = cfg.relayKeyFile != null;
        message = "services.fleetDarwinProxy: relayKeyFile must be set.";
      }
      {
        assertion = cfg.vmctlKeyFile != cfg.relayKeyFile;
        message = "services.fleetDarwinProxy: vmctlKeyFile and relayKeyFile must differ.";
      }
      {
        assertion = cfg.readyTimeoutSec >= 10 && cfg.readyTimeoutSec <= 220;
        message = "services.fleetDarwinProxy: readyTimeoutSec must be from 10 to 220.";
      }
    ];

    users.groups.${hubGroup} = {};
    users.users.fleet-darwin-vm = {
      isSystemUser = true;
      group = hubGroup;
      home = "/var/empty";
      shell = "${pkgs.shadow}/bin/nologin";
      description = "Fleet Darwin VM remote lifecycle proxy";
    };

    systemd.services.sandboxvm-fleet-darwin = {
      description = "Fleet Darwin VM remote lifecycle proxy (tlamini Tart VM)";
      restartIfChanged = false;
      after = ["network-online.target" "sops-install-secrets.service"];
      wants = ["network-online.target"];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "notify";
        NotifyAccess = "main";
        Restart = "no";
        User = "fleet-darwin-vm";
        Group = hubGroup;
        RuntimeDirectory = "fleet-darwin-vm";
        RuntimeDirectoryMode = "0750";
        # See the timeout budget at the READY wait in proxyScript.
        TimeoutStartSec = "${toString (cfg.readyTimeoutSec + 30)}s";
        TimeoutStopSec = "20s";
        # Only the monitor gets SIGTERM, so that the control session lives
        # until the host has torn the VM down. The rest is killed afterwards.
        KillMode = "mixed";
        LoadCredential = [
          "vmctl-key:${toString cfg.vmctlKeyFile}"
          "relay-key:${toString cfg.relayKeyFile}"
        ];
        ExecStart = "${proxyScript}";
        ExecStopPost = "${cleanupScript}";

        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateIPC = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        SystemCallFilter = ["@system-service"];
        SystemCallErrorNumber = "EPERM";
        RemoveIPC = true;
        MemorySwapMax = "0";
        MemoryMax = "256M";
        TasksMax = 64;
        UMask = "0027";
      };
    };

    systemd.services.sandboxvm-fleet-darwin-recovery = {
      description = "Restart a failed Fleet Darwin VM proxy";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${recoveryScript}";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        RestrictAddressFamilies = ["AF_UNIX"];
      };
    };

    systemd.timers.sandboxvm-fleet-darwin-recovery = {
      wantedBy = ["timers.target"];
      timerConfig = {
        # OnUnitInactiveSec= alone never fires for a unit that has not run.
        OnActiveSec = "5min";
        OnUnitInactiveSec = "5min";
        RandomizedDelaySec = "30s";
      };
    };
  };
}
