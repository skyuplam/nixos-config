# Automatic recycling of Fleet worker VMs (pi-config ADR 0009): a Linux
# microVM, a Windows VM and a macOS VM, each optional and with its own recycler
# service. `instances` adds further Linux microVM workers.
#
# The Linux recycler runs as `fleet-recycler`, the others as
# `fleet-recycler-windows` and `fleet-recycler-darwin`, and each instance as
# `fleet-recycler@<name>.service` with the user `fleet-recycler-<name>`.
# When the hub reports that a task finished, a recycler
# restarts its worker's VM and confirms the recycle to the hub. It has no SSH
# keys, model credentials or writable state, and no root of its own. Connecting to its private socket triggers one fixed root command, a
# `systemctl try-restart` of that one unit. `polkit` grants it nothing.
# With `notifyUser`, that user gets a desktop notification when one gives up.
#
# Opt-in: nothing is created or changed unless `services.fleetRecycler.enable`,
# `services.fleetRecycler.windows.enable`,
# `services.fleetRecycler.darwin.enable` or a non-empty
# `services.fleetRecycler.instances`.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.services.fleetRecycler;
  hubCfg = config.services.fleetHub;
  anyEnabled = cfg.enable || cfg.windows.enable || cfg.darwin.enable || cfg.instances != {};

  # `toString`: an unset value must reach the assertions, not abort evaluation.
  linuxUnit = "microvm@${toString cfg.vmName}.service";
  linuxSocket = "/run/fleet-vm-restart.sock";
  windowsSocket = "/run/fleet-vm-restart-windows.sock";
  darwinSocket = "/run/fleet-vm-restart-darwin.sock";
  instanceSocket = name: "/run/fleet-vm-restart-${name}.sock";
  instanceUser = name: "fleet-recycler-${name}";
  restartSockets = [linuxSocket windowsSocket darwinSocket] ++ map instanceSocket (lib.attrNames cfg.instances);
  recyclerUsers =
    ["fleet-recycler" "fleet-recycler-windows" "fleet-recycler-darwin"]
    ++ map instanceUser (lib.attrNames cfg.instances);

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

  # The sockets and services of one recycler, and its entry for the hub. Each has
  # its own user and socket group, invisible foreign /proc entries, a private IPC
  # namespace and no view of the others' restart sockets.
  mkRecyclerInstance = {
    serviceName,
    notifyServiceName,
    socketName,
    helperName,
    socketPath,
    userName,
    socketGroup,
    workerId,
    unit,
    label,
  }: let
    otherSocketPaths = lib.remove socketPath restartSockets;

    # Runs as `notifyUser`, whose UID need not be set in the configuration. Fixed
    # text only: nothing from the journal. Fails if no one serves the bus.
    notifyLauncher = pkgs.writeShellScript notifyServiceName ''
      set -eu
      uid="$(${pkgs.coreutils}/bin/id -u)"
      case "$uid" in
        "" | *[!0-9]*)
          echo "${notifyServiceName}: cannot resolve own UID" >&2
          exit 1
          ;;
      esac
      export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"
      exec ${pkgs.libnotify}/bin/notify-send --urgency=critical 'Fleet recycler failed' \
        ${lib.escapeShellArg "Worker ${workerId} is no longer recycled. Run: journalctl -u ${serviceName}"}
    '';
  in {
    hubEntry = {
      inherit workerId unit;
      recyclerUnit = "${serviceName}.service";
      user = userName;
    };

    # Connecting is the whole request. `SocketGroup` limits who may connect.
    # The recycler needs one connection at a time. A short Backlog drops a flood
    # instead of queueing it: measured on a fast host, 1000 queued connections
    # kept restarting the VM for 10 s after their client had gone.
    # PollLimit* and TriggerLimit* keep systemd's defaults.
    # On a stopped VM the command returns at once, so a flood could reach
    # TriggerLimit and fail the socket until `systemctl reset-failed` and start.
    # Only root and the recycler can do that, and it only stops recycling.
    sockets.${socketName} = import ../../lib/mkFleetSocket.nix {
      description = "Restart requests for the ${label}";
      listenStream = socketPath;
      inherit socketGroup;
      maxConnections = 1;
      backlog = 4;
      socketMode = "0660";
      removeOnStop = true;
    };

    services = {
      # Runs as root: one fixed command, no shell, no specifiers, nothing read
      # from the caller. `--job-mode=fail` fails instead of replacing a
      # conflicting queued job. `ok` does not prove a restart (a stopped unit
      # gets it too): the recycler and the hub verify. No ordering against the
      # VM unit, which could deadlock.
      ${helperName} = {
        description = "Restart the ${label}";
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
            # Below the client's 330 s. A microVM's stop and start limits are
            # 150 s each (300 s). A Windows VM restart is budgeted as 20 s stop,
            # 10 s key staging, 20 s helpers, 240 s start and 20 s stop after a
            # failed start (310 s; see readyTimeoutSec in
            # machines/sandboxvm/options.nix). A macOS VM restart is at most
            # 20 s stop, readyTimeoutSec + 30 s start and 20 s stop after a
            # failed start (290 s; see ./fleet-darwin-proxy.nix).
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

      ${serviceName} = {
        description = "${label} recycler";
        wantedBy = ["multi-user.target"];
        # Order only. It must survive hub restarts and never start or stop the
        # hub.
        after = ["fleet-hub.service" "${socketName}.socket"];
        wants = ["${socketName}.socket"];
        onFailure = lib.mkIf (cfg.notifyUser != null) ["${notifyServiceName}.service"];

        # A broken setup ends as failed instead of looping. After fixing it, run
        # `systemctl reset-failed` on this unit, then restart it.
        startLimitIntervalSec = 300;
        startLimitBurst = 5;

        environment = {
          FLEET_HUB_SOCKET = hubCfg.socketPath;
          FLEET_RECYCLER_WORKER = workerId;
          FLEET_RECYCLER_UNIT = unit;
          FLEET_SYSTEMCTL_BIN = "${config.systemd.package}/bin/systemctl";
          FLEET_RECYCLER_RESTART_SOCKET = socketPath;
        };

        serviceConfig =
          hubCfg.hardening
          // {
            ExecStart = recyclerLauncher;
            User = userName;
            Group = socketGroup;
            # Only to reach the hub's socket.
            SupplementaryGroups = ["fleet-hub"];
            # Distinct users + hidepid isolate recyclers without making Bun PID 1
            # of a private PID namespace (where Linux drops SIGTERM before Bun
            # installs its signal handler, causing 90 s stop-sigterm timeouts).
            ProtectProc = "invisible";
            ProcSubset = "pid";
            PrivateIPC = true;
            # The bus, the hub and the restart socket are filesystem sockets, so
            # it needs no network.
            PrivateNetwork = true;
            RestrictAddressFamilies = ["AF_UNIX"];
            # That does not cut off host brokers behind filesystem sockets, so
            # hide those of resolved, nscd and the Nix daemon. This is partial:
            # resolved is still reachable over the system bus, and a restarted
            # nscd recreates /run/nscd, visible until this service restarts.
            InaccessiblePaths =
              [
                "-/run/systemd/resolve"
                "-/run/nscd"
                "-/nix/var/nix/daemon-socket"
              ]
              ++ map (path: "-${path}") otherSocketPaths;
            Restart = "on-failure";
            RestartSec = "5s";
            # Automatic restarts skip `failed`, so they do not fire OnFailure=.
            # Exit 70 and the start limit still end in `failed`, which does
            # (systemd 262: service_enter_dead and service_test_startable).
            RestartMode = "direct";
            # 70: it gave up. Fix the cause, then `systemctl restart` this unit.
            RestartPreventExitStatus = 70;
            MemoryMax = "512M";
            # Bun starts threads per CPU.
            TasksMax = 256;
            LimitNOFILE = 512;
          };
      };

      # A failure here touches neither the recycler nor the hub. The sandbox does
      # not confine what the user's session bus lets this user do.
      ${notifyServiceName} = lib.mkIf (cfg.notifyUser != null) {
        description = "Notify that the ${label} recycler failed";
        serviceConfig =
          hubCfg.hardening
          // {
            Type = "oneshot";
            ExecStart = notifyLauncher;
            User = cfg.notifyUser;
            # On, it would delete this desktop user's shared memory, semaphores
            # and message queues when the unit stops.
            RemoveIPC = false;
            # `true` would also hide /run/user and with it the bus.
            ProtectHome = "read-only";
            InaccessiblePaths = [
              "/home"
              "/root"
              "-/run/systemd/resolve"
              "-/run/nscd"
              "-/nix/var/nix/daemon-socket"
            ];
            PrivateNetwork = true;
            RestrictAddressFamilies = ["AF_UNIX"];
            MemoryDenyWriteExecute = true;
            MemoryMax = "64M";
            TasksMax = 16;
            TimeoutStartSec = 30;
            UMask = "0077";
          };
      };
    };
  };

  instances =
    lib.optional cfg.enable (mkRecyclerInstance {
      serviceName = "fleet-recycler";
      notifyServiceName = "fleet-recycler-notify";
      socketName = "fleet-vm-restart";
      helperName = "fleet-vm-restart@";
      socketPath = linuxSocket;
      userName = "fleet-recycler";
      socketGroup = "fleet-recycler";
      workerId = toString cfg.workerId;
      unit = linuxUnit;
      label = "Fleet worker VM";
    })
    ++ lib.optional cfg.windows.enable (mkRecyclerInstance {
      serviceName = "fleet-recycler-windows";
      notifyServiceName = "fleet-recycler-windows-notify";
      socketName = "fleet-vm-restart-windows";
      helperName = "fleet-vm-restart-windows@";
      socketPath = windowsSocket;
      userName = "fleet-recycler-windows";
      socketGroup = "fleet-recycler-windows";
      workerId = toString cfg.windows.workerId;
      inherit (cfg.windows) unit;
      label = "Windows Fleet worker VM";
    })
    ++ lib.optional cfg.darwin.enable (mkRecyclerInstance {
      serviceName = "fleet-recycler-darwin";
      notifyServiceName = "fleet-recycler-darwin-notify";
      socketName = "fleet-vm-restart-darwin";
      helperName = "fleet-vm-restart-darwin@";
      socketPath = darwinSocket;
      userName = "fleet-recycler-darwin";
      socketGroup = "fleet-recycler-darwin";
      workerId = toString cfg.darwin.workerId;
      inherit (cfg.darwin) unit;
      label = "macOS Fleet worker VM";
    })
    ++ lib.mapAttrsToList (name: instance:
      mkRecyclerInstance {
        serviceName = "fleet-recycler@${name}";
        notifyServiceName = "fleet-recycler-${name}-notify";
        socketName = "fleet-vm-restart-${name}";
        helperName = "fleet-vm-restart-${name}@";
        socketPath = instanceSocket name;
        userName = instanceUser name;
        socketGroup = instanceUser name;
        inherit (instance) workerId;
        unit = "microvm@${instance.vmName}.service";
        label = "Fleet worker VM (${name})";
      })
    cfg.instances;
  workerIds = map (i: i.hubEntry.workerId) instances;
  units = map (i: i.hubEntry.unit) instances;
in {
  imports = [./fleet-hub.nix];

  options.services.fleetRecycler = {
    enable = lib.mkEnableOption "automatic recycling of the Linux microVM Fleet worker";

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
      description = "Hub ID of the Linux microVM worker to recycle. Required when enable is true.";
    };

    vmName = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,63}");
      default = null;
      description = "Name of the Linux worker's microVM. The unit is `microvm@<vmName>.service`. Required when enable is true.";
    };

    notifyUser = mkOption {
      type = types.nullOr (types.strMatching "[A-Za-z_][A-Za-z0-9_-]{0,30}");
      default = null;
      description = "Desktop user to notify when a recycler gives up. Null sends nothing.";
    };

    windows = {
      enable = lib.mkEnableOption "automatic recycling of the Windows Fleet worker VM";

      workerId = mkOption {
        type = types.nullOr workerIdType;
        default = null;
        example = "fleet-windows";
        description = "Hub ID of the Windows worker to recycle. Required when windows.enable is true.";
      };

      unit = mkOption {
        type = types.enum ["sandboxvm-fleet-windows.service"];
        default = "sandboxvm-fleet-windows.service";
        readOnly = true;
        description = "Fixed systemd unit of the Windows Fleet worker VM.";
      };
    };

    darwin = {
      enable = lib.mkEnableOption "automatic recycling of the macOS Fleet worker VM";

      workerId = mkOption {
        type = workerIdType;
        default = "fleet-darwin";
        description = "Hub ID of the macOS worker to recycle.";
      };

      unit = mkOption {
        type = types.enum ["sandboxvm-fleet-darwin.service"];
        default = "sandboxvm-fleet-darwin.service";
        readOnly = true;
        description = "Fixed systemd unit of the macOS Fleet worker VM's proxy.";
      };
    };

    instances = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          workerId = mkOption {
            type = workerIdType;
            example = "fleet-linux-2";
            description = "Hub ID of this Linux microVM worker.";
          };
          vmName = mkOption {
            type = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,63}";
            description = "Name of this worker's microVM. The unit is `microvm@<vmName>.service`.";
          };
        };
      });
      default = {};
      description = ''
        Further Linux microVM workers to recycle, each by its own
        `fleet-recycler@<name>.service`. Names match `[a-z0-9][a-z0-9-]{0,15}`.
      '';
    };
  };

  config = lib.mkIf anyEnabled {
    assertions =
      [
        {
          assertion = hubCfg.enable;
          message = "services.fleetRecycler: services.fleetHub.enable must be true.";
        }
        {
          assertion = !cfg.enable || cfg.workerId != null;
          message = "services.fleetRecycler: workerId must be set.";
        }
        {
          assertion = !cfg.enable || cfg.vmName != null;
          message = "services.fleetRecycler: vmName must be set.";
        }
        {
          assertion = !cfg.windows.enable || cfg.windows.workerId != null;
          message = "services.fleetRecycler: windows.workerId must be set.";
        }
        {
          assertion = lib.length (lib.unique workerIds) == lib.length workerIds;
          message = "services.fleetRecycler: workerId, windows.workerId, darwin.workerId and instances.<name>.workerId must differ.";
        }
        {
          assertion = lib.length (lib.unique units) == lib.length units;
          message = "services.fleetRecycler: every recycler, including instances, must restart a different VM unit.";
        }
        {
          assertion = cfg.notifyUser == null || config.users.users ? ${cfg.notifyUser};
          message = "services.fleetRecycler: notifyUser must be declared in users.users.";
        }
      ]
      ++ lib.concatMap (name: [
        {
          # Keeps `fleet-recycler-<name>` within the 31 characters of a user name.
          assertion = builtins.match "[a-z0-9][a-z0-9-]{0,15}" name != null;
          message = "services.fleetRecycler: instance name ${builtins.toJSON name} must match [a-z0-9][a-z0-9-]{0,15}.";
        }
        {
          # They would share a socket, a user and a notify service.
          assertion = !(name == "windows" && cfg.windows.enable) && !(name == "darwin" && cfg.darwin.enable);
          message = "services.fleetRecycler: instance name ${builtins.toJSON name} collides with the enabled recycler of that name.";
        }
      ]) (lib.attrNames cfg.instances);

    # The hub's side: it accepts each recycler's UID for its own worker only.
    services.fleetHub.recyclers = map (i: i.hubEntry) instances;

    users.groups = lib.mkMerge [
      {
        fleet-recycler = lib.mkIf cfg.enable {};
        fleet-recycler-windows = lib.mkIf cfg.windows.enable {};
        fleet-recycler-darwin = lib.mkIf cfg.darwin.enable {};
      }
      (lib.mapAttrs' (name: _: lib.nameValuePair (instanceUser name) {}) cfg.instances)
    ];
    users.users = lib.mkMerge [
      {
        fleet-recycler = lib.mkIf cfg.enable {
          isSystemUser = true;
          group = "fleet-recycler";
          description = "Fleet worker VM recycler";
          home = "/var/empty";
          shell = "${pkgs.shadow}/bin/nologin";
        };
        fleet-recycler-windows = lib.mkIf cfg.windows.enable {
          isSystemUser = true;
          group = "fleet-recycler-windows";
          description = "Windows Fleet worker VM recycler";
          home = "/var/empty";
          shell = "${pkgs.shadow}/bin/nologin";
        };
        fleet-recycler-darwin = lib.mkIf cfg.darwin.enable {
          isSystemUser = true;
          group = "fleet-recycler-darwin";
          description = "macOS Fleet worker VM recycler";
          home = "/var/empty";
          shell = "${pkgs.shadow}/bin/nologin";
        };
      }
      (lib.mapAttrs' (name: _:
          lib.nameValuePair (instanceUser name) {
            isSystemUser = true;
            group = instanceUser name;
            description = "Fleet worker VM recycler (${name})";
            home = "/var/empty";
            shell = "${pkgs.shadow}/bin/nologin";
          })
        cfg.instances)
    ];

    security.polkit.enable = true;
    # These users get nothing from polkit, which cannot see a D-Bus job mode: a
    # restart grant would also let it flush unrelated queued jobs. The first
    # rule that answers wins, and `mkBefore` puts this one ahead of the other
    # `extraConfig` rules, so none of them can grant them anything.
    security.polkit.extraConfig = lib.mkBefore ''
      polkit.addRule(function(action, subject) {
        if (${builtins.toJSON recyclerUsers}.indexOf(subject.user) >= 0) {
          return polkit.Result.NO;
        }
        return undefined;
      });
    '';

    systemd.sockets = lib.mkMerge (map (instance: instance.sockets) instances);
    systemd.services = lib.mkMerge (map (instance: instance.services) instances);
  };
}
