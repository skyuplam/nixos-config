# Fleet hub + LLM proxy: two isolated, unprivileged system users.
#
#   fleet-llm-proxy  holds the only upstream LLM credentials (Vertex service
#                    account and/or GitHub Copilot Business OAuth refresh
#                    token) and nothing else: no SSH keys, no libvirt/kvm.
#   fleet-hub        holds the per-worker SSH keys and talks to the proxy over
#                    a Unix socket: no LLM credential, no libvirt/kvm, no root.
#
# The proxy accepts exactly the hub's UID (SO_PEERCRED). On its control socket
# the hub accepts `allowedClientUids`, with `dedicatedOperatorUser` the
# `fleet-operator` UID, and with `services.fleetRecycler`
# (./fleet-recycler.nix) the recycler users' UIDs to recycle their workers. All
# daemons are the immutable /nix/store wrappers of pi-config's `fleet-runtime`
# package.
#
# NOTE: `fleet-hub.service` has `requires = ["fleet-llm-proxy.service"]`, so
# restarting `fleet-llm-proxy` (credential rotation or rollback) also restarts
# `fleet-hub` and interrupts active workers. Drain active workers first, and
# keep `restartUnits = []` on the sops secrets feeding the proxy so a secret
# change never restarts it mid-task.
#
# Opt-in: nothing is created or started unless `services.fleetHub.enable`.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (import ../../lib/fleet-common.nix {inherit lib;}) absPathType credentialPathType;
  cfg = config.services.fleetHub;
  ed25519KeyData = import ../../lib/ed25519.nix;
  # The sshKeyFiles name of the Darwin guest worker key.
  darwinWorkerCredential = "fleet-darwin-worker-key";
  checkDarwinKey = cfg.enableDarwinProxy || cfg.darwinExpectedWorkerPublicKey != null || cfg.darwinForbiddenPublicKeys != [];
  darwinExpectedKeyData = ed25519KeyData cfg.darwinExpectedWorkerPublicKey;

  hasVertex = cfg.vertexCredentialsFile != null || cfg.vertexProject != null;
  hasCopilot = cfg.copilotOAuthFile != null;

  hasRecyclers = cfg.recyclers != [];
  # pi-config assumes `fleet-recycler.service` for a worker it gets no name for,
  # so FLEET_RECYCLER_UNITS is only set when another recycler unit is in use.
  needsExplicitRecyclerUnits = lib.any (r: r.recyclerUnit != "fleet-recycler.service") cfg.recyclers;
  # Likewise, one FLEET_RECYCLER_UID serves a single `fleet-recycler` worker;
  # otherwise the hub binds each worker to its own recycler's UID.
  needsPerWorkerRecyclerUids = lib.length cfg.recyclers > 1 || lib.any (r: r.user != "fleet-recycler") cfg.recyclers;

  credentialNameType = types.strMatching "[A-Za-z0-9_-]{1,64}";
  userNameType = types.strMatching "[a-z_][a-z0-9_-]{0,31}";

  # The hub caps client UIDs at 64 and operator UIDs at 16. The dedicated
  # operator's UID is appended at start, so it takes one slot of each.
  reservedUids =
    if cfg.dedicatedOperatorUser
    then 1
    else 0;
  maxClientUids = 64 - reservedUids;
  maxOperatorUids = 16 - reservedUids;

  proxySocket = "/run/fleet-llm-proxy/proxy.sock";
  hubSocket = "/run/fleet-hub/control.sock";
  hubStateDir = "/var/lib/fleet-hub";
  hubArtifactDir = "${hubStateDir}/artifacts";
  outsideDir = dir: path: path != dir && !(lib.hasPrefix "${dir}/" path);
  outsideHubStateDir = outsideDir hubStateDir;
  # Directories the hub can write besides its state directory.
  outsideHubWritableDirs = path: outsideDir "/var/lib/fleet-hub-guard" path && outsideDir "/run/fleet-hub" path;

  # Operator grants as data for jq; never interpolated into the shell script.
  operatorRepoGrantsFile = pkgs.writeText "fleet-operator-repo-grants.json" (builtins.toJSON cfg.operatorRepoGrants);
  # The hub's policy schema is exact: repos carry their own refs, and there is
  # one per-UID daily limit, so the merge takes the smallest one configured.
  # Unknown keys of the base policy are kept for the hub to refuse.
  routePolicyMerge = pkgs.writeText "fleet-route-policy-merge.jq" ''
    $base[0] as $policy
    | $operator[0] as $entries
    | ([$entries[].maxTasksPer24h] | min) as $limit
    | $policy + {
        grants: ($policy.grants + [
          $entries[]
          | .refs as $refs
          | {
              uid: ($op_uid | tonumber),
              projectScope,
              model,
              taskClasses: ["repo-workspace"],
              repos: (.repos | map({repoId: ., refs: $refs}))
            }
        ]),
        maxTasksPer24h: (
          if ($policy | has("maxTasksPer24h") | not) then $limit
          elif ($policy.maxTasksPer24h | type) == "number" then [$policy.maxTasksPer24h, $limit] | min
          else $policy.maxTasksPer24h
          end
        )
      }
  '';
  baseRoutePolicy =
    if cfg.routePolicyJson != null
    then cfg.routePolicyJson
    else pkgs.writeText "fleet-route-policy-empty.json" (builtins.toJSON {grants = [];});

  # Shared syscall filter: the standard service set minus privileged,
  # resource-control, mount, reboot, swap, raw-I/O, debug and obsolete calls.
  syscallFilter = [
    "@system-service"
    "~@privileged"
    "~@resources"
    "~@mount"
    "~@reboot"
    "~@swap"
    "~@raw-io"
    "~@debug"
    "~@obsolete"
  ];

  # Resolve fleet-hub's numeric UID at start so the proxy enforces the exact
  # UID (never a group or a name). Fails closed on anything non-numeric.
  proxyLauncher = pkgs.writeShellScript "fleet-llm-proxy-launch" ''
    set -eu
    uid="$(${pkgs.coreutils}/bin/id -u -- fleet-hub)"
    case "$uid" in
      "" | *[!0-9]*)
        echo "fleet-llm-proxy: cannot resolve fleet-hub UID" >&2
        exit 1
        ;;
    esac
    export FLEET_LLM_PROXY_ALLOWED_UIDS="$uid"
    exec ${cfg.package}/bin/fleet-llm-proxy
  '';

  # As the proxy launcher, for the UIDs only known at start: the recyclers the
  # hub accepts recycle requests from, and the dedicated operator, whose repo
  # grants are merged into a private route policy.
  hubLauncher = pkgs.writeShellScript "fleet-hub-launch" ''
    set -eu
    ${lib.optionalString (hasRecyclers && !needsPerWorkerRecyclerUids) ''
      uid="$(${pkgs.coreutils}/bin/id -u -- fleet-recycler)"
      case "$uid" in
        "" | *[!0-9]*)
          echo "fleet-hub: cannot resolve fleet-recycler UID" >&2
          exit 1
          ;;
      esac
      export FLEET_RECYCLER_UID="$uid"
    ''}${lib.optionalString needsPerWorkerRecyclerUids ''
      recycler_uids=""
      ${lib.concatMapStrings (r: ''
          uid="$(${pkgs.coreutils}/bin/id -u -- ${lib.escapeShellArg r.user})"
          case "$uid" in
            "" | *[!0-9]* | 0*)
              echo ${lib.escapeShellArg "fleet-hub: cannot resolve a non-root UID for recycler user ${r.user}"} >&2
              exit 1
              ;;
          esac
          worker=${lib.escapeShellArg r.workerId}
          recycler_uids="''${recycler_uids:+$recycler_uids,}$worker=$uid"
        '')
        cfg.recyclers}
      export FLEET_RECYCLER_UIDS="$recycler_uids"
    ''}
    ${lib.optionalString cfg.dedicatedOperatorUser ''
      op_uid="$(${pkgs.coreutils}/bin/id -u -- fleet-operator)"
      case "$op_uid" in
        "" | *[!0-9]* | 0*)
          echo "fleet-hub: cannot resolve a non-root fleet-operator UID" >&2
          exit 1
          ;;
      esac
      case ",$FLEET_HUB_ALLOWED_UIDS," in
        *",$op_uid,"*) ;;
        *) export FLEET_HUB_ALLOWED_UIDS="$FLEET_HUB_ALLOWED_UIDS,$op_uid" ;;
      esac
      case ",''${FLEET_OPERATOR_UIDS-}," in
        *",$op_uid,"*) ;;
        *) export FLEET_OPERATOR_UIDS="''${FLEET_OPERATOR_UIDS:+$FLEET_OPERATOR_UIDS,}$op_uid" ;;
      esac
    ''}
    ${lib.optionalString (cfg.operatorRepoGrants != []) ''
      # A subshell: the hub must not inherit this umask for its socket.
      (
        umask 077
        ${pkgs.jq}/bin/jq -cn --arg op_uid "$op_uid" \
          --slurpfile base ${baseRoutePolicy} \
          --slurpfile operator ${operatorRepoGrantsFile} \
          -f ${routePolicyMerge} > /run/fleet-hub/route-policy.json
      )
      export FLEET_HUB_ROUTE_POLICY="/run/fleet-hub/route-policy.json"
    ''}${lib.optionalString (cfg.orchestratorUsers != []) ''
      orchestrator_uids=""
      ${lib.concatMapStrings (user: ''
          uid="$(${pkgs.coreutils}/bin/id -u -- ${lib.escapeShellArg user})"
          case "$uid" in
            "" | *[!0-9]* | 0*)
              echo ${lib.escapeShellArg "fleet-hub: cannot resolve a non-root UID for orchestrator user ${user}"} >&2
              exit 1
              ;;
          esac
          orchestrator_uids="''${orchestrator_uids:+$orchestrator_uids,}$uid"
        '')
        cfg.orchestratorUsers}
      export FLEET_ORCHESTRATOR_UIDS="$orchestrator_uids"
    ''}
    exec ${cfg.package}/bin/fleet-hub
  '';

  # The worker key must be the expected one, and not also a key that controls the
  # VM's host accounts. Compared by content, so a second copy of a key file is
  # caught.
  darwinKeyCheck = pkgs.writeShellScript "fleet-hub-darwin-key-check" ''
    set -eu
    public="$(${pkgs.openssh}/bin/ssh-keygen -y -P "" -f "$CREDENTIALS_DIRECTORY/${darwinWorkerCredential}" </dev/null)" || {
      echo "fleet-hub: cannot read the Darwin worker key" >&2
      exit 1
    }
    read -r type blob _ <<<"$public"
    if [[ $type != ssh-ed25519 || -z $blob ]]; then
      echo "fleet-hub: the Darwin worker key is not an ssh-ed25519 key" >&2
      exit 1
    fi
    ${lib.optionalString (cfg.darwinExpectedWorkerPublicKey != null) ''
      if [[ $blob != ${lib.escapeShellArg (toString darwinExpectedKeyData)} ]]; then
        echo "fleet-hub: the Darwin worker key does not match darwinExpectedWorkerPublicKey" >&2
        exit 1
      fi
    ''}
    for forbidden in ${lib.escapeShellArgs (map ed25519KeyData (builtins.filter (key: ed25519KeyData key != null) cfg.darwinForbiddenPublicKeys))}; do
      if [[ $blob == "$forbidden" ]]; then
        echo "fleet-hub: the Darwin worker key is a forbidden (VM control or relay) key" >&2
        exit 1
      fi
    done
  '';

  hardening = {
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    NoNewPrivileges = true;
    RestrictNamespaces = true;
    LockPersonality = true;
    RestrictSUIDSGID = true;
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";
    # Not PrivateUsers (it would remap SO_PEERCRED UIDs) and not
    # MemoryDenyWriteExecute (Bun's JIT needs writable+executable pages).
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictRealtime = true;
    RemoveIPC = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = syscallFilter;
    SystemCallErrorNumber = "EPERM";
    RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
    MemorySwapMax = "0";
    UMask = "0027";
  };
in {
  options.services.fleetHub = {
    enable = lib.mkEnableOption "the Fleet hub and its credential-holding LLM proxy";

    package = mkOption {
      type = types.package;
      default = inputs.pi-config.packages.${pkgs.stdenv.hostPlatform.system}.fleet-runtime;
      defaultText = lib.literalExpression "inputs.pi-config.packages.\${pkgs.stdenv.hostPlatform.system}.fleet-runtime";
      description = "Immutable pi-config `fleet-runtime` package (`bin/fleet-hub`, `bin/fleet-llm-proxy`).";
    };

    vertexCredentialsFile = mkOption {
      type = types.nullOr credentialPathType;
      default = null;
      example = "/run/secrets/fleet-vertex-sa";
      description = ''
        Host file with the Vertex AI service-account credentials (for example
        a sops-nix secret path). Read as root and handed to the proxy only
        through systemd `LoadCredential=vertex-sa:`; never copied to the Nix
        store, never visible to `fleet-hub`. It is a string on purpose: a Nix
        path literal would be copied into the world-readable store.
      '';
    };

    copilotOAuthFile = mkOption {
      type = types.nullOr credentialPathType;
      default = null;
      example = "/run/secrets/fleet-copilot-oauth";
      description = ''
        Host file with a dedicated GitHub Copilot Business OAuth refresh
        token (a single-line token or `{ "refresh": "..." }` JSON), for
        example a sops-nix secret path. Read as root and handed to
        `fleet-llm-proxy` only through systemd `LoadCredential=copilot-oauth:`;
        never copied to the Nix store, never visible to `fleet-hub`. It is a
        string on purpose: a Nix path literal would be copied into the
        world-readable store.
      '';
    };

    vertexProject = mkOption {
      type = types.nullOr (types.strMatching "[a-z][a-z0-9-]{4,28}[a-z0-9]");
      default = null;
      description = "Google Cloud project ID used for Vertex AI.";
    };

    vertexRegion = mkOption {
      type = types.strMatching "(global|us|eu|[a-z]+-[a-z]+[0-9]{1,2})";
      default = "global";
      description = "Vertex AI region.";
    };

    allowedModelsJson = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Proxy policy JSON document (model allowlist and budgets; the file read
        from `FLEET_LLM_PROXY_POLICY`). Copied to the world-readable Nix
        store: it must not contain secrets.
      '';
    };

    allowedClientUids = mkOption {
      type = types.listOf (types.ints.between 1 4294967294);
      default = [];
      description = ''
        Exact operator UIDs the hub accepts on its control socket
        (`${hubSocket}`, checked with SO_PEERCRED; a matching GID grants
        nothing). The operator also needs to reach the socket: add the user
        to the `fleet-hub` group.
      '';
    };

    workersJson = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Hub worker table JSON (`FLEET_HUB_WORKERS`). Copied to the
        world-readable Nix store: it must not contain secrets. Reference SSH
        keys as `/run/credentials/fleet-hub.service/<name>` for each
        `sshKeyFiles.<name>`.
      '';
    };

    routePolicyJson = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Hub route policy JSON (`FLEET_HUB_ROUTE_POLICY`): the grants that
        allow `route_dispatch`; without it the hub refuses every such request.
        Copied to the world-readable Nix store: it must not contain secrets.
      '';
    };

    operatorRepoGrants = mkOption {
      type = types.listOf (types.submodule {
        options = {
          projectScope = mkOption {
            type = types.str;
            description = "Exact project scope the grant applies to.";
          };
          model = mkOption {
            type = types.str;
            description = "`provider/model` that routed tasks use.";
          };
          repos = mkOption {
            type = types.listOf types.str;
            description = "Repo IDs of `services.fleetGitService.repos`; no wildcards.";
          };
          refs = mkOption {
            type = types.listOf types.str;
            description = "Refs allowed in each listed repo: exact refs or `/*` namespaces.";
          };
          maxTasksPer24h = mkOption {
            type = types.ints.positive;
            description = ''
              Daily route limit. The hub has one limit per UID for the whole
              policy, so the smallest of all these values and the one in
              `routePolicyJson` applies to every client.
            '';
          };
        };
      });
      default = [];
      description = ''
        `repo-workspace` route grants for the `fleet-operator` UID only, merged
        with `routePolicyJson` at hub start into
        `/run/fleet-hub/route-policy.json`. Requires `dedicatedOperatorUser`
        and `enableArtifacts`.
      '';
    };

    sshKeyFiles = mkOption {
      type =
        types.addCheck (types.attrsOf credentialPathType)
        (keys: lib.all credentialNameType.check (lib.attrNames keys));
      default = {};
      example = {worker-a = "/run/secrets/fleet-worker-a-ssh";};
      description = ''
        Per-worker SSH private key files on the host, delivered to
        `fleet-hub` only through systemd `LoadCredential=<name>:<file>`.
        Names must match `[A-Za-z0-9_-]{1,64}`.
      '';
    };

    operatorUids = mkOption {
      type = types.listOf (types.ints.between 1 4294967294);
      default = [];
      description = ''
        Exact privileged operator UIDs allowed to confirm worker VM recycles
        (`worker_recycled`), release verified artifacts (`artifact_release`),
        dispatch canaries (`canary_dispatch`) and read worker claim status
        (`worker_claim_status`) over `control.sock` (`FLEET_OPERATOR_UIDS`).
        Deny-by-default; every entry must also be in `allowedClientUids`.
        Operators cannot confirm the workers that `services.fleetRecycler`
        recycles.
      '';
    };

    dedicatedOperatorUser = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Creates the system user `fleet-operator` and, at hub start, adds its
        UID to both `FLEET_HUB_ALLOWED_UIDS` and `FLEET_OPERATOR_UIDS`, so
        privileged operations can run as `sudo -u fleet-operator fleet ...`.
        It takes one slot of each list: `allowedClientUids` then holds at most
        63 entries and `operatorUids` at most 15.
      '';
    };

    orchestratorUsers = mkOption {
      type = types.listOf userNameType;
      default = [];
      description = "System user names whose UIDs are exported in FLEET_ORCHESTRATOR_UIDS at hub startup. Must not overlap recycler or operator users.";
    };

    fvVerifier = mkOption {
      type = types.submodule {
        options = {
          enable = lib.mkEnableOption "FV verifier Unix socket client wiring on fleet-hub";

          socketPath = mkOption {
            type = absPathType;
            default = "/run/fleet-fv-verifier/helper.sock";
            description = "Helper socket of `fleet-fv-verifier.service` (`FLEET_FV_VERIFIER_SOCKET`).";
          };

          sourceId = mkOption {
            type = types.strMatching "[A-Za-z0-9._:-]{1,64}";
            default = "fleet-fv-verifier";
            description = "ID of the FV verifier source (`FLEET_FV_VERIFIER_SOURCE_ID`).";
          };

          timeoutMs = mkOption {
            type = types.ints.between 1000 3600000;
            default = 720000;
            description = ''
              Deadline of one FV job (`FLEET_FV_VERIFIER_TIMEOUT_MS`). Must
              exceed `services.fleetFvVerifier.timeoutMs`, which in turn
              covers the limit inside the guest.
            '';
          };
        };
      };
      default = {};
      description = "FV verifier helper used by `fleet-hub`.";
    };

    enableArtifacts = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Enables `FLEET_ARTIFACT_DIR` (`/var/lib/fleet-hub/artifacts`) backed
        by a size-bounded `nosuid,nodev,noexec` kernel `tmpfs` mount for Git
        bundle staging and verified snapshots.

        The hub runs no Git on worker-supplied bundles: it hands them to the
        isolated per-job service of `./fleet-git-service.nix`, which
        `services.fleetGitService.enable` must turn on (pi-config ADR 0008).
      '';
    };

    artifactQuotaSize = mkOption {
      type = types.strMatching "[1-9][0-9]*[KMG]";
      default = "512M";
      description = ''
        Kernel-enforced `tmpfs` size cap for `/var/lib/fleet-hub/artifacts`
        (hard OS-level ceiling over the hub's 256 MiB logical staging quota).
      '';
    };

    inputBundleRoot = mkOption {
      type = types.nullOr absPathType;
      default = null;
      example = "/srv/fleet/input-bundles";
      description = ''
        Optional host directory mounted read-only into `fleet-hub.service`
        (`ReadOnlyPaths=`) for `inputBundleHandle` DAG inputs
        (`FLEET_INPUT_BUNDLE_ROOT`). Requires `enableArtifacts = true`.
      '';
    };

    enablePersistentPins = lib.mkEnableOption "persistent goal bundle pin directory (FLEET_PIN_DIR) outside the artifact tmpfs";

    maxPinBytes = mkOption {
      type = types.ints.positive;
      default = 536870912;
      description = ''
        Cap in bytes on the pin files in `FLEET_PIN_DIR`
        (`FLEET_MAX_PIN_BYTES`, default 512 MiB). Only used with
        `enablePersistentPins`.
      '';
    };

    restoreEpochGuard = mkOption {
      type = types.submodule {
        options = {
          enable = lib.mkEnableOption "external restore-epoch and high-water mark guard on fleet-hub";

          restoreEpochFile = mkOption {
            type = absPathType;
            default = "/etc/fleet-hub/restore-epoch";
            description = "Absolute path to root-only writable restore-epoch file (`FLEET_RESTORE_EPOCH_FILE`), kept outside `/var/lib/fleet-hub`.";
          };

          highWaterFile = mkOption {
            type = absPathType;
            default = "/var/lib/fleet-hub-guard/high-water";
            description = "Absolute path to hub-writable high-water file (`FLEET_HIGH_WATER_FILE`), kept outside `/var/lib/fleet-hub`.";
          };
        };
      };
      default = {};
      description = "Restore-epoch guard for `fleet-hub`, independent of decision record verification.";
    };

    decisionAuth = mkOption {
      type = types.submodule {
        options = {
          enable = lib.mkEnableOption "native Rust FIDO2 + ML-DSA-65 decision verification";

          package = mkOption {
            type = types.nullOr types.package;
            default = null;
            description = "pi-config `fleet-decision-auth` package (`bin/fleet-decision-auth`).";
          };

          configPath = mkOption {
            type = types.nullOr absPathType;
            default = null;
            description = "Absolute path to root-owned decision verifier config JSON (`FLEET_DECISION_AUTH_CONFIG`).";
          };
        };
      };
      default = {};
      description = "Decision record verification for `fleet-hub`. Requires `restoreEpochGuard.enable`.";
    };

    enableDarwinProxy = lib.mkEnableOption "grant fleet-hub group access to /run/fleet-darwin-vm (sandboxvm-fleet-darwin.service)";

    darwinExpectedWorkerPublicKey = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        `ssh-ed25519` public key that the Darwin worker key
        (`sshKeyFiles.${darwinWorkerCredential}`) must match: the hub does not
        start otherwise. Required with `enableDarwinProxy`.
      '';
    };

    darwinForbiddenPublicKeys = mkOption {
      type = types.listOf types.str;
      default = [];
      description = ''
        `ssh-ed25519` public keys that the Darwin worker key
        (`sshKeyFiles.${darwinWorkerCredential}`) must not be: the hub does not
        start if it is one of them.
      '';
    };

    hubMemoryMax = mkOption {
      type = types.strMatching "[1-9][0-9]*[KMG]";
      default = "1G";
      description = ''
        cgroup `MemoryMax=` cap for `fleet-hub.service` (bounds Bun and its
        `ssh` subprocesses).
      '';
    };

    hubCpuQuota = mkOption {
      type = types.strMatching "[1-9][0-9]*%";
      default = "200%";
      description = "cgroup `CPUQuota=` cap for `fleet-hub.service`.";
    };

    hubTasksMax = mkOption {
      type = types.ints.positive;
      default = 256;
      description = ''
        cgroup `TasksMax=` cap for `fleet-hub.service`. The default matches
        `./fleet-recycler.nix`: Bun starts threads per CPU, and the hub also
        spawns `ssh` subprocesses.
      '';
    };

    proxyMemoryMax = mkOption {
      type = types.strMatching "[1-9][0-9]*[KMG]";
      default = "512M";
      description = "cgroup `MemoryMax=` cap for `fleet-llm-proxy.service`.";
    };

    proxyTasksMax = mkOption {
      type = types.ints.positive;
      default = 256;
      description = ''
        cgroup `TasksMax=` cap for `fleet-llm-proxy.service`. The default
        matches `./fleet-recycler.nix`: Bun starts threads per CPU.
      '';
    };

    # Internal: how ./fleet-recycler.nix joins the hub and shares its settings.
    recyclers = mkOption {
      type = types.listOf (types.submodule {
        options = {
          workerId = mkOption {type = types.str;};
          unit = mkOption {type = types.str;};
          user = mkOption {
            type = types.str;
            default = "fleet-recycler";
            description = "User the worker's recycler runs as; the hub accepts only its UID for this worker.";
          };
          recyclerUnit = mkOption {
            type =
              types.either
              (types.enum ["fleet-recycler.service" "fleet-recycler-windows.service" "fleet-recycler-darwin.service"])
              (types.strMatching "fleet-recycler@[a-z0-9][a-z0-9-]{0,31}\\.service");
            default = "fleet-recycler.service";
          };
        };
      });
      default = [];
      internal = true;
      description = "Set by `services.fleetRecycler`; workers and units the hub lets automatic recyclers manage.";
    };

    socketPath = mkOption {
      type = types.str;
      default = hubSocket;
      readOnly = true;
      internal = true;
      description = "Path of the hub control socket.";
    };

    hardening = mkOption {
      type = types.attrs;
      default = hardening;
      readOnly = true;
      internal = true;
      description = "Sandbox settings shared by the Fleet services.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = hasVertex || hasCopilot;
        message = "services.fleetHub: at least one provider must be configured (vertexCredentialsFile + vertexProject, and/or copilotOAuthFile).";
      }
      {
        assertion = !hasVertex || (cfg.vertexCredentialsFile != null && cfg.vertexProject != null);
        message = "services.fleetHub: vertexCredentialsFile and vertexProject must both be set when Vertex is enabled.";
      }
      {
        assertion = cfg.allowedModelsJson != null && cfg.workersJson != null;
        message = "services.fleetHub: allowedModelsJson and workersJson are required.";
      }
      {
        assertion = cfg.allowedClientUids != [] && lib.length cfg.allowedClientUids <= maxClientUids;
        message = "services.fleetHub: allowedClientUids must list between 1 and ${toString maxClientUids} UIDs.";
      }
      {
        assertion = lib.length cfg.operatorUids <= maxOperatorUids;
        message = "services.fleetHub: operatorUids must list at most ${toString maxOperatorUids} UIDs.";
      }
      {
        assertion = lib.all (u: lib.elem u cfg.allowedClientUids) cfg.operatorUids;
        message = "services.fleetHub: every operatorUids entry must also be in allowedClientUids.";
      }
      {
        assertion = cfg.inputBundleRoot == null || cfg.enableArtifacts;
        message = "services.fleetHub: inputBundleRoot requires enableArtifacts = true.";
      }
      {
        assertion = !cfg.enablePersistentPins || cfg.enableArtifacts;
        message = "services.fleetHub: enablePersistentPins requires enableArtifacts = true.";
      }
      {
        assertion = !cfg.decisionAuth.enable || cfg.restoreEpochGuard.enable;
        message = "services.fleetHub: decisionAuth.enable requires restoreEpochGuard.enable.";
      }
      {
        assertion = !cfg.decisionAuth.enable || cfg.decisionAuth.package != null;
        message = "services.fleetHub: decisionAuth.enable requires decisionAuth.package.";
      }
      {
        assertion = !cfg.decisionAuth.enable || cfg.decisionAuth.configPath != null;
        message = "services.fleetHub: decisionAuth.enable requires decisionAuth.configPath.";
      }
      {
        assertion = !cfg.restoreEpochGuard.enable || cfg.restoreEpochGuard.restoreEpochFile != cfg.restoreEpochGuard.highWaterFile;
        message = "services.fleetHub: restoreEpochGuard.restoreEpochFile and restoreEpochGuard.highWaterFile must differ.";
      }
      {
        # The hub replaces the high-water file, so it can write that directory.
        assertion = !cfg.restoreEpochGuard.enable || dirOf cfg.restoreEpochGuard.restoreEpochFile != dirOf cfg.restoreEpochGuard.highWaterFile;
        message = "services.fleetHub: restoreEpochGuard.restoreEpochFile and restoreEpochGuard.highWaterFile must be in different directories.";
      }
      {
        assertion = !cfg.restoreEpochGuard.enable || outsideHubStateDir cfg.restoreEpochGuard.restoreEpochFile;
        message = "services.fleetHub: restoreEpochGuard.restoreEpochFile must be outside ${hubStateDir}.";
      }
      {
        assertion = !cfg.restoreEpochGuard.enable || outsideHubStateDir cfg.restoreEpochGuard.highWaterFile;
        message = "services.fleetHub: restoreEpochGuard.highWaterFile must be outside ${hubStateDir}.";
      }
      {
        assertion = !cfg.decisionAuth.enable || cfg.decisionAuth.configPath == null || outsideHubStateDir cfg.decisionAuth.configPath;
        message = "services.fleetHub: decisionAuth.configPath must be outside ${hubStateDir}.";
      }
      {
        assertion = !cfg.restoreEpochGuard.enable || outsideHubWritableDirs cfg.restoreEpochGuard.restoreEpochFile;
        message = "services.fleetHub: restoreEpochGuard.restoreEpochFile must be outside /var/lib/fleet-hub-guard and /run/fleet-hub.";
      }
      {
        assertion = !cfg.decisionAuth.enable || cfg.decisionAuth.configPath == null || outsideHubWritableDirs cfg.decisionAuth.configPath;
        message = "services.fleetHub: decisionAuth.configPath must be outside /var/lib/fleet-hub-guard and /run/fleet-hub.";
      }
      {
        assertion = !lib.any (user: lib.elem user (["fleet-operator" "fleet-hub" "root"] ++ map (r: r.user) cfg.recyclers)) cfg.orchestratorUsers;
        message = "services.fleetHub: orchestratorUsers must not include a recycler user, fleet-operator, fleet-hub or root.";
      }
      {
        assertion = !cfg.fvVerifier.enable || cfg.enableArtifacts;
        message = "services.fleetHub: fvVerifier.enable requires enableArtifacts = true.";
      }
      {
        assertion = !cfg.fvVerifier.enable || lib.hasPrefix "/run/fleet-fv-verifier/" cfg.fvVerifier.socketPath;
        message = "services.fleetHub: fvVerifier.socketPath must be inside /run/fleet-fv-verifier/.";
      }
      {
        # Otherwise the hub gives up on a job the helper is still running.
        assertion =
          !(cfg.fvVerifier.enable && (config.services.fleetFvVerifier.enable or false))
          || cfg.fvVerifier.timeoutMs > config.services.fleetFvVerifier.timeoutMs;
        message = "services.fleetHub: fvVerifier.timeoutMs must be greater than services.fleetFvVerifier.timeoutMs.";
      }
      {
        # The unit joins this group; without it systemd fails only at start.
        assertion = !cfg.fvVerifier.enable || (config.users.groups ? fleet-fv-verifier);
        message = "services.fleetHub: fvVerifier.enable requires the fleet-fv-verifier group (enable services.fleetFvVerifier or declare users.groups.fleet-fv-verifier).";
      }
      {
        assertion = !cfg.enableArtifacts || (config.services.fleetGitService.enable or false);
        message = "services.fleetHub: enableArtifacts = true requires services.fleetGitService.enable = true.";
      }
      {
        assertion = !cfg.enableDarwinProxy || (config.services.fleetDarwinProxy.enable or false);
        message = "services.fleetHub: enableDarwinProxy = true requires services.fleetDarwinProxy.enable = true.";
      }
      {
        assertion = lib.all (key: ed25519KeyData key != null) cfg.darwinForbiddenPublicKeys;
        message = "services.fleetHub: darwinForbiddenPublicKeys entries must be single-line ssh-ed25519 public keys.";
      }
      {
        assertion = !checkDarwinKey || cfg.sshKeyFiles ? ${darwinWorkerCredential};
        message = "services.fleetHub: enableDarwinProxy, darwinExpectedWorkerPublicKey and darwinForbiddenPublicKeys require sshKeyFiles.${darwinWorkerCredential}.";
      }
      {
        assertion = !cfg.enableDarwinProxy || cfg.darwinExpectedWorkerPublicKey != null;
        message = "services.fleetHub: enableDarwinProxy = true requires darwinExpectedWorkerPublicKey.";
      }
      {
        assertion = cfg.darwinExpectedWorkerPublicKey == null || darwinExpectedKeyData != null;
        message = "services.fleetHub: darwinExpectedWorkerPublicKey must be a single-line ssh-ed25519 public key.";
      }
      {
        assertion = !(builtins.elem darwinExpectedKeyData (map ed25519KeyData (builtins.filter (key: ed25519KeyData key != null) cfg.darwinForbiddenPublicKeys)));
        message = "services.fleetHub: darwinExpectedWorkerPublicKey must not be one of darwinForbiddenPublicKeys.";
      }
      {
        assertion =
          cfg.routePolicyJson
          == null
          || lib.all
          (grant: !(lib.elem "repo-workspace" grant.taskClasses) || lib.elem grant.uid cfg.operatorUids)
          (builtins.fromJSON (cfg.routePolicyJson.text or (builtins.readFile cfg.routePolicyJson))).grants;
        message = "services.fleetHub: routePolicyJson repo-workspace grants may only target operatorUids or operatorRepoGrants.";
      }
      {
        assertion = cfg.operatorRepoGrants == [] || cfg.dedicatedOperatorUser;
        message = "services.fleetHub: operatorRepoGrants requires dedicatedOperatorUser = true.";
      }
      {
        assertion = cfg.operatorRepoGrants == [] || cfg.enableArtifacts;
        message = "services.fleetHub: operatorRepoGrants requires enableArtifacts = true.";
      }
      {
        assertion = lib.all (grant: lib.all (id: (config.services.fleetGitService.repos or {}) ? ${id}) grant.repos) cfg.operatorRepoGrants;
        message = "services.fleetHub: operatorRepoGrants references unknown repoId (see services.fleetGitService.repos).";
      }
      {
        assertion =
          lib.all
          (grant: grant.repos != [] && grant.refs != [] && !(lib.any (lib.hasInfix "*") grant.repos))
          cfg.operatorRepoGrants;
        message = "services.fleetHub: every operatorRepoGrants entry needs non-empty repos and refs, without `*` in repos.";
      }
      {
        assertion = lib.length (lib.unique (map (r: r.workerId) cfg.recyclers)) == lib.length cfg.recyclers;
        message = "services.fleetHub: recyclers must not repeat a workerId.";
      }
      {
        assertion = lib.length (lib.unique (map (r: r.unit) cfg.recyclers)) == lib.length cfg.recyclers;
        message = "services.fleetHub: recyclers must not repeat a unit.";
      }
      {
        # Includes templated `fleet-recycler@<name>.service` units: no two
        # workers share one.
        assertion = lib.length (lib.unique (map (r: r.recyclerUnit) cfg.recyclers)) == lib.length cfg.recyclers;
        message = "services.fleetHub: recyclers must not repeat a recyclerUnit.";
      }
      {
        assertion = lib.length (lib.unique (map (r: r.user) cfg.recyclers)) == lib.length cfg.recyclers;
        message = "services.fleetHub: recyclers must not repeat a user.";
      }
    ];

    # Kernel-enforced size bound for artifact staging: a runaway bundle fills
    # this tmpfs, never the host disk or RAM beyond `artifactQuotaSize`.
    systemd.mounts = lib.mkIf cfg.enableArtifacts [
      {
        description = "Size-bounded tmpfs for Fleet Hub artifact staging and verified snapshots";
        what = "tmpfs";
        where = hubArtifactDir;
        type = "tmpfs";
        options = "mode=0700,size=${cfg.artifactQuotaSize},nosuid,nodev,noexec";
        wantedBy = ["local-fs.target"];
      }
    ];

    users.groups = {
      fleet-llm-proxy = {};
      fleet-hub = {};
      # Narrow group that only grants the hub access to the proxy socket.
      fleet-hub-llm = {};
    };

    users.users =
      {
        fleet-llm-proxy = {
          isSystemUser = true;
          group = "fleet-llm-proxy";
          description = "Fleet LLM proxy (holds the Vertex credential)";
          home = "/var/empty";
          shell = "${pkgs.shadow}/bin/nologin";
        };

        fleet-hub = {
          isSystemUser = true;
          group = "fleet-hub";
          extraGroups =
            ["fleet-hub-llm"]
            ++ lib.optional cfg.enableArtifacts "fleet-hub-git"
            ++ lib.optional cfg.enableDarwinProxy "fleet-hub-darwin";
          description = "Fleet hub (holds the worker SSH keys)";
          home = hubStateDir;
          shell = "${pkgs.shadow}/bin/nologin";
        };
      }
      // lib.optionalAttrs cfg.dedicatedOperatorUser {
        # `fleet-hub` group only to reach the control socket.
        fleet-operator = {
          isSystemUser = true;
          group = "fleet-hub";
          description = "Fleet hub operator (privileged control.sock operations)";
          home = "/var/empty";
          shell = "${pkgs.shadow}/bin/nologin";
        };
      };

    systemd.services.fleet-llm-proxy = {
      description = "Fleet LLM proxy (Vertex credential holder)";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target" "sops-install-secrets.service"];
      wants = ["network-online.target"];

      environment =
        {
          FLEET_LLM_PROXY_SOCKET = proxySocket;
          FLEET_LLM_PROXY_POLICY = toString cfg.allowedModelsJson;
        }
        // lib.optionalAttrs hasVertex {
          GOOGLE_APPLICATION_CREDENTIALS = "%d/vertex-sa";
          ANTHROPIC_VERTEX_PROJECT_ID = cfg.vertexProject;
          CLOUD_ML_REGION = cfg.vertexRegion;
        }
        // lib.optionalAttrs hasCopilot {
          FLEET_COPILOT_OAUTH_FILE = "%d/copilot-oauth";
        };

      serviceConfig =
        hardening
        // {
          ExecStart = proxyLauncher;
          User = "fleet-llm-proxy";
          # The runtime directory (and so the socket the daemon creates in it)
          # takes this group: the hub reaches it via its supplementary
          # `fleet-hub-llm` membership and no other principal can.
          Group = "fleet-hub-llm";
          RuntimeDirectory = "fleet-llm-proxy";
          RuntimeDirectoryMode = "0750";
          LoadCredential =
            lib.optional hasVertex "vertex-sa:${cfg.vertexCredentialsFile}"
            ++ lib.optional hasCopilot "copilot-oauth:${cfg.copilotOAuthFile}";
          MemoryMax = cfg.proxyMemoryMax;
          TasksMax = cfg.proxyTasksMax;
          LimitNOFILE = 512;
          Restart = "on-failure";
          RestartSec = "5s";
        };
    };

    systemd.services.fleet-hub = {
      description = "Fleet hub";
      wantedBy = ["multi-user.target"];
      after =
        ["fleet-llm-proxy.service" "network-online.target" "sops-install-secrets.service"]
        ++ lib.optional cfg.enableArtifacts "fleet-git-service.socket"
        ++ lib.optional cfg.fvVerifier.enable "fleet-fv-verifier.service";
      requires = ["fleet-llm-proxy.service"] ++ lib.optional cfg.enableArtifacts "fleet-git-service.socket";
      wants = ["network-online.target"] ++ lib.optional cfg.fvVerifier.enable "fleet-fv-verifier.service";

      # The hub spawns `ssh` to reach workers.
      path = [pkgs.openssh];

      unitConfig = lib.optionalAttrs cfg.enableArtifacts {
        # Never start the hub without the bounded tmpfs mounted.
        RequiresMountsFor = [hubArtifactDir];
      };

      environment =
        {
          FLEET_HUB_DB = "${hubStateDir}/hub.sqlite";
          FLEET_HUB_RECEIPTS_DIR = "${hubStateDir}/receipts";
          FLEET_HUB_LLM_PROXY_SOCKET = proxySocket;
          FLEET_HUB_SOCKET = hubSocket;
          FLEET_HUB_ALLOWED_UIDS = lib.concatMapStringsSep "," toString cfg.allowedClientUids;
          FLEET_HUB_WORKERS = toString cfg.workersJson;
        }
        // lib.optionalAttrs (cfg.routePolicyJson != null) {
          FLEET_HUB_ROUTE_POLICY = toString cfg.routePolicyJson;
        }
        // lib.optionalAttrs cfg.enableArtifacts {
          FLEET_ARTIFACT_DIR = hubArtifactDir;
          FLEET_GIT_SERVICE_SOCKET = config.services.fleetGitService.socketPath;
        }
        // lib.optionalAttrs cfg.enablePersistentPins {
          FLEET_PIN_DIR = "${hubStateDir}/pins";
          FLEET_MAX_PIN_BYTES = toString cfg.maxPinBytes;
        }
        // lib.optionalAttrs cfg.restoreEpochGuard.enable {
          FLEET_RESTORE_EPOCH_FILE = cfg.restoreEpochGuard.restoreEpochFile;
          FLEET_HIGH_WATER_FILE = cfg.restoreEpochGuard.highWaterFile;
        }
        // lib.optionalAttrs cfg.decisionAuth.enable {
          FLEET_DECISION_AUTH_BIN = "${cfg.decisionAuth.package}/bin/fleet-decision-auth";
          FLEET_DECISION_AUTH_CONFIG = cfg.decisionAuth.configPath;
        }
        // lib.optionalAttrs cfg.fvVerifier.enable {
          FLEET_FV_VERIFIER_SOCKET = cfg.fvVerifier.socketPath;
          FLEET_FV_VERIFIER_SOURCE_ID = cfg.fvVerifier.sourceId;
          FLEET_FV_VERIFIER_TIMEOUT_MS = toString cfg.fvVerifier.timeoutMs;
        }
        // lib.optionalAttrs (cfg.inputBundleRoot != null) {
          FLEET_INPUT_BUNDLE_ROOT = cfg.inputBundleRoot;
        }
        // lib.optionalAttrs (cfg.operatorUids != []) {
          FLEET_OPERATOR_UIDS = lib.concatMapStringsSep "," toString cfg.operatorUids;
        }
        // lib.optionalAttrs hasRecyclers ({
            FLEET_RECYCLER_WORKERS = lib.concatMapStringsSep "," (r: "${r.workerId}=${r.unit}") cfg.recyclers;
            FLEET_SYSTEMCTL_BIN = "${config.systemd.package}/bin/systemctl";
          }
          // lib.optionalAttrs needsExplicitRecyclerUnits {
            FLEET_RECYCLER_UNITS = lib.concatMapStringsSep "," (r: "${r.workerId}=${r.recyclerUnit}") cfg.recyclers;
          });

      serviceConfig =
        hardening
        // {
          ExecStart =
            if hasRecyclers || cfg.dedicatedOperatorUser || cfg.orchestratorUsers != []
            then hubLauncher
            else "${cfg.package}/bin/fleet-hub";
          User = "fleet-hub";
          Group = "fleet-hub";
          SupplementaryGroups =
            ["fleet-hub-llm"]
            ++ lib.optional cfg.enableArtifacts "fleet-hub-git"
            # ./fleet-darwin-proxy.nix declares the group.
            ++ lib.optional cfg.enableDarwinProxy "fleet-hub-darwin"
            # ./fleet-fv-verifier.nix declares the group.
            ++ lib.optional cfg.fvVerifier.enable "fleet-fv-verifier";
          # PID 1 creates/chowns the artifacts dir (the tmpfs mount root) to
          # fleet-hub:fleet-hub 0700 before the unprivileged hub starts.
          StateDirectory =
            ["fleet-hub" "fleet-hub/receipts"]
            ++ lib.optional cfg.enableArtifacts "fleet-hub/artifacts"
            ++ lib.optional cfg.enablePersistentPins "fleet-hub/pins"
            ++ lib.optional (cfg.restoreEpochGuard.enable && lib.hasPrefix "/var/lib/fleet-hub-guard/" cfg.restoreEpochGuard.highWaterFile) "fleet-hub-guard";
          StateDirectoryMode = "0700";
          ReadWritePaths = lib.optional cfg.enableArtifacts hubArtifactDir;
          ReadOnlyPaths =
            lib.optional (cfg.inputBundleRoot != null) cfg.inputBundleRoot
            ++ lib.optional cfg.restoreEpochGuard.enable cfg.restoreEpochGuard.restoreEpochFile
            ++ lib.optional cfg.decisionAuth.enable cfg.decisionAuth.configPath;
          # Resource bounds for the hub and its `ssh` subprocesses.
          MemoryMax = cfg.hubMemoryMax;
          CPUQuota = cfg.hubCpuQuota;
          TasksMax = cfg.hubTasksMax;
          LimitNOFILE = 1024;
          RuntimeDirectory = "fleet-hub";
          RuntimeDirectoryMode = "0750";
          LoadCredential = lib.mapAttrsToList (name: file: "${name}:${file}") cfg.sshKeyFiles;
          Restart = "on-failure";
          RestartSec = "5s";
        }
        // lib.optionalAttrs checkDarwinKey {
          ExecStartPre = "${darwinKeyCheck}";
        };
    };
  };
}
