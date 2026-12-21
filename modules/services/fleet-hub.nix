# Fleet hub + LLM proxy: two isolated, unprivileged system users.
#
#   fleet-llm-proxy  holds the only LLM (Vertex) credential and nothing else:
#                    no SSH keys, no libvirt/kvm.
#   fleet-hub        holds the per-worker SSH keys and talks to the proxy over
#                    a Unix socket: no LLM credential, no libvirt/kvm, no root.
#
# The proxy accepts exactly the hub's UID (SO_PEERCRED); the hub accepts
# exactly `allowedClientUids` on its control socket. Both daemons are the
# immutable /nix/store wrappers of pi-config's `fleet-runtime` package.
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
  cfg = config.services.fleetHub;

  # Absolute path without `..` segments, whitespace, `:` or `%` (systemd
  # specifiers), so it is safe inside LoadCredential= and Environment=.
  absPathType =
    types.addCheck (types.strMatching "(/[A-Za-z0-9._-]+)+")
    (p: !(lib.any (s: s == "." || s == "..") (lib.splitString "/" p)));
  credentialNameType = types.strMatching "[A-Za-z0-9_-]{1,64}";

  proxySocket = "/run/fleet-llm-proxy/proxy.sock";
  hubSocket = "/run/fleet-hub/control.sock";
  hubStateDir = "/var/lib/fleet-hub";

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
      type = types.nullOr absPathType;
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

    sshKeyFiles = mkOption {
      type =
        types.addCheck (types.attrsOf absPathType)
        (keys: lib.all credentialNameType.check (lib.attrNames keys));
      default = {};
      example = {worker-a = "/run/secrets/fleet-worker-a-ssh";};
      description = ''
        Per-worker SSH private key files on the host, delivered to
        `fleet-hub` only through systemd `LoadCredential=<name>:<file>`.
        Names must match `[A-Za-z0-9_-]{1,64}`.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.vertexCredentialsFile != null && cfg.vertexProject != null;
        message = "services.fleetHub: vertexCredentialsFile and vertexProject are required.";
      }
      {
        assertion = cfg.allowedModelsJson != null && cfg.workersJson != null;
        message = "services.fleetHub: allowedModelsJson and workersJson are required.";
      }
      {
        assertion = cfg.allowedClientUids != [] && lib.length cfg.allowedClientUids <= 64;
        message = "services.fleetHub: allowedClientUids must list between 1 and 64 UIDs.";
      }
    ];

    users.groups = {
      fleet-llm-proxy = {};
      fleet-hub = {};
      # Narrow group that only grants the hub access to the proxy socket.
      fleet-hub-llm = {};
    };

    users.users = {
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
        extraGroups = ["fleet-hub-llm"];
        description = "Fleet hub (holds the worker SSH keys)";
        home = hubStateDir;
        shell = "${pkgs.shadow}/bin/nologin";
      };
    };

    systemd.services.fleet-llm-proxy = {
      description = "Fleet LLM proxy (Vertex credential holder)";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target" "sops-install-secrets.service"];
      wants = ["network-online.target"];

      environment = {
        FLEET_LLM_PROXY_SOCKET = proxySocket;
        FLEET_LLM_PROXY_POLICY = toString cfg.allowedModelsJson;
        GOOGLE_APPLICATION_CREDENTIALS = "%d/vertex-sa";
        ANTHROPIC_VERTEX_PROJECT_ID = cfg.vertexProject;
        CLOUD_ML_REGION = cfg.vertexRegion;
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
          LoadCredential = ["vertex-sa:${cfg.vertexCredentialsFile}"];
          Restart = "on-failure";
          RestartSec = "5s";
        };
    };

    systemd.services.fleet-hub = {
      description = "Fleet hub";
      wantedBy = ["multi-user.target"];
      after = ["fleet-llm-proxy.service" "network-online.target" "sops-install-secrets.service"];
      requires = ["fleet-llm-proxy.service"];
      wants = ["network-online.target"];

      # The hub spawns `ssh` to reach workers.
      path = [pkgs.openssh];

      environment = {
        FLEET_HUB_DB = "${hubStateDir}/hub.sqlite";
        FLEET_HUB_RECEIPTS_DIR = "${hubStateDir}/receipts";
        FLEET_HUB_LLM_PROXY_SOCKET = proxySocket;
        FLEET_HUB_SOCKET = hubSocket;
        FLEET_HUB_ALLOWED_UIDS = lib.concatMapStringsSep "," toString cfg.allowedClientUids;
        FLEET_HUB_WORKERS = toString cfg.workersJson;
      };

      serviceConfig =
        hardening
        // {
          ExecStart = "${cfg.package}/bin/fleet-hub";
          User = "fleet-hub";
          Group = "fleet-hub";
          SupplementaryGroups = ["fleet-hub-llm"];
          StateDirectory = ["fleet-hub" "fleet-hub/receipts"];
          StateDirectoryMode = "0700";
          RuntimeDirectory = "fleet-hub";
          RuntimeDirectoryMode = "0750";
          LoadCredential = lib.mapAttrsToList (name: file: "${name}:${file}") cfg.sshKeyFiles;
          Restart = "on-failure";
          RestartSec = "5s";
        };
    };
  };
}
