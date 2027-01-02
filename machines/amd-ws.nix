{
  pkgs,
  inputs,
  config,
  lib,
  ...
}: let
  fleetKnownHosts = pkgs.writeText "fleet-known-hosts" ''
    ${inputs.nix-secrets.sandboxvmFleet.guestAddress} ${inputs.nix-secrets.sandboxvmFleet.sshHostPublicKey}
  '';

  # Checked-in values are in `fleet.host` below.
  enableFleetCopilot = config.fleet.host.copilot;
  enableFleetTlamini = config.fleet.host.tlamini;
  enableFleetAutoRecycle = config.fleet.host.autoRecycle;
  enableFleetWorkspaceTools = config.fleet.host.workspaceTools;
  enableFleetAutoRoute = config.fleet.host.autoRoute;
  enableFleetArtifacts = config.fleet.host.artifacts;
  enableFleetWindows = config.fleet.host.windowsWorker;
  enableFleetWindowsTools = config.fleet.host.windowsWorkspaceTools;
  enableFleetDarwin = config.fleet.host.darwinWorker;
  enableFleetDarwinTools = config.fleet.host.darwinWorkspaceTools;
  enableFleetMultiwireProxy = config.fleet.host.multiwireProxy;
  enableFleetLinuxWorker2 = config.fleet.host.linuxWorker2;
  enableFleetRestoreEpochGuard = config.fleet.host.restoreEpochGuard;
  enableFleetDecisionRecords = config.fleet.host.decisionRecords;
  enableFleetPersistentPins = config.fleet.host.persistentPins;
  enableFleetOrchestrator = config.fleet.host.orchestrator;
  enableFleetFvVerifier = config.fleet.host.fvVerifier;
  enableFleetRustVerifierVm = config.fleet.host.rustVerifierVm;

  # `repoId` to host directory, from the private input so that no local path is
  # checked in here.
  fleetRepos = inputs.nix-secrets.fleetRepos or {};

  # The hub's host alias grammar (pi-config fleet/transport-ssh/ssh-argv.ts). A
  # value outside it stops the shared hub at startup.
  hostAliasRegex = "[A-Za-z0-9][A-Za-z0-9._-]{0,127}";
  isValidHostAlias = host: builtins.isString host && builtins.match hostAliasRegex host != null;
  # Single line only: the value is written into a known_hosts file.
  isValidGuestHostKey = key:
    builtins.isString key
    && builtins.match "(ssh-ed25519|ssh-mldsa44-ed25519) [A-Za-z0-9+/=]+( [^\r\n]*)?" key != null;
  # Never interpolate an invalid value: a non-string would abort evaluation
  # before the assertions below can report it.
  mkKnownHosts = name: host: key:
    pkgs.writeText name ''
      ${lib.optionalString (isValidHostAlias host && builtins.isString key) "${host} ${key}"}
    '';

  fleetTlaminiHost = inputs.nix-secrets.tlamini.host or "tlamini";
  fleetTlaminiHostValid = isValidHostAlias fleetTlaminiHost;
  fleetTlaminiKnownHosts = mkKnownHosts "fleet-tlamini-known-hosts" fleetTlaminiHost (inputs.nix-secrets.tlamini.sshHostPublicKey or "");

  fleetLinux2 = inputs.nix-secrets.sandboxvmFleet2 or null;
  fleetLinux2Host =
    if fleetLinux2 != null
    then fleetLinux2.guestAddress or null
    else null;
  fleetLinux2HostValid = isValidHostAlias fleetLinux2Host;
  fleetLinux2HostKey = fleetLinux2.sshHostPublicKey or null;
  fleetLinux2HostKeyValid = isValidGuestHostKey fleetLinux2HostKey;
  fleetLinux2KnownHosts = mkKnownHosts "fleet-linux-2-known-hosts" fleetLinux2Host fleetLinux2HostKey;

  fleetRustVerifier = inputs.nix-secrets.sandboxvmFleetRustVerifier or null;
  fleetRustVerifierHost =
    if fleetRustVerifier != null
    then fleetRustVerifier.guestAddress or null
    else null;
  fleetRustVerifierHostValid = isValidHostAlias fleetRustVerifierHost;
  fleetRustVerifierHostKey = fleetRustVerifier.sshHostPublicKey or null;
  fleetRustVerifierHostKeyValid = isValidGuestHostKey fleetRustVerifierHostKey;
  fleetRustVerifierKnownHosts = mkKnownHosts "fleet-rust-verifier-known-hosts" fleetRustVerifierHost fleetRustVerifierHostKey;

  fleetWindows = inputs.nix-secrets.sandboxvmFleetWindows or null;
  fleetWindowsHost =
    if fleetWindows != null
    then fleetWindows.guestAddress or null
    else null;
  fleetWindowsHostValid = isValidHostAlias fleetWindowsHost;
  fleetWindowsKnownHosts = mkKnownHosts "fleet-windows-known-hosts" fleetWindowsHost (fleetWindows.sshHostPublicKey or "");
  fleetWindowsUser =
    if fleetWindows != null && fleetWindows ? sshUser
    then fleetWindows.sshUser
    else "pi-agent";
  fleetWindowsUserValid =
    builtins.isString fleetWindowsUser
    && builtins.match "[a-z_][a-z0-9_.-]{0,63}" fleetWindowsUser != null;

  # Read only while the Darwin worker is on. A value of the wrong type becomes
  # one the assertions below reject, instead of aborting evaluation.
  fleetDarwinVm = inputs.nix-secrets.tlaminiDarwinVm or null;
  fleetDarwinField = name: default:
    if builtins.isAttrs fleetDarwinVm
    then fleetDarwinVm.${name} or default
    else default;
  fleetDarwinString = name: default: let
    value = fleetDarwinField name default;
  in
    if builtins.isString value
    then value
    else "";
  fleetDarwinHost = fleetDarwinString "tlaminiHost" "";
  fleetDarwinHostKey = fleetDarwinString "tlaminiHostPublicKey" "";
  # The forced-command accounts that tlamini creates; not configurable.
  fleetDarwinVmctlUser = "fleet-darwin-vmctl";
  fleetDarwinRelayUser = "fleet-darwin-relay";
  fleetDarwinGuestUser = fleetDarwinString "guestUser" "fleet-worker";
  fleetDarwinReadyTimeoutSec = let
    value = fleetDarwinField "readyTimeoutSec" 210;
  in
    if builtins.isInt value
    then value
    else 0;
  isValidSshUser = user: builtins.match "[a-z_][a-z0-9_.-]{0,31}" user != null && user != "root";
  fleetDarwinWorkerKey = fleetDarwinField "workerPublicKey" null;
  # The VM control and relay keys, when the VM record names valid ones; tlamini
  # refuses to build without them.
  fleetDarwinHostAccessKeys = builtins.filter (key: builtins.isString key && ed25519KeyData key != null) [
    (fleetDarwinField "vmctlAuthorizedKey" null)
    (fleetDarwinField "relayAuthorizedKey" null)
  ];
  fleetDarwinOtherKeys = let
    bareMetal = inputs.nix-secrets.tlamini or {};
  in
    fleetDarwinHostAccessKeys
    ++ [
      (bareMetal.authorizedKey or null)
      (bareMetal.adminAuthorizedKey or null)
      (bareMetal.fleetWorkerAuthorizedKey or null)
    ];

  # Exact numeric UID of `terrencelam` (check with `id -u terrencelam`), and the
  # Vertex model that routed tasks run on.
  fleetClientUid = 1000;
  fleetSonnetModel = "claude-sonnet-5-5";

  # The operator's `fleet` command (machines/tlamini.md, section 7). Older
  # pi-config revisions have no `fleet-cli` package.
  fleetCli = inputs.pi-config.packages.${pkgs.stdenv.hostPlatform.system}.fleet-cli or null;
  # The VMs `fleet recycle` may restart. Never `tlamini`, and not `fleet-linux`
  # while it recycles automatically: the hub refuses the operator's confirm.
  fleetWorkerUnits = lib.optionalString (!enableFleetAutoRecycle) "fleet-linux=microvm@${inputs.nix-secrets.sandboxvmFleet.name}.service";
  fleetCommand = pkgs.writeShellScriptBin "fleet" ''
    export FLEET_WORKER_UNITS=${lib.escapeShellArg fleetWorkerUnits}
    export FLEET_OPERATOR_USER=fleet-operator
    exec ${fleetCli}/bin/fleet "$@"
  '';

  # Only read while `decisionRecords` is on; the assertions reject a missing one.
  fleetDecisionAuthPkg = inputs.pi-config.packages.${pkgs.stdenv.hostPlatform.system}.fleet-decision-auth or null;
  fleetDecisionAuthConfig = inputs.nix-secrets.fleetDecisionAuthConfig or null;

  # Only read while `orchestrator` or `fvVerifier` is on; the assertions reject a
  # missing package.
  fleetOrchestratorPkg = inputs.pi-config.packages.${pkgs.stdenv.hostPlatform.system}.fleet-orchestrator or null;
  fleetFvSupervisorPkg = inputs.pi-config.packages.${pkgs.stdenv.hostPlatform.system}.fleet-fv-supervisor or null;
  # Forced only while `fvVerifier` is on and nix-secrets names no VM program.
  fleetLeanVerifierGuest = import ./sandboxvm/fleet-lean-verifier-guest.nix {
    inherit pkgs;
    piConfig = inputs.pi-config;
  };

  ed25519KeyData = import ../lib/ed25519.nix;
  # `llmProxy` also stands for the hub's platform binding and the reviewed
  # Copilot upstream.
  piCompat = import ../lib/pi-config-compat.nix {
    inherit lib;
    piConfig = inputs.pi-config;
  };

  copilotModels = wireApi:
    map (id: {
      provider = "github-copilot";
      inherit wireApi;
      modelId = id;
      upstreamModelId = id;
      maxTokens = 8192;
    });

  fleetPolicyJson = pkgs.writeText "fleet-llm-policy.json" (builtins.toJSON {
    allowedModels =
      [
        {
          provider = "anthropic-vertex";
          modelId = fleetSonnetModel;
          vertexModelId = fleetSonnetModel;
          maxTokens = 8192;
        }
        {
          provider = "anthropic-vertex";
          modelId = "claude-opus-5-5";
          vertexModelId = "claude-opus-5-5";
          maxTokens = 8192;
        }
      ]
      ++ lib.optionals enableFleetCopilot (copilotModels "anthropic-messages" ["claude-opus-5.6" "claude-sonnet-5.6"])
      ++ lib.optionals (enableFleetCopilot && enableFleetMultiwireProxy) (
        copilotModels "anthropic-messages" ["claude-haiku-5.5"]
        ++ copilotModels "openai-responses" ["gpt-6-luna" "gpt-6.2-sol" "gpt-6.3-astra"]
        ++ copilotModels "openai-completions" ["gemini-4-carbon" "gemini-4-hydrogen" "gemini-4-neon"]
      );
    maxConcurrentStreams =
      if enableFleetLinuxWorker2 || enableFleetRustVerifierVm
      then 6
      else 4;
    maxRequestsPerTask =
      if piCompat.roleCeilings
      then 96
      else 32;
    maxInputTokensPerTask =
      if piCompat.roleCeilings
      then 4000000
      else 200000;
    maxOutputTokensPerTask =
      if piCompat.roleCeilings
      then 128000
      else 32768;
    maxContextChars =
      if piCompat.protocolV3
      then 524288
      else 400000;
    maxTrackedTasks = 10000;
    idleTaskTtlMs = 3600000;
  });

  fleetRoutePolicyJson = pkgs.writeText "fleet-route-policy.json" (builtins.toJSON {
    maxTasksPer24h = 500;
    grants = [
      {
        uid = fleetClientUid;
        projectScope = "proj:auto-route";
        taskClasses = ["text" "scratch-workspace"];
        model = "anthropic-vertex/${fleetSonnetModel}";
      }
    ];
  });

  fleetWorkersJson = pkgs.writeText "fleet-workers.json" (builtins.toJSON ([
      ({
          workerId = "fleet-linux";
          agentRole = "worker";
          ssh = {
            hostAlias = inputs.nix-secrets.sandboxvmFleet.guestAddress;
            user = "agent";
            knownHostsFile = "${fleetKnownHosts}";
            # Delivered read-only by systemd LoadCredential= from sshKeyFiles below:
            identityFile = "/run/credentials/fleet-hub.service/fleet_linux_ssh";
            connectTimeoutSec = 10;
            # Must match sshd ForceCommand; guest sshd enforces it server-side too:
            remoteCommand = ["pi-worker-shim" "--stdio"];
          };
        }
        # Absent while off: an older hub rejects unknown keys.
        // lib.optionalAttrs enableFleetWorkspaceTools {toolProfile = "workspace";}
        // lib.optionalAttrs enableFleetAutoRoute {platform = "linux";})
    ]
    # Without the VM record the assertions below fail the build.
    ++ lib.optional (enableFleetLinuxWorker2 && fleetLinux2 != null) ({
        workerId = "fleet-linux-2";
        agentRole = "worker";
        ssh = {
          hostAlias =
            if fleetLinux2HostValid
            then fleetLinux2Host
            else "";
          user = "agent";
          knownHostsFile = "${fleetLinux2KnownHosts}";
          identityFile = "/run/credentials/fleet-hub.service/fleet_linux_2_ssh";
          connectTimeoutSec = 10;
          remoteCommand = ["pi-worker-shim" "--stdio"];
        };
      }
      // lib.optionalAttrs enableFleetWorkspaceTools {toolProfile = "workspace";}
      // lib.optionalAttrs enableFleetAutoRoute {platform = "linux";})
    ++ lib.optional (enableFleetRustVerifierVm && fleetRustVerifier != null) ({
        workerId = "fleet-rust-verifier";
        agentRole = "worker";
        isolationProfile = "rust-verifier-vm";
        ssh = {
          hostAlias =
            if fleetRustVerifierHostValid
            then fleetRustVerifierHost
            else "";
          user = "agent";
          knownHostsFile = "${fleetRustVerifierKnownHosts}";
          identityFile = "/run/credentials/fleet-hub.service/fleet_rust_verifier_ssh";
          connectTimeoutSec = 10;
          remoteCommand = ["pi-worker-shim" "--stdio"];
        };
      }
      // lib.optionalAttrs enableFleetWorkspaceTools {toolProfile = "workspace";}
      // lib.optionalAttrs enableFleetAutoRoute {platform = "linux";})
    ++ lib.optional enableFleetTlamini {
      workerId = "tlamini";
      agentRole = "worker";
      isolationProfile = "darwin-canary-user";
      ssh = {
        hostAlias = fleetTlaminiHost;
        user = "fleet-worker";
        knownHostsFile = "${fleetTlaminiKnownHosts}";
        identityFile = "/run/credentials/fleet-hub.service/fleet_tlamini_ssh";
        # Below the hub's 5 s limit for worker readiness.
        connectTimeoutSec = 3;
        remoteCommand = ["pi-worker-shim" "--stdio"];
      };
    }
    ++ lib.optional enableFleetWindows {
      workerId = "fleet-windows";
      agentRole = "worker";
      platform = "win32";
      isolationProfile = "windows-shareless-vm";
      toolProfile =
        if enableFleetWindowsTools
        then "workspace"
        else "none";
      ssh = {
        hostAlias =
          if fleetWindowsHostValid
          then fleetWindowsHost
          else "";
        user =
          if fleetWindowsUserValid
          then fleetWindowsUser
          else "";
        knownHostsFile = "${fleetWindowsKnownHosts}";
        identityFile = "/run/credentials/fleet-hub.service/fleet_windows_ssh";
        connectTimeoutSec = 10;
        remoteCommand = ["pi-worker-shim" "--stdio"];
      };
    }
    # The Tart VM on tlamini, apart from the bare-metal `tlamini` canary.
    ++ lib.optional enableFleetDarwin {
      workerId = "fleet-darwin";
      agentRole = "worker";
      platform = "darwin";
      isolationProfile = "darwin-shareless-vm";
      toolProfile =
        if enableFleetDarwinTools
        then "workspace"
        else "none";
      ssh = {
        hostAlias = "fleet-darwin";
        user =
          if isValidSshUser fleetDarwinGuestUser
          then fleetDarwinGuestUser
          else "";
        knownHostsFile = config.services.fleetDarwinProxy.knownHostsPath;
        identityFile = "/run/credentials/fleet-hub.service/fleet-darwin-worker-key";
        inherit (config.services.fleetDarwinProxy) sshBin;
        connectTimeoutSec = 10;
        remoteCommand =
          ["pi-worker-shim" "--stdio" "--darwin-vm"]
          ++ lib.optional enableFleetDarwinTools "--allow-darwin-vm-tools";
      };
    }));
in {
  imports = [
    # Include the results of the hardware scan.
    ./hardware/amd-ws.nix
    ./linux-shared.nix
    ./disko-config-ws.nix
    ../modules/services/fleet-darwin-proxy.nix
    ../modules/services/fleet-fv-verifier.nix
    ../modules/services/fleet-git-service.nix
    ../modules/services/fleet-host-options.nix
    ../modules/services/fleet-hub.nix
    ../modules/services/fleet-orchestrator.nix
    ../modules/services/fleet-recycler.nix
    ./tlamini-host.nix
    ./sandboxvm
  ];

  # This host's Fleet opt-ins; the module defaults are all off.
  fleet.host = {
    # Copilot upstream for the Fleet LLM proxy. Draining and the microVM
    # restart after a pi-config update: machines/tlamini.md, section 7.
    # Enable: add a dedicated Copilot OAuth refresh token as `fleet-copilot-oauth`
    # in the nix-secrets sops file, confirm the two model IDs in `fleetPolicyJson`
    # with the Copilot account, drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    copilot = lib.mkDefault true;

    # `tlamini` canary worker: machines/tlamini.md, section 7.
    # Enable it on tlamini first. Independent of `copilot`.
    tlamini = lib.mkDefault true;

    # Automatic recycling of `fleet-linux` (pi-config ADR 0009): after
    # each task its VM restarts and the worker is available again. `tlamini`
    # stays manual. While on, `fleet confirm fleet-linux` is refused.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild, then recycle by hand.
    autoRecycle = lib.mkDefault true;

    # Workspace tools for `fleet-linux`: its tasks may then use Pi's
    # file and shell tools inside the guest. `tlamini` never has them. Needs
    # `autoRecycle` and a pi-config input with the tool catalog:
    # machines/tlamini.md, section 7.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    workspaceTools = lib.mkDefault true;

    # Automatic routing: a Pi session of `terrencelam` with `FLEET_AUTO_ROUTE=1`
    # sends a task to a worker chosen by platform, with no approval step. Only
    # `fleet-linux` takes such tasks, at most 500 per user in any 24 hours. Needs
    # `autoRecycle`, `workspaceTools` and a pi-config input whose
    # fleet/hub/route.ts has `maxTasksPer24h`: machines/tlamini.md, section 7.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    autoRoute = lib.mkDefault true;

    # Artifact staging. All Git work on worker-supplied bundles runs in the
    # isolated `fleet-git-service` (pi-config ADR 0008), so this needs a
    # pi-config input with that package. `inputs.nix-secrets.fleetRepos` is the
    # operator repo allowlist; while it is empty there is no repo grant.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    artifacts = lib.mkDefault true;

    # Shareless `fleet-windows` worker, `--no-tools` first. Needs `autoRecycle`,
    # a locked pi-config input with `windowsWorker` support,
    # `sandboxvmFleetWindows` and the `fleet-windows-worker-key` sops secret in
    # nix-secrets, and the sealed `base.raw` on this host.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    windowsWorker = lib.mkDefault true;

    # Workspace tools for `fleet-windows`: its tasks may then use Pi's file and
    # shell tools inside the guest. Needs `windowsWorker` and a pi-config input
    # with `windowsTools` support. `tlamini` never has them.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    windowsWorkspaceTools = lib.mkDefault true;

    # Shareless `fleet-darwin` Tart VM worker on `tlamini`, `--no-tools` unless
    # `darwinWorkspaceTools` is on. The bare-metal `tlamini` canary is separate.
    # Needs `autoRecycle`, a pi-config input with `darwinWorker` support,
    # `tlaminiDarwinVm` and the `fleet-darwin-{worker,vmctl,relay}-key` sops
    # secrets in nix-secrets, and the VM accounts set up on tlamini.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    darwinWorker = lib.mkDefault true;

    # Workspace tools for `fleet-darwin`: its tasks may then use Pi's file and
    # shell tools inside the guest. The bare-metal `tlamini` canary never has
    # them. Needs `darwinWorker`, a pi-config input with `darwinTools` support
    # and `tlaminiDarwinVm.allowWorkspaceTools = true`, deployed to `tlamini`
    # first: machines/sandboxvm/darwin/README.md.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    darwinWorkspaceTools = lib.mkDefault true;

    # Multi-wire Copilot models on the Fleet LLM proxy. Needs `copilot` and a
    # pi-config input with `multiwireProxy` support.
    # Enable: confirm the added model IDs in `fleetPolicyJson` with the Copilot
    # account, drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    multiwireProxy = lib.mkDefault true;

    # Second shareless Linux worker, `fleet-linux-2`, with its own
    # `fleet-recycler@linux-2.service`; raises the LLM proxy from 4 to 6
    # streams. It follows `workspaceTools` and `autoRoute`. Needs
    # `autoRecycle`, a pi-config input with `recyclerTemplate` support,
    # `sandboxvmFleet2` and the `fleet-nixos-worker-2-key` sops secret in
    # nix-secrets.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    linuxWorker2 = lib.mkDefault true;

    # Restore-epoch guard on the hub: after a database restore it refuses every
    # effect until root raises the epoch. Needs a pi-config input with
    # `restoreEpochGuard` support.
    # Bootstrap, once, offline, with the hub drained and stopped (never reset or
    # lower these files afterwards):
    #   - `/etc/fleet-hub/restore-epoch`: root-owned 0644, in a root-owned
    #     directory, initial content `1`.
    #   - `/var/lib/fleet-hub-guard/high-water`: owner `fleet-hub`, 0600, in a
    #     `fleet-hub` 0700 directory, initial content
    #     `{"restore_epoch":1,"last_effect_seq":0}`.
    # Enable: set `true` and rebuild as its own generation FIRST, before
    # `decisionRecords`.
    # Roll back: roll back `decisionRecords` only and leave this `true`. NEVER
    # disable it on an enrolled database: the hub refuses to serve one unguarded.
    restoreEpochGuard = lib.mkDefault true;

    # Decision verification (FIDO2 + ML-DSA-65) on the hub. Needs
    # `restoreEpochGuard = true`, a pi-config input with `decisionRecords`
    # support and the `fleet-decision-auth` package, and
    # `fleetDecisionAuthConfig` in nix-secrets (the path of the root-owned
    # verifier config).
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set only this `false`, rebuild; keep
    # `restoreEpochGuard = true`.
    decisionRecords = lib.mkDefault true;

    # Goal bundle pins kept outside the artifact tmpfs. Needs `artifacts` and a
    # pi-config input with `persistentPins` support.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    persistentPins = lib.mkDefault true;

    # Goal orchestrator daemon for `terrencelam`. Needs a pi-config input with
    # `orchestrator` support and the `fleet-orchestrator` package.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    orchestrator = lib.mkDefault true;

    # Isolated FV verifier VM helper, used by the hub. Needs `artifacts` and a
    # pi-config input with `fvVerifier` support and the `fleet-fv-supervisor`
    # package. The VM is ./sandboxvm/fleet-lean-verifier-guest.nix;
    # `fleetFvVmProgram` and `fleetFvVmArgs` in nix-secrets override it. Leave
    # off until that VM has passed its test under real KVM.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    fvVerifier = lib.mkDefault false;

    # `fleet-rust-verifier` microVM worker (`rust-verifier-vm`), with its own
    # `fleet-recycler@rust-verifier.service`. It follows `workspaceTools` and
    # `autoRoute`. Needs `autoRecycle`, a pi-config input with
    # `recyclerTemplate` support, `sandboxvmFleetRustVerifier` and the
    # `fleet-nixos-rust-verifier-key` sops secret in nix-secrets, and that VM in
    # `microvm.vms`. Also raises the LLM proxy's `maxConcurrentStreams` from 4
    # to 6 if `linuxWorker2` is off.
    # Enable: drain, set `true`, rebuild.
    # Roll back: drain, set `false`, rebuild.
    rustVerifierVm = lib.mkDefault true;
  };

  # Lean 4 for agents in the NixOS sandbox VM. Needs a pi-config input with the `lean-toolchain` package.
  sandboxvm.vms.${inputs.nix-secrets.sandboxvm.name}.nixos.enableLean = true;

  nixpkgs.config = {
    permittedInsecurePackages = [
      "mdatp"
    ];
  };

  warnings = lib.optional (fleetCli == null) "amd-ws: the `fleet` command is not installed until the pi-config input is updated.";

  environment = {
    systemPackages = with pkgs;
      [
        # QEMU + swtpm + Secure Boot OVMF for building the Windows golden
        # image; see machines/sandboxvm/windows/README.md.
        (import ./sandboxvm/windows/install-vm.nix {inherit pkgs;})

        # Core dependencies
        libsecret
        seahorse

        # Web authentication dependencies
        webkitgtk_6_0
        glib-networking
        gsettings-desktop-schemas

        # Credential storage
        libgnome-keyring
        xwayland-satellite
        # TLS/SSL support
        gnutls
        openssl

        # virtiofs (microvm.nix shares for sandboxvm)
        # NOTE: guestfs-tools removed — libguestfs is marked broken in
        # nixos-unstable (stuck on fuse2) and is not needed for virtiofs.
        # If you need virt-customize/guestfish, use pkgs.stable.guestfs-tools.
        virtiofsd
      ]
      ++ lib.optional (fleetCli != null) fleetCommand;
    # Environment variables for WebKit
    sessionVariables = {
      # GIO_EXTRA_MODULES = "${pkgs.glib-networking}/lib/gio/modules";
      GST_PLUGIN_SYSTEM_PATH_1_0 = "${pkgs.glib-networking}/lib/gio/modules";
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      WEBKIT_DISABLE_COMPOSITING_MODE = "1";
    };
  };

  # Microsoft Defender for Endpoint on NixOS
  services.mdatp = {
    enable = true;
    onboardingFile = "/etc/opt/microsoft/mdatp/_mdatp_onboard.json";
    managedSettings = {
      antivirusEngine = {
        enforcementLevel = "real_time";
      };
      cloudService = {
        enabled = true;
        automaticSampleSubmissionConsent = "none";
        automaticDefinitionUpdateEnabled = true;
      };
      networkProtection = {
        enforcementLevel = "block";
      };
    };
  };

  virtualisation.libvirtd = {
    enable = true;
    qemu.swtpm.enable = true;
  };

  users.users.terrencelam.extraGroups =
    [
      # To enable local user access to libvirt, for example by using virt-manager or gnome-boxes, add yourself to the libvirtd group
      "libvirtd"
      # /dev/kvm for sandboxvm-win-install (QEMU without sudo)
      "kvm"
      "fleet-hub" # Access fleet-hub
    ]
    # Access the orchestrator's control socket
    ++ lib.optional enableFleetOrchestrator "fleet-orchestrator";

  sops.secrets.fleet-nixos-worker-key = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = ["fleet-hub.service"];
  };

  # No auto-restart: drain active tasks, then restart `fleet-hub` by hand.
  sops.secrets.fleet-tlamini-worker-key = lib.mkIf enableFleetTlamini {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };

  sops.secrets.fleet-nixos-worker-2-key = lib.mkIf enableFleetLinuxWorker2 {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };

  sops.secrets.fleet-nixos-rust-verifier-key = lib.mkIf enableFleetRustVerifierVm {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };

  sops.secrets.fleet-windows-worker-key = lib.mkIf enableFleetWindows {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };

  # No auto-restart: drain first. Only the worker key reaches the hub; the other
  # two reach `sandboxvm-fleet-darwin.service` alone.
  sops.secrets.fleet-darwin-worker-key = lib.mkIf enableFleetDarwin {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };
  sops.secrets.fleet-darwin-vmctl-key = lib.mkIf enableFleetDarwin {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };
  sops.secrets.fleet-darwin-relay-key = lib.mkIf enableFleetDarwin {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };

  assertions =
    lib.optionals enableFleetCopilot [
      {
        assertion = piCompat.llmProxy;
        message = "amd-ws: enableFleetCopilot needs a pi-config input with llmProxy support.";
      }
    ]
    ++ lib.optionals enableFleetMultiwireProxy [
      {
        assertion = enableFleetCopilot;
        message = "amd-ws: enableFleetMultiwireProxy needs enableFleetCopilot.";
      }
      {
        assertion = piCompat.multiwireProxy;
        message = "amd-ws: enableFleetMultiwireProxy needs a pi-config input with multiwireProxy support.";
      }
    ]
    ++ lib.optionals enableFleetPersistentPins [
      {
        assertion = piCompat.persistentPins;
        message = "amd-ws: enableFleetPersistentPins needs a pi-config input with persistentPins support.";
      }
      {
        assertion = enableFleetArtifacts;
        message = "amd-ws: enableFleetPersistentPins needs enableFleetArtifacts.";
      }
    ]
    ++ lib.optionals enableFleetRestoreEpochGuard [
      {
        assertion = piCompat.restoreEpochGuard;
        message = "amd-ws: enableFleetRestoreEpochGuard needs a pi-config input with restoreEpochGuard support.";
      }
    ]
    ++ lib.optionals enableFleetDecisionRecords [
      {
        assertion = enableFleetRestoreEpochGuard;
        message = "amd-ws: fleet.host.decisionRecords requires fleet.host.restoreEpochGuard = true.";
      }
      {
        assertion = piCompat.decisionRecords;
        message = "amd-ws: enableFleetDecisionRecords needs a pi-config input with decisionRecords support.";
      }
      {
        assertion = fleetDecisionAuthPkg != null;
        message = "amd-ws: enableFleetDecisionRecords needs a pi-config input with the fleet-decision-auth package.";
      }
    ]
    ++ lib.optionals enableFleetTlamini [
      {
        # An older hub ignores `isolationProfile` and would treat tlamini as an
        # ordinary worker.
        assertion = piCompat.llmProxy;
        message = "amd-ws: enableFleetTlamini needs a pi-config input with llmProxy support.";
      }
      {
        assertion = ed25519KeyData (inputs.nix-secrets.tlamini.sshHostPublicKey or null) != null;
        message = "tlamini.sshHostPublicKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = fleetTlaminiHostValid;
        message = "tlamini.host must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar.";
      }
    ]
    ++ lib.optionals enableFleetAutoRecycle [
      {
        # An older recycler does not restart through the module's socket.
        assertion = piCompat.recyclerSocket;
        message = "amd-ws: enableFleetAutoRecycle needs a pi-config input whose recycler uses the restart socket (FLEET_RECYCLER_RESTART_SOCKET in fleet/recycler/main.ts).";
      }
      {
        assertion = builtins.hasAttr inputs.nix-secrets.sandboxvmFleet.name config.microvm.vms;
        message = "amd-ws: enableFleetAutoRecycle needs the sandboxvmFleet VM in microvm.vms.";
      }
    ]
    ++ lib.optionals enableFleetLinuxWorker2 [
      {
        assertion = piCompat.recyclerTemplate;
        message = "amd-ws: enableFleetLinuxWorker2 needs a pi-config input with recyclerTemplate support (fleet-recycler@<name>.service).";
      }
      {
        assertion = enableFleetAutoRecycle;
        message = "amd-ws: enableFleetLinuxWorker2 needs enableFleetAutoRecycle.";
      }
      {
        assertion = fleetLinux2 != null;
        message = "amd-ws: enableFleetLinuxWorker2 needs inputs.nix-secrets.sandboxvmFleet2.";
      }
      {
        assertion = fleetLinux2HostValid;
        message = "sandboxvmFleet2.guestAddress must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar.";
      }
      {
        assertion = fleetLinux2HostKeyValid;
        message = "sandboxvmFleet2.sshHostPublicKey must be a single-line ssh-ed25519 or ssh-mldsa44-ed25519 public key.";
      }
      {
        assertion = fleetLinux2 != null && builtins.hasAttr fleetLinux2.name config.microvm.vms;
        message = "amd-ws: enableFleetLinuxWorker2 needs the sandboxvmFleet2 VM in microvm.vms.";
      }
      {
        # The same name would replace the first worker's VM.
        assertion = fleetLinux2 != null && fleetLinux2.name != inputs.nix-secrets.sandboxvmFleet.name;
        message = "amd-ws: sandboxvmFleet2.name must differ from sandboxvmFleet.name.";
      }
    ]
    ++ lib.optionals enableFleetRustVerifierVm [
      {
        assertion = piCompat.recyclerTemplate;
        message = "amd-ws: enableFleetRustVerifierVm needs a pi-config input with recyclerTemplate support (fleet-recycler@<name>.service).";
      }
      {
        assertion = enableFleetAutoRecycle;
        message = "amd-ws: enableFleetRustVerifierVm needs enableFleetAutoRecycle.";
      }
      {
        assertion = fleetRustVerifier != null;
        message = "amd-ws: enableFleetRustVerifierVm needs inputs.nix-secrets.sandboxvmFleetRustVerifier.";
      }
      {
        assertion = fleetRustVerifierHostValid;
        message = "sandboxvmFleetRustVerifier.guestAddress must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar.";
      }
      {
        assertion = fleetRustVerifierHostKeyValid;
        message = "sandboxvmFleetRustVerifier.sshHostPublicKey must be a single-line ssh-ed25519 or ssh-mldsa44-ed25519 public key.";
      }
      {
        assertion = fleetRustVerifier != null && builtins.hasAttr fleetRustVerifier.name config.microvm.vms;
        message = "amd-ws: enableFleetRustVerifierVm needs the sandboxvmFleetRustVerifier VM in microvm.vms.";
      }
      {
        # The same name would replace the first worker's VM.
        assertion = fleetRustVerifier != null && fleetRustVerifier.name != inputs.nix-secrets.sandboxvmFleet.name;
        message = "amd-ws: sandboxvmFleetRustVerifier.name must differ from sandboxvmFleet.name.";
      }
      {
        assertion = !enableFleetLinuxWorker2 || (fleetRustVerifier != null && fleetRustVerifier.name != (fleetLinux2.name or null));
        message = "amd-ws: sandboxvmFleetRustVerifier.name must differ from sandboxvmFleet2.name.";
      }
    ]
    ++ lib.optionals enableFleetOrchestrator [
      {
        assertion = piCompat.orchestrator;
        message = "amd-ws: enableFleetOrchestrator needs a pi-config input with orchestrator support.";
      }
      {
        assertion = fleetOrchestratorPkg != null;
        message = "amd-ws: enableFleetOrchestrator needs a pi-config input with the fleet-orchestrator package.";
      }
    ]
    ++ lib.optionals enableFleetFvVerifier [
      {
        assertion = piCompat.fvVerifier;
        message = "amd-ws: enableFleetFvVerifier needs a pi-config input with fvVerifier support.";
      }
      {
        assertion = enableFleetArtifacts;
        message = "amd-ws: enableFleetFvVerifier needs enableFleetArtifacts.";
      }
      {
        assertion = fleetFvSupervisorPkg != null;
        message = "amd-ws: enableFleetFvVerifier needs a pi-config input with the fleet-fv-supervisor package.";
      }
    ]
    ++ lib.optionals enableFleetWorkspaceTools [
      {
        # Tools can change the guest, so every task needs a restarted VM.
        assertion = enableFleetAutoRecycle;
        message = "amd-ws: enableFleetWorkspaceTools needs enableFleetAutoRecycle.";
      }
      {
        # An older hub rejects `toolProfile` and stops at startup.
        assertion = piCompat.toolCatalog;
        message = "amd-ws: enableFleetWorkspaceTools needs a pi-config input with agent/lib/fleet-protocol/tool-catalog.ts.";
      }
    ]
    ++ lib.optionals enableFleetAutoRoute [
      {
        # The hub routes only to a worker that recycles automatically.
        assertion = enableFleetAutoRecycle;
        message = "amd-ws: enableFleetAutoRoute needs enableFleetAutoRecycle.";
      }
      {
        # The grant includes `scratch-workspace`.
        assertion = enableFleetWorkspaceTools;
        message = "amd-ws: enableFleetAutoRoute needs enableFleetWorkspaceTools.";
      }
      {
        # An older hub rejects `platform` or `maxTasksPer24h` and stops at startup.
        assertion = piCompat.autoRouteDailyLimit;
        message = "amd-ws: enableFleetAutoRoute needs a pi-config input whose fleet/hub/route.ts has the daily limit (maxTasksPer24h).";
      }
    ]
    ++ lib.optionals enableFleetWindows [
      {
        assertion = piCompat.windowsWorker && piCompat.perWorkerRecyclerUids;
        message = "amd-ws: enableFleetWindows needs a pi-config input with Windows worker support (FLEET_RECYCLER_UNITS, FLEET_RECYCLER_UIDS, windows-shareless-vm, and lib.mkFleetWindowsRuntime).";
      }
      {
        # The hub refuses a Windows worker that does not recycle automatically.
        assertion = enableFleetAutoRecycle;
        message = "amd-ws: enableFleetWindows needs enableFleetAutoRecycle.";
      }
      {
        assertion = fleetWindows != null && (fleetWindows.id or null) == "fleet-windows";
        message = "amd-ws: enableFleetWindows needs inputs.nix-secrets.sandboxvmFleetWindows with id = \"fleet-windows\".";
      }
      {
        assertion =
          ed25519KeyData (
            if fleetWindows != null
            then fleetWindows.sshHostPublicKey or null
            else null
          )
          != null;
        message = "sandboxvmFleetWindows.sshHostPublicKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = fleetWindowsHostValid;
        message = "sandboxvmFleetWindows.guestAddress must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar.";
      }
      {
        assertion = fleetWindowsUserValid;
        message = "sandboxvmFleetWindows.sshUser must match [a-z_][a-z0-9_.-]{0,63}, the hub's SSH user grammar.";
      }
      {
        assertion =
          !(fleetWindows ? readyTimeoutSec)
          || (builtins.isInt fleetWindows.readyTimeoutSec && fleetWindows.readyTimeoutSec <= 220);
        message = "sandboxvmFleetWindows.readyTimeoutSec must be <= 220 so VM teardown and startup fit inside the 320 s recycler helper timeout.";
      }
      {
        # The unit the recycler restarts.
        assertion = config.systemd.services ? sandboxvm-fleet-windows;
        message = "amd-ws: enableFleetWindows needs sandboxvm-fleet-windows.service to be configured.";
      }
    ]
    ++ lib.optionals enableFleetWindowsTools [
      {
        assertion = enableFleetWindows;
        message = "amd-ws: enableFleetWindowsTools needs enableFleetWindows.";
      }
      {
        assertion = piCompat.windowsTools;
        message = "amd-ws: enableFleetWindowsTools needs a pi-config input with windowsTools support.";
      }
    ]
    ++ lib.optionals enableFleetDarwinTools [
      {
        assertion = enableFleetDarwin;
        message = "amd-ws: enableFleetDarwinTools needs enableFleetDarwin.";
      }
      {
        assertion = piCompat.darwinTools;
        message = "amd-ws: enableFleetDarwinTools needs a pi-config input with darwinTools support.";
      }
      {
        assertion = let
          value = fleetDarwinField "allowWorkspaceTools" false;
        in
          builtins.isBool value && value;
        message = "amd-ws: enableFleetDarwinTools needs tlaminiDarwinVm.allowWorkspaceTools = true.";
      }
    ]
    ++ lib.optionals enableFleetDarwin [
      {
        assertion = builtins.isAttrs fleetDarwinVm;
        message = "amd-ws: enableFleetDarwin needs inputs.nix-secrets.tlaminiDarwinVm.";
      }
      {
        assertion = piCompat.darwinWorker;
        message = "amd-ws: enableFleetDarwin needs a pi-config input with darwinWorker support (darwin-shareless-vm, sandboxvm-fleet-darwin.service, mountPolicy and lib.mkFleetDarwinRuntime).";
      }
      {
        assertion = piCompat.perWorkerRecyclerUids;
        message = "amd-ws: enableFleetDarwin needs a pi-config input with perWorkerRecyclerUids support (FLEET_RECYCLER_UIDS).";
      }
      {
        # The hub refuses a VM worker that does not recycle automatically.
        assertion = enableFleetAutoRecycle;
        message = "amd-ws: enableFleetDarwin needs enableFleetAutoRecycle.";
      }
      {
        assertion = isValidHostAlias fleetDarwinHost;
        message = "tlaminiDarwinVm.tlaminiHost must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar.";
      }
      {
        assertion = ed25519KeyData fleetDarwinHostKey != null;
        message = "tlaminiDarwinVm.tlaminiHostPublicKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = fleetDarwinField "vmctlUser" fleetDarwinVmctlUser == fleetDarwinVmctlUser;
        message = "tlaminiDarwinVm.vmctlUser is fixed to ${fleetDarwinVmctlUser}; remove the override.";
      }
      {
        assertion = fleetDarwinField "relayUser" fleetDarwinRelayUser == fleetDarwinRelayUser;
        message = "tlaminiDarwinVm.relayUser is fixed to ${fleetDarwinRelayUser}; remove the override.";
      }
      {
        assertion = isValidSshUser fleetDarwinGuestUser;
        message = "tlaminiDarwinVm.guestUser must match [a-z_][a-z0-9_.-]{0,31} and not be root.";
      }
      {
        assertion = ed25519KeyData (fleetDarwinField "vmctlAuthorizedKey" null) != null;
        message = "tlaminiDarwinVm.vmctlAuthorizedKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = ed25519KeyData (fleetDarwinField "relayAuthorizedKey" null) != null;
        message = "tlaminiDarwinVm.relayAuthorizedKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion =
          ed25519KeyData fleetDarwinWorkerKey
          != null
          && !(builtins.elem (ed25519KeyData fleetDarwinWorkerKey) (map ed25519KeyData fleetDarwinOtherKeys));
        message = "tlaminiDarwinVm.workerPublicKey is required: an ssh-ed25519 public key that differs from the vmctl, relay, agent, admin and fleet-worker keys.";
      }
      {
        assertion = fleetDarwinReadyTimeoutSec >= 10 && fleetDarwinReadyTimeoutSec <= 220;
        message = "tlaminiDarwinVm.readyTimeoutSec must be from 10 to 220 so VM teardown and startup fit inside the 320 s recycler helper timeout.";
      }
      {
        # The unit the recycler restarts.
        assertion = config.systemd.services ? sandboxvm-fleet-darwin;
        message = "amd-ws: enableFleetDarwin needs sandboxvm-fleet-darwin.service to be configured.";
      }
    ];

  # Manual preflight + drain + restart of `fleet-llm-proxy`; NEVER auto-restart
  # mid-task (the restart cascades to `fleet-hub` via `Requires=`).
  sops.secrets.fleet-copilot-oauth = lib.mkIf enableFleetCopilot {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [];
  };

  services.fleetHub = {
    enable = true;

    # String path (NOT Nix path literal!) delivered via LoadCredential=vertex-sa:
    vertexCredentialsFile = "/etc/fleet-secrets/vertex-sa.json";
    vertexProject = inputs.nix-secrets.fleetVertexProject; # e.g. "my-gcp-project-123"
    vertexRegion = "global";

    # String path (NOT Nix path literal!) delivered via LoadCredential=copilot-oauth:
    copilotOAuthFile =
      if enableFleetCopilot
      then config.sops.secrets.fleet-copilot-oauth.path
      else null;

    allowedModelsJson = fleetPolicyJson;
    workersJson = fleetWorkersJson;
    routePolicyJson =
      if enableFleetAutoRoute
      then fleetRoutePolicyJson
      else null;

    allowedClientUids = [fleetClientUid];

    # Only `fleet-operator` is authorized for `worker_recycled`,
    # `artifact_release`, `canary_dispatch` and `worker_claim_status` over
    # control.sock: `sudo -u fleet-operator fleet ...`. Owner decision D1:
    # `terrencelam` stays in `docker` and `libvirtd`, so this is a guardrail
    # against accidents, not a security boundary.
    dedicatedOperatorUser = true;
    operatorUids = [];

    enableArtifacts = enableFleetArtifacts;
    enablePersistentPins = enableFleetPersistentPins;
    restoreEpochGuard = lib.mkIf enableFleetRestoreEpochGuard {enable = true;};
    decisionAuth = lib.mkIf enableFleetDecisionRecords {
      enable = true;
      package = fleetDecisionAuthPkg;
      configPath = lib.mkDefault fleetDecisionAuthConfig;
    };

    orchestratorUsers = lib.optional enableFleetOrchestrator "fleet-orchestrator";
    fvVerifier = lib.mkIf enableFleetFvVerifier {enable = true;};

    operatorRepoGrants = lib.optionals (enableFleetArtifacts && fleetRepos != {}) [
      {
        projectScope = "proj:operator-repo";
        model = "anthropic-vertex/${fleetSonnetModel}";
        repos = builtins.attrNames fleetRepos;
        refs = ["HEAD" "main"];
        maxTasksPer24h = 500;
      }
    ];

    # Key names must match [A-Za-z0-9_-]{1,64}; string paths (NOT Nix path literals):
    sshKeyFiles =
      {
        fleet_linux_ssh = config.sops.secrets.fleet-nixos-worker-key.path;
      }
      // lib.optionalAttrs enableFleetLinuxWorker2 {
        fleet_linux_2_ssh = config.sops.secrets.fleet-nixos-worker-2-key.path;
      }
      // lib.optionalAttrs enableFleetRustVerifierVm {
        fleet_rust_verifier_ssh = config.sops.secrets.fleet-nixos-rust-verifier-key.path;
      }
      // lib.optionalAttrs enableFleetTlamini {
        fleet_tlamini_ssh = config.sops.secrets.fleet-tlamini-worker-key.path;
      }
      // lib.optionalAttrs enableFleetWindows {
        fleet_windows_ssh = config.sops.secrets.fleet-windows-worker-key.path;
      }
      // lib.optionalAttrs enableFleetDarwin {
        fleet-darwin-worker-key = config.sops.secrets.fleet-darwin-worker-key.path;
      };

    enableDarwinProxy = enableFleetDarwin;
    darwinExpectedWorkerPublicKey =
      if enableFleetDarwin && ed25519KeyData fleetDarwinWorkerKey != null
      then fleetDarwinWorkerKey
      else null;
    darwinForbiddenPublicKeys = lib.optionals enableFleetDarwin (builtins.filter (key: ed25519KeyData key != null) fleetDarwinOtherKeys);
  };

  services.fleetDarwinProxy = lib.mkIf enableFleetDarwin {
    enable = true;
    hostAlias = fleetDarwinHost;
    hostPublicKey = fleetDarwinHostKey;
    vmctlUser = fleetDarwinVmctlUser;
    relayUser = fleetDarwinRelayUser;
    guestUser = fleetDarwinGuestUser;
    workerPublicKey =
      if builtins.isString fleetDarwinWorkerKey
      then fleetDarwinWorkerKey
      else null;
    readyTimeoutSec = fleetDarwinReadyTimeoutSec;
    vmctlKeyFile = config.sops.secrets.fleet-darwin-vmctl-key.path;
    relayKeyFile = config.sops.secrets.fleet-darwin-relay-key.path;
  };

  services.fleetOrchestrator = lib.mkIf enableFleetOrchestrator {
    enable = true;
    package = fleetOrchestratorPkg;
    allowedClientUids = [fleetClientUid];
  };

  services.fleetFvVerifier = lib.mkIf enableFleetFvVerifier {
    enable = true;
    package = fleetFvSupervisorPkg;
    # Without input support the assertions below report it; the VM's packages
    # may then not exist.
    vmProgram = lib.mkDefault (inputs.nix-secrets.fleetFvVmProgram or (
      if piCompat.fvVerifier
      then "${fleetLeanVerifierGuest.launcher}/bin/fleet-fv-vm-launch"
      else null
    ));
    vmArgs = lib.mkDefault (inputs.nix-secrets.fleetFvVmArgs or ["{input_dir}" "{job_binding}" "{output_block}"]);
  };

  services.fleetGitService = {
    enable = enableFleetArtifacts;
    repos = lib.mkIf enableFleetArtifacts fleetRepos;
  };

  # `sudo -u fleet-operator` asks for the password every time. Keep it without
  # a NOPASSWD rule.
  security.sudo.extraConfig = ''
    Defaults>fleet-operator timestamp_timeout=0
  '';

  services.fleetRecycler = {
    enable = enableFleetAutoRecycle;
    workerId = "fleet-linux";
    vmName = inputs.nix-secrets.sandboxvmFleet.name;
    notifyUser = "terrencelam";
    instances =
      lib.optionalAttrs (enableFleetLinuxWorker2 && fleetLinux2 != null) {
        "linux-2" = {
          workerId = "fleet-linux-2";
          vmName = fleetLinux2.name;
        };
      }
      // lib.optionalAttrs (enableFleetRustVerifierVm && fleetRustVerifier != null) {
        "rust-verifier" = {
          workerId = "fleet-rust-verifier";
          vmName = fleetRustVerifier.name;
        };
      };
    windows = {
      enable = enableFleetWindows;
      workerId = "fleet-windows";
    };
    darwin = {
      enable = enableFleetDarwin;
      workerId = "fleet-darwin";
    };
  };

  # Keep the systemd user manager (and the Rex user server) running across logouts/SSH disconnects
  users.users.terrencelam.linger = true;

  # Make sure systemd machine-id is available
  systemd.services.systemd-machine-id-setup = {
    enable = true;
  };

  programs.seahorse.enable = true;
  # Microsoft Intune Company Portal (custom package with version control)
  services.intune.enable = true;

  # Enable necessary authentication services
  services.gnome.gnome-keyring.enable = true;
  # Enable D-Bus (required for broker authentication)
  services.dbus.enable = true;
  # Enable secret service for credential storage
  security.pam.services.login.enableGnomeKeyring = true;
  # Ensure system-wide GIO modules
  services.gvfs.enable = true;
  # SSL/TLS certificates
  security.pki.certificateFiles = [
    "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
  ];
  # add licence for microsoft defender
  environment.etc = {
    "opt/microsoft/mdatp/_mdatp_onboard.json" = {
      source = inputs.nix-secrets.mdatpLicence.source;
      mode = "0600";
      user = "root";
      group = "root";
    };
  };

  services.upower = {
    enable = true;
  };

  boot = {
    # This is not a complete NixOS configuration and you need to reference
    # your normal configuration here.
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;
  };

  fonts = {
    # use fonts specified by user rather than default ones
    enableDefaultPackages = false;
    fontDir.enable = true;

    packages = with pkgs; [
      # icon fonts
      dejavu_fonts
      font-awesome
      material-design-icons
      nerd-fonts.jetbrains-mono
      nerd-fonts.symbols-only
      noto-fonts-color-emoji
      source-han-sans
      source-han-serif
      source-sans
      source-serif
    ];
    # user defined fonts
    # the reason there's Noto Color Emoji everywhere is to override DejaVu's
    # B&W emojis that would sometimes show instead of some Color emojis
    fontconfig.defaultFonts = {
      serif = ["Source Han Serif TC" "Noto Color Emoji"];
      sansSerif = ["Source Han Sans TC" "Noto Color Emoji"];
      monospace = ["JetBrainsMono Nerd Font" "Noto Color Emoji"];
      emoji = ["Noto Color Emoji"];
    };
  };

  networking.hostName = "tlamws";
  networking.firewall = {
    allowedUDPPorts = [inputs.nix-secrets.networking.wireguard.wg0.listenPort];
    # NixOS firewall will block wg traffic because of rpfilter
    checkReversePath = "loose";
    trustedInterfaces = ["virbr0"];
  };

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "25.05"; # Did you read the comment?
}
