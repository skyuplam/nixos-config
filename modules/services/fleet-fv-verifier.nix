# Isolated FV verifier VM helper (pi-config `fleet-fv-supervisor
# vm-helper-serve`): an unprivileged system user without network access that
# runs one verifier VM per job and serves exactly the UID of `allowedHubUser`
# (SO_PEERCRED) on its Unix socket; the `fleet-fv-verifier` group only lets that
# user reach it. The hub side is `services.fleetHub.fvVerifier`. A job's input
# arrives with its request on the socket and is staged below `work/`.
#
# Approved deviation from pi-config ADR 0016 (decision 4): the host helper runs
# as the unprivileged `fleet-fv-verifier` user, not as host `root`.
#
# Opt-in: nothing is created or started unless `services.fleetFvVerifier.enable`.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (import ../../lib/fleet-common.nix {inherit lib;}) absPathType;
  cfg = config.services.fleetFvVerifier;
  stateDir = "/var/lib/fleet-fv-verifier";
  runtimeDir = "/run/fleet-fv-verifier";
  serverConfig = "${runtimeDir}/server-config.json";

  # pi-config `VmHelperServerConfig` without `allowedUids`, which is only known
  # at start. Data for jq; never interpolated into the shell script.
  serverConfigBase = pkgs.writeText "fleet-fv-verifier-config-base.json" (builtins.toJSON {
    inherit (cfg) socketPath readTimeoutMs;
    # 0660
    socketMode = 432;
    helper = {
      stateDir = "${stateDir}/state";
      workRoot = "${stateDir}/work";
      inherit (cfg) vmProgram vmArgs timeoutMs;
    };
  });

  # Resolve the hub's numeric UID at start. Fails closed on anything that is not
  # a positive decimal integer.
  launcher = pkgs.writeShellScript "fleet-fv-verifier-start" ''
    set -eu
    umask 077
    hub_uid="$(${pkgs.coreutils}/bin/id -u -- ${lib.escapeShellArg cfg.allowedHubUser})"
    case "$hub_uid" in
      "" | *[!0-9]* | 0*)
        echo ${lib.escapeShellArg "fleet-fv-verifier: cannot resolve a non-root UID for ${cfg.allowedHubUser}"} >&2
        exit 1
        ;;
    esac
    ${pkgs.jq}/bin/jq -c --argjson hubUid "$hub_uid" '.allowedUids = [$hubUid]' \
      ${serverConfigBase} > ${serverConfig}
    exec ${cfg.package}/bin/fleet-fv-supervisor vm-helper-serve --config ${serverConfig}
  '';
in {
  options.services.fleetFvVerifier = {
    enable = lib.mkEnableOption "Fleet isolated FV verifier VM helper (fleet-fv-supervisor vm-helper-serve)";

    package = mkOption {
      type = types.nullOr types.package;
      default = null;
      description = "pi-config `fleet-fv-supervisor` package (`bin/fleet-fv-supervisor`).";
    };

    allowedHubUser = mkOption {
      type = types.strMatching "[a-z_][a-z0-9_-]{0,31}";
      default = "fleet-hub";
      description = "System user allowed via SO_PEERCRED on helper.sock.";
    };

    socketPath = mkOption {
      type = absPathType;
      default = "${runtimeDir}/helper.sock";
      description = "Helper Unix socket path inside `/run/fleet-fv-verifier/`.";
    };

    vmProgram = mkOption {
      type = types.nullOr absPathType;
      default = null;
      description = "Absolute path to the VM binary executed per job (`vmProgram`).";
    };

    vmArgs = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Argument template containing `{input_dir}`, `{job_binding}` and `{output_block}`.";
    };

    timeoutMs = mkOption {
      type = types.ints.between 1000 3600000;
      default = 600000;
      description = "Wall-clock limit of one VM job.";
    };

    readTimeoutMs = mkOption {
      type = types.ints.between 1000 60000;
      default = 10000;
      description = "How long a peer has to send its whole request.";
    };

    enableKvm = mkOption {
      type = types.bool;
      default = true;
      description = "Give the helper `/dev/kvm` and the `kvm` group.";
    };

    memoryMax = mkOption {
      type = types.str;
      default = "6G";
      description = "cgroup `MemoryMax=` cap for `fleet-fv-verifier.service`, VM included.";
    };

    cpuQuota = mkOption {
      type = types.str;
      default = "200%";
      description = "cgroup `CPUQuota=` cap for `fleet-fv-verifier.service`, VM included.";
    };

    tasksMax = mkOption {
      type = types.ints.between 32 4096;
      default = 256;
      description = "cgroup `TasksMax=` cap for `fleet-fv-verifier.service`, VM included.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.package != null;
        message = "services.fleetFvVerifier: package must be set.";
      }
      {
        assertion = cfg.vmProgram != null;
        message = "services.fleetFvVerifier: vmProgram must be set.";
      }
      {
        assertion =
          lib.all (placeholder: lib.any (lib.hasInfix placeholder) cfg.vmArgs)
          ["{input_dir}" "{job_binding}" "{output_block}"];
        message = "services.fleetFvVerifier: vmArgs must contain the {input_dir}, {job_binding} and {output_block} placeholders.";
      }
      {
        assertion = lib.hasPrefix "${runtimeDir}/" cfg.socketPath;
        message = "services.fleetFvVerifier: socketPath must be inside ${runtimeDir}/.";
      }
    ];

    users.users.fleet-fv-verifier = {
      isSystemUser = true;
      group = "fleet-fv-verifier";
    };
    users.groups.fleet-fv-verifier = {};

    systemd.services.fleet-fv-verifier = {
      description = "Fleet isolated FV verifier VM helper";
      wantedBy = ["multi-user.target"];

      serviceConfig = {
        ExecStart = launcher;
        User = "fleet-fv-verifier";
        Group = "fleet-fv-verifier";
        SupplementaryGroups = lib.optional cfg.enableKvm "kvm";
        StateDirectory = ["fleet-fv-verifier" "fleet-fv-verifier/state" "fleet-fv-verifier/work"];
        StateDirectoryMode = "0700";
        RuntimeDirectory = "fleet-fv-verifier";
        RuntimeDirectoryMode = "0750";

        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        # Off on purpose: systemd's `RestrictSUIDSGID` seccomp filter fails
        # `openat2(2)` with `ENOSYS`, and `fleet-fv-supervisor` requires it for
        # `RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS` input confinement.
        # `NoNewPrivileges`, the empty `CapabilityBoundingSet` and
        # `AmbientCapabilities`, `ProtectSystem = "strict"` and `UMask = "0077"`
        # remain enforced.
        RestrictSUIDSGID = false;
        PrivateTmp = true;
        PrivateNetwork = true;
        # `/dev/kvm` must stay visible to the VM.
        PrivateDevices = !cfg.enableKvm;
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
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        # No `MemoryDenyWriteExecute` and no `SystemCallFilter` with
        # `~@privileged`/`~@raw-io`, because this unit launches QEMU/KVM: guest
        # memory mappings and generated code may need writable and executable
        # pages, and the filter may block calls the VM makes around KVM ioctls
        # and guest memory. Test in a real KVM VM before tightening further.
        UMask = "0077";
        DevicePolicy = "closed";
        DeviceAllow = lib.optional cfg.enableKvm "/dev/kvm rw";

        MemoryMax = cfg.memoryMax;
        MemorySwapMax = "0";
        CPUQuota = cfg.cpuQuota;
        TasksMax = cfg.tasksMax;
        # An OOM-killed VM yields an unproved verdict; the helper keeps serving.
        OOMPolicy = "continue";
        LimitNOFILE = 512;
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };
  };
}
