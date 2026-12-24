# Automatic recycling of one Fleet worker VM (pi-config ADR 0009).
#
# `fleet-recycler` has its own user. When the hub reports that a task finished,
# it restarts the worker's microVM and confirms the recycle to the hub. It has
# no SSH keys, model credentials or writable state, and no root of its own.
# Connecting to a private socket triggers one fixed root command, a
# `systemctl try-restart` of that one unit. `polkit` grants it nothing.
#
# Opt-in: nothing is created or changed unless `services.fleetRecycler.enable`.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.services.fleetRecycler;
  hubCfg = config.services.fleetHub;

  # `toString`: an unset value must reach the assertions, not abort evaluation.
  unit = "microvm@${toString cfg.vmName}.service";
  restartSocket = "/run/fleet-vm-restart.sock";

  # pi-config's safe identifier grammar. It excludes the `,` and `=` that
  # separate entries in FLEET_RECYCLER_WORKERS.
  workerIdType =
    types.addCheck (types.strMatching "[A-Za-z0-9][A-Za-z0-9._:-]{0,127}")
    (id: !(lib.hasInfix ".." id));

  # Resolve fleet-hub's numeric UID at start: nothing is sent to a socket peer
  # with another UID. Fails closed on anything non-numeric.
  recyclerLauncher = pkgs.writeShellScript "fleet-recycler-launch" ''
    set -eu
    uid="$(${pkgs.coreutils}/bin/id -u -- fleet-hub)"
    case "$uid" in
      "" | *[!0-9]*)
        echo "fleet-recycler: cannot resolve fleet-hub UID" >&2
        exit 1
        ;;
    esac
    export FLEET_HUB_UID="$uid"
    exec ${cfg.package}/bin/fleet-recycler
  '';
in {
  imports = [./fleet-hub.nix];

  options.services.fleetRecycler = {
    enable = lib.mkEnableOption "automatic recycling of one Fleet worker VM";

    package = mkOption {
      type = types.package;
      default = hubCfg.package;
      defaultText = lib.literalExpression "config.services.fleetHub.package";
      description = "pi-config `fleet-runtime` package (`bin/fleet-recycler`).";
    };

    workerId = mkOption {
      type = types.nullOr workerIdType;
      default = null;
      example = "fleet-linux";
      description = "Hub ID of the one worker to recycle. Required.";
    };

    vmName = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,63}");
      default = null;
      description = "Name of that worker's microVM. The unit is `microvm@<vmName>.service`. Required.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = hubCfg.enable;
        message = "services.fleetRecycler: services.fleetHub.enable must be true.";
      }
      {
        assertion = cfg.workerId != null;
        message = "services.fleetRecycler: workerId must be set.";
      }
      {
        assertion = cfg.vmName != null;
        message = "services.fleetRecycler: vmName must be set.";
      }
    ];

    # The hub's side: it accepts this service's UID for this one worker.
    services.fleetHub.recycler = {
      workerId = toString cfg.workerId;
      inherit unit;
    };

    users.groups.fleet-recycler = {};
    users.users.fleet-recycler = {
      isSystemUser = true;
      group = "fleet-recycler";
      description = "Fleet worker VM recycler";
      home = "/var/empty";
      shell = "${pkgs.shadow}/bin/nologin";
    };

    security.polkit.enable = true;
    # This user gets nothing from polkit, which cannot see a D-Bus job mode: a
    # restart grant would also let it flush unrelated queued jobs. The first
    # rule that answers wins, and `mkBefore` puts this one ahead of the other
    # `extraConfig` rules, so none of them can grant it anything.
    security.polkit.extraConfig = lib.mkBefore ''
      polkit.addRule(function(action, subject) {
        if (subject.user === "fleet-recycler") {
          return polkit.Result.NO;
        }
        return undefined;
      });
    '';

    # Connecting is the whole request. `SocketGroup` limits who may connect.
    # The recycler needs one connection at a time. A short Backlog drops a flood
    # instead of queueing it: measured on a fast host, 1000 queued connections
    # kept restarting the VM for 10 s after their client had gone.
    # PollLimit* and TriggerLimit* keep systemd's defaults.
    # On a stopped VM the command returns at once, so a flood could reach
    # TriggerLimit and fail the socket until `systemctl reset-failed` and start.
    # Only root and the recycler can do that, and it only stops recycling.
    systemd.sockets.fleet-vm-restart = {
      description = "Restart requests for the Fleet worker VM";
      wantedBy = ["sockets.target"];
      listenStreams = [restartSocket];
      socketConfig = {
        Accept = true;
        SocketUser = "root";
        SocketGroup = "fleet-recycler";
        SocketMode = "0660";
        MaxConnections = 1;
        Backlog = 4;
        RemoveOnStop = true;
      };
    };

    # Runs as root: one fixed command, no shell, no specifiers, nothing read
    # from the caller. `--job-mode=fail` fails instead of replacing a
    # conflicting queued job. `ok` does not prove a restart (a stopped unit
    # gets it too): the recycler and the hub verify. No ordering against the
    # microvm unit, which could deadlock.
    systemd.services."fleet-vm-restart@" = {
      description = "Restart the Fleet worker VM";
      restartIfChanged = false;
      unitConfig.CollectMode = "inactive-or-failed";
      serviceConfig =
        hubCfg.hardening
        // {
          Type = "oneshot";
          ExecStart = [
            "${config.systemd.package}/bin/systemctl --quiet --no-ask-password --no-pager --job-mode=fail try-restart -- ${unit}"
            "${pkgs.coreutils}/bin/echo ok"
          ];
          # Below the client's 330 s. The VM's stop and start limits are 150 s
          # each.
          TimeoutStartSec = 320;
          # Still ends before the client's limit if systemctl ignores SIGTERM.
          TimeoutStopSec = 5;
          StandardInput = "null";
          StandardOutput = "socket";
          StandardError = "journal";
          # Accept=yes would pass on the address a caller bound its socket to.
          UnsetEnvironment = "REMOTE_ADDR";
          PrivateNetwork = true;
          RestrictAddressFamilies = ["AF_UNIX"];
          MemoryDenyWriteExecute = true;
          MemoryMax = "64M";
          TasksMax = 8;
          UMask = "0077";
        };
    };

    systemd.services.fleet-recycler = {
      description = "Fleet worker VM recycler";
      wantedBy = ["multi-user.target"];
      # Order only. It must survive hub restarts and never start or stop the hub.
      after = ["fleet-hub.service" "fleet-vm-restart.socket"];
      wants = ["fleet-vm-restart.socket"];

      # A broken setup ends as failed instead of looping. After fixing it, run
      # `systemctl reset-failed fleet-recycler`, then restart it.
      startLimitIntervalSec = 300;
      startLimitBurst = 5;

      environment = {
        FLEET_HUB_SOCKET = hubCfg.socketPath;
        FLEET_RECYCLER_WORKER = toString cfg.workerId;
        FLEET_RECYCLER_UNIT = unit;
        FLEET_SYSTEMCTL_BIN = "${config.systemd.package}/bin/systemctl";
        FLEET_RECYCLER_RESTART_SOCKET = restartSocket;
      };

      serviceConfig =
        hubCfg.hardening
        // {
          ExecStart = recyclerLauncher;
          User = "fleet-recycler";
          Group = "fleet-recycler";
          # Only to reach the hub's socket.
          SupplementaryGroups = ["fleet-hub"];
          # The bus, the hub and the restart socket are filesystem sockets, so
          # it needs no network.
          PrivateNetwork = true;
          RestrictAddressFamilies = ["AF_UNIX"];
          # That does not cut off host brokers behind filesystem sockets, so
          # hide those of resolved, nscd and the Nix daemon. This is partial:
          # resolved is still reachable over the system bus, and a restarted
          # nscd recreates /run/nscd, visible until this service restarts.
          InaccessiblePaths = [
            "-/run/systemd/resolve"
            "-/run/nscd"
            "-/nix/var/nix/daemon-socket"
          ];
          Restart = "on-failure";
          RestartSec = "5s";
          # 70: it gave up. Fix the cause, then `systemctl restart fleet-recycler`.
          RestartPreventExitStatus = 70;
          MemoryMax = "512M";
          # Bun starts threads per CPU.
          TasksMax = 256;
          LimitNOFILE = 512;
        };
    };
  };
}
