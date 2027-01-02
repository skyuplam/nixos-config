# Fleet goal orchestrator daemon (pi-config `fleet-orchestrator serve`): an
# unprivileged system user that holds only its own SQLite goal database. Its
# control socket serves exactly `allowedClientUids` (SO_PEERCRED); membership of
# the `fleet-orchestrator` group only lets a user reach the socket.
#
# The `fleet-hub` supplementary group only lets it reach the hub's control
# socket. The hub authorizes it by UID (`services.fleetHub.orchestratorUsers`)
# for `ORCHESTRATOR_ALLOWED_RPCS` alone.
#
# Opt-in: nothing is created or started unless `services.fleetOrchestrator.enable`.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (import ../../lib/fleet-common.nix {inherit lib;}) absPathType;
  cfg = config.services.fleetOrchestrator;
  stateDir = "/var/lib/fleet-orchestrator";
  runtimeDir = "/run/fleet-orchestrator";
in {
  options.services.fleetOrchestrator = {
    enable = lib.mkEnableOption "Fleet goal orchestrator daemon (fleet-orchestrator)";

    package = mkOption {
      type = types.nullOr types.package;
      default = null;
      description = "pi-config `fleet-orchestrator` package (`bin/fleet-orchestrator`).";
    };

    allowedClientUids = mkOption {
      type = types.listOf types.ints.positive;
      default = [];
      description = "Exact UIDs permitted to connect over SO_PEERCRED (`--allowed-uids`). Deny-by-default; must be non-empty when enabled.";
    };

    socketPath = mkOption {
      type = absPathType;
      default = "${runtimeDir}/control.sock";
      description = "Control Unix socket path inside `/run/fleet-orchestrator/`.";
    };

    dbPath = mkOption {
      type = absPathType;
      default = "${stateDir}/orchestrator.sqlite";
      description = "SQLite database path inside `/var/lib/fleet-orchestrator/`.";
    };

    socketMode = mkOption {
      type = types.strMatching "0?[0-7][0-7]0";
      default = "0660";
      description = "Octal permission mode for the control socket; no access for others.";
    };

    hubSocketPath = mkOption {
      type = absPathType;
      default = "/run/fleet-hub/control.sock";
      description = "Fleet hub control Unix socket path inside `/run/fleet-hub/`.";
    };

    pollIntervalMs = mkOption {
      type = types.ints.between 100 60000;
      default = 1000;
      description = "Reconciliation poll interval in milliseconds for `fleet-orchestrator serve --hub-socket`.";
    };

    memoryMax = mkOption {
      type = types.str;
      default = "512M";
      description = "cgroup `MemoryMax=` cap for `fleet-orchestrator.service`.";
    };

    cpuQuota = mkOption {
      type = types.str;
      default = "100%";
      description = "cgroup `CPUQuota=` cap for `fleet-orchestrator.service`.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.package != null;
        message = "services.fleetOrchestrator: package must be set.";
      }
      {
        assertion = cfg.allowedClientUids != [];
        message = "services.fleetOrchestrator: allowedClientUids must not be empty.";
      }
      {
        assertion = lib.hasPrefix "${stateDir}/" cfg.dbPath;
        message = "services.fleetOrchestrator: dbPath must be inside ${stateDir}/.";
      }
      {
        assertion = lib.hasPrefix "${runtimeDir}/" cfg.socketPath;
        message = "services.fleetOrchestrator: socketPath must be inside ${runtimeDir}/.";
      }
      {
        assertion = lib.hasPrefix "/run/fleet-hub/" cfg.hubSocketPath;
        message = "services.fleetOrchestrator: hubSocketPath must be inside /run/fleet-hub/.";
      }
    ];

    users.users.fleet-orchestrator = {
      isSystemUser = true;
      group = "fleet-orchestrator";
    };
    users.groups.fleet-orchestrator = {};

    systemd.services.fleet-orchestrator = {
      description = "Fleet goal orchestrator";
      wantedBy = ["multi-user.target"];
      after = ["fleet-hub.service"];
      wants = ["fleet-hub.service"];

      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          "${cfg.package}/bin/fleet-orchestrator"
          "serve"
          "--db"
          cfg.dbPath
          "--control-socket"
          cfg.socketPath
          "--allowed-uids"
          (lib.concatMapStringsSep "," toString cfg.allowedClientUids)
          "--socket-mode"
          cfg.socketMode
          "--hub-socket"
          cfg.hubSocketPath
          "--poll-ms"
          (toString cfg.pollIntervalMs)
        ];
        User = "fleet-orchestrator";
        Group = "fleet-orchestrator";
        SupplementaryGroups = ["fleet-hub"];
        StateDirectory = "fleet-orchestrator";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "fleet-orchestrator";
        RuntimeDirectoryMode = "0750";

        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        RestrictSUIDSGID = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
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
        RestrictAddressFamilies = ["AF_UNIX"];
        RestrictNamespaces = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [
          "@system-service"
          "~@privileged"
          "~@resources"
          "~@mount"
          "~@raw-io"
          "~@reboot"
          "~@swap"
          "~@clock"
          "~@module"
          "~@debug"
          "~@cpu-emulation"
          "~@obsolete"
        ];
        SystemCallErrorNumber = "EPERM";
        RemoveIPC = true;
        UMask = "0077";

        MemoryMax = cfg.memoryMax;
        MemorySwapMax = "0";
        CPUQuota = cfg.cpuQuota;
        TasksMax = 32;
        LimitNOFILE = 512;
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };
  };
}
