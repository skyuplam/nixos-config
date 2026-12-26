# Git work on worker-supplied bundles, apart from the hub (pi-config ADR 0008).
#
# systemd accepts each connection on a private socket and starts one
# `fleet-git-service` process for that one job, as a dynamic user with no
# network, no sight of the hub's state, sockets or credentials, and its own
# namespaces, cgroup and job directory. Both are gone when the job ends. Only the group
# `fleet-hub-git` reaches the socket, and the service accepts only the hub's UID
# (SO_PEERCRED). Its reply stays untrusted: a bundle may take Git over.
#
# Opt-in: nothing is created unless `services.fleetGitService.enable`.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.services.fleetGitService;
  hubCfg = config.services.fleetHub;

  socketPath = "/run/fleet-git-service/git.sock";
  # Canonical absolute path with no whitespace, `:` or `%`, so that one value
  # stays exactly one mount in BindReadOnlyPaths=.
  isRepoPath = p:
    builtins.match "(/[A-Za-z0-9._-]+)+" p
    != null
    && !(lib.any (s: s == "." || s == "..") (lib.splitString "/" p));
  memorySizeType = types.strMatching "[1-9][0-9]*[KMG]";
  # ProtectHome=true hides these trees, bound repositories included.
  needsHomeTmpfs = lib.any (p: p == "/home" || lib.hasPrefix "/home/" p || p == "/root" || lib.hasPrefix "/root/" p || p == "/run/user" || lib.hasPrefix "/run/user/" p) (lib.attrValues cfg.repos);

  # Resolve fleet-hub's numeric UID at start so the service accepts that exact
  # UID only. The job directory is the one systemd made for this instance.
  # Fails closed on anything else. Nothing here reads the socket on stdin.
  launcher = pkgs.writeShellScript "fleet-git-service-launch" ''
    set -eu
    uid="$(${pkgs.coreutils}/bin/id -u -- fleet-hub)"
    case "$uid" in
      "" | *[!0-9]* | 0*)
        echo "fleet-git-service: cannot resolve a non-root fleet-hub UID" >&2
        exit 1
        ;;
    esac
    case "''${RUNTIME_DIRECTORY-}" in
      /run/fleet-git-service-jobs/?*) ;;
      *)
        echo "fleet-git-service: no job directory" >&2
        exit 1
        ;;
    esac
    export FLEET_GIT_SERVICE_HUB_UID="$uid"
    export FLEET_GIT_SERVICE_DIR="$RUNTIME_DIRECTORY"
    exec ${cfg.package}/bin/fleet-git-service
  '';
in {
  imports = [./fleet-hub.nix];

  options.services.fleetGitService = {
    enable = lib.mkEnableOption "isolated per-job Fleet Git bundle service";

    package = mkOption {
      type = types.nullOr types.package;
      default = inputs.pi-config.packages.${pkgs.stdenv.hostPlatform.system}.fleet-git-service or null;
      defaultText = lib.literalExpression "inputs.pi-config.packages.\${pkgs.stdenv.hostPlatform.system}.fleet-git-service or null";
      description = "Immutable pi-config `fleet-git-service` package (`bin/fleet-git-service`).";
    };

    repos = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {demo = "/srv/demo";};
      description = ''
        Read-only operator allowlist mapping `repoId` to the canonical host
        directory of a repository a job may snapshot
        (`FLEET_GIT_SERVICE_REPOS`). Each directory is bound read-only into the
        job; it must be readable by the job's dynamic user. `/home` stays empty
        apart from listed directories.
      '';
    };

    socketPath = mkOption {
      type = types.str;
      default = socketPath;
      readOnly = true;
      description = "Path of the service socket.";
    };

    maxConnections = mkOption {
      type = types.ints.between 1 32;
      default = 4;
      description = "Jobs that may run at once; further connections are refused.";
    };

    backlog = mkOption {
      type = types.ints.between 1 32;
      default = 8;
      description = "Listen queue length (`Backlog=`) of the service socket.";
    };

    memoryMax = mkOption {
      type = memorySizeType;
      default = "1G";
      description = "cgroup `MemoryMax=` cap for one job, its files in `/run` and `/tmp` included.";
    };

    sliceMemoryMax = mkOption {
      type = memorySizeType;
      default = "2G";
      description = "cgroup `MemoryMax=` cap for all jobs together.";
    };

    tasksMax = mkOption {
      type = types.ints.between 8 256;
      default = 64;
      description = "cgroup `TasksMax=` cap for one job.";
    };

    runtimeMaxSec = mkOption {
      type = types.ints.between 15 300;
      default = 60;
      description = "Seconds after which systemd kills a job and everything it started.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = hubCfg.enable;
        message = "services.fleetGitService requires services.fleetHub.enable = true.";
      }
      {
        assertion = cfg.package != null;
        message = "services.fleetGitService: package is required (update pi-config input to a revision providing fleet-git-service).";
      }
      {
        assertion = lib.all (id: builtins.match "[a-z0-9][a-z0-9._-]{0,63}" id != null) (lib.attrNames cfg.repos);
        message = "services.fleetGitService.repos: every repoId must match ^[a-z0-9][a-z0-9._-]{0,63}$.";
      }
      {
        assertion = lib.all isRepoPath (lib.attrValues cfg.repos);
        message = "services.fleetGitService.repos: every path must be a canonical absolute path other than /, using only [A-Za-z0-9._-] segments.";
      }
    ];

    users.groups.fleet-hub-git = {};

    systemd.slices.fleet-git-service = {
      description = "Fleet Git bundle jobs";
      sliceConfig = {
        MemoryMax = cfg.sliceMemoryMax;
        MemorySwapMax = "0";
        TasksMax = 256;
        CPUQuota = "200%";
      };
    };

    systemd.sockets.fleet-git-service = import ../../lib/mkFleetSocket.nix {
      description = "Fleet Git bundle service socket";
      listenStream = cfg.socketPath;
      socketGroup = "fleet-hub-git";
      inherit (cfg) maxConnections backlog;
      socketMode = "0660";
      removeOnStop = true;
      extraSocketConfig = {
        DirectoryMode = "0750";
        # DirectoryMode= alone leaves the directory root:root, which the hub
        # cannot enter. Make it before the socket is bound.
        ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0750 -o root -g fleet-hub-git -- ${dirOf cfg.socketPath}";
        MaxConnectionsPerSource = cfg.maxConnections;
        # A burst of jobs must not fail the socket; MaxConnections bounds them.
        TriggerLimitIntervalSec = 0;
      };
    };

    systemd.services."fleet-git-service@" = {
      description = "Fleet Git bundle job";
      environment = lib.optionalAttrs (cfg.repos != {}) {
        FLEET_GIT_SERVICE_REPOS = builtins.toJSON cfg.repos;
      };
      serviceConfig =
        hubCfg.hardening
        // {
          Slice = "fleet-git-service.slice";
          ExecStart = launcher;
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          # No User= or Group=: systemd names the dynamic user after the unit,
          # so all instances share one UID. Jobs are kept apart by their own
          # PID, mount, IPC, network and keyring namespaces instead.
          DynamicUser = true;
          PrivatePIDs = true;
          KeyringMode = "private";
          # Hide the other jobs' directories; systemd still mounts this one's.
          TemporaryFileSystem = "/run/fleet-git-service-jobs:ro";
          RuntimeDirectory = "fleet-git-service-jobs/%i";
          RuntimeDirectoryMode = "0700";
          PrivateNetwork = true;
          RestrictAddressFamilies = ["AF_UNIX"];
          PrivateIPC = true;
          ProtectProc = "invisible";
          ProcSubset = "pid";
          InaccessiblePaths = [
            "-/var/lib/fleet-hub"
            "-/run/fleet-hub"
            "-/run/fleet-llm-proxy"
            "-/run/fleet-git-service"
            "-/run/credentials"
          ];
          MemoryMax = cfg.memoryMax;
          TasksMax = cfg.tasksMax;
          LimitNOFILE = 256;
          RuntimeMaxSec = cfg.runtimeMaxSec;
          # Also what a Git process detached with setsid leaves behind.
          KillMode = "control-group";
          TimeoutStartSec = "15s";
          TimeoutStopSec = "5s";
          UMask = "0077";
        }
        // lib.optionalAttrs (cfg.repos != {}) {
          # An empty tmpfs exposes only the allowlisted repositories of a home
          # tree. Without one, keep the home trees inaccessible.
          ProtectHome =
            if needsHomeTmpfs
            then "tmpfs"
            else true;
          BindReadOnlyPaths = lib.attrValues cfg.repos;
        };
    };
  };
}
