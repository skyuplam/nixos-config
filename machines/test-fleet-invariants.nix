# Fleet safety invariants. Evaluate the module contracts without IFD, then
# inspect the generated artifacts at build time.
{
  pkgs,
  lib ? pkgs.lib,
}: let
  rejects = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  bounded = v: builtins.isInt v && v >= 1 && v <= 32;

  inherit (lib) types;
  inherit (import ../lib/fleet-common.nix {inherit lib;}) capabilityNames fleetHostOptionNames;
  option = type: default: lib.mkOption {inherit type default;};
  attrsOption = option (types.attrsOf types.anything) {};
  listOption = type: option (types.listOf type) [];
  commonStubs.options = {
    assertions = listOption (types.submodule {
      options = {
        assertion = lib.mkOption {type = types.bool;};
        message = lib.mkOption {type = types.str;};
      };
    });
    environment.systemPackages = listOption types.package;
    systemd = {
      package = option types.package pkgs.systemd;
      services = attrsOption;
      slices = attrsOption;
      sockets = attrsOption;
      timers = attrsOption;
      mounts = listOption types.anything;
      tmpfiles.rules = listOption types.str;
    };
    users.users = attrsOption;
    users.groups = attrsOption;
  };
  failedAssertions = cfg: map (entry: entry.message) (builtins.filter (entry: !entry.assertion) cfg.assertions);
  requireFields = label: expected: actual:
    lib.concatMap (field:
      lib.optional ((actual.${field} or null) != expected.${field}) "${label}: incorrect or missing ${field}")
    (builtins.attrNames expected);
  defaultUtils = import (pkgs.path + "/nixos/lib/utils.nix") {
    inherit lib pkgs;
    config = {};
  };
  mockRuntimeDisk = pkgs.emptyDirectory;
  mockPkgs = pkgs // {pi = pkgs.hello;};
  mkFleetWindowsRuntime = {piPackage, ...}: {
    disk = assert piPackage == mockPkgs.pi; mockRuntimeDisk;
  };
  mockModelsJson = pkgs.writeText "models.json" "[]";
  mockWorkersJson = pkgs.writeText "workers.json" "[]";
  mockFleetRuntime = pkgs.emptyDirectory;

  # lib/mkFleetSocket.nix
  mkFleetSocket = import ../lib/mkFleetSocket.nix;
  socketArgs = {
    description = "Invariant probe";
    listenStream = "/run/fleet-invariant-probe.sock";
    socketGroup = "fleet-invariant-probe";
    maxConnections = 1;
    backlog = 1;
  };
  reservedSocketKeys = [
    "Accept"
    "Backlog"
    "ListenStream"
    "MaxConnections"
    "RemoveOnStop"
    "SocketGroup"
    "SocketMode"
    "SocketUser"
  ];
  invalidSocketArgs =
    {
      "a missing backlog" = removeAttrs socketArgs ["backlog"];
      "backlog 0" = socketArgs // {backlog = 0;};
      "backlog 33" = socketArgs // {backlog = 33;};
      "socketMode 0666" = socketArgs // {socketMode = "0666";};
      "socketMode 0664" = socketArgs // {socketMode = "0664";};
      "a relative listenStream" = socketArgs // {listenStream = "fleet-invariant-probe.sock";};
    }
    // lib.listToAttrs (map (key:
        lib.nameValuePair "extraSocketConfig.${key}"
        (socketArgs // {extraSocketConfig.${key} = true;}))
      reservedSocketKeys);
  constructorViolations =
    lib.optional (rejects (mkFleetSocket socketArgs)) "mkFleetSocket rejects a valid call"
    ++ map (name: "mkFleetSocket accepts ${name}") (builtins.attrNames
      (lib.filterAttrs (_: args: !rejects (mkFleetSocket args)) invalidSocketArgs));

  # lib/pi-config-compat.nix
  compat = piConfig: import ../lib/pi-config-compat.nix {inherit lib piConfig;};

  # Static source fixtures each omit exactly one marker; probing is pure.
  windowsPiConfig = {
    source ? ./fixtures/pi-config-windows/full,
    runtime ? true,
  }: {
    outPath = toString source;
    lib = lib.optionalAttrs runtime {
      mkFleetWindowsRuntime = _: throw "capability probing must not call mkFleetWindowsRuntime";
    };
  };
  windowsCapabilityViolations = let
    supported = windowsPiConfig {};
    unsupported = {
      "no runtime builder" = windowsPiConfig {runtime = false;};
      "no FLEET_RECYCLER_UNITS" = windowsPiConfig {source = ./fixtures/pi-config-windows/no-units;};
      "no FLEET_RECYCLER_UIDS" = windowsPiConfig {source = ./fixtures/pi-config-windows/no-uids;};
      "no windows-shareless-vm" = windowsPiConfig {source = ./fixtures/pi-config-windows/no-profile;};
      "explicit opt-out" = supported // {fleetCapabilities.windowsWorker = false;};
    };
  in
    lib.optional (!(compat supported).windowsWorker || !(compat supported).perWorkerRecyclerUids)
    "pi-config-compat does not detect Windows worker support"
    ++ lib.concatMap (name:
      lib.optional (compat unsupported.${name}).windowsWorker
      "pi-config-compat detects Windows worker support with ${name}")
    (builtins.attrNames unsupported);
  windowsToolsCapabilityViolations = let
    supported = windowsPiConfig {};
    noHub = windowsPiConfig {source = ./fixtures/pi-config-windows/no-hub-marker;};
    noShim = windowsPiConfig {source = ./fixtures/pi-config-windows/no-shim-marker;};
    cases = [
      {
        label = "both markers";
        piConfig = supported;
        expected = true;
      }
      {
        label = "missing hub marker";
        piConfig = noHub;
        expected = false;
      }
      {
        label = "missing shim marker";
        piConfig = noShim;
        expected = false;
      }
      {
        label = "policy table and shim marker";
        piConfig = windowsPiConfig {source = ./fixtures/pi-config-darwin/policy-table;};
        expected = true;
      }
      {
        label = "policy table with only the shim marker missing";
        piConfig = windowsPiConfig {source = ./fixtures/pi-config-darwin/policy-table-no-shim-marker;};
        expected = false;
      }
      {
        label = "declared opt-out";
        piConfig = supported // {fleetCapabilities.windowsTools = false;};
        expected = false;
      }
      {
        label = "declared opt-in";
        piConfig = noHub // {fleetCapabilities.windowsTools = true;};
        expected = true;
      }
    ];
  in
    lib.concatMap ({
      label,
      piConfig,
      expected,
    }: let
      actual = (compat piConfig).windowsTools or null;
    in
      lib.optional (actual != expected)
      "pi-config-compat windowsTools (${label}): expected ${lib.boolToString expected}, got ${builtins.toJSON actual}")
    cases;
  darwinCapabilityViolations = let
    supported = {
      outPath = toString ./fixtures/pi-config-darwin/full;
      lib.mkFleetDarwinRuntime = _: throw "capability probing must not call mkFleetDarwinRuntime";
    };
    unsupported = {
      "no runtime builder" = removeAttrs supported ["lib"];
      "no isolation profile marker" = supported // {outPath = toString ./fixtures/pi-config-darwin/no-profile;};
      "no recycler service marker" = supported // {outPath = toString ./fixtures/pi-config-darwin/no-unit;};
      "no mount policy marker" = supported // {outPath = toString ./fixtures/pi-config-darwin/no-mount-policy;};
      "explicit opt-out" = supported // {fleetCapabilities.darwinWorker = false;};
    };
  in
    lib.optional (((compat supported).darwinWorker or null) != true)
    "pi-config-compat darwinWorker is missing or does not recognize all four legacy markers"
    ++ lib.concatMap (name:
      lib.optional (((compat unsupported.${name}).darwinWorker or null) != false)
      "pi-config-compat darwinWorker must be false with ${name}")
    (builtins.attrNames unsupported);
  # A declared boolean is authoritative: the source tree is never read.
  declaredViolations =
    lib.concatMap (value: let
      declared = lib.genAttrs capabilityNames (_: value);
      piConfig = {
        outPath = throw "pi-config-compat probed the source tree for a declared capability";
        fleetCapabilities = declared;
      };
    in
      lib.optional (compat piConfig != declared)
      "pi-config-compat ignores capabilities declared ${lib.boolToString value}")
    [true false];
  # Rollout capabilities are opt-in even on a source tree we cannot read.
  undeclaredRolloutViolations =
    requireFields "pi-config-compat undeclared rollout capability" (lib.genAttrs [
      "roleCeilings"
      "protocolV3"
      "restoreEpochGuard"
      "decisionRecords"
      "persistentPins"
      "recyclerTemplate"
      "multiwireProxy"
      "fvVerifier"
      "orchestrator"
    ] (_: false)) (compat {
      outPath = throw "pi-config-compat probed source tree for undeclared rollout capability";
      fleetCapabilities = {};
    });
  # A tree without any probed file: falling back to detection would succeed, so
  # only the type check can reject.
  declaring = fleetCapabilities: {
    outPath = toString ./.;
    inherit fleetCapabilities;
  };
  nonBooleanViolations =
    lib.concatMap (name:
      lib.concatMap (value: let
        result = compat (declaring {${name} = value;});
      in
        lib.optional (!(result ? ${name}) || !rejects result.${name})
        "pi-config-compat does not reject a non-boolean ${name} declaration")
      ["true" 1 null])
    capabilityNames
    ++ lib.optional (!rejects (compat (declaring true)).llmProxy)
    "pi-config-compat accepts fleetCapabilities that is not an attribute set";

  # The Fleet modules on their own. Only option values and sockets are read, so
  # the rest of NixOS and nix-darwin is not declared.
  evalFleet = settings:
    (lib.evalModules {
      specialArgs = {
        inherit pkgs;
        inputs = {};
      };
      modules =
        [
          ../modules/services/fleet-hub.nix
          ../modules/services/fleet-recycler.nix
          ../modules/services/fleet-git-service.nix
          ../modules/services/fleet-host-options.nix
          ../modules/services/fleet-orchestrator.nix
          ../modules/services/fleet-fv-verifier.nix
          ./tlamini-fleet-worker.nix
          {
            options.systemd = {
              package = commonStubs.options.systemd.package;
              services = attrsOption;
              sockets = lib.mkOption {
                type = lib.types.lazyAttrsOf lib.types.raw;
                default = {};
              };
            };
            config._module.check = false;
          }
          settings
        ]
        ++ [darwinProxyPath];
    }).config;

  darwinProxyPath = ../modules/services/fleet-darwin-proxy.nix;
  darwinDefaultSwitches = [
    ["fleet" "host" "darwinWorker"]
    ["services" "fleetDarwinProxy" "enable"]
    ["services" "fleetRecycler" "darwin" "enable"]
    ["services" "fleetHub" "enableDarwinProxy"]
  ];
  # Every Fleet feature is opt-in.
  defaults = evalFleet {};
  serviceSwitches = [
    ["services" "fleetHub" "enable"]
    ["services" "fleetHub" "enableArtifacts"]
    ["services" "fleetHub" "enablePersistentPins"]
    ["services" "fleetHub" "restoreEpochGuard" "enable"]
    ["services" "fleetHub" "decisionAuth" "enable"]
    ["services" "fleetHub" "fvVerifier" "enable"]
    ["services" "fleetOrchestrator" "enable"]
    ["services" "fleetFvVerifier" "enable"]
    ["services" "fleetRecycler" "enable"]
    ["services" "fleetRecycler" "windows" "enable"]
    ["services" "fleetGitService" "enable"]
    ["fleet" "tlamini" "enable"]
  ];
  switches = serviceSwitches ++ map (name: ["fleet" "host" name]) fleetHostOptionNames;
  defaultViolations =
    lib.optional (builtins.attrNames defaults.fleet.host != lib.sort builtins.lessThan fleetHostOptionNames)
    "fleet.host option names differ from the Fleet registry"
    ++ lib.optional (!(builtins.elem "multiwireProxy" fleetHostOptionNames))
    "Fleet host registry is missing multiwireProxy"
    ++ lib.optional (defaults.fleet.host.windowsWorker != false) "fleet.host.windowsWorker does not default to false"
    ++ lib.optional ((defaults.fleet.host.windowsWorkspaceTools or null) != false)
    "fleet.host.windowsWorkspaceTools is missing or does not default to false"
    ++ map (path: "${lib.concatStringsSep "." path} does not default to false")
    (builtins.filter (path: lib.getAttrFromPath path defaults != false) switches)
    ++ map (path: "${lib.concatStringsSep "." path} is missing or does not default to false")
    (builtins.filter (path: lib.attrByPath path null defaults != false) darwinDefaultSwitches);

  # Every `Accept=true` socket is bounded, removed on stop and closed to others.
  enabled = evalFleet {
    services = {
      fleetHub = {
        enable = true;
        enableArtifacts = true;
        package = mockFleetRuntime;
      };
      fleetRecycler.enable = true;
      fleetGitService = {
        enable = true;
        package = mockFleetRuntime;
      };
    };
  };
  acceptSockets =
    lib.filterAttrs (_: socket: (socket.socketConfig.Accept or false) == true)
    enabled.systemd.sockets;
  safeSocket = {socketConfig, ...}: let
    mode = socketConfig.SocketMode or null;
  in
    bounded (socketConfig.Backlog or null)
    && bounded (socketConfig.MaxConnections or null)
    && (socketConfig.RemoveOnStop or null) == true
    && builtins.isString mode
    && builtins.match "0[0-7]{2}0" mode != null;
  socketViolations =
    # Without the known sockets the check below would pass vacuously.
    map (name: "Accept=true socket ${name} is missing")
    (builtins.filter (name: !(acceptSockets ? ${name})) ["fleet-git-service" "fleet-vm-restart"])
    ++ map (name: "socket ${name} has unsafe Backlog, MaxConnections, RemoveOnStop or SocketMode")
    (builtins.attrNames (lib.filterAttrs (_: socket: !safeSocket socket) acceptSockets));

  # Evaluate the real sandbox modules without a NixOS host or private inputs.
  evalSandboxVm = {
    sandboxPkgs ? pkgs,
    inputs ? {},
    sandboxModules ? [
      ./sandboxvm/options.nix
      ./sandboxvm/network.nix
      ./sandboxvm/host-keys.nix
      ./sandboxvm/share-isolation.nix
      ./sandboxvm/fleet-windows-guest.nix
    ],
  }: extraConfig:
    (lib.evalModules {
      specialArgs = {
        inherit inputs;
        pkgs = sandboxPkgs;
        utils = defaultUtils;
      };
      modules =
        sandboxModules
        ++ [
          commonStubs
          {
            options = {
              sops.secrets = attrsOption;
              programs.ssh.knownHosts = attrsOption;
              boot.kernel.sysctl = attrsOption;
              systemd.network = attrsOption;
              networking.nftables.tables = attrsOption;
            };
            config = {
              _module.check = false;
              sops.secrets.fleet-windows-ssh-host-key.path = "/run/secrets/fleet-windows-ssh-host-key";
            };
          }
          extraConfig
        ];
    }).config;

  fleetWindowsFixture = {
    network = {
      bridge = "br-test";
      subnet = "192.168.83.0/24";
      hostAddress = "192.168.83.1";
      prefixLength = 24;
      egressInterface = "eth0";
    };
    vms.fleet-win-fixture = {
      os = "fleet-windows";
      id = "fleet-windows";
      tap = "tap-fleet-win";
      mac = "52:54:00:12:34:56";
      guestAddress = "192.168.83.20";
      vcpu = 4;
      memoryMiB = 8192;
      # Ed25519 public key from RFC 8032 test vector 1, in SSH wire format.
      sshHostPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea fleet-win-fixture";
      fleetWindows = {
        baseImage = "/var/lib/sandboxvm/fleet-windows/base.raw";
        runtimeDisk = "/var/lib/sandboxvm/fleet-windows/test-runtime.raw";
      };
    };
  };
  evalFleetWindows = sandboxArgs: vmOverrides:
    evalSandboxVm sandboxArgs {
      sandboxvm = lib.recursiveUpdate fleetWindowsFixture {vms.fleet-win-fixture = vmOverrides;};
    };
  windowsVm = fleetWindowsFixture.vms.fleet-win-fixture;
  mixedSandbox = evalSandboxVm {} {
    sandboxvm = lib.recursiveUpdate fleetWindowsFixture {
      vms = {
        fleet-linux = {
          inherit (windowsVm) vcpu memoryMiB sshHostPublicKey;
          os = "fleet-nixos";
          id = "fleet-linux";
          tap = "tap-fleet-linux";
          mac = "52:54:00:12:34:57";
          guestAddress = "192.168.83.21";
        };
        pi-agent = {
          inherit (windowsVm) vcpu memoryMiB sshHostPublicKey;
          os = "nixos";
          id = "pi-agent";
          tap = "tap-pi-agent";
          mac = "52:54:00:12:34:58";
          guestAddress = "192.168.83.22";
        };
      };
    };
  };
  mappedWindows = {
    baseImage = "/var/lib/sandboxvm/fleet-windows/mapped-base.raw";
    runtimeDisk = "/var/lib/sandboxvm/fleet-windows/mapped-runtime.raw";
    readyTimeoutSec = 219;
  };
  sandboxAgentInput =
    fleetWindowsFixture.network
    // {
      name = "pi-agent";
      inherit (mixedSandbox.sandboxvm.vms.pi-agent) tap mac guestAddress vcpu memoryMiB;
      sshHostPublicKey = windowsVm.sshHostPublicKey + " linux-fixture";
      inputDir = "/srv/linux/input";
      piDir = "/srv/linux/pi";
      gcloudDir = "/srv/linux/gcloud";
      authorizedKey = windowsVm.sshHostPublicKey;
      agentUid = 1000;
      agentGid = 1000;
      vsockCid = 3;
      varDiskMiB = 1024;
      workDiskMiB = 1024;
      nixStoreMiB = 1024;
    };
  hostSandbox = evalSandboxVm {
    sandboxModules = [./sandboxvm/default.nix];
    inputs = {
      microvm.nixosModules.host.options.microvm.vms = attrsOption;
      nix-secrets = {
        sandboxvm = sandboxAgentInput;
        sandboxvmWindows = {
          name = "interactive-windows";
          id = "interactive-win";
          tap = "tap-inter-win";
          mac = "52:54:00:12:34:59";
          guestAddress = "192.168.83.23";
          inherit (windowsVm) vcpu memoryMiB;
          sshHostPublicKey = windowsVm.sshHostPublicKey + " windows-fixture";
          inputDir = "/srv/windows/input";
          piDir = "/srv/windows/pi";
          gcloudDir = "/srv/windows/gcloud";
          piOwnerUid = 1000;
        };
        sandboxvmFleetWindows = removeAttrs windowsVm ["os" "fleetWindows"] // {name = "fleet-windows";} // mappedWindows;
      };
    };
  } {};

  # The arguments relevant to these fixtures have no spaces within them;
  # accept both bare tokens and the quotes added by escapeSystemdExecArgs.
  execWords = command:
    builtins.filter (part: builtins.isString part && part != "")
    (builtins.split ''[[:space:]"']+'' (toString command));
  takeWhile = predicate: values:
    if values == [] || !predicate (builtins.head values)
    then []
    else [(builtins.head values)] ++ takeWhile predicate (builtins.tail values);
  diskArgs = args:
    if args == []
    then []
    else let
      arg = builtins.head args;
      rest = builtins.tail args;
    in
      lib.optionals (arg == "--disk") (takeWhile (word: !lib.hasPrefix "-" word) rest)
      ++ lib.optional (lib.hasPrefix "--disk=" arg) (lib.removePrefix "--disk=" arg)
      ++ diskArgs rest;
  runsRm = matchesArgs: commands:
    lib.any (command: let
      args = execWords command;
    in
      args
      != []
      && builtins.baseNameOf (builtins.head args) == "rm"
      && matchesArgs (builtins.tail args))
    (lib.toList commands);
  removesFile = file: runsRm (lib.any (arg: builtins.baseNameOf arg == file));

  windowsConfig = evalFleetWindows {} {};
  windowsUnit = "sandboxvm-fleet-windows";
  fleetWindowsViolations = let
    config = windowsConfig;
    services = config.systemd.services;
    unit = windowsUnit;
    main = services.${unit} or {};
    serviceConfig = main.serviceConfig or {};
    argv = execWords (serviceConfig.ExecStart or "");
    execStart = lib.concatStringsSep " " argv;
    disks = map (lib.splitString ",") (diskArgs argv);
    diskHasOption = diskSpecs: pathMatches: key: value: let
      matching =
        builtins.filter (fields:
          lib.any (field: lib.hasPrefix "path=" field && pathMatches (lib.removePrefix "path=" field)) fields)
        diskSpecs;
    in
      matching
      != []
      && lib.all (fields: builtins.filter (lib.hasPrefix "${key}=") fields == ["${key}=${value}"]) matching;
    hostkeyUnit = "${unit}-hostkey-disk.service";
    staging = services.fleet-windows-ssh-host-key or {};
    needsUnits = label: dependencies: expected:
      map (name: "fleet-windows ${label} is missing ${name}")
      (builtins.filter (name: !lib.elem name dependencies) expected)
      ++ lib.optional (lib.any (lib.hasInfix "virtiofsd") dependencies)
      "fleet-windows ${label} references virtiofsd";
    hardening = {
      User = unit;
      Group = unit;
      DevicePolicy = "closed";
      CapabilityBoundingSet = "";
      RestrictNamespaces = true;
      KillSignal = "SIGKILL";
      SuccessExitStatus = "SIGKILL";
      TimeoutStartSec = "240s";
      TimeoutStopSec = "20s";
      DeviceAllow = ["/dev/kvm rw" "/dev/net/tun rw"];
      ReadWritePaths = ["/run/sandboxvm-fleet-windows" "/var/lib/sandboxvm/fleet-windows"];
    };
    tableRules = mixedSandbox.networking.nftables.tables."pi-agent-isolation".content;
    forwardOpening = ''[[:space:]]*chain[[:space:]]+forward[[:space:]]*\{[[:space:]]*'';
    tableLines = lib.splitString "\n" tableRules;
    beforeOpening = takeWhile (line: builtins.match forwardOpening line == null) tableLines;
    afterOpening = lib.drop (lib.length beforeOpening + 1) tableLines;
    forwardLines = takeWhile (line: builtins.match ''[[:space:]]*}[[:space:]]*'' line == null) afterOpening;
    # The chain's default policy is not a terminating accept rule.
    beforeAccept =
      takeWhile (line:
        !lib.elem "accept" (execWords (lib.replaceStrings ["policy accept;" ";"] ["" " "]
            (builtins.head (lib.splitString " comment " line)))))
      forwardLines;
    checkDrop = lines: direction: address:
      lib.any (line: let
        args = execWords line;
        index = lib.length direction;
      in
        lib.take (index + 1) args
        == direction ++ [address]
        && lib.elem "drop" (takeWhile (word: word != "comment") (lib.drop (index + 1) args)))
      lines;
    directions = [["iifname" "br-test" "ip" "saddr"] ["oifname" "br-test" "ip" "daddr"]];
    mappedGuest = hostSandbox.sandboxvm.vms.fleet-windows.fleetWindows;
    fallbackConfig = evalFleetWindows {
      sandboxPkgs = mockPkgs;
      inputs.pi-config.lib = {inherit mkFleetWindowsRuntime;};
    } {fleetWindows.runtimeDisk = null;};
    fallbackDisks = map (lib.splitString ",") (diskArgs (execWords (fallbackConfig.systemd.services.${unit}.serviceConfig.ExecStart or "")));
    mockRuntimePath = path: path == "${mockRuntimeDisk}/fleet-windows-runtime.raw";
    sharelessMessage = "sandboxvm: fleet-windows VM fleet-win-fixture must not have inputDir, piDir or gcloudDir (it is shareless).";
    invalidVms = [
      {
        overrides.inputDir = "/srv/input";
        message = sharelessMessage;
      }
      {
        overrides.piDir = "/srv/pi";
        message = sharelessMessage;
      }
      {
        overrides.gcloudDir = "/srv/gcloud";
        message = sharelessMessage;
      }
      {
        overrides.fleetWindows.baseImage = "/nix/store/fake-base.raw";
        message = "sandboxvm: base image of fleet-win-fixture must not be in the Nix store.";
      }
      {
        overrides.fleetWindows.runtimeDisk = "/nix/store/fake-runtime.raw";
        message = "sandboxvm: fleetWindows.runtimeDisk of fleet-win-fixture must not be a Nix store path string; pass the derivation or package.";
      }
      {
        overrides.fleetWindows.runtimeDisk = null;
        message = "sandboxvm: fleet-windows VM fleet-win-fixture needs fleetWindows.runtimeDisk, or a pi-config input with lib.mkFleetWindowsRuntime and pkgs.pi.";
      }
      {
        overrides.sshHostPublicKey = "ssh-mldsa44-ed25519 U3ludGhldGljSHlicmlkS2V5 fleet-win-fixture";
        message = "sandboxvm: fleet-windows VM fleet-win-fixture must use an ssh-ed25519 host key.";
      }
    ];
  in
    map (failure: "fleet-windows valid fixture failed an assertion: ${failure}") (failedAssertions config)
    ++ lib.optional (config.sandboxvm.vms.fleet-win-fixture.fleetWindows.readyTimeoutSec != 210)
    "fleet-windows readyTimeoutSec does not default to 210"
    ++ lib.optional (!(services ? ${unit})) "fleet-windows main service is missing"
    ++ lib.optionals (services ? ${unit}) (
      lib.optional (!lib.hasInfix " --seccomp true " " ${execStart} ")
      "fleet-windows ExecStart lacks --seccomp true"
      ++ lib.optional (lib.length disks != 3) "fleet-windows ExecStart must attach exactly three disks"
      ++ lib.optional (!diskHasOption disks (path: path == "/var/lib/sandboxvm/fleet-windows/disk.raw") "image_type" "raw")
      "fleet-windows ExecStart lacks a raw disk.raw disk"
      ++ lib.optional (!diskHasOption disks (path: path == "/var/lib/sandboxvm/fleet-windows/test-runtime.raw") "readonly" "on")
      "fleet-windows runtime disk is missing or is not read-only"
      ++ lib.optional (!diskHasOption disks (path: path == "/run/sandboxvm-fleet-windows-hostkey/hostkey.raw") "readonly" "on")
      "fleet-windows host-key disk is missing or is not read-only"
      ++ lib.concatMap (flag:
        lib.optional (lib.hasInfix flag execStart) "fleet-windows ExecStart contains ${flag}")
      ["--fs" "shared=on" "virtiofs"]
      ++ lib.concatMap (field: needsUnits field (main.${field} or []) ["${unit}-tap.service" "${unit}-disk.service" hostkeyUnit])
      ["requires" "after"]
      ++ lib.concatMap (field:
        lib.optional ((serviceConfig.${field} or null) != hardening.${field})
        "fleet-windows main service has incorrect ${field}") (builtins.attrNames hardening)
      ++ lib.optional (serviceConfig ? RuntimeMaxSec) "fleet-windows main service specifies RuntimeMaxSec"
      ++ lib.optional (!lib.elem "/run/sandboxvm-fleet-windows-hostkey" (serviceConfig.ReadOnlyPaths or []))
      "fleet-windows main service does not allow read-only access to the host-key disk directory"
      ++ lib.optional (execWords (serviceConfig.ExecStartPost or "") == [])
      "fleet-windows main service has no readiness command"
      ++ lib.concatMap (socket:
        lib.optional (!runsRm (args:
          (lib.elem "-f" args || lib.elem "--force" args)
          && lib.elem "/run/sandboxvm-fleet-windows/${socket}" args)
        (serviceConfig.ExecStartPre or []))
        "fleet-windows ExecStartPre does not force-remove stale ${socket}")
      ["api.sock" "serial.sock"]
    )
    ++ lib.optional (lib.any (lib.hasPrefix "${unit}-virtiofsd-") (builtins.attrNames services))
    "fleet-windows has a virtiofsd service"
    ++ lib.optional (!removesFile "disk.raw" (services."${unit}-disk".serviceConfig.ExecStop or ""))
    "fleet-windows disk helper does not remove disk.raw on stop"
    ++ lib.optional (!removesFile "hostkey.raw" (services."${unit}-hostkey-disk".serviceConfig.ExecStop or ""))
    "fleet-windows host-key disk helper does not remove hostkey.raw on stop"
    ++ lib.concatMap (helper:
      lib.optional ((services.${helper}.unitConfig.StopWhenUnneeded or null) != true)
      "${helper} does not set StopWhenUnneeded=true")
    ["${unit}-disk" "${unit}-hostkey-disk"]
    ++ lib.concatMap (helper:
      lib.optional ((services.${helper}.partOf or []) != ["${unit}.service"])
      "${helper} must stop and restart with ${unit}.service")
    ["${unit}-tap" "${unit}-disk" "${unit}-hostkey-disk" "fleet-windows-ssh-host-key"]
    ++ lib.concatMap (helper: let
      cfg = services.${helper}.serviceConfig or {};
    in
      lib.optional ((cfg.Type or null) != "oneshot" || (cfg.TimeoutStartSec or null) != "20s" || (cfg.TimeoutStopSec or null) != "10s")
      "${helper} must be a bounded oneshot with 20s start and 10s stop timeouts")
    ["${unit}-tap" "${unit}-disk" "${unit}-hostkey-disk"]
    ++ lib.optional ((staging.restartIfChanged or null)
      != false
      || (staging.serviceConfig.TimeoutStartSec or null) != "10s"
      || (staging.serviceConfig.TimeoutStopSec or null) != "10s")
    "fleet-windows SSH host-key staging can restart on change or lacks the 10s start and stop timeouts"
    ++ needsUnits "host-key staging requiredBy" (staging.requiredBy or []) [hostkeyUnit]
    ++ needsUnits "host-key staging before" (staging.before or []) [hostkeyUnit]
    ++ lib.concatMap (address:
      lib.optional (!(lib.all (direction: checkDrop beforeAccept direction address) directions))
      "pi-agent-isolation forward chain must drop both directions for ${address} before any accept rule")
    ["192.168.83.20" "192.168.83.21"]
    ++ lib.optional (lib.any (direction: checkDrop forwardLines direction "192.168.83.22") directions)
    "pi-agent-isolation forward chain applies a Fleet drop rule to the non-Fleet VM"
    ++ map (failure: "mixed sandbox host failed an assertion: ${failure}") (failedAssertions hostSandbox)
    ++ lib.optional (hostSandbox.sandboxvm.vms.interactive-windows.os
      != "windows"
      || hostSandbox.sandboxvm.vms.fleet-windows.os != "fleet-windows"
      || (builtins.intersectAttrs mappedWindows mappedGuest) != mappedWindows)
    "sandboxvm/default.nix does not map interactive and Fleet Windows secrets to their own VM options"
    ++ lib.optional (lib.length (builtins.filter (rule:
          lib.elemAt (execWords rule) 1 == "/var/lib/sandboxvm")
        hostSandbox.systemd.tmpfiles.rules)
      != 1
      || !lib.elem "d /var/lib/sandboxvm 0755 root root -" hostSandbox.systemd.tmpfiles.rules)
    "interactive and Fleet Windows guests must share exactly one /var/lib/sandboxvm tmpfiles rule"
    ++ map (failure: "fleet-windows runtime fallback failed an assertion: ${failure}")
    (failedAssertions fallbackConfig)
    ++ lib.optional (!(diskHasOption fallbackDisks mockRuntimePath "image_type" "raw"
      && diskHasOption fallbackDisks mockRuntimePath "readonly" "on"))
    "fleet-windows ExecStart does not attach the mock runtime disk as raw and read-only"
    ++ lib.concatMap ({
      overrides,
      message,
    }:
      lib.optional (failedAssertions (evalFleetWindows {} overrides) != [message])
      "expected only this failed guest assertion: ${message}")
    invalidVms;

  # Evaluate the public hub, Git and recycler options and generated service
  # configuration without realizing the runtime package or loading host secrets.
  evalRecycler = evalRecyclerWith pkgs mockFleetRuntime;
  evalRecyclerWith = testPkgs: runtime: services: evalRecyclerConfigWith testPkgs runtime {inherit services;};
  evalRecyclerConfigWith = testPkgs: runtime: settings:
    (lib.evalModules {
      specialArgs = {
        pkgs = testPkgs;
        inputs = {};
      };
      modules = [
        ../modules/services/fleet-recycler.nix
        ../modules/services/fleet-git-service.nix
        ../modules/services/fleet-fv-verifier.nix
        darwinProxyPath
        commonStubs
        {
          options = {
            security.polkit = {
              enable = option types.bool false;
              extraConfig = option types.lines "";
            };
            system.stateVersion = option types.str "26.11";
          };
        }
        (lib.recursiveUpdate {
            users.users.notifyuser = {};
            services.fleetHub = {
              enable = true;
              vertexCredentialsFile = "/run/secrets/test-vertex.json";
              vertexProject = "test-proj";
              allowedModelsJson = mockModelsJson;
              workersJson = mockWorkersJson;
              allowedClientUids = [1000];
              package = runtime;
            };
          }
          settings)
      ];
    }).config;

  hubResourceViolations = let
    check = label: cfg: proxyLimits: hubTasksMax:
      requireFields "${label}/fleet-llm-proxy" proxyLimits cfg.systemd.services.fleet-llm-proxy.serviceConfig
      ++ requireFields "${label}/fleet-hub" {TasksMax = hubTasksMax;} cfg.systemd.services.fleet-hub.serviceConfig;
    overridden = evalRecycler {
      fleetHub = {
        proxyMemoryMax = "1G";
        proxyTasksMax = 128;
        hubTasksMax = 192;
      };
    };
    invalid = evalRecycler {fleetHub.proxyMemoryMax = "512MB";};
  in
    check "default" (evalRecycler {}) {
      MemoryMax = "512M";
      TasksMax = 256;
    }
    256
    ++ check "overridden" overridden {
      MemoryMax = "1G";
      TasksMax = 128;
    }
    192
    # Force only the option, so unrelated service or assertion failures cannot satisfy rejection.
    ++ lib.optional (!rejects invalid.services.fleetHub.proxyMemoryMax)
    "services.fleetHub.proxyMemoryMax accepts invalid value 512MB";

  evalStage4Services = testPkgs: services:
    (lib.evalModules {
      specialArgs.pkgs = testPkgs;
      modules = [
        ../modules/services/fleet-orchestrator.nix
        ../modules/services/fleet-fv-verifier.nix
        commonStubs
        {inherit services;}
      ];
    }).config;
  mockOrchestrator = pkgs.writeShellScriptBin "fleet-orchestrator" "exit 1";
  fvServerConfig = "/run/fleet-fv-verifier/server-config.json";
  mockFvSupervisor = pkgs.writeShellScriptBin "fleet-fv-supervisor" ''
    set -eu
    [[ $# == 3 && $1 == vm-helper-serve && $2 == --config && $3 == "$FV_TEST_CONFIG" ]]
    cat -- "$3"
  '';
  # Inject UID lookup, not the launcher. The generated scripts still resolve
  # users by name; no system account, socket or running unit is required.
  stage4ProbePkgs =
    pkgs
    // {
      coreutils = pkgs.writeShellScriptBin "id" ''
        [[ $# == 3 && $1 == -u && $2 == -- ]] || exit 1
        case "$3" in
          fleet-orchestrator) printf '%s\n' 4201 ;;
          fleet-hub) printf '%s\n' 4202 ;;
          *) exit 1 ;;
        esac
      '';
    };
  orchestratorSettings = {
    enable = true;
    package = mockOrchestrator;
    allowedClientUids = [1000];
  };
  fvSettings = {
    enable = true;
    package = mockFvSupervisor;
    vmProgram = "/run/current-system/sw/bin/qemu-system-x86_64";
    vmArgs = ["-drive" "file={input_dir}/fixture image,readonly=on" "{job_binding}" "-drive" "file={output_block}"];
  };
  evalOrchestrator = overrides: evalStage4Services pkgs {fleetOrchestrator = orchestratorSettings // overrides;};
  evalFvVerifier = overrides: evalStage4Services stage4ProbePkgs {fleetFvVerifier = fvSettings // overrides;};
  fvLauncher = (evalFvVerifier {}).systemd.services.fleet-fv-verifier.serviceConfig.ExecStart;
  stage4ServiceViolations = let
    off = evalStage4Services pkgs {};
    checkAccount = name: cfg:
      requireFields "${name} system account" {
        isSystemUser = true;
        group = name;
      } (cfg.users.users.${name} or {})
      ++ lib.optional (!(builtins.hasAttr name cfg.users.groups)) "${name}: missing system group";
    checkDisabled = name:
      lib.optional (builtins.hasAttr name off.systemd.services || builtins.hasAttr name off.users.users || builtins.hasAttr name off.users.groups)
      "${name}: disabled module creates a service or account";
    checkInvalid = module: evaluate: fields:
      lib.concatMap (field: let
        test = fields.${field};
      in
        checkFailedAssertions "${module} invalid ${field}" (evaluate {${field} = test.value;}) [
          "services.${module}: ${test.message}"
        ]) (builtins.attrNames fields);
    orchestrator = evalOrchestrator {};
    orchestratorService = orchestrator.systemd.services.fleet-orchestrator.serviceConfig or {};
    orchestratorFilters = lib.toList (orchestratorService.SystemCallFilter or []);
    orchestratorExecStart = hubSocketPath: pollIntervalMs: "${mockOrchestrator}/bin/fleet-orchestrator serve --db /var/lib/fleet-orchestrator/orchestrator.sqlite --control-socket /run/fleet-orchestrator/control.sock --allowed-uids 1000 --socket-mode 0660 --hub-socket ${hubSocketPath} --poll-ms ${toString pollIntervalMs}";
    worldAccessibleOrchestrator = evalOrchestrator {socketMode = "0666";};
    fv = evalFvVerifier {};
    fvService = fv.systemd.services.fleet-fv-verifier.serviceConfig or {};
    checkFvHardening = enableKvm: privateDevices: let
      cfg = evalFvVerifier {inherit enableKvm;};
      label = "fleet-fv-verifier service (enableKvm=${lib.boolToString enableKvm})";
    in
      checkFailedAssertions label cfg []
      ++ requireFields label {
        PrivateDevices = privateDevices;
        ProtectKernelLogs = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
      } (cfg.systemd.services.fleet-fv-verifier.serviceConfig or {});
  in
    checkFailedAssertions "Stage 4 standalone services disabled" off []
    ++ lib.concatMap checkDisabled ["fleet-orchestrator" "fleet-fv-verifier"]
    ++ checkFailedAssertions "fleet-orchestrator enabled" orchestrator []
    ++ checkAccount "fleet-orchestrator" orchestrator
    ++ requireFields "fleet-orchestrator service" {
      ExecStart = orchestratorExecStart "/run/fleet-hub/control.sock" 1000;
      User = "fleet-orchestrator";
      Group = "fleet-orchestrator";
      SupplementaryGroups = ["fleet-hub"];
      StateDirectory = "fleet-orchestrator";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "fleet-orchestrator";
      RuntimeDirectoryMode = "0750";
      NoNewPrivileges = true;
      PrivateNetwork = true;
      ProtectSystem = "strict";
      ProtectKernelLogs = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      RestrictAddressFamilies = ["AF_UNIX"];
      MemoryDenyWriteExecute = true;
      SystemCallErrorNumber = "EPERM";
      RemoveIPC = true;
      MemorySwapMax = "0";
    }
    orchestratorService
    ++ lib.optional (!lib.any (filter: builtins.isString filter && lib.trim filter != "") orchestratorFilters)
    "fleet-orchestrator service: SystemCallFilter is missing or empty"
    ++ lib.concatMap (group:
      lib.optional (!lib.elem group orchestratorFilters)
      "fleet-orchestrator service: SystemCallFilter is missing ${group}") [
      "~@privileged"
      "~@resources"
      "~@mount"
      "~@raw-io"
      "~@reboot"
      "~@module"
      "~@debug"
      "~@clock"
      "~@cpu-emulation"
      "~@obsolete"
      "~@swap"
    ]
    # Force only the option; a failed service assertion does not count as a type rejection.
    ++ lib.optional (!rejects worldAccessibleOrchestrator.services.fleetOrchestrator.socketMode)
    "services.fleetOrchestrator.socketMode accepts world-accessible value 0666"
    ++ checkInvalid "fleetOrchestrator" evalOrchestrator {
      allowedClientUids = {
        value = [];
        message = "allowedClientUids must not be empty.";
      };
      package = {
        value = null;
        message = "package must be set.";
      };
      dbPath = {
        value = "/var/lib/fleet-orchestrator-other/db.sqlite";
        message = "dbPath must be inside /var/lib/fleet-orchestrator/.";
      };
      socketPath = {
        value = "/run/fleet-orchestrator-other/control.sock";
        message = "socketPath must be inside /run/fleet-orchestrator/.";
      };
      hubSocketPath = {
        value = "/run/fleet-hub-other/control.sock";
        message = "hubSocketPath must be inside /run/fleet-hub/.";
      };
    }
    # Force only the option so failures unrelated to the interval do not satisfy rejection.
    ++ lib.concatMap (pollIntervalMs: let
      cfg = evalOrchestrator {inherit pollIntervalMs;};
    in
      lib.optional (!rejects cfg.services.fleetOrchestrator.pollIntervalMs)
      "services.fleetOrchestrator.pollIntervalMs accepts out-of-range value ${toString pollIntervalMs}") [99 60001]
    ++ lib.concatMap (pollIntervalMs: let
      hubSocketPath = "/run/fleet-hub/alternate.sock";
      cfg = evalOrchestrator {inherit hubSocketPath pollIntervalMs;};
      label = "fleet-orchestrator with pollIntervalMs=${toString pollIntervalMs}";
    in
      checkFailedAssertions label cfg []
      ++ requireFields label {ExecStart = orchestratorExecStart hubSocketPath pollIntervalMs;}
      (cfg.systemd.services.fleet-orchestrator.serviceConfig or {})) [100 60000]
    ++ checkFailedAssertions "fleet-fv-verifier enabled" fv []
    ++ checkAccount "fleet-fv-verifier" fv
    ++ requireFields "fleet-fv-verifier service" {
      User = "fleet-fv-verifier";
      Group = "fleet-fv-verifier";
      PrivateNetwork = true;
      DevicePolicy = "closed";
      DeviceAllow = ["/dev/kvm rw"];
      RuntimeDirectory = "fleet-fv-verifier";
      RuntimeDirectoryMode = "0750";
      MemoryMax = "6G";
      MemorySwapMax = "0";
      TasksMax = 256;
      OOMPolicy = "continue";
    }
    fvService
    ++ checkFvHardening true false
    ++ checkFvHardening false true
    ++ lib.concatMap (dir:
      lib.optional (!(lib.elem "fleet-fv-verifier/${dir}" (fvService.StateDirectory or [])))
      "fleet-fv-verifier: StateDirectory does not include fleet-fv-verifier/${dir}") ["state" "work"]
    ++ lib.optional (lib.elem "fleet-fv-verifier/inputs" (fvService.StateDirectory or []))
    "fleet-fv-verifier: StateDirectory unexpectedly includes fleet-fv-verifier/inputs"
    ++ lib.concatMap (tasksMax:
      lib.optional (!rejects (evalFvVerifier {inherit tasksMax;}).services.fleetFvVerifier.tasksMax)
      "services.fleetFvVerifier.tasksMax accepts out-of-range value ${toString tasksMax}") [31 4097]
    ++ checkInvalid "fleetFvVerifier" evalFvVerifier {
      package = {
        value = null;
        message = "package must be set.";
      };
      vmProgram = {
        value = null;
        message = "vmProgram must be set.";
      };
      socketPath = {
        value = "/run/fleet-fv-verifier-other/helper.sock";
        message = "socketPath must be inside /run/fleet-fv-verifier/.";
      };
    }
    ++ lib.concatMap (missing: let
      vmArgs = builtins.filter (arg: arg != missing) ["{input_dir}" "{job_binding}" "{output_block}"];
    in
      checkFailedAssertions "fleet-fv-verifier vmArgs missing ${missing}" (evalFvVerifier {inherit vmArgs;}) [
        "services.fleetFvVerifier: vmArgs must contain the {input_dir}, {job_binding} and {output_block} placeholders."
      ]) ["{input_dir}" "{job_binding}" "{output_block}"];

  mockDecisionAuthPackage = pkgs.writeShellScriptBin "fleet-decision-auth" "exit 1";
  decisionAuthConfigPath = "/etc/fleet-hub/decision-auth.json";
  restoreEpochPath = "/etc/fleet-hub/restore-epoch";
  highWaterPath = "/var/lib/fleet-hub-guard/high-water";
  decisionAuthEnv = {
    FLEET_DECISION_AUTH_BIN = "${mockDecisionAuthPackage}/bin/fleet-decision-auth";
    FLEET_DECISION_AUTH_CONFIG = decisionAuthConfigPath;
  };
  restoreEpochGuardEnv = {
    FLEET_RESTORE_EPOCH_FILE = restoreEpochPath;
    FLEET_HIGH_WATER_FILE = highWaterPath;
  };
  pinStateDirectory = "fleet-hub/pins";
  pinPath = "/var/lib/fleet-hub/pins";
  artifactPath = "/var/lib/fleet-hub/artifacts";
  hubEnvironment = cfg: cfg.systemd.services.fleet-hub.environment or {};
  hubStateDirectories = cfg: cfg.systemd.services.fleet-hub.serviceConfig.StateDirectory or [];
  omitHubEnvironment = label: cfg: keys:
    map (key: "${label}: unexpectedly exports ${key}")
    (builtins.filter (key: builtins.hasAttr key (hubEnvironment cfg)) keys);
  checkFailedAssertions = label: cfg: expected: let
    actual = failedAssertions cfg;
  in
    lib.optional (actual != expected)
    "${label}: expected failed assertions ${builtins.toJSON expected}, got ${builtins.toJSON actual}";
  checkPersistentPins = label: cfg:
    requireFields "${label} environment" {FLEET_PIN_DIR = pinPath;} (hubEnvironment cfg)
    ++ lib.optional (!lib.elem pinStateDirectory (hubStateDirectories cfg))
    "${label}: StateDirectory is missing ${pinStateDirectory}";
  checkHubReadOnlyPath = label: cfg: file:
    lib.optional (!lib.elem file (cfg.systemd.services.fleet-hub.serviceConfig.ReadOnlyPaths or []))
    "${label}: ReadOnlyPaths is missing ${file}";
  checkRestoreEpochGuard = label: cfg:
    requireFields "${label} environment" restoreEpochGuardEnv (hubEnvironment cfg)
    ++ lib.optional (!lib.elem "fleet-hub-guard" (hubStateDirectories cfg))
    "${label}: StateDirectory is missing fleet-hub-guard"
    ++ checkHubReadOnlyPath label cfg restoreEpochPath;
  checkGuardOnly = label: cfg:
    checkFailedAssertions label cfg []
    ++ checkRestoreEpochGuard label cfg
    ++ omitHubEnvironment label cfg (builtins.attrNames decisionAuthEnv);
  checkDecisionAuth = label: cfg:
    requireFields "${label} environment" decisionAuthEnv (hubEnvironment cfg)
    ++ checkHubReadOnlyPath label cfg decisionAuthConfigPath
    ++ checkRestoreEpochGuard label cfg;

  evalDecisionAuth = guardEnabled: overrides:
    evalRecycler {
      fleetHub = {
        restoreEpochGuard.enable = guardEnabled;
        decisionAuth =
          {
            enable = true;
            package = mockDecisionAuthPackage;
            configPath = decisionAuthConfigPath;
          }
          // overrides;
      };
    };
  evalGuardOnly = overrides:
    evalRecycler {
      fleetHub = {
        decisionAuth.enable = false;
        restoreEpochGuard = {enable = true;} // overrides;
      };
    };
  restoreEpochGuardViolations = let
    invalidPaths = [
      {
        label = "the same file";
        overrides.highWaterFile = restoreEpochPath;
        messages = [
          "restoreEpochGuard.restoreEpochFile and restoreEpochGuard.highWaterFile must differ."
          "restoreEpochGuard.restoreEpochFile and restoreEpochGuard.highWaterFile must be in different directories."
        ];
      }
      {
        label = "distinct files in the same directory";
        overrides = {
          restoreEpochFile = "/etc/fleet-hub/epoch";
          highWaterFile = "/etc/fleet-hub/high-water";
        };
        messages = ["restoreEpochGuard.restoreEpochFile and restoreEpochGuard.highWaterFile must be in different directories."];
      }
      {
        label = "restore epoch in the hub state directory";
        overrides.restoreEpochFile = "/var/lib/fleet-hub/restore-epoch";
        messages = ["restoreEpochGuard.restoreEpochFile must be outside /var/lib/fleet-hub."];
      }
      {
        label = "high-water mark in the hub state directory";
        overrides.highWaterFile = "/var/lib/fleet-hub/high-water";
        messages = ["restoreEpochGuard.highWaterFile must be outside /var/lib/fleet-hub."];
      }
      {
        # Use a different parent from the default high-water file so only the
        # writable-tree restriction can reject this path.
        label = "restore epoch in the guard state directory";
        overrides.restoreEpochFile = "/var/lib/fleet-hub-guard/copy/restore-epoch";
        messages = ["restoreEpochGuard.restoreEpochFile must be outside /var/lib/fleet-hub-guard and /run/fleet-hub."];
      }
      {
        label = "restore epoch in the hub runtime directory";
        overrides.restoreEpochFile = "/run/fleet-hub/restore-epoch";
        messages = ["restoreEpochGuard.restoreEpochFile must be outside /var/lib/fleet-hub-guard and /run/fleet-hub."];
      }
    ];
  in
    checkGuardOnly "hub restore epoch guard without decision auth" (evalGuardOnly {})
    ++ checkFailedAssertions "hub decision auth without restore epoch guard" (evalDecisionAuth false {}) [
      "services.fleetHub: decisionAuth.enable requires restoreEpochGuard.enable."
    ]
    ++ lib.concatMap ({
      label,
      overrides,
      messages,
    }:
      checkFailedAssertions "hub restore epoch guard with ${label}" (evalGuardOnly overrides)
      (map (message: "services.fleetHub: ${message}") messages))
    invalidPaths;

  stage3BHubViolations = let
    pins = enableArtifacts: enablePersistentPins: overrides:
      evalRecycler {
        fleetHub = {inherit enableArtifacts enablePersistentPins;} // overrides;
        fleetGitService = {
          enable = enableArtifacts;
          package = mockFleetRuntime;
        };
      };
    pinsOn = pins true true {};
    pinsOff = pins true false {};
    pinsCustom = pins true true {maxPinBytes = 104857600;};
    tmpfsMounts = builtins.filter (mount: (mount.type or null) == "tmpfs") pinsOn.systemd.mounts;
    coversPins = mount: let
      path = mount.where or null;
    in
      path != null && lib.hasPrefix "${lib.removeSuffix "/" path}/" "${pinPath}/";
    authOn = evalDecisionAuth true {};
    invalidAuth = [
      {
        overrides.package = null;
        message = "decisionAuth.enable requires decisionAuth.package.";
      }
      {
        overrides.configPath = null;
        message = "decisionAuth.enable requires decisionAuth.configPath.";
      }
      {
        overrides.configPath = "/var/lib/fleet-hub/decision-auth.json";
        message = "decisionAuth.configPath must be outside /var/lib/fleet-hub.";
      }
    ];
  in
    checkFailedAssertions "hub persistent pins enabled" pinsOn []
    ++ checkPersistentPins "hub persistent pins enabled" pinsOn
    ++ requireFields "services.fleetHub default options" {maxPinBytes = 536870912;} pinsOn.services.fleetHub
    ++ requireFields "hub persistent pins default environment" {FLEET_MAX_PIN_BYTES = "536870912";} (hubEnvironment pinsOn)
    ++ checkFailedAssertions "hub persistent pins with custom maxPinBytes" pinsCustom []
    ++ requireFields "hub persistent pins custom environment" {FLEET_MAX_PIN_BYTES = "104857600";} (hubEnvironment pinsCustom)
    ++ requireFields "hub artifact staging environment" {FLEET_ARTIFACT_DIR = artifactPath;} (hubEnvironment pinsOn)
    ++ lib.optional (!lib.any (mount: (mount.where or null) == artifactPath) tmpfsMounts)
    "hub persistent pins enabled: artifact tmpfs is not mounted at ${artifactPath}"
    ++ lib.optional (lib.any coversPins tmpfsMounts)
    "hub persistent pins enabled: ${pinPath} is covered by a tmpfs mount"
    ++ checkFailedAssertions "hub persistent pins enabled without artifacts" (pins false true {}) [
      "services.fleetHub: enablePersistentPins requires enableArtifacts = true."
    ]
    ++ checkFailedAssertions "hub persistent pins disabled with artifacts" pinsOff []
    ++ omitHubEnvironment "hub persistent pins disabled with artifacts" pinsOff ["FLEET_PIN_DIR" "FLEET_MAX_PIN_BYTES"]
    ++ lib.optional (lib.elem pinStateDirectory (hubStateDirectories pinsOff))
    "hub persistent pins disabled with artifacts: StateDirectory unexpectedly includes ${pinStateDirectory}"
    ++ checkFailedAssertions "hub decision auth enabled" authOn []
    ++ checkDecisionAuth "hub decision auth enabled" authOn
    ++ lib.concatMap ({
      overrides,
      message,
    }:
      checkFailedAssertions "hub decision auth invalid ${lib.concatStringsSep ", " (builtins.attrNames overrides)}"
      (evalDecisionAuth true overrides) ["services.fleetHub: ${message}"])
    invalidAuth;

  orchestratorProbeRuntime = pkgs.writeShellScriptBin "fleet-hub" ''
    printf '%s\n' "''${FLEET_ORCHESTRATOR_UIDS-unset}"
  '';
  hubOrchestratorFixture = users:
    evalRecyclerWith stage4ProbePkgs orchestratorProbeRuntime {fleetHub.orchestratorUsers = users;};
  stage4HubExec = cfg: cfg.systemd.services.fleet-hub.serviceConfig.ExecStart;
  hubOrchestratorLauncher = stage4HubExec (hubOrchestratorFixture ["fleet-orchestrator"]);
  stage4HubViolations = let
    hubWithFv = {
      enableArtifacts ? true,
      enableVerifier ? true,
      declareVerifierGroup ? true,
      enableHelper ? false,
      hubTimeoutMs ? null,
      socketPath ? "/run/fleet-fv-verifier/fixture.sock",
    }:
      evalRecyclerConfigWith pkgs mockFleetRuntime ({
          services.fleetHub = {
            inherit enableArtifacts;
            fvVerifier =
              {
                enable = enableVerifier;
                inherit socketPath;
                sourceId = "fixture-verifier";
              }
              // lib.optionalAttrs (hubTimeoutMs != null) {timeoutMs = hubTimeoutMs;};
          };
          services.fleetFvVerifier = lib.mkIf enableHelper (fvSettings // {timeoutMs = 600000;});
          services.fleetGitService = {
            enable = enableArtifacts;
            package = mockFleetRuntime;
          };
        }
        // lib.optionalAttrs declareVerifierGroup {users.groups.fleet-fv-verifier = {};});
    fvOn = hubWithFv {};
    fvOff = hubWithFv {
      enableVerifier = false;
      declareVerifierGroup = false;
    };
    hubGroups = cfg: cfg.systemd.services.fleet-hub.serviceConfig.SupplementaryGroups or [];
    fvEnv = {
      FLEET_FV_VERIFIER_SOCKET = "/run/fleet-fv-verifier/fixture.sock";
      FLEET_FV_VERIFIER_SOURCE_ID = "fixture-verifier";
      FLEET_FV_VERIFIER_TIMEOUT_MS = "720000";
    };
    asRecycler = {
      workerId = "fixture-worker";
      unit = "sandboxvm-fixture-worker.service";
      recyclerUnit = "fleet-recycler@fixture-worker.service";
      user = "fixture-recycler";
    };
    allowedWithRecycler = evalRecycler {
      fleetHub = {
        recyclers = [asRecycler];
        orchestratorUsers = ["fleet-orchestrator"];
      };
    };
    rejectOverlap = user:
      checkFailedAssertions "hub orchestrator/recycler authorization overlap: ${user}" (evalRecycler {
        fleetHub = {
          recyclers = [asRecycler];
          orchestratorUsers = [user];
        };
      }) ["services.fleetHub: orchestratorUsers must not include a recycler user, fleet-operator, fleet-hub or root."];
    rejectWritableDir = dir:
      checkFailedAssertions "hub decisionAuth.configPath under ${dir}"
      (evalDecisionAuth true {configPath = "${dir}/fixture-configPath";}) [
        "services.fleetHub: decisionAuth.configPath must be outside /var/lib/fleet-hub-guard and /run/fleet-hub."
      ];
  in
    checkFailedAssertions "hub with an orchestrator UID source" (hubOrchestratorFixture ["fleet-orchestrator"]) []
    ++ checkFailedAssertions "hub with no orchestrator UID sources" (hubOrchestratorFixture []) []
    ++ lib.optional (hubOrchestratorLauncher == "${orchestratorProbeRuntime}/bin/fleet-hub")
    "hub with an orchestrator UID source must start through its launcher"
    ++ checkFailedAssertions "hub with distinct recycler and orchestrator users" allowedWithRecycler []
    ++ lib.concatMap rejectOverlap ["fleet-hub" "root" "fleet-operator" "fixture-recycler"]
    ++ checkFailedAssertions "hub FV verifier enabled with artifacts" fvOn []
    ++ requireFields "hub FV verifier" fvEnv (hubEnvironment fvOn)
    ++ checkFailedAssertions "hub FV timeout equals helper timeout" (hubWithFv {
      enableHelper = true;
      declareVerifierGroup = false;
      hubTimeoutMs = 600000;
    }) ["services.fleetHub: fvVerifier.timeoutMs must be greater than services.fleetFvVerifier.timeoutMs."]
    ++ checkFailedAssertions "hub FV timeout exceeds helper timeout by 1ms" (hubWithFv {
      enableHelper = true;
      declareVerifierGroup = false;
      hubTimeoutMs = 600001;
    }) []
    ++ lib.optional (!(lib.elem "fleet-fv-verifier" (hubGroups fvOn)))
    "hub FV verifier enabled: missing supplementary group fleet-fv-verifier"
    ++ checkFailedAssertions "hub FV verifier disabled with artifacts" fvOff []
    ++ omitHubEnvironment "hub FV verifier disabled" fvOff (builtins.attrNames fvEnv)
    ++ lib.optional (lib.elem "fleet-fv-verifier" (hubGroups fvOff))
    "hub FV verifier disabled: unexpectedly has supplementary group fleet-fv-verifier"
    ++ checkFailedAssertions "hub FV verifier enabled without artifacts" (hubWithFv {enableArtifacts = false;}) [
      "services.fleetHub: fvVerifier.enable requires enableArtifacts = true."
    ]
    ++ checkFailedAssertions "hub FV verifier enabled without its group" (hubWithFv {declareVerifierGroup = false;}) [
      "services.fleetHub: fvVerifier.enable requires the fleet-fv-verifier group (enable services.fleetFvVerifier or declare users.groups.fleet-fv-verifier)."
    ]
    ++ lib.concatMap (socketPath:
      checkFailedAssertions "hub FV verifier socket outside runtime directory: ${socketPath}" (hubWithFv {inherit socketPath;}) [
        "services.fleetHub: fvVerifier.socketPath must be inside /run/fleet-fv-verifier/."
      ]) ["/tmp/helper.sock" "/run/fleet-fv-verifier-other/helper.sock"]
    ++ lib.concatMap rejectWritableDir ["/var/lib/fleet-hub-guard" "/run/fleet-hub"];

  linux = {
    enable = true;
    workerId = "fleet-linux";
    vmName = "fleet-fixture";
    notifyUser = "notifyuser";
  };
  windows = {
    enable = true;
    workerId = "fleet-windows";
  };
  recyclerModes = {
    dual = evalRecycler {fleetRecycler = linux // {inherit windows;};};
    linuxOnly = evalRecycler {fleetRecycler = linux // {windows.enable = false;};};
    windowsOnly = evalRecycler {
      fleetRecycler = {
        enable = false;
        inherit windows;
      };
    };
  };

  recyclerViolations = let
    inherit (recyclerModes) dual linuxOnly windowsOnly;
    hubEnv = config: config.systemd.services.fleet-hub.environment or {};
    dualServices = dual.systemd.services;
    dualSockets = dual.systemd.sockets;
    linuxVmUnit = "microvm@fleet-fixture.service";
    windowsVmUnit = "sandboxvm-fleet-windows.service";
    linuxSocketPath = "/run/fleet-vm-restart.sock";
    windowsSocketPath = "/run/fleet-vm-restart-windows.sock";
    checkSocket = name: path: group: let
      socket = dualSockets.${name} or {};
      socketConfig = socket.socketConfig or {};
      # NixOS emits both forms as ListenStream directives, in this order.
      streams =
        lib.foldl' (paths: stream:
          if stream == ""
          then []
          else paths ++ [stream])
        [] (lib.toList (socketConfig.ListenStream or []))
        ++ (socket.listenStreams or []);
    in
      lib.optional (!(dualSockets ? ${name})) "dual recycler: ${name}.socket is missing"
      ++ lib.optional (streams != [path]) "dual recycler: ${name}.socket has incorrect ListenStream"
      ++ requireFields "dual recycler ${name}.socket" {
        Accept = true;
        SocketGroup = group;
        SocketMode = "0660";
        RemoveOnStop = true;
      }
      socketConfig
      ++ lib.concatMap (field:
        lib.optional (!bounded (socketConfig.${field} or null))
        "dual recycler: ${name}.socket ${field} is not an integer in 1..32")
      ["Backlog" "MaxConnections"];
    checkRestart = name: target: otherTarget: let
      serviceConfig = dualServices.${name}.serviceConfig or {};
      commands = map execWords (lib.toList (serviceConfig.ExecStart or []));
      runs = executable: argv: argv != [] && builtins.baseNameOf (builtins.head argv) == executable;
      restartArgs = argv:
        if runs "systemctl" argv
        then lib.drop (1 + lib.length (takeWhile (word: !lib.elem word ["restart" "try-restart"]) argv)) argv
        else [];
    in
      lib.optional (!(dualServices ? ${name})) "dual recycler: ${name}.service is missing"
      ++ requireFields "dual recycler ${name}.service" {
        TimeoutStartSec = 320;
        TimeoutStopSec = 5;
      }
      serviceConfig
      ++ lib.optional (!(lib.any (argv: lib.elem target (restartArgs argv)) commands))
      "dual recycler: ${name}.service ExecStart does not restart ${target}"
      ++ lib.optional (lib.any (lib.elem otherTarget) commands)
      "dual recycler: ${name}.service ExecStart references ${otherTarget}"
      ++ lib.optional (!(lib.any (argv: runs "echo" argv && builtins.tail argv == ["ok"]) commands))
      "dual recycler: ${name}.service ExecStart lacks echo ok";
    checkRecycler = name: worker: target: path: otherPath: let
      service = dualServices.${name} or {};
      serviceConfig = service.serviceConfig or {};
      notify = "${name}-notify";
    in
      lib.optional (!(dualServices ? ${name})) "dual recycler: ${name}.service is missing"
      ++ requireFields "dual recycler ${name}.service" {
        User = name;
        Group = name;
        SupplementaryGroups = ["fleet-hub"];
        ProtectProc = "invisible";
        ProcSubset = "pid";
        PrivateIPC = true;
      }
      serviceConfig
      ++ lib.optional ((serviceConfig.PrivatePIDs or false) == true)
      "dual recycler: ${name}.service must not set PrivatePIDs (PID 1 drops early SIGTERM)"
      ++ lib.optional (!(lib.elem "-${otherPath}" (serviceConfig.InaccessiblePaths or [])))
      "dual recycler: ${name}.service does not hide ${otherPath}"
      ++ requireFields "dual recycler ${name}.service environment" {
        FLEET_RECYCLER_WORKER = worker;
        FLEET_RECYCLER_UNIT = target;
        FLEET_RECYCLER_RESTART_SOCKET = path;
      } (service.environment or {})
      ++ lib.optional (!(lib.elem "${notify}.service" (service.onFailure or [])))
      "dual recycler: ${name}.service onFailure lacks ${notify}.service"
      ++ lib.optional (!(dualServices ? ${notify})) "dual recycler: ${notify}.service is missing";
    windowsGroup = dual.users.groups.fleet-recycler-windows or {};
    dualSystemctl = (hubEnv dual).FLEET_SYSTEMCTL_BIN or null;
    linuxRecycler = {
      workerId = "fleet-linux";
      unit = linuxVmUnit;
      recyclerUnit = "fleet-recycler.service";
      user = "fleet-recycler";
    };
    windowsRecycler = {
      workerId = "fleet-windows";
      unit = windowsVmUnit;
      recyclerUnit = "fleet-recycler-windows.service";
      user = "fleet-recycler-windows";
    };
    hubWithRecyclers = recyclers: evalRecycler {fleetHub = {inherit recyclers;};};
    duplicateMessages = {
      workerId = "services.fleetHub: recyclers must not repeat a workerId.";
      unit = "services.fleetHub: recyclers must not repeat a unit.";
      recyclerUnit = "services.fleetHub: recyclers must not repeat a recyclerUnit.";
      user = "services.fleetHub: recyclers must not repeat a user.";
    };
    invalid = {
      "duplicate worker IDs" = {
        fleetRecycler =
          linux
          // {
            workerId = "same";
            windows = windows // {workerId = "same";};
          };
      };
      # Keep Linux disabled so its assertions cannot satisfy either case.
      "Windows recycler without a worker ID" = {
        fleetRecycler = {
          enable = false;
          windows = windows // {workerId = null;};
        };
      };
      "Windows recycler without the hub" = {
        fleetRecycler = {
          enable = false;
          inherit windows;
        };
        fleetHub.enable = false;
      };
    };
  in
    lib.concatMap (name:
      map (message: "${name} recycler fixture failed an assertion: ${message}")
      (failedAssertions recyclerModes.${name}))
    ["dual" "linuxOnly" "windowsOnly"]
    ++ requireFields "dual recycler hub environment" {
      FLEET_RECYCLER_WORKERS = "fleet-linux=microvm@fleet-fixture.service,fleet-windows=sandboxvm-fleet-windows.service";
      FLEET_RECYCLER_UNITS = "fleet-linux=fleet-recycler.service,fleet-windows=fleet-recycler-windows.service";
    } (hubEnv dual)
    ++ lib.optional (!(builtins.isString dualSystemctl && dualSystemctl != ""))
    "dual recycler hub environment: FLEET_SYSTEMCTL_BIN is not set"
    ++ checkSocket "fleet-vm-restart" linuxSocketPath "fleet-recycler"
    ++ checkSocket "fleet-vm-restart-windows" windowsSocketPath "fleet-recycler-windows"
    ++ checkRestart "fleet-vm-restart@" linuxVmUnit windowsVmUnit
    ++ checkRestart "fleet-vm-restart-windows@" windowsVmUnit linuxVmUnit
    ++ checkRecycler "fleet-recycler" "fleet-linux" linuxVmUnit linuxSocketPath windowsSocketPath
    ++ checkRecycler "fleet-recycler-windows" "fleet-windows" windowsVmUnit windowsSocketPath linuxSocketPath
    ++ lib.optional (!(dual.users.users ? fleet-recycler-windows))
    "dual recycler: fleet-recycler-windows user is missing"
    ++ lib.optional (!(dual.users.groups ? fleet-recycler-windows))
    "dual recycler: fleet-recycler-windows group is missing"
    ++ lib.optional (lib.elem "fleet-recycler" (windowsGroup.members or []))
    "dual recycler: fleet-recycler is a member of the fleet-recycler-windows group"
    ++ requireFields "Linux-only recycler hub environment" {
      FLEET_RECYCLER_WORKERS = "fleet-linux=microvm@fleet-fixture.service";
    } (hubEnv linuxOnly)
    ++ lib.optional ((hubEnv linuxOnly) ? FLEET_RECYCLER_UNITS)
    "Linux-only recycler unexpectedly sets FLEET_RECYCLER_UNITS"
    ++ lib.optional (linuxOnly.systemd.services ? fleet-recycler-windows)
    "Linux-only recycler unexpectedly defines fleet-recycler-windows.service"
    ++ lib.optional (linuxOnly.systemd.sockets ? fleet-vm-restart-windows)
    "Linux-only recycler unexpectedly defines fleet-vm-restart-windows.socket"
    ++ lib.optional (linuxOnly.systemd.services ? "fleet-vm-restart-windows@")
    "Linux-only recycler unexpectedly defines fleet-vm-restart-windows@.service"
    ++ requireFields "Windows-only recycler hub environment" {
      FLEET_RECYCLER_WORKERS = "fleet-windows=sandboxvm-fleet-windows.service";
      FLEET_RECYCLER_UNITS = "fleet-windows=fleet-recycler-windows.service";
    } (hubEnv windowsOnly)
    ++ lib.optional (!(windowsOnly.systemd.services ? fleet-recycler-windows))
    "Windows-only recycler lacks fleet-recycler-windows.service"
    ++ lib.optional (!(windowsOnly.systemd.sockets ? fleet-vm-restart-windows))
    "Windows-only recycler lacks fleet-vm-restart-windows.socket"
    ++ lib.optional (windowsOnly.systemd.services ? fleet-recycler)
    "Windows-only recycler unexpectedly defines fleet-recycler.service"
    ++ lib.optional (windowsOnly.systemd.sockets ? fleet-vm-restart)
    "Windows-only recycler unexpectedly defines fleet-vm-restart.socket"
    ++ lib.optional (failedAssertions (hubWithRecyclers [linuxRecycler windowsRecycler]) != [])
    "direct hub configuration rejects two unique recyclers"
    ++ lib.concatMap (field: let
      duplicate = windowsRecycler // {${field} = linuxRecycler.${field};};
    in
      lib.optional (failedAssertions (hubWithRecyclers [linuxRecycler duplicate]) != [duplicateMessages.${field}])
      "expected only this failed hub assertion: ${duplicateMessages.${field}}")
    (builtins.attrNames duplicateMessages)
    ++ lib.concatMap (name:
      lib.optional (failedAssertions (evalRecycler invalid.${name}) == [])
      "recycler fixture did not reject ${name} with a failed assertion")
    (builtins.attrNames invalid);

  linux2RecyclerConfig = {
    workerId = "fleet-linux-2";
    vmName = "fleet-linux-2";
  };
  evalTemplatedRecycler = instances: legacy:
    evalRecycler {fleetRecycler = legacy // {inherit instances;};};
  templatedRecycler = evalTemplatedRecycler {linux-2 = linux2RecyclerConfig;} (linux // {inherit windows;});
  templatedRecyclerViolations = let
    cfg = templatedRecycler;
    service = cfg.systemd.services."fleet-recycler@linux-2" or {};
    helper = cfg.systemd.services."fleet-vm-restart-linux-2@" or {};
    socket = cfg.systemd.sockets.fleet-vm-restart-linux-2 or {};
    socketPath = "/run/fleet-vm-restart-linux-2.sock";
    account = "fleet-recycler-linux-2";
    streamDirectives = lib.toList (socket.socketConfig.ListenStream or []) ++ (socket.listenStreams or []);
    listenStreams =
      lib.foldl' (paths: stream:
        if stream == ""
        then []
        else paths ++ [stream]) []
      streamDirectives;
    hidden = serviceName: cfg.systemd.services.${serviceName}.serviceConfig.InaccessiblePaths or [];
    hubEntries = lib.filter (r: r.workerId == "fleet-linux-2") cfg.services.fleetHub.recyclers;
    hubUnits = lib.splitString "," (cfg.systemd.services.fleet-hub.environment.FLEET_RECYCLER_UNITS or "");
    requireRejection = label: expected: tested:
      lib.optional (!(lib.elem expected (failedAssertions tested))) "templated recycler did not reject ${label} with: ${expected}";
    named = name: legacy: evalTemplatedRecycler {${name} = linux2RecyclerConfig;} legacy;
    instanceNameCheck = name:
      requireRejection "instance name ${name}"
      ''services.fleetRecycler: instance name ${builtins.toJSON name} must match [a-z0-9][a-z0-9-]{0,15}.''
      (named name linux);
    evalHubPair = secondUnit:
      evalRecycler {
        fleetHub.recyclers = [
          {
            workerId = "fleet-linux-2";
            unit = "microvm@fleet-linux-2.service";
            recyclerUnit = "fleet-recycler@linux-2.service";
            user = "fleet-recycler-linux-2";
          }
          {
            workerId = "fleet-linux-3";
            unit = "microvm@fleet-linux-3.service";
            recyclerUnit = secondUnit;
            user = "fleet-recycler-linux-3";
          }
        ];
      };
  in
    map (message: "valid templated recycler failed an assertion: ${message}") (failedAssertions cfg)
    ++ requireFields "templated recycler service" {
      User = account;
      Group = account;
    } (service.serviceConfig or {})
    ++ requireFields "templated recycler environment" {
      FLEET_RECYCLER_WORKER = "fleet-linux-2";
      FLEET_RECYCLER_UNIT = "microvm@fleet-linux-2.service";
      FLEET_RECYCLER_RESTART_SOCKET = socketPath;
    } (service.environment or {})
    ++ lib.optional (listenStreams != [socketPath]) "templated restart socket must listen exclusively on ${socketPath}"
    ++ requireFields "templated restart socket" {
      Accept = true;
      SocketMode = "0660";
      SocketGroup = account;
    } (socket.socketConfig or {})
    ++ lib.optional (!(cfg.systemd.services ? "fleet-vm-restart-linux-2@")) "templated restart socket lacks its instance helper service"
    ++ lib.optional (!(lib.any (command:
      lib.elem "try-restart" (execWords command)
      && lib.last (execWords command) == "microvm@fleet-linux-2.service") (lib.toList (helper.serviceConfig.ExecStart or []))))
    "templated restart helper does not target microvm@fleet-linux-2.service"
    ++ requireFields "templated recycler system user" {
      isSystemUser = true;
      group = account;
    } (cfg.users.users.${account} or {})
    ++ lib.optional (!(cfg.users.groups ? ${account})) "templated recycler lacks its dedicated group"
    ++ lib.optional (!(lib.elem "-/run/fleet-vm-restart.sock" (hidden "fleet-recycler@linux-2")))
    "templated recycler does not hide the legacy Linux restart socket"
    ++ lib.optional (!(lib.elem "-/run/fleet-vm-restart-linux-2.sock" (hidden "fleet-recycler")))
    "legacy Linux recycler does not hide the templated restart socket"
    ++ lib.optional (map (r: r.recyclerUnit) hubEntries != ["fleet-recycler@linux-2.service"])
    "hub must configure exactly one fleet-linux-2 recycler mapped to fleet-recycler@linux-2.service"
    ++ lib.optional (!(lib.elem "fleet-linux-2=fleet-recycler@linux-2.service" hubUnits))
    "hub environment lacks the fleet-linux-2 recycler unit mapping"
    ++ lib.optional (!cfg.security.polkit.enable) "templated recycler polkit deny rule is not enabled"
    ++ requireRejection "a workerId shared with the legacy recycler"
    "services.fleetRecycler: workerId, windows.workerId, darwin.workerId and instances.<name>.workerId must differ."
    (evalTemplatedRecycler {linux-2 = linux2RecyclerConfig // {inherit (linux) workerId;};} linux)
    ++ requireRejection "a VM unit shared with the legacy recycler"
    "services.fleetRecycler: every recycler, including instances, must restart a different VM unit."
    (evalTemplatedRecycler {linux-2 = linux2RecyclerConfig // {inherit (linux) vmName;};} linux)
    ++ lib.optional (failedAssertions (named "abcdefghijklmnop" linux) != []) "templated recycler rejects a valid 16-character instance name"
    ++ instanceNameCheck "abcdefghijklmnopq"
    # The hub's unit type rejects uppercase before all assertions can be forced.
    ++ lib.optional (!rejects (named "Linux-2" linux).services.fleetHub.recyclers)
    "hub accepted the recycler unit generated by an uppercase instance name"
    ++ lib.optional (failedAssertions (named "windows" linux) != []) "instance windows should be allowed when the legacy Windows recycler is off"
    ++ requireRejection "the name windows with the legacy Windows recycler enabled"
    ''services.fleetRecycler: instance name "windows" collides with the enabled recycler of that name.''
    (named "windows" (linux // {inherit windows;}))
    ++ lib.optional (failedAssertions (evalHubPair "fleet-recycler@linux-3.service") != []) "hub rejects distinct templated recycler units"
    ++ lib.optional (failedAssertions (evalHubPair "fleet-recycler@linux-2.service")
      != [
        "services.fleetHub: recyclers must not repeat a recyclerUnit."
      ]) "hub did not reject a duplicate templated recyclerUnit with its uniqueness assertion";

  darwinUnit = "sandboxvm-fleet-darwin.service";
  darwinProxyName = "sandboxvm-fleet-darwin";
  darwinKnownHosts = "/run/fleet-darwin-vm/known_hosts";
  darwinSocket = "/run/fleet-darwin-vm/vsock.sock";
  darwinProxyFixture = {
    enable = true;
    hostAlias = "darwin-host.fixture";
    hostPublicKey = windowsVm.sshHostPublicKey;
    workerPublicKey = darwinVmKeys.darwinWorker;
    vmctlKeyFile = "/run/secrets/fixture-vmctl-key";
    relayKeyFile = "/run/secrets/fixture-relay-key";
  };
  evalDarwinProxy = evalDarwinProxyWith pkgs;
  evalDarwinProxyWith = testPkgs: settings:
    lib.evalModules {
      specialArgs = {
        pkgs = testPkgs;
        utils = defaultUtils;
      };
      modules = [darwinProxyPath commonStubs {services.fleetDarwinProxy = settings;}];
    };
  darwinProxy = (evalDarwinProxy darwinProxyFixture).config;
  darwinProxyService = darwinProxy.systemd.services.${darwinProxyName} or {};
  darwinProxySsh = darwinProxy.services.fleetDarwinProxy.sshBin;
  darwinProxyViolations = let
    disabled = (evalDarwinProxy {}).config;
    cfg = darwinProxy.services.fleetDarwinProxy;
    service = darwinProxyService.serviceConfig or {};
    invalid = {
      "null worker public key" = {workerPublicKey = null;};
      "invalid worker public key" = {workerPublicKey = "ssh-rsa AAAA";};
      "null VM-control credential file" = {vmctlKeyFile = null;};
      "null relay credential file" = {relayKeyFile = null;};
      "shared credential file" = {relayKeyFile = darwinProxyFixture.vmctlKeyFile;};
      "leading dash in hostAlias" = {hostAlias = "-darwin-host";};
      "129-character hostAlias" = {hostAlias = lib.concatStrings (lib.replicate 129 "a");};
      "non-ed25519 hostPublicKey" = {hostPublicKey = "ssh-rsa AAAA";};
      "multiline hostPublicKey" = {hostPublicKey = darwinProxyFixture.hostPublicKey + "\nsecond line";};
      "invalid vmctlUser" = {vmctlUser = "-vmctl";};
      "invalid relayUser" = {relayUser = "-relay";};
      "invalid guestUser" = {guestUser = "-guest";};
      "shared vmctl and relay user" = {
        vmctlUser = "shared";
        relayUser = "shared";
      };
      "readyTimeoutSec below minimum" = {readyTimeoutSec = 9;};
      "readyTimeoutSec above maximum" = {readyTimeoutSec = 221;};
    };
    validBoundary = readyTimeoutSec: let
      cfg = (evalDarwinProxy (darwinProxyFixture // {inherit readyTimeoutSec;})).config;
    in
      lib.optional (failedAssertions cfg != []) "Darwin proxy rejects valid readyTimeoutSec=${toString readyTimeoutSec}"
      ++ requireFields "Darwin proxy timeout boundary ${toString readyTimeoutSec}" {
        TimeoutStopSec = "20s";
        TimeoutStartSec = "${toString (readyTimeoutSec + 30)}s";
      }
      cfg.systemd.services.${darwinProxyName}.serviceConfig;
    storeContextPath = builtins.appendContext "/run/secrets/context-fixture" (builtins.getContext "${pkgs.emptyDirectory}");
    user = darwinProxy.users.users.fleet-darwin-vm or {};
  in
    lib.optional (disabled.systemd.services ? ${darwinProxyName}) "disabled Darwin proxy defines a systemd unit"
    ++ lib.optional (disabled.users.users ? fleet-darwin-vm) "disabled Darwin proxy defines a user"
    ++ lib.optional (disabled.users.groups ? fleet-hub-darwin) "disabled Darwin proxy defines a group"
    ++ map (message: "enabled Darwin proxy failed an assertion: ${message}") (failedAssertions darwinProxy)
    ++ requireFields "enabled Darwin proxy default" {
      vmctlUser = "fleet-darwin-vmctl";
      relayUser = "fleet-darwin-relay";
      guestUser = "fleet-worker";
      readyTimeoutSec = 210;
      knownHostsPath = darwinKnownHosts;
      vsockSocketPath = darwinSocket;
    }
    cfg
    ++ lib.concatMap (field:
      lib.optional (!((evalDarwinProxy {}).options.services.fleetDarwinProxy.${field}.readOnly or false))
      "Darwin proxy ${field} is not read-only") ["knownHostsPath" "vsockSocketPath" "sshBin"]
    ++ lib.optional (!(lib.hasPrefix "${builtins.storeDir}/" (toString darwinProxySsh)
      && (builtins.baseNameOf (toString darwinProxySsh)
        == "fleet-darwin-ssh"
        || lib.hasSuffix "-fleet-darwin-ssh" (builtins.baseNameOf (toString darwinProxySsh)))))
    "Darwin proxy sshBin is not a pinned fleet-darwin-ssh executable"
    ++ requireFields "Darwin proxy system account" {
      isSystemUser = true;
      group = "fleet-hub-darwin";
    }
    user
    ++ lib.optional (builtins.baseNameOf (toString (user.shell or "")) != "nologin") "Darwin proxy account lacks a nologin shell"
    ++ lib.optional (!(darwinProxy.users.groups ? fleet-hub-darwin)) "Darwin proxy lacks fleet-hub-darwin group"
    ++ requireFields "Darwin proxy unit" {restartIfChanged = false;} darwinProxyService
    ++ requireFields "Darwin proxy unit" {
      User = "fleet-darwin-vm";
      Group = "fleet-hub-darwin";
      Type = "notify";
      NotifyAccess = "main";
      Restart = "no";
      RuntimeDirectory = "fleet-darwin-vm";
      RuntimeDirectoryMode = "0750";
      TimeoutStopSec = "20s";
      TimeoutStartSec = "240s";
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      UMask = "0027";
      SystemCallFilter = ["@system-service"];
      RemoveIPC = true;
      MemorySwapMax = "0";
      KillMode = "mixed";
    }
    service
    ++ requireFields "Darwin recovery timer" {
      OnActiveSec = "5min";
      OnUnitInactiveSec = "5min";
    }
    darwinProxy.systemd.timers.sandboxvm-fleet-darwin-recovery.timerConfig
    ++ lib.optional (!(lib.all (entry: lib.elem entry (service.LoadCredential or [])) [
      "vmctl-key:${darwinProxyFixture.vmctlKeyFile}"
      "relay-key:${darwinProxyFixture.relayKeyFile}"
    ])) "Darwin proxy unit lacks its separate VM-control and relay credentials"
    ++ lib.optional ((service.ExecStopPost or []) == [] && (darwinProxyService.postStop or "") == "")
    "Darwin proxy unit has no ExecStopPost cleanup"
    ++ lib.concatMap validBoundary [10 220]
    ++ lib.optional (failedAssertions (evalDarwinProxy (removeAttrs darwinProxyFixture ["workerPublicKey"])).config == [])
    "Darwin proxy does not reject a missing worker public key"
    ++ lib.concatMap (label: let
      cfg = (evalDarwinProxy (darwinProxyFixture // invalid.${label})).config;
    in
      lib.optional (failedAssertions cfg == []) "Darwin proxy did not reject ${label} with an assertion")
    (builtins.attrNames invalid)
    ++ lib.concatMap (field:
      lib.concatMap (path: let
        cfg = (evalDarwinProxy (darwinProxyFixture // {${field} = path;})).config;
      in
        lib.optional (!rejects cfg.services.fleetDarwinProxy.${field})
        "Darwin proxy ${field} accepts a store path or a path with store context")
      ["${builtins.storeDir}/darwin-credential-fixture" storeContextPath]) ["vmctlKeyFile" "relayKeyFile"];

  proxyToolPackage = pkgs.runCommand "fleet-proxy-behavior-stubs" {} ''
    mkdir -p "$out/bin"
    for tool in ssh ssh-keygen socat systemd-notify systemctl; do
      { printf '#!%s/bin/python3\n' ${pkgs.python3}; cat ${./fixtures/pi-config-darwin/proxy-tools.py}; } > "$out/bin/$tool"
      chmod 0755 "$out/bin/$tool"
    done
  '';
  proxyBehaviorPkgs =
    pkgs
    // {
      openssh = proxyToolPackage;
      socat = proxyToolPackage;
      systemd = proxyToolPackage;
    };
  proxyBehaviorSettings =
    darwinProxyFixture
    // {
      runtimeDir = "/fleet-proxy-runtime-fixture";
      guestUser = "test-guest";
      readyTimeoutSec = 10;
    };
  proxyBehavior = (evalDarwinProxyWith proxyBehaviorPkgs proxyBehaviorSettings).config;
  proxyBehaviorService = proxyBehavior.systemd.services.${darwinProxyName}.serviceConfig;
  proxyBehaviorManifest = pkgs.writeText "fleet-proxy-behavior.json" (builtins.toJSON {
    proxy = proxyBehaviorService.ExecStart;
    inherit (proxyBehaviorSettings) runtimeDir hostAlias hostPublicKey guestUser;
    socat = "${proxyToolPackage}/bin/socat";
    shell = proxyBehaviorPkgs.runtimeShell;
    inherit (proxyBehavior.services.fleetDarwinProxy) vmctlUser;
    wrapper = proxyBehavior.services.fleetDarwinProxy.sshBin;
    recovery = proxyBehavior.systemd.services.sandboxvm-fleet-darwin-recovery.serviceConfig.ExecStart;
    cleanup = proxyBehaviorService.ExecStopPost;
    keys = map (key: lib.concatStringsSep " " (lib.take 2 (lib.splitString " " key))) [darwinVmKeys.vmctl darwinVmKeys.relay darwinVmKeys.worker darwinVmKeys.darwinWorker];
  });

  # Run the real hub launcher with fixture UID lookup and an inert hub that
  # records only the recycler environment. No users or units are started.
  probeId = pkgs.writeShellScript "darwin-recycler-probe-id" ''
    [[ $# -eq 3 && $1 == -u && $2 == -- ]] || exit 1
    case "$3" in
      fleet-recycler) printf '%s\n' 4101 ;;
      fleet-recycler-windows) printf '%s\n' 4102 ;;
      fleet-recycler-darwin) printf '%s\n' 4103 ;;
      *) exit 1 ;;
    esac
  '';
  recyclerProbePkgs =
    pkgs
    // {
      coreutils = pkgs.runCommand "darwin-recycler-probe-coreutils" {} ''
        mkdir -p "$out/bin"
        for tool in ${pkgs.coreutils}/bin/*; do
          [[ ''${tool##*/} == id ]] || ln -s "$tool" "$out/bin/"
        done
        ln -s ${probeId} "$out/bin/id"
      '';
    };
  recyclerProbeRuntime = pkgs.writeShellScriptBin "fleet-hub" ''
    [[ -z ''${FLEET_RECYCLER_UID+x} ]] || exit 1
    printf '%s\n' "$FLEET_RECYCLER_UIDS"
  '';
  evalDarwinRecycler = settings:
    evalRecyclerWith recyclerProbePkgs recyclerProbeRuntime settings;
  darwinHubFixture = {
    enableDarwinProxy = true;
    darwinExpectedWorkerPublicKey = darwinVmKeys.darwinWorker;
    inherit darwinForbiddenPublicKeys;
    sshKeyFiles.fleet-darwin-worker-key = "/run/secrets/fixture-darwin-worker-key";
  };
  darwinRecyclerModes = {
    triple = evalDarwinRecycler {
      fleetRecycler =
        linux
        // {
          inherit windows;
          darwin.enable = true;
        };
      fleetHub = darwinHubFixture;
      fleetDarwinProxy = darwinProxyFixture;
    };
    darwinOnly = evalDarwinRecycler {fleetRecycler.darwin.enable = true;};
  };
  darwinHubKeyViolations = let
    invalid =
      {
        "null worker key" = {darwinExpectedWorkerPublicKey = null;};
        "invalid worker key" = {darwinExpectedWorkerPublicKey = "ssh-rsa AAAA";};
        "invalid denylist entry" = {darwinForbiddenPublicKeys = ["ssh-rsa AAAA"];};
        "missing worker credential" = {sshKeyFiles = {};};
      }
      // lib.genAttrs darwinForbiddenRoles (role: {
        darwinExpectedWorkerPublicKey = (lib.concatStringsSep " " (lib.take 2 (lib.splitString " " darwinVmKeys.${role}))) + " retagged";
      });
    check = label: settings: let
      cfg = evalDarwinRecycler {
        fleetHub = settings;
        fleetDarwinProxy = darwinProxyFixture;
      };
    in
      lib.optional (failedAssertions cfg == []) "hub accepted Darwin key fixture: ${label}";
  in
    check "missing worker key" (removeAttrs darwinHubFixture ["darwinExpectedWorkerPublicKey"])
    ++ lib.concatLists (lib.mapAttrsToList (label: override: check label (darwinHubFixture // override)) invalid);
  darwinRecyclerViolations = let
    inherit (darwinRecyclerModes) triple darwinOnly;
    workerUnits = {
      fleet-linux = "microvm@fleet-fixture.service";
      fleet-windows = "sandboxvm-fleet-windows.service";
      fleet-darwin = darwinUnit;
    };
    recyclerUnits = {
      fleet-linux = "fleet-recycler.service";
      fleet-windows = "fleet-recycler-windows.service";
      fleet-darwin = "fleet-recycler-darwin.service";
    };
    checkHubMaps = cfg: ids: let
      env = cfg.systemd.services.fleet-hub.environment;
      mapEntries = units: map (id: "${id}=${units.${id}}") ids;
      readEntries = key: lib.sort builtins.lessThan (lib.splitString "," (env.${key} or ""));
    in
      lib.optional (readEntries "FLEET_RECYCLER_WORKERS" != mapEntries workerUnits) "Darwin recycler hub exports incorrect FLEET_RECYCLER_WORKERS"
      ++ lib.optional (readEntries "FLEET_RECYCLER_UNITS" != mapEntries recyclerUnits) "Darwin recycler hub exports incorrect FLEET_RECYCLER_UNITS";
    groups = cfg: cfg.systemd.services.fleet-hub.serviceConfig.SupplementaryGroups or [];
    helper = triple.systemd.services."fleet-vm-restart-darwin@".serviceConfig or {};
    systemctl = command: let
      argv = execWords command;
    in
      argv != [] && builtins.baseNameOf (builtins.head argv) == "systemctl";
    reloadCommands = builtins.filter systemctl (lib.toList (helper.ExecStart or []));
    validRestart = command: let
      args = execWords command;
      operands = lib.drop (1 + lib.length (takeWhile (arg: !lib.elem arg ["restart" "try-restart"]) args)) args;
    in
      lib.filter (arg: arg != "--") operands == [darwinUnit];
    socket = triple.systemd.sockets.fleet-vm-restart-darwin or {};
    socketConfig = socket.socketConfig or {};
    listenStreams =
      lib.foldl' (paths: stream:
        if stream == ""
        then []
        else paths ++ [stream])
      [] (lib.toList (socketConfig.ListenStream or []))
      ++ (socket.listenStreams or []);
    checkHiddenSockets = recycler: paths: let
      hidden = map (lib.removePrefix "-") (triple.systemd.services.${recycler}.serviceConfig.InaccessiblePaths or []);
    in
      lib.concatMap (path: lib.optional (!(lib.elem path hidden)) "${recycler} does not hide ${path}") paths;
    linuxPath = "/run/fleet-vm-restart.sock";
    windowsPath = "/run/fleet-vm-restart-windows.sock";
    darwinPath = "/run/fleet-vm-restart-darwin.sock";
    darwinService = triple.systemd.services.fleet-recycler-darwin or {};
  in
    requireFields "Darwin recycler default" {
      enable = false;
      workerId = "fleet-darwin";
      unit = darwinUnit;
    }
    defaults.services.fleetRecycler.darwin
    ++ lib.concatMap (mode:
      map (message: "${mode} Darwin recycler failed an assertion: ${message}") (failedAssertions darwinRecyclerModes.${mode}))
    ["triple" "darwinOnly"]
    ++ requireFields "Darwin recycler unit" {
      User = "fleet-recycler-darwin";
      Group = "fleet-recycler-darwin";
      PrivateNetwork = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      PrivateIPC = true;
    } (darwinService.serviceConfig or {})
    ++ checkHiddenSockets "fleet-recycler" [windowsPath darwinPath]
    ++ checkHiddenSockets "fleet-recycler-windows" [linuxPath darwinPath]
    ++ checkHiddenSockets "fleet-recycler-darwin" [linuxPath windowsPath]
    ++ requireFields "Darwin recycler socket" {
      Accept = true;
      SocketGroup = "fleet-recycler-darwin";
      SocketMode = "0660";
      MaxConnections = 1;
      Backlog = 4;
      RemoveOnStop = true;
    }
    socketConfig
    ++ lib.optional (listenStreams != [darwinPath]) "Darwin recycler socket does not listen exclusively on ${darwinPath}"
    ++ lib.optional (reloadCommands == [] || !(lib.all validRestart reloadCommands)) "Darwin recycler helper must restart only ${darwinUnit}"
    ++ lib.optional (!(triple.systemd.services ? fleet-recycler-darwin-notify)
      || !(lib.elem "fleet-recycler-darwin-notify.service" (darwinService.onFailure or [])))
    "Darwin recycler does not wire failure notification with notifyUser configured"
    ++ lib.optional (!(darwinOnly.systemd.services ? fleet-recycler-darwin)
      || !(darwinOnly.systemd.sockets ? fleet-vm-restart-darwin)
      || darwinOnly.systemd.services ? fleet-recycler
      || darwinOnly.systemd.services ? fleet-recycler-windows
      || darwinOnly.systemd.services ? fleet-recycler-darwin-notify
      || darwinOnly.systemd.sockets ? fleet-vm-restart
      || darwinOnly.systemd.sockets ? fleet-vm-restart-windows)
    "Darwin-only recycler does not create just the Darwin worker without a notifier"
    ++ lib.optional (!(lib.elem "fleet-hub-darwin" (groups triple)) || lib.elem "fleet-hub-darwin" (groups darwinOnly))
    "hub needs the Darwin supplementary group exactly when enableDarwinProxy is true"
    ++ lib.optional (!(lib.elem "fleet-hub-darwin" triple.users.users.fleet-hub.extraGroups))
    "hub user is not in the Darwin proxy group"
    ++ lib.optional (failedAssertions (evalDarwinRecycler {fleetHub = darwinHubFixture;})
      != [
        "services.fleetHub: enableDarwinProxy = true requires services.fleetDarwinProxy.enable = true."
      ]) "hub does not reject Darwin proxy group access without the proxy enabled"
    ++ checkHubMaps triple ["fleet-darwin" "fleet-linux" "fleet-windows"]
    ++ checkHubMaps darwinOnly ["fleet-darwin"]
    ++ lib.optional (!rejects (evalDarwinRecycler {fleetRecycler.darwin.unit = "other.service";}).services.fleetRecycler.darwin.unit)
    "Darwin recycler accepts an override of its fixed unit"
    ++ lib.concatMap (workerId: let
      cfg = evalDarwinRecycler {
        fleetRecycler =
          linux
          // {
            inherit windows;
            darwin = {
              enable = true;
              inherit workerId;
            };
          };
      };
    in
      lib.optional (failedAssertions cfg == []) "Darwin recycler does not reject duplicate workerId ${workerId}")
    ["fleet-linux" "fleet-windows"];

  # Evaluate the real amd-ws host module and Fleet services, not the whole
  # desktop or its private inputs. Only the surrounding NixOS options needed
  # to observe Fleet outputs are stubbed.
  evalAmdWs = {
    hostOverrides ? {},
    hostOpinion ? {},
    hostDefaults ? {},
    hostExtraConfig ? {},
    checkedInHostOptions ? [],
    capabilitiesOverride ? {},
    piPackages ? {},
    secretOverrides ? {},
    provisioned ? true,
    windowsOverrides ? {},
    darwinVm ? null,
    sandboxVmInputs ? null,
    extraMicrovms ? {},
    windowsService ? (hostOverrides.windowsWorker or (builtins.elem "windowsWorker" checkedInHostOptions)),
  }:
    (lib.evalModules {
      specialArgs = {
        inherit pkgs;
        inputs = {
          pi-config =
            (windowsPiConfig {})
            // {
              fleetCapabilities =
                {
                  recyclerSocket = true;
                }
                // capabilitiesOverride;
              packages.${pkgs.stdenv.hostPlatform.system} =
                {
                  fleet-runtime = pkgs.hello;
                  fleet-git-service = pkgs.hello;
                }
                // lib.optionalAttrs (sandboxVmInputs != null) {lean-toolchain = pkgs.hello;}
                // piPackages;
            };
          microvm = {
            nixosModules.host = {};
            overlay = _final: _prev: {};
          };
          nixpkgs = pkgs.path;
          pi-agent.packages.x86_64-linux.default = pkgs.hello;
          nix-secrets =
            {
              sandboxvm.name = "agent-fixture";
              sandboxvmFleet = {
                name = "fleet-linux-fixture";
                guestAddress = "192.0.2.10";
                inherit (windowsVm) sshHostPublicKey;
              };
              sandboxvmFleetWindows =
                if provisioned
                then
                  removeAttrs windowsVm ["fleetWindows"]
                  // windowsVm.fleetWindows
                  // {
                    name = "fleet-windows";
                    readyTimeoutSec = 220;
                  }
                  // windowsOverrides
                else null;
              tlamini = darwinVmHostSettings // {inherit (windowsVm) sshHostPublicKey;};
              fleetVertexProject = "fixture-project";
            }
            // lib.optionalAttrs (darwinVm != null) {tlaminiDarwinVm = darwinVm;}
            // (
              if sandboxVmInputs == null
              then {}
              else sandboxVmInputs
            )
            // secretOverrides;
        };
      };
      modules = [
        (args @ {config, ...}: let
          host = import ./amd-ws.nix {
            inherit pkgs lib config;
            inherit (args) inputs;
          };
          fleetModules =
            [
              ../modules/services/fleet-git-service.nix
              ../modules/services/fleet-host-options.nix
              ../modules/services/fleet-hub.nix
              ../modules/services/fleet-recycler.nix
              ../modules/services/fleet-orchestrator.nix
              ../modules/services/fleet-fv-verifier.nix
            ]
            ++ [darwinProxyPath];
        in
          host
          // {
            imports =
              builtins.filter (path: lib.elem path fleetModules) host.imports
              ++ lib.optional (sandboxVmInputs != null) ./sandboxvm/default.nix;
            fleet.host = host.fleet.host // lib.mapAttrs (_: lib.mkDefault) hostDefaults;
          })
        commonStubs
        {fleet.host = hostOpinion;}
        hostExtraConfig
        {
          options = {
            microvm.vms = option (types.attrsOf (types.submodule {
              freeformType = types.attrsOf types.anything;
              options = {
                config = option (types.nullOr types.deferredModule) null;
                pkgs = option (types.nullOr types.raw) null;
              };
            })) {};
            networking.nftables = {
              enable = option types.bool false;
              tables = attrsOption;
            };
            sops.secrets = option (types.attrsOf (types.submodule ({name, ...}: {
              freeformType = types.attrsOf types.anything;
              options.path = option types.str "/run/secrets/${name}";
            }))) {};
          };
          config =
            {
              _module.check = false;
              # Only explicit snapshot cases inherit any checked-in toggle.
              fleet.host =
                lib.genAttrs
                (builtins.filter (name: !(builtins.elem name checkedInHostOptions)) fleetHostOptionNames)
                (name: lib.mkForce (hostOverrides.${name} or false));
            }
            // lib.optionalAttrs (sandboxVmInputs == null) {
              microvm.vms = {fleet-linux-fixture = {};} // extraMicrovms;
            }
            // lib.optionalAttrs windowsService {
              # This fixture excludes ./sandboxvm, which normally defines the unit.
              systemd.services.sandboxvm-fleet-windows = {};
            };
        }
      ];
    }).config;
  # Inspect the text passed to writeText, not the unrealized store file.
  proxyPolicy = cfg:
    builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.services.fleetHub.allowedModelsJson.text);
  proxyPolicyWiringViolations = label: cfg:
    lib.optional ((cfg.systemd.services.fleet-llm-proxy.environment.FLEET_LLM_PROXY_POLICY or null)
      != toString cfg.services.fleetHub.allowedModelsJson)
    "${label}: proxy does not use the inspected policy file";
  amdWsProxyPolicyViolations = let
    check = roleCeilings: taskCaps: {
      protocolV3,
      maxContextChars,
    }: let
      cfg = evalAmdWs {capabilitiesOverride = {inherit roleCeilings protocolV3;};};
      label = "amd-ws proxy policy (roleCeilings = ${builtins.toJSON roleCeilings}, protocolV3 = ${builtins.toJSON protocolV3})";
    in
      map (message: "${label} fixture failed an assertion: ${message}") (failedAssertions cfg)
      ++ proxyPolicyWiringViolations label cfg
      ++ requireFields label ({
          inherit maxContextChars;
          maxConcurrentStreams = 4;
        }
        // taskCaps) (proxyPolicy cfg);
    contextCases = [
      {
        protocolV3 = false;
        maxContextChars = 400000;
      }
      {
        protocolV3 = true;
        maxContextChars = 524288;
      }
    ];
  in
    lib.concatMap (check false {
      maxRequestsPerTask = 32;
      maxInputTokensPerTask = 200000;
      maxOutputTokensPerTask = 32768;
    })
    contextCases
    ++ lib.concatMap (check true {
      maxRequestsPerTask = 96;
      maxInputTokensPerTask = 4000000;
      maxOutputTokensPerTask = 128000;
    })
    contextCases;
  amdWsMultiwireProxyViolations = let
    fixture = copilot: multiwireProxy: supported:
      evalAmdWs {
        hostOverrides = {inherit copilot multiwireProxy;};
        capabilitiesOverride = {
          llmProxy = true;
          multiwireProxy = supported;
        };
      };
    vertex = map (modelId: {
      provider = "anthropic-vertex";
      inherit modelId;
      # Vertex uses the implicit Anthropic wire and its own upstream ID field.
      vertexModelId = modelId;
      maxTokens = 8192;
    }) ["claude-sonnet-5-5" "claude-opus-5-5"];
    copilot = wireApi: modelIds:
      map (modelId: {
        provider = "github-copilot";
        inherit wireApi modelId;
        upstreamModelId = modelId;
        maxTokens = 8192;
      })
      modelIds;
    baselineModels = vertex ++ copilot "anthropic-messages" ["claude-opus-5.6" "claude-sonnet-5.6"];
    certifiedModels =
      baselineModels
      ++ copilot "anthropic-messages" ["claude-haiku-5.5"]
      ++ copilot "openai-responses" ["gpt-6-luna" "gpt-6.2-sol" "gpt-6.3-astra"]
      ++ copilot "openai-completions" ["gemini-4-carbon" "gemini-4-hydrogen" "gemini-4-neon"];
    # Order is not part of the allowlist contract. Keep full JSON records so
    # missing fields, unexpected keys, wrong values, and duplicates all fail.
    sortModels = lib.sort (a: b: builtins.toJSON a < builtins.toJSON b);
    checkModels = label: cfg: expected: let
      actual = (proxyPolicy cfg).allowedModels or null;
    in
      proxyPolicyWiringViolations label cfg
      ++ lib.optional (!builtins.isList actual || sortModels actual != sortModels expected)
      "${label}: expected exactly the certified policy entries for this rollout state";
    checkAssertions = label: cfg: expected: let
      actual = failedAssertions cfg;
    in
      lib.optional (actual != expected)
      "${label}: expected failed assertions ${builtins.toJSON expected}, got ${builtins.toJSON actual}";
    optedOut = fixture true false true;
    withoutCopilot = fixture false true true;
    withoutSupport = fixture true true false;
    optedIn = fixture true true true;
  in
    checkAssertions "amd-ws multiwire proxy opted out" optedOut []
    ++ checkModels "amd-ws multiwire proxy opted out" optedOut baselineModels
    ++ checkAssertions "amd-ws multiwire proxy without Copilot" withoutCopilot [
      "amd-ws: enableFleetMultiwireProxy needs enableFleetCopilot."
    ]
    ++ checkModels "amd-ws multiwire proxy without Copilot" withoutCopilot vertex
    ++ checkAssertions "amd-ws multiwire proxy without input support" withoutSupport [
      "amd-ws: enableFleetMultiwireProxy needs a pi-config input with multiwireProxy support."
    ]
    ++ checkAssertions "amd-ws multiwire proxy opted in" optedIn []
    ++ checkModels "amd-ws multiwire proxy opted in" optedIn certifiedModels;
  amdWsStage3BViolations = let
    defaultSwitches = {
      persistentPins = true;
      restoreEpochGuard = true;
      decisionRecords = true;
    };
    fixture = {
      hostOpinion ? {},
      capabilitiesOverride ? {},
      artifacts ? true,
    }:
      evalAmdWs {
        # Evaluate the host's real defaults unless a normal host option overrides them.
        checkedInHostOptions = builtins.attrNames defaultSwitches;
        hostOverrides = {inherit artifacts;};
        inherit hostOpinion;
        capabilitiesOverride =
          {
            persistentPins = true;
            restoreEpochGuard = true;
            decisionRecords = true;
          }
          // capabilitiesOverride;
        piPackages.fleet-decision-auth = mockDecisionAuthPackage;
        secretOverrides.fleetDecisionAuthConfig = decisionAuthConfigPath;
      };
    defaults = fixture {};
    pinsOff = fixture {hostOpinion.persistentPins = false;};
    pinsUnsupported = fixture {
      hostOpinion.persistentPins = true;
      capabilitiesOverride.persistentPins = false;
    };
    # Keep the pins-only scenario independent of the checked-in guard and auth defaults.
    pinsOn = fixture {
      hostOpinion = {
        persistentPins = true;
        restoreEpochGuard = false;
        decisionRecords = false;
      };
    };
    authArgs = {
      hostOpinion = {
        persistentPins = false;
        decisionRecords = true;
        restoreEpochGuard = true;
      };
      artifacts = false;
    };
    authUnsupported = fixture (authArgs
      // {
        capabilitiesOverride = {
          restoreEpochGuard = false;
          decisionRecords = false;
        };
      });
    authOn = fixture authArgs;
    # Change only the host's decisionRecords flag to model the documented rollback.
    guardOnlyArgs = authArgs // {hostOpinion = authArgs.hostOpinion // {decisionRecords = false;};};
    authRolledBack = fixture guardOnlyArgs;
    # Pre-hardening pi-config advertised decisionRecords without a safe restore guard.
    guardUnsupported = fixture (guardOnlyArgs // {capabilitiesOverride.restoreEpochGuard = false;});
    guardOnlySupported = fixture (guardOnlyArgs // {capabilitiesOverride.decisionRecords = false;});
    guardSupportMessage = "amd-ws: enableFleetRestoreEpochGuard needs a pi-config input with restoreEpochGuard support.";
    authWithoutGuard = fixture (authArgs // {hostOpinion = authArgs.hostOpinion // {restoreEpochGuard = false;};});
    couplingMessage = "amd-ws: fleet.host.decisionRecords requires fleet.host.restoreEpochGuard = true.";
    authKeys = builtins.attrNames (decisionAuthEnv // restoreEpochGuardEnv);
  in
    checkFailedAssertions "amd-ws Stage 3B defaults" defaults []
    ++ requireFields "amd-ws Stage 3B defaults" defaultSwitches defaults.fleet.host
    ++ requireFields "amd-ws default decision auth" {enable = true;} defaults.services.fleetHub.decisionAuth
    ++ checkDecisionAuth "amd-ws Stage 3B defaults" defaults
    ++ checkPersistentPins "amd-ws Stage 3B defaults" defaults
    ++ checkFailedAssertions "amd-ws persistent pins opt-out" pinsOff []
    ++ omitHubEnvironment "amd-ws persistent pins opt-out" pinsOff ["FLEET_PIN_DIR"]
    ++ checkFailedAssertions "amd-ws persistent pins without input support" pinsUnsupported [
      "amd-ws: enableFleetPersistentPins needs a pi-config input with persistentPins support."
    ]
    ++ checkFailedAssertions "amd-ws persistent pins opt-in" pinsOn []
    ++ checkPersistentPins "amd-ws persistent pins opt-in" pinsOn
    ++ omitHubEnvironment "amd-ws persistent pins opt-in" pinsOn authKeys
    ++ checkFailedAssertions "amd-ws decision records without input support" authUnsupported [
      guardSupportMessage
      "amd-ws: enableFleetDecisionRecords needs a pi-config input with decisionRecords support."
    ]
    ++ checkFailedAssertions "amd-ws decision records opt-in" authOn []
    ++ checkDecisionAuth "amd-ws decision records opt-in" authOn
    ++ omitHubEnvironment "amd-ws decision records opt-in" authOn ["FLEET_PIN_DIR"]
    ++ checkGuardOnly "amd-ws decision records rollback with restore epoch guard retained" authRolledBack
    ++ checkFailedAssertions "amd-ws restore epoch guard with decisionRecords but no restoreEpochGuard capability" guardUnsupported [guardSupportMessage]
    ++ checkGuardOnly "amd-ws restore epoch guard with restoreEpochGuard but no decisionRecords capability" guardOnlySupported
    # The hub may also reject this combination; require the host assertion itself.
    ++ lib.optional (!lib.elem couplingMessage (failedAssertions authWithoutGuard))
    "amd-ws decision records without restore epoch guard: missing failed assertion ${couplingMessage}";

  # The Windows behavior matrix opts into Linux recycling as a prerequisite.
  evalAmdWsWindows = args:
    evalAmdWs (args
      // {
        hostOverrides = {autoRecycle = true;} // (args.hostOverrides or {});
      });
  enabledWs = evalAmdWsWindows {
    hostOverrides = {
      windowsWorker = true;
      windowsWorkspaceTools = false;
    };
  };
  amdWsWindowsViolations = let
    disabledWs = evalAmdWsWindows {
      hostOverrides = {
        windowsWorker = false;
        windowsWorkspaceTools = false;
      };
    };
    workersById = cfg: id:
      builtins.filter (worker: worker.workerId == id)
      (builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.services.fleetHub.workersJson.text));
    windowsWorkers = cfg: workersById cfg "fleet-windows";
    enabledWsTools = evalAmdWsWindows {
      hostOverrides = {
        windowsWorker = true;
        windowsWorkspaceTools = true;
        tlamini = true;
      };
      capabilitiesOverride.llmProxy = true;
    };
    tlaminiWorkers = workersById enabledWsTools "tlamini";
    toolsPrerequisite = args: message: let
      evaluate = on: evalAmdWsWindows (args // {hostOverrides = args.hostOverrides // {windowsWorkspaceTools = on;};});
    in
      lib.optional (failedAssertions (evaluate false) != [])
      "amd-ws failed an assertion with Windows workspace tools off (${message})"
      ++ lib.optional (!(lib.any (lib.hasInfix message) (failedAssertions (evaluate true))))
      "amd-ws did not report the Windows workspace tools prerequisite (${message})";
    hub = cfg: cfg.systemd.services.fleet-hub;
    windowsCredentials = cfg:
      builtins.filter (lib.hasPrefix "fleet_windows_ssh:") (hub cfg).serviceConfig.LoadCredential;
    workers = windowsWorkers enabledWs;
    worker =
      if lib.length workers == 1
      then builtins.head workers
      else {};
    contract = {
      platform = "win32";
      isolationProfile = "windows-shareless-vm";
      toolProfile = "none";
    };
    sshContract = {
      identityFile = "/run/credentials/fleet-hub.service/fleet_windows_ssh";
      hostAlias = "192.168.83.20";
      user = "pi-agent";
      remoteCommand = ["pi-worker-shim" "--stdio"];
    };
    capabilityMessage = "amd-ws: enableFleetWindows needs a pi-config input with Windows worker support (FLEET_RECYCLER_UNITS, FLEET_RECYCLER_UIDS, windows-shareless-vm, and lib.mkFleetWindowsRuntime).";
    windowsIdMessage = ''amd-ws: enableFleetWindows needs inputs.nix-secrets.sandboxvmFleetWindows with id = "fleet-windows".'';
    hostKeyMessage = "sandboxvmFleetWindows.sshHostPublicKey must be a valid single-line ssh-ed25519 public key.";
    invalid = [
      {
        args.windowsOverrides.id = "other";
        expected = [windowsIdMessage];
      }
      {
        args.windowsOverrides.sshHostPublicKey = "not a key";
        expected = [hostKeyMessage];
      }
      {
        args.windowsOverrides.sshHostPublicKey = windowsVm.sshHostPublicKey + "\nsecond line";
        expected = [hostKeyMessage];
      }
      {
        args.windowsOverrides.guestAddress = "-bad host";
        expected = ["sandboxvmFleetWindows.guestAddress must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar."];
      }
      {
        args.windowsOverrides.sshUser = "Administrator";
        expected = ["sandboxvmFleetWindows.sshUser must match [a-z_][a-z0-9_.-]{0,63}, the hub's SSH user grammar."];
      }
      {
        args.windowsOverrides.readyTimeoutSec = 221;
        expected = ["sandboxvmFleetWindows.readyTimeoutSec must be <= 220 so VM teardown and startup fit inside the 320 s recycler helper timeout."];
      }
      {
        args.capabilitiesOverride.perWorkerRecyclerUids = false;
        expected = [capabilityMessage];
      }
      {
        args.capabilitiesOverride.windowsWorker = false;
        expected = [capabilityMessage];
      }
      {
        args.hostOverrides.autoRecycle = false;
        expected = ["amd-ws: enableFleetWindows needs enableFleetAutoRecycle."];
      }
      {
        args.windowsService = false;
        expected = ["amd-ws: enableFleetWindows needs sandboxvm-fleet-windows.service to be configured."];
      }
      {
        args.provisioned = false;
        expected = [
          windowsIdMessage
          hostKeyMessage
          "sandboxvmFleetWindows.guestAddress must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar."
        ];
      }
    ];
  in
    lib.optional (windowsWorkers disabledWs != []) "amd-ws registers a Windows worker when opted out"
    ++ lib.optional (disabledWs.sops.secrets ? fleet-windows-worker-key) "amd-ws adds a Windows worker secret when opted out"
    ++ lib.optional (windowsCredentials disabledWs != []) "amd-ws loads a Windows worker credential when opted out"
    ++ lib.optional (disabledWs.systemd.services ? fleet-recycler-windows) "amd-ws defines fleet-recycler-windows when opted out"
    ++ lib.optional ((hub disabledWs).environment ? FLEET_RECYCLER_UNITS) "amd-ws emits FLEET_RECYCLER_UNITS when opted out"
    ++ map (message: "amd-ws opted-out fixture failed an assertion: ${message}") (failedAssertions disabledWs)
    ++ map (message: "amd-ws Windows workspace tools fixture failed an assertion: ${message}") (failedAssertions enabledWsTools)
    ++ lib.optional (map (worker: worker.toolProfile or null) (windowsWorkers enabledWsTools) != ["workspace"])
    "amd-ws must register exactly one fleet-windows worker with toolProfile workspace when opted in"
    ++ lib.optional (lib.length tlaminiWorkers != 1 || lib.any (worker: (worker.toolProfile or null) == "workspace") tlaminiWorkers)
    "amd-ws must still register tlamini without workspace access when Windows workspace tools are enabled"
    ++ toolsPrerequisite {hostOverrides.windowsWorker = false;} "enableFleetWindows"
    ++ toolsPrerequisite {
      hostOverrides.windowsWorker = true;
      capabilitiesOverride.windowsTools = false;
    } "windowsTools"
    ++ map (message: "amd-ws provisioned fixture failed an assertion: ${message}") (failedAssertions enabledWs)
    ++ lib.optional (lib.length workers != 1) "amd-ws opt-in does not register exactly one fleet-windows worker"
    ++ lib.concatMap (field:
      lib.optional ((worker.${field} or null) != contract.${field}) "amd-ws fleet-windows has incorrect ${field}")
    (builtins.attrNames contract)
    ++ lib.concatMap (field:
      lib.optional ((worker.ssh.${field} or null) != sshContract.${field}) "amd-ws fleet-windows has incorrect SSH ${field}")
    (builtins.attrNames sshContract)
    ++ lib.optional (!(enabledWs.sops.secrets ? fleet-windows-worker-key)) "amd-ws opt-in lacks fleet-windows-worker-key"
    ++ lib.optional (windowsCredentials enabledWs != ["fleet_windows_ssh:/run/secrets/fleet-windows-worker-key"])
    "amd-ws opt-in lacks the correct fleet_windows_ssh credential"
    ++ lib.optional (!(enabledWs.systemd.services ? fleet-recycler-windows)
      || !(enabledWs.systemd.services.fleet-recycler-windows.enable or true))
    "amd-ws opt-in does not enable fleet-recycler-windows"
    ++ lib.optional (((hub enabledWs).environment.FLEET_RECYCLER_UNITS or null)
      != "fleet-linux=fleet-recycler.service,fleet-windows=fleet-recycler-windows.service")
    "amd-ws opt-in has incorrect FLEET_RECYCLER_UNITS"
    ++ lib.concatMap ({
      args,
      expected,
    }: let
      evaluate = on:
        evalAmdWsWindows (args
          // {
            hostOverrides =
              (args.hostOverrides or {})
              // {
                windowsWorker = on;
                windowsWorkspaceTools = false;
              };
          });
      sort = lib.sort builtins.lessThan;
    in
      lib.optional (failedAssertions (evaluate false) != []) "amd-ws runs Windows-only assertions when opted out (${builtins.toJSON expected})"
      ++ lib.optional (sort (failedAssertions (evaluate true)) != sort expected)
      "amd-ws did not report exactly the Windows assertion(s) ${builtins.toJSON expected}")
    invalid;

  darwinPairingSettings =
    darwinVmSecrets
    // {
      tlaminiHost = "darwin-host.fixture";
      tlaminiHostPublicKey = windowsVm.sshHostPublicKey;
      vmctlUser = "fleet-darwin-vmctl";
      relayUser = "fleet-darwin-relay";
      guestUser = "test-guest";
      readyTimeoutSec = 220;
    };
  amdWsDarwin = let
    darwinVm = darwinPairingSettings;
    base = {
      inherit darwinVm;
      hostOverrides = {
        tlamini = true;
        autoRecycle = true;
        windowsWorker = false;
        windowsWorkspaceTools = false;
      };
      capabilitiesOverride = {
        llmProxy = true;
        darwinWorker = true;
        perWorkerRecyclerUids = true;
      };
    };
    fixture = on: args: let
      merged = lib.recursiveUpdate (base
        // {
          hostOverrides = base.hostOverrides // {darwinWorker = on;};
        }) (removeAttrs args ["omitCapability" "omitDarwinField"]);
    in
      evalAmdWs (merged
        // {
          darwinVm =
            if args ? omitDarwinField
            then removeAttrs merged.darwinVm [args.omitDarwinField]
            else merged.darwinVm;
          capabilitiesOverride = removeAttrs merged.capabilitiesOverride (lib.optional (args ? omitCapability) args.omitCapability);
        });
  in {inherit fixture;};
  fleetWorkers = cfg:
    builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.services.fleetHub.workersJson.text);
  workersById = cfg: id: builtins.filter (worker: worker.workerId == id) (fleetWorkers cfg);
  stage4RustVm = {
    name = "fleet-rust-verifier-fixture";
    guestAddress = "192.0.2.24";
    inherit (windowsVm) sshHostPublicKey;
  };
  evalAmdWsStage4 = {
    hostOpinion ? {},
    hostOverrides ? {},
    capabilitiesOverride ? {},
    omitOrchestratorPackage ? false,
    omitFvSupervisorPackage ? false,
    overrideFvVmArgs ? true,
    rustVm ? stage4RustVm,
  }:
    evalAmdWs {
      # Do not force these three switches to false: exercise real host defaults.
      checkedInHostOptions = ["orchestrator" "fvVerifier" "rustVerifierVm"];
      inherit hostOpinion;
      # Isolate verifier prerequisites from the other Stage 4 controls.
      hostOverrides = {artifacts = true;} // hostOverrides;
      capabilitiesOverride =
        {
          orchestrator = true;
          fvVerifier = true;
          recyclerTemplate = true;
        }
        // capabilitiesOverride;
      piPackages =
        lib.optionalAttrs (!omitFvSupervisorPackage) {fleet-fv-supervisor = mockFvSupervisor;}
        // lib.optionalAttrs (!omitOrchestratorPackage) {fleet-orchestrator = mockOrchestrator;};
      secretOverrides =
        {
          # Avoid evaluating the guest derivation in this synthetic host.
          fleetFvVmProgram = fvSettings.vmProgram;
          sandboxvmFleetRustVerifier = rustVm;
        }
        // lib.optionalAttrs overrideFvVmArgs {fleetFvVmArgs = fvSettings.vmArgs;};
      extraMicrovms.${rustVm.name} = {};
    };
  stage4RustArgs = {
    hostOpinion.rustVerifierVm = true;
    hostOverrides.autoRecycle = true;
  };
  stage4RustOn = evalAmdWsStage4 stage4RustArgs;
  expectedRustKnownHosts =
    pkgs.writeText "expected-rust-verifier-known-hosts"
    "${stage4RustVm.guestAddress} ${stage4RustVm.sshHostPublicKey}\n";
  amdWsStage4Violations = let
    defaultArgs.hostOverrides.autoRecycle = true;
    defaults = evalAmdWsStage4 defaultArgs;
    rustOptOut.rustVerifierVm = false;
    off = evalAmdWsStage4 {hostOpinion = rustOptOut;};
    orchestratorArgs.hostOpinion = rustOptOut // {orchestrator = true;};
    orchestratorOn = evalAmdWsStage4 orchestratorArgs;
    orchestratorOff = evalAmdWsStage4 (defaultArgs // {hostOpinion.orchestrator = false;});
    fvOff = evalAmdWsStage4 (defaultArgs // {hostOpinion.fvVerifier = false;});
    fvArgs.hostOpinion = rustOptOut // {fvVerifier = true;};
    fvOn = evalAmdWsStage4 fvArgs;
    fvWithDefaultVmArgs = evalAmdWsStage4 (fvArgs // {overrideFvVmArgs = false;});
    groups = cfg: cfg.users.users.terrencelam.extraGroups or [];
    checkOrchestratorOn = label: cfg:
      lib.optional (!(cfg.systemd.services ? fleet-orchestrator) || !(cfg.systemd.services.fleet-orchestrator.enable or true))
      "${label}: fleet-orchestrator.service is missing or disabled"
      ++ requireFields "${label} orchestrator options" {
        enable = true;
        package = mockOrchestrator;
        allowedClientUids = [1000];
      }
      cfg.services.fleetOrchestrator
      ++ requireFields "${label} hub wiring" {orchestratorUsers = ["fleet-orchestrator"];} cfg.services.fleetHub
      ++ lib.optional (!(lib.elem "fleet-orchestrator" (groups cfg)))
      "${label}: terrencelam is missing the orchestrator group";
    fvEnvironment = {
      FLEET_FV_VERIFIER_SOCKET = "/run/fleet-fv-verifier/helper.sock";
      FLEET_FV_VERIFIER_SOURCE_ID = "fleet-fv-verifier";
      FLEET_FV_VERIFIER_TIMEOUT_MS = "720000";
    };
    checkFvOn = label: cfg:
      requireFields "${label} helper" {enable = true;} cfg.services.fleetFvVerifier
      ++ lib.optional (!(cfg.systemd.services ? fleet-fv-verifier) || !(cfg.systemd.services.fleet-fv-verifier.enable or true))
      "${label}: fleet-fv-verifier.service is missing or disabled"
      ++ requireFields "${label} hub wiring" {enable = true;} cfg.services.fleetHub.fvVerifier
      ++ requireFields "${label} hub environment" fvEnvironment (hubEnvironment cfg);
    rustId = "fleet-rust-verifier";
    rustWorkers = workersById stage4RustOn rustId;
    rust = builtins.head (rustWorkers ++ [{}]);
    colliding = evalAmdWsStage4 (stage4RustArgs // {rustVm = stage4RustVm // {name = "fleet-linux-fixture";};});
    # Other modules can also reject these inputs. Require the specific host
    # assertion so a downstream rejection cannot mask a missing host check.
    requireHostRejection = label: cfg: message:
      lib.optional (!(lib.elem "amd-ws: ${message}" (failedAssertions cfg)))
      "amd-ws ${label}: missing assertion: ${message}";
  in
    checkFailedAssertions "amd-ws Stage 4 defaults" defaults []
    ++ requireFields "amd-ws Stage 4 defaults" {
      orchestrator = true;
      fvVerifier = true;
      rustVerifierVm = true;
    }
    defaults.fleet.host
    ++ checkOrchestratorOn "amd-ws Stage 4 defaults" defaults
    ++ checkFvOn "amd-ws Stage 4 defaults" defaults
    ++ checkFailedAssertions "amd-ws FV verifier opt-out" fvOff []
    ++ requireFields "amd-ws FV verifier opt-out" {fvVerifier = false;} fvOff.fleet.host
    ++ requireFields "amd-ws FV verifier opt-out helper" {enable = false;} fvOff.services.fleetFvVerifier
    ++ requireFields "amd-ws FV verifier opt-out hub wiring" {enable = false;} fvOff.services.fleetHub.fvVerifier
    ++ lib.optional (fvOff.systemd.services ? fleet-fv-verifier)
    "amd-ws FV verifier opt-out: unexpectedly creates fleet-fv-verifier.service"
    ++ omitHubEnvironment "amd-ws FV verifier opt-out" fvOff (builtins.attrNames fvEnvironment)
    ++ checkFailedAssertions "amd-ws orchestrator opt-out" orchestratorOff []
    ++ requireFields "amd-ws orchestrator opt-out" {orchestrator = false;} orchestratorOff.fleet.host
    ++ requireFields "amd-ws orchestrator opt-out module" {enable = false;} orchestratorOff.services.fleetOrchestrator
    ++ lib.optional (orchestratorOff.systemd.services ? fleet-orchestrator)
    "amd-ws orchestrator opt-out: unexpectedly creates fleet-orchestrator.service"
    ++ requireFields "amd-ws orchestrator opt-out hub wiring" {orchestratorUsers = [];} orchestratorOff.services.fleetHub
    ++ lib.optional (lib.elem "fleet-orchestrator" (groups orchestratorOff))
    "amd-ws orchestrator opt-out: terrencelam unexpectedly has the orchestrator group"
    ++ checkFailedAssertions "amd-ws Stage 4 Rust verifier opt-out" off []
    ++ requireFields "amd-ws Stage 4 Rust verifier opt-out" rustOptOut off.fleet.host
    ++ lib.optional (workersById off rustId != [] || off.services.fleetRecycler.instances ? rust-verifier)
    "amd-ws Stage 4 Rust verifier opt-out: unexpectedly registers a Rust verifier worker or recycler"
    ++ checkFailedAssertions "amd-ws orchestrator without input support"
    (evalAmdWsStage4 (orchestratorArgs // {capabilitiesOverride.orchestrator = false;})) [
      "amd-ws: enableFleetOrchestrator needs a pi-config input with orchestrator support."
    ]
    ++ checkFailedAssertions "amd-ws default orchestrator without package"
    (evalAmdWsStage4 (defaultArgs // {omitOrchestratorPackage = true;})) [
      "services.fleetOrchestrator: package must be set."
      "amd-ws: enableFleetOrchestrator needs a pi-config input with the fleet-orchestrator package."
    ]
    ++ checkFailedAssertions "amd-ws orchestrator enabled" orchestratorOn []
    ++ checkOrchestratorOn "amd-ws orchestrator enabled" orchestratorOn
    ++ checkFailedAssertions "amd-ws FV verifier without input support"
    (evalAmdWsStage4 (fvArgs // {capabilitiesOverride.fvVerifier = false;})) [
      "amd-ws: enableFleetFvVerifier needs a pi-config input with fvVerifier support."
    ]
    ++ requireHostRejection "FV verifier without artifacts"
    (evalAmdWsStage4 (fvArgs // {hostOverrides.artifacts = false;}))
    "enableFleetFvVerifier needs enableFleetArtifacts."
    ++ checkFailedAssertions "amd-ws default FV verifier without package"
    (evalAmdWsStage4 (defaultArgs // {omitFvSupervisorPackage = true;})) [
      "services.fleetFvVerifier: package must be set."
      "amd-ws: enableFleetFvVerifier needs a pi-config input with the fleet-fv-supervisor package."
    ]
    ++ checkFailedAssertions "amd-ws FV verifier enabled" fvOn []
    ++ checkFvOn "amd-ws FV verifier enabled" fvOn
    ++ requireFields "amd-ws FV verifier VM wiring" {inherit (fvSettings) package vmProgram vmArgs;} fvOn.services.fleetFvVerifier
    ++ checkFailedAssertions "amd-ws FV verifier without vmArgs override" fvWithDefaultVmArgs []
    ++ requireFields "amd-ws FV verifier without vmArgs override" {
      vmArgs = ["{input_dir}" "{job_binding}" "{output_block}"];
    }
    fvWithDefaultVmArgs.services.fleetFvVerifier
    ++ checkFailedAssertions "amd-ws Rust verifier without recycler template support"
    (evalAmdWsStage4 (stage4RustArgs // {capabilitiesOverride.recyclerTemplate = false;})) [
      "amd-ws: enableFleetRustVerifierVm needs a pi-config input with recyclerTemplate support (fleet-recycler@<name>.service)."
    ]
    ++ requireHostRejection "Rust verifier sharing the Linux VM name" colliding
    "sandboxvmFleetRustVerifier.name must differ from sandboxvmFleet.name."
    ++ checkFailedAssertions "amd-ws Rust verifier enabled" stage4RustOn []
    ++ lib.optional (lib.length rustWorkers != 1) "amd-ws Rust verifier enabled: expected exactly one ${rustId} worker"
    ++ requireFields "amd-ws Rust verifier worker" {isolationProfile = "rust-verifier-vm";} rust
    ++ requireFields "amd-ws Rust verifier worker SSH" {
      user = "agent";
      hostAlias = stage4RustVm.guestAddress;
      identityFile = "/run/credentials/fleet-hub.service/fleet_rust_verifier_ssh";
    } (rust.ssh or {})
    ++ requireFields "amd-ws Rust verifier recycler" {
      workerId = rustId;
      vmName = stage4RustVm.name;
    }
    (stage4RustOn.services.fleetRecycler.instances.rust-verifier or {});
  fleetLinuxVmInput = {
    name = "fleet-linux-fixture";
    id = "fleet-linux";
    tap = "tap-fleet-linux";
    mac = "52:54:00:12:34:57";
    guestAddress = "192.168.83.21";
    vsockCid = 4;
    inherit (windowsVm) sshHostPublicKey vcpu memoryMiB;
    inherit (sandboxAgentInput) agentUid agentGid varDiskMiB workDiskMiB nixStoreMiB;
    forcedCommandAuthorizedKey = darwinVmKeys.agent;
  };
  fleetLinux2VmInput =
    fleetLinuxVmInput
    // {
      name = "fleet-linux-2";
      id = "fleet-linux-2";
      tap = "tap-fleet-ln2";
      mac = "52:54:00:12:34:5a";
      guestAddress = "192.168.83.24";
      vsockCid = 5;
      sshHostPublicKey = darwinVmKeys.admin;
      forcedCommandAuthorizedKey = darwinVmKeys.worker;
    };
  amdWsLinuxWorker2Violations = let
    secondVm = fleetLinux2VmInput;
    fixture = {
      hostOpinion ? {},
      recyclerTemplate ? true,
      provisionedVm ? secondVm,
    }:
      evalAmdWs {
        checkedInHostOptions = ["linuxWorker2"];
        inherit hostOpinion;
        hostOverrides.autoRecycle = true;
        capabilitiesOverride = {inherit recyclerTemplate;};
        provisioned = false;
        sandboxVmInputs =
          {
            sandboxvm = sandboxAgentInput;
            sandboxvmFleet = fleetLinuxVmInput;
          }
          // lib.optionalAttrs (provisionedVm != null) {sandboxvmFleet2 = provisionedVm;};
      };
    optOut.hostOpinion.linuxWorker2 = false;
    optedOut = fixture optOut;
    unprovisionedOptOut = fixture (optOut
      // {
        recyclerTemplate = false;
        provisionedVm = null;
      });
    defaults = fixture {};
    unsupported = fixture {recyclerTemplate = false;};
    missingVm = fixture {provisionedVm = null;};
    colliding = fixture {provisionedVm = secondVm // {inherit (fleetLinuxVmInput) vsockCid;};};
    workerIds = cfg: lib.sort builtins.lessThan (map (worker: worker.workerId) (fleetWorkers cfg));
    worker2 = builtins.head ((workersById defaults "fleet-linux-2") ++ [{}]);
    vm2 = defaults.sandboxvm.vms.fleet-linux-2 or {};
    hubMappings = cfg: map (r: r.recyclerUnit) (lib.filter (r: r.workerId == "fleet-linux-2") cfg.services.fleetHub.recyclers);
    hubUnits = lib.splitString "," (defaults.systemd.services.fleet-hub.environment.FLEET_RECYCLER_UNITS or "");
    checkOptOut = label: cfg:
      checkFailedAssertions label cfg []
      ++ requireFields label {linuxWorker2 = false;} cfg.fleet.host
      ++ proxyPolicyWiringViolations label cfg
      ++ requireFields "${label} proxy policy" {maxConcurrentStreams = 4;} (proxyPolicy cfg)
      ++ lib.optional (workerIds cfg != ["fleet-linux"]) "${label} must register only fleet-linux in the Linux fixture"
      ++ lib.optional (cfg.systemd.services ? "fleet-recycler@linux-2") "${label} unexpectedly defines the second Linux recycler unit"
      ++ lib.optional (cfg.services.fleetHub.sshKeyFiles ? fleet_linux_2_ssh || hubMappings cfg != [])
      "${label} unexpectedly wires a second Linux worker credential or recycler";
  in
    checkOptOut "amd-ws linuxWorker2 opt-out" optedOut
    ++ checkOptOut "amd-ws linuxWorker2 opt-out without prerequisites" unprovisionedOptOut
    ++ lib.optional (failedAssertions unsupported
      != [
        "amd-ws: enableFleetLinuxWorker2 needs a pi-config input with recyclerTemplate support (fleet-recycler@<name>.service)."
      ]) "amd-ws with linuxWorker2 but without recyclerTemplate support must fail its prerequisite assertion"
    ++ lib.optional (!lib.elem "amd-ws: enableFleetLinuxWorker2 needs inputs.nix-secrets.sandboxvmFleet2." (failedAssertions missingVm))
    "amd-ws with linuxWorker2 but without sandboxvmFleet2 must fail its prerequisite assertion"
    ++ requireFields "amd-ws host default" {linuxWorker2 = true;} defaults.fleet.host
    ++ map (message: "amd-ws linuxWorker2 default failed an assertion: ${message}") (failedAssertions defaults)
    ++ proxyPolicyWiringViolations "amd-ws linuxWorker2 default" defaults
    ++ requireFields "amd-ws default proxy policy" {maxConcurrentStreams = 6;} (proxyPolicy defaults)
    ++ lib.optional (workerIds defaults != ["fleet-linux" "fleet-linux-2"]) "amd-ws default must register both Linux workers exactly once"
    ++ requireFields "amd-ws fleet-linux-2 SSH transport" {
      hostAlias = secondVm.guestAddress;
      identityFile = "/run/credentials/fleet-hub.service/fleet_linux_2_ssh";
    } (worker2.ssh or {})
    ++ requireFields "amd-ws fleet-linux-2 SSH credential" {
      fleet_linux_2_ssh = "/run/secrets/fleet-nixos-worker-2-key";
    }
    defaults.services.fleetHub.sshKeyFiles
    ++ requireFields "sandboxvm second Linux VM" {
      os = "fleet-nixos";
      inherit (secondVm) id tap mac guestAddress sshHostPublicKey;
    }
    vm2
    ++ requireFields "sandboxvm second Linux VM vsock" {vsockCid = 5;} (vm2.fleetNixos or {})
    ++ lib.optional (!(defaults.microvm.vms ? fleet-linux-2)) "sandboxvm does not define the second Linux microVM"
    ++ lib.optional (!(defaults.systemd.services ? "fleet-recycler@linux-2")
      || hubMappings defaults != ["fleet-recycler@linux-2.service"]
      || !(lib.elem "fleet-linux-2=fleet-recycler@linux-2.service" hubUnits))
    "amd-ws default does not wire fleet-linux-2 to fleet-recycler@linux-2.service"
    ++ lib.optional (failedAssertions colliding != ["sandboxvm: microVM vsock CIDs must be unique."])
    "sandboxvm did not reject a vsock CID shared by the two Linux workers with its uniqueness assertion";
  amdWsRustVerifierVmChecks = let
    standardVm =
      fleetLinuxVmInput
      // {
        memoryMiB = 2048;
        workDiskMiB = 1024;
      };
    rustVm =
      standardVm
      // {
        inherit (stage4RustVm) name;
        id = "rust-verifier";
        tap = "tap-fleet-rust";
        mac = "52:54:00:12:34:5b";
        guestAddress = "192.168.83.25";
        memoryMiB = 4096;
        workDiskMiB = 4096;
        vsockCid = 6;
        sshHostPublicKey = darwinVmKeys.admin;
        forcedCommandAuthorizedKey = darwinVmKeys.worker;
      };
    fixture = rustVerifierVm: hostExtraConfig:
      evalAmdWs {
        inherit hostExtraConfig;
        hostOverrides = {
          inherit rustVerifierVm;
          linuxWorker2 = false;
          autoRecycle = true;
        };
        capabilitiesOverride = {
          llmProxy = true;
          recyclerTemplate = true;
        };
        provisioned = false;
        sandboxVmInputs = {
          sandboxvm = sandboxAgentInput;
          sandboxvmFleet = standardVm;
          sandboxvmFleetRustVerifier = rustVm;
        };
        piPackages.bun = pkgs.hello;
      };
    baseline = fixture false {};
    optedIn = fixture true {};
    missingMicrovm = fixture true {microvm.vms = lib.mkForce {${standardVm.name} = {};};};
    withShare = fixture true {sandboxvm.vms.${rustVm.name}.inputDir = "/srv/unexpected-share";};
    label = "amd-ws Rust verifier microVM";
    rustSizeFixture = overrides: fixture true {sandboxvm.vms.${rustVm.name} = overrides;};
    rustMemoryFailure = "sandboxvm: Fleet VM ${rustVm.name} uses the rust-verifier profile and needs memoryMiB of at least 4096 (MiB of RAM).";
    rustWorkDiskFailure = "sandboxvm: Fleet VM ${rustVm.name} uses the rust-verifier profile and needs fleetNixos.workDiskMiB of at least 4096 (MiB of /work disk).";
    workerId = "fleet-rust-verifier";
    workers = workersById optedIn workerId;
    recyclerService = "fleet-recycler@rust-verifier";
    recyclerUnit = "${recyclerService}.service";
    unitMappings = cfg: lib.splitString "," ((hubEnvironment cfg).FLEET_RECYCLER_UNITS or "");
    rustMapping = "${workerId}=${recyclerUnit}";

    # Evaluate the actual guest modules registered by sandboxvm. Mock only
    # the external MicroVM options and pi-config/pi-agent packages; use real
    # NixOS environment options and nixpkgs toolchain outputs.
    guestConfigs = lib.genAttrs [rustVm.name standardVm.name] (name: let
      entry = optedIn.microvm.vms.${name};
    in
      (import (pkgs.path + "/nixos/lib/eval-config.nix") {
        inherit (entry) pkgs;
        system = null;
        modules = [
          entry.config
          ({config, ...}: {
            options.microvm = attrsOption;
            # MicroVM normally declares the volume/share filesystems.
            config.fileSystems = lib.listToAttrs (
              map (volume: lib.nameValuePair volume.mountPoint {inherit (volume) fsType;}) config.microvm.volumes
              ++ map (share: lib.nameValuePair share.mountPoint {fsType = share.proto;}) config.microvm.shares
            );
          })
        ];
      }).config);
    checkGuest = vm: profile: inspect: let
      hostVm = optedIn.sandboxvm.vms.${vm.name} or {};
      entry = optedIn.microvm.vms.${vm.name} or {};
      guestLabel = "${label} (${vm.id})";
    in
      requireFields guestLabel {
        os = "fleet-nixos";
        inherit (vm) guestAddress memoryMiB;
      }
      hostVm
      ++ requireFields guestLabel {
        inherit profile;
        inherit (vm) workDiskMiB;
      } (hostVm.fleetNixos or {})
      ++ (
        if (entry.config or null) != null && (entry.pkgs or null) != null
        then inspect guestLabel entry.pkgs guestConfigs.${vm.name}
        else ["${guestLabel}: missing microvm.vms.${vm.name} guest configuration"]
      );
    hasPackage = guest: pkg: builtins.elem (toString pkg) (map toString guest.environment.systemPackages);
    rustCompiler = guestPkgs: {inherit (guestPkgs) rustc cargo;};
    rustPackages = guestPkgs: {
      inherit (guestPkgs) rustc clippy rustfmt cargo-deny cargo-vet;
      "sqlite.dev" = guestPkgs.sqlite.dev;
      "openssl.dev" = guestPkgs.openssl.dev;
    };
    wrappedPrograms = ["cargo" "pkg-config"];
    wrappers = guest: program:
      builtins.filter (pkg: lib.getName pkg == "${program}-fleet-rust-verifier") guest.environment.systemPackages;
    cargoTargetRule = "d /work/.cargo-target 0700 agent agent -";
    rustGuest = guestConfigs.${rustVm.name};
    rustGuestPkgs = optedIn.microvm.vms.${rustVm.name}.pkgs;
    wrappedCargo = builtins.head (wrappers rustGuest "cargo");
    wrappedPkgConfig = builtins.head (wrappers rustGuest "pkg-config");
    # A Cargo external subcommand observes the real environment after the
    # wrapper execs Cargo, without inspecting its shell syntax or building crates.
    cargoProbe = pkgs.writeShellScriptBin "cargo-fleet-wrapper-probe" ''
      set -eu
      [[ ''${CARGO_NET_OFFLINE-} == true ]] || { echo 'wrapped cargo did not set CARGO_NET_OFFLINE=true' >&2; exit 1; }
      [[ ''${CARGO_TARGET_DIR-} == /work/.cargo-target ]] || { echo 'wrapped cargo did not set CARGO_TARGET_DIR=/work/.cargo-target' >&2; exit 1; }
      for expected in ${rustGuestPkgs.sqlite.dev}/lib/pkgconfig ${rustGuestPkgs.openssl.dev}/lib/pkgconfig; do
        case ":''${PKG_CONFIG_PATH-}:" in
          *":$expected:"*) ;;
          *) echo "wrapped cargo PKG_CONFIG_PATH lacks $expected" >&2; exit 1 ;;
        esac
      done
    '';
    runtimeProof = ''
      for module in sqlite3 openssl; do
        env -i PATH=${wrappedPkgConfig}/bin pkg-config --exists "$module" \
          || { echo "wrapped pkg-config could not find $module with a clean environment" >&2; exit 1; }
      done
      env -i PATH=${wrappedCargo}/bin cargo --version \
        || { echo 'wrapped cargo --version failed with a clean environment' >&2; exit 1; }
      cargo_probe_home=$(mktemp -d)
      (
        cd "$cargo_probe_home"
        env -i PATH=${wrappedCargo}/bin:${cargoProbe}/bin HOME="$cargo_probe_home" cargo fleet-wrapper-probe
      ) || { echo 'wrapped cargo environment probe failed' >&2; exit 1; }
    '';

    firewall = optedIn.networking.nftables;
    table = firewall.tables."pi-agent-isolation" or {};
    # Inspect the forward hook, not a matching comment or rule in another
    # chain. Unfold continued rules so an earlier terminating verdict cannot
    # hide on a separate line.
    ruleLines = lib.splitString "\n" (lib.replaceStrings ["\\\n"] [" "] (table.content or ""));
    beforeForward = takeWhile (line: builtins.match ''[[:space:]]*chain[[:space:]]+forward[[:space:]]*\{[[:space:]]*'' line == null) ruleLines;
    forwardLines =
      takeWhile (line: builtins.match ''[[:space:]]*}[[:space:]]*'' line == null)
      (lib.drop (lib.length beforeForward + 1) ruleLines);
    verdictLines =
      takeWhile (line:
        !lib.any (word: lib.elem word ["accept" "return" "goto"])
        (execWords (lib.removeSuffix ";" (builtins.head (lib.splitString " comment " line)))))
      (lib.filter (line: lib.take 1 (execWords line) != ["type"]) forwardLines);
    egressMatch = ''iifname "${sandboxAgentInput.bridge}" ip saddr ${rustVm.guestAddress}'';
    egressVerdict = ''drop comment "Block all forwarded egress from fleet guest ${rustVm.id}"'';
    dropsVerifierEgress =
      lib.any (line: let
        words = builtins.filter builtins.isString (builtins.split "[[:space:]]+" (lib.removeSuffix ";" (lib.trim line)));
      in
        lib.elem (lib.concatStringsSep " " words) [
          "${egressMatch} ${egressVerdict}"
          "${egressMatch} counter ${egressVerdict}"
        ])
      verdictLines;
    violations =
      checkFailedAssertions "${label} off" baseline []
      ++ checkFailedAssertions "${label} at both Rust floors and standard at 2048 MiB RAM / 1024 MiB work" optedIn []
      ++ checkFailedAssertions "${label} with memoryMiB = 4095" (rustSizeFixture {memoryMiB = lib.mkForce 4095;}) [rustMemoryFailure]
      ++ checkFailedAssertions "${label} with workDiskMiB = 4095" (rustSizeFixture {fleetNixos.workDiskMiB = lib.mkForce 4095;}) [rustWorkDiskFailure]
      ++ checkFailedAssertions "${label} with workDiskMiB = null" (rustSizeFixture {fleetNixos.workDiskMiB = lib.mkForce null;}) [
        "sandboxvm: Fleet VM ${rustVm.name} needs every sandboxvm.vms.${rustVm.name}.fleetNixos.* option set (except fleetRuntimePackage)."
        rustWorkDiskFailure
      ]
      ++ checkFailedAssertions "${label} without a registered guest" missingMicrovm [
        "amd-ws: enableFleetRustVerifierVm needs the sandboxvmFleetRustVerifier VM in microvm.vms."
      ]
      ++ checkFailedAssertions "${label} with a host input share" withShare [
        "sandboxvm: fleet-nixos VM ${rustVm.id} must not have inputDir, piDir or gcloudDir (it is shareless)."
      ]
      ++ proxyPolicyWiringViolations "${label} off" baseline
      ++ proxyPolicyWiringViolations "${label} on" optedIn
      ++ requireFields "${label} off" {maxConcurrentStreams = 4;} (proxyPolicy baseline)
      ++ requireFields "${label} on" {maxConcurrentStreams = 6;} (proxyPolicy optedIn)
      ++ lib.optional (workersById baseline workerId != [] || baseline.systemd.services ? ${recyclerService})
      "${label}: worker or recycler registered while opted out"
      ++ lib.optional (lib.length workers != 1) "${label}: expected exactly one ${workerId} worker"
      ++ requireFields label {isolationProfile = "rust-verifier-vm";} (builtins.head (workers ++ [{}]))
      ++ lib.optional (!(optedIn.systemd.services ? ${recyclerService})
        || !(optedIn.systemd.services.${recyclerService}.enable or true)
        || lib.filter (lib.hasPrefix "${workerId}=") (unitMappings optedIn) != [rustMapping])
      "${label}: hub must map ${workerId} to the enabled ${recyclerUnit}"
      ++ checkGuest rustVm "rust-verifier" (guestLabel: guestPkgs: guest:
        lib.concatLists (lib.mapAttrsToList (name: pkg:
            lib.optional (!hasPackage guest pkg) "${guestLabel}: guest environment lacks ${name}") (rustPackages guestPkgs))
        ++ lib.concatMap (program:
          lib.optional (lib.length (wrappers guest program) != 1) "${guestLabel}: expected exactly one wrapped ${program} package"
          ++ lib.optional (hasPackage guest guestPkgs.${program}) "${guestLabel}: guest environment includes raw ${program}")
        wrappedPrograms
        ++ lib.optional (!lib.elem cargoTargetRule guest.systemd.tmpfiles.rules)
        "${guestLabel}: missing tmpfiles rule ${cargoTargetRule}"
        ++ requireFields guestLabel {CARGO_NET_OFFLINE = "true";} guest.environment.variables
        ++ lib.optional (lib.trim (guest.environment.variables.PKG_CONFIG_PATH or "") == "")
        "${guestLabel}: guest environment lacks a non-empty PKG_CONFIG_PATH"
        ++ lib.optional (map (share: {inherit (share) mountPoint readOnly;}) guest.microvm.shares
          != [
            {
              mountPoint = "/var/lib/ssh";
              readOnly = true;
            }
          ])
        "${guestLabel}: the only guest share must be the read-only host-key mount")
      ++ checkGuest standardVm "standard" (guestLabel: guestPkgs: guest:
        lib.concatLists (lib.mapAttrsToList (name: pkg:
            lib.optional (hasPackage guest pkg) "${guestLabel}: standard guest unexpectedly includes ${name}") (rustCompiler guestPkgs))
        ++ lib.concatMap (program:
          lib.optional (wrappers guest program != []) "${guestLabel}: standard guest unexpectedly includes wrapped ${program}")
        wrappedPrograms
        ++ lib.optional (lib.any (rule: lib.take 1 (lib.drop 1 (execWords rule)) == ["/work/.cargo-target"]) guest.systemd.tmpfiles.rules)
        "${guestLabel}: standard guest unexpectedly has a tmpfiles rule for /work/.cargo-target"
        ++ lib.optional (guest.environment.variables ? CARGO_NET_OFFLINE)
        "${guestLabel}: standard guest unexpectedly sets CARGO_NET_OFFLINE")
      ++ lib.optional (!firewall.enable
        || (table.family or null) != "inet"
        || !lib.any (line: lib.take 5 (execWords line) == ["type" "filter" "hook" "forward" "priority"]) forwardLines
        || !dropsVerifierEgress)
      "${label}: missing unconditional nftables forward drop for ${rustVm.guestAddress}";
  in {inherit violations runtimeProof;};
  amdWsCheckedInViolations = let
    checkedInArgs = {
      checkedInHostOptions = fleetHostOptionNames;
      capabilitiesOverride = {
        llmProxy = true;
        multiwireProxy = true;
        persistentPins = true;
        restoreEpochGuard = true;
        decisionRecords = true;
        recyclerTemplate = true;
        toolCatalog = true;
        autoRouteDailyLimit = true;
        darwinWorker = true;
        darwinTools = true;
        orchestrator = true;
        fvVerifier = true;
      };
      darwinVm = darwinPairingSettings // {allowWorkspaceTools = true;};
      piPackages = {
        fleet-decision-auth = mockDecisionAuthPackage;
        fleet-orchestrator = mockOrchestrator;
        fleet-fv-supervisor = mockFvSupervisor;
      };
      secretOverrides = {
        fleetDecisionAuthConfig = decisionAuthConfigPath;
        fleetFvVmProgram = fvSettings.vmProgram;
        sandboxvmFleet2 = fleetLinux2VmInput;
        sandboxvmFleetRustVerifier = stage4RustVm;
      };
      extraMicrovms = {
        ${fleetLinux2VmInput.name} = {};
        ${stage4RustVm.name} = {};
      };
    };
    defaultWs = evalAmdWs checkedInArgs;
    flipped = {
      autoRecycle = true;
      restoreEpochGuard = true;
      darwinWorker = true;
      darwinWorkspaceTools = true;
      windowsWorker = true;
      windowsWorkspaceTools = false;
    };
    flippedWs = evalAmdWs (checkedInArgs // {hostOpinion = flipped;});
    check = label: cfg: let
      toggles = cfg.fleet.host;
      profile = enabled:
        if enabled
        then "workspace"
        else "none";
      optionalProfile = workerEnabled: toolsEnabled: lib.optional workerEnabled (profile toolsEnabled);
      profiles = workerId: default: map (worker: worker.toolProfile or default) (workersById cfg workerId);
      workers = builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.services.fleetHub.workersJson.text);
      canaries = workersById cfg "tlamini";
    in
      map (message: "amd-ws ${label} fixture failed an assertion: ${message}") (failedAssertions cfg)
      ++ lib.optional (!lib.all (name: builtins.isBool (toggles.${name} or null)) fleetHostOptionNames)
      "amd-ws ${label} fixture lacks boolean Fleet host opt-ins"
      # Linux omits toolProfile in its default (none) mode.
      ++ lib.optional (profiles "fleet-linux" "none" != [(profile toggles.workspaceTools)])
      "amd-ws ${label} Linux tool profile does not follow workspaceTools"
      ++ lib.optional (profiles "fleet-linux-2" "none" != optionalProfile toggles.linuxWorker2 toggles.workspaceTools)
      "amd-ws ${label} second Linux worker or tool profile does not follow Fleet host opt-ins"
      ++ lib.optional (profiles "fleet-rust-verifier" "none" != optionalProfile toggles.rustVerifierVm toggles.workspaceTools)
      "amd-ws ${label} Rust verifier worker or tool profile does not follow Fleet host opt-ins"
      ++ lib.optional (profiles "fleet-windows" null != optionalProfile toggles.windowsWorker toggles.windowsWorkspaceTools)
      "amd-ws ${label} Windows worker or tool profile does not follow Fleet host opt-ins"
      ++ lib.optional (profiles "fleet-darwin" null != optionalProfile toggles.darwinWorker toggles.darwinWorkspaceTools)
      "amd-ws ${label} Darwin worker or tool profile does not follow Fleet host opt-ins"
      ++ lib.optional (map (worker: worker.isolationProfile or null) canaries != lib.optional toggles.tlamini "darwin-canary-user")
      "amd-ws ${label} does not retain the separate tlamini canary when opted in"
      ++ lib.optional (lib.any (worker:
          worker ? toolProfile && !(builtins.elem worker.workerId ["fleet-linux" "fleet-linux-2" "fleet-rust-verifier" "fleet-windows" "fleet-darwin"]))
        workers)
      "amd-ws ${label} assigns a tool profile outside the Fleet VM workers";
  in
    check "checked-in" defaultWs
    ++ requireFields "amd-ws checked-in rollout" {
      multiwireProxy = true;
      linuxWorker2 = true;
      restoreEpochGuard = true;
      decisionRecords = true;
      orchestrator = true;
      fvVerifier = true;
      rustVerifierVm = true;
    }
    defaultWs.fleet.host
    ++ lib.optional (!(defaultWs.systemd.services ? "fleet-recycler@rust-verifier")
      || !(defaultWs.systemd.services."fleet-recycler@rust-verifier".enable or true))
    "amd-ws checked-in default does not register an enabled fleet-recycler@rust-verifier.service"
    ++ requireFields "amd-ws flipped rollout" flipped flippedWs.fleet.host
    ++ check "flipped rollout" flippedWs;

  amdWsDarwinViolations = let
    inherit (amdWsDarwin) fixture;
    darwinVm = darwinPairingSettings;
    optedIn = fixture true {};
    rolledBack = fixture false {darwinVm = null;};
    workerName = "fleet-darwin";
    checkCanary = label: cfg:
      lib.optional (map (worker: worker.isolationProfile or null) (workersById cfg "tlamini") != ["darwin-canary-user"])
      "amd-ws ${label} does not retain the separate tlamini bare-metal canary";
    workerKey = "fleet-darwin-worker-key";
    vmctlKey = "fleet-darwin-vmctl-key";
    relayKey = "fleet-darwin-relay-key";
    hubKeys = optedIn.services.fleetHub.sshKeyFiles;
    secrets = optedIn.sops.secrets;
    proxy = optedIn.services.fleetDarwinProxy;
    pairedVm =
      (evalDarwinVm {
        enable = true;
        inputs = mkDarwinVmInputs {vm = darwinVm;};
      }).config;
    optedInWorkers = workersById optedIn workerName;
    worker =
      if lib.length optedInWorkers == 1
      then builtins.head optedInWorkers
      else {};
    invalid =
      {
        "null worker public key" = {
          args.darwinVm.workerPublicKey = null;
          identifies = ["workerPublicKey"];
        };
        "invalid worker public key" = {
          args.darwinVm.workerPublicKey = "ssh-rsa AAAA";
          identifies = ["workerPublicKey"];
        };
        "missing VM inputs" = {
          args.darwinVm = null;
          exact = "amd-ws: enableFleetDarwin needs inputs.nix-secrets.tlaminiDarwinVm.";
        };
        "bad host" = {
          args.darwinVm.tlaminiHost = "-bad host";
          identifies = ["tlaminiHost" "hostAlias"];
        };
        "non-ed25519 host public key" = {
          args.darwinVm.tlaminiHostPublicKey = "ssh-rsa AAAA";
          identifies = ["tlaminiHostPublicKey" "hostPublicKey"];
        };
        "bad VM-control user" = {
          args.darwinVm.vmctlUser = "-bad";
          identifies = ["vmctlUser"];
        };
        "bad relay user" = {
          args.darwinVm.relayUser = "-bad";
          identifies = ["relayUser"];
        };
        "bad guest user" = {
          args.darwinVm.guestUser = "-bad";
          identifies = ["guestUser"];
        };
        "shared VM-control / relay user" = {
          args.darwinVm.vmctlUser = darwinVm.relayUser;
          identifies = ["vmctlUser" "relayUser"];
        };
        "different valid VM-control user" = {
          args.darwinVm.vmctlUser = "test-vmctl";
          identifies = ["vmctlUser"];
        };
        "different valid relay user" = {
          args.darwinVm.relayUser = "test-relay";
          identifies = ["relayUser"];
        };
        "under-budget startup timeout" = {
          args.darwinVm.readyTimeoutSec = 9;
          identifies = ["readyTimeoutSec"];
        };
        "non-integer startup timeout" = {
          args.darwinVm.readyTimeoutSec = 20.5;
          identifies = ["readyTimeoutSec"];
        };
        "over-budget startup timeout" = {
          args.darwinVm.readyTimeoutSec = 221;
          identifies = ["readyTimeoutSec"];
        };
        "no Darwin capability" = {
          args.omitCapability = "darwinWorker";
          identifies = ["darwinWorker" "darwin-shareless-vm"];
        };
        "no per-worker UID capability" = {
          args.capabilitiesOverride.perWorkerRecyclerUids = false;
          identifies = ["perWorkerRecyclerUids" "FLEET_RECYCLER_UIDS"];
        };
        "autoRecycle disabled" = {
          args.hostOverrides.autoRecycle = false;
          identifies = ["autoRecycle"];
        };
      }
      // lib.genAttrs ["workerPublicKey" "vmctlAuthorizedKey" "relayAuthorizedKey"] (field: {
        args.omitDarwinField = field;
        identifies = [field];
      })
      // lib.genAttrs darwinForbiddenRoles (role: {
        args.darwinVm.workerPublicKey = (lib.concatStringsSep " " (lib.take 2 (lib.splitString " " darwinVmKeys.${role}))) + " retagged";
        exact = "tlaminiDarwinVm.workerPublicKey is required: an ssh-ed25519 public key that differs from the vmctl, relay, agent, admin and fleet-worker keys.";
      });
  in
    lib.optional (rolledBack.fleet.host.darwinWorker != false) "amd-ws does not honor explicit Darwin opt-out"
    ++ lib.optional (workersById rolledBack workerName != []) "amd-ws registers a Darwin VM worker when opted out"
    ++ lib.optional (rolledBack.systemd.services ? ${darwinProxyName} || rolledBack.systemd.services ? fleet-recycler-darwin)
    "amd-ws defines a Darwin VM unit or recycler when opted out"
    ++ lib.optional ((rolledBack.services.fleetHub.enableDarwinProxy or null) != false) "amd-ws grants the Darwin proxy group when opted out"
    ++ lib.optional (failedAssertions rolledBack != []) "amd-ws fails an assertion with explicit Darwin opt-out and no VM inputs"
    ++ lib.optional (failedAssertions (fixture false {darwinVm = "not-a-VM-record";}) != [])
    "amd-ws evaluates malformed Darwin VM inputs despite opt-out"
    ++ checkCanary "opt-out" rolledBack
    ++ checkCanary "opt-in" optedIn
    ++ map (message: "amd-ws Darwin opt-in failed an assertion: ${message}") (failedAssertions optedIn)
    ++ lib.optional (lib.length optedInWorkers != 1) "amd-ws does not register exactly one fleet-darwin VM worker when opted in"
    ++ requireFields "amd-ws Darwin worker" {
      platform = "darwin";
      isolationProfile = "darwin-shareless-vm";
      toolProfile = "none";
    }
    worker
    ++ requireFields "amd-ws Darwin worker SSH" {
      hostAlias = "fleet-darwin";
      knownHostsFile = darwinKnownHosts;
      identityFile = "/run/credentials/fleet-hub.service/${workerKey}";
      sshBin = builtins.unsafeDiscardStringContext (toString proxy.sshBin);
      user = darwinVm.guestUser;
      remoteCommand = ["pi-worker-shim" "--stdio" "--darwin-vm"];
    } (worker.ssh or {})
    ++ requireFields "amd-ws Darwin worker-key binding" {
      darwinExpectedWorkerPublicKey = darwinVmKeys.darwinWorker;
      inherit darwinForbiddenPublicKeys;
    }
    optedIn.services.fleetHub
    ++ lib.optional ((hubKeys.${workerKey} or null) != "/run/secrets/${workerKey}") "amd-ws hub lacks the Darwin guest worker credential"
    ++ lib.concatMap (name:
      lib.optional (hubKeys ? ${name} || lib.elem "/run/secrets/${name}" (builtins.attrValues hubKeys))
      "amd-ws exposes proxy-only credential ${name} to the hub") [vmctlKey relayKey]
    ++ lib.concatMap (name:
      requireFields "amd-ws secret ${name}" {
        owner = "root";
        group = "root";
        mode = "0400";
        restartUnits = [];
      } (secrets.${name} or {})) [workerKey vmctlKey relayKey]
    ++ requireFields "amd-ws Darwin proxy wiring" {
      enable = true;
      hostAlias = darwinVm.tlaminiHost;
      hostPublicKey = darwinVm.tlaminiHostPublicKey;
      inherit (darwinVm) vmctlUser relayUser guestUser readyTimeoutSec workerPublicKey;
      vmctlKeyFile = "/run/secrets/${vmctlKey}";
      relayKeyFile = "/run/secrets/${relayKey}";
    }
    proxy
    ++ lib.optional (failedAssertions pairedVm != []) "tlamini rejects the shared amd-ws Darwin VM record"
    ++ lib.optional (lib.sort builtins.lessThan pairedVm.users.knownUsers != lib.sort builtins.lessThan [proxy.vmctlUser proxy.relayUser])
    "amd-ws proxy SSH accounts do not match the accounts provisioned on tlamini"
    ++ lib.optional (!(optedIn.services.fleetRecycler.darwin.enable or false)) "amd-ws does not enable Darwin recycling when opted in"
    ++ lib.optional (!(optedIn.systemd.services ? ${darwinProxyName}) || !(optedIn.systemd.services ? fleet-recycler-darwin))
    "amd-ws opt-in does not generate both Darwin units"
    ++ lib.optional (!(optedIn.services.fleetHub.enableDarwinProxy or false)) "amd-ws does not enable Darwin proxy access for the hub"
    ++ lib.concatMap (label: let
      test = invalid.${label};
      inherit (test) args;
      errors = failedAssertions (fixture true args);
      identifiesFailure = message:
        if test ? exact
        then message == test.exact
        else lib.any (name: lib.hasInfix (lib.toLower name) (lib.toLower message)) test.identifies;
    in
      lib.optional (failedAssertions (fixture false args) != []) "amd-ws runs Darwin-only assertions when opted out (${label})"
      ++ lib.optional (!(lib.any identifiesFailure errors)) "amd-ws lacks a targeted Darwin assertion for ${label}")
    (builtins.attrNames invalid);
  amdWsDarwinToolsViolations = let
    inherit (amdWsDarwin) fixture;
    allowed = {
      checkedInHostOptions = ["darwinWorkspaceTools"];
      # Keep the default-off and priority cases independent of the rollout.
      # Exercise the standalone option default as a host-level mkDefault.
      hostDefaults.darwinWorkspaceTools = defaults.fleet.host.darwinWorkspaceTools;
      hostOpinion.darwinWorkspaceTools = true;
      capabilitiesOverride.darwinTools = true;
      darwinVm.allowWorkspaceTools = true;
    };
    on = fixture true allowed;
    defaultOff = fixture true (removeAttrs allowed ["hostOpinion"]);
    weakerOptIn = fixture true (allowed // {hostOpinion.darwinWorkspaceTools = lib.mkOverride 1200 true;});
    explicitOff = fixture true (allowed // {hostOpinion.darwinWorkspaceTools = false;});
    shim = ["pi-worker-shim" "--stdio" "--darwin-vm"];
    check = label: profile: command: cfg: let
      workers = workersById cfg "fleet-darwin";
    in
      lib.optional (failedAssertions cfg != []) "amd-ws Darwin workspace tools ${label}: unexpected failed assertions"
      ++ lib.optional (map (worker: worker.toolProfile or null) workers != [profile])
      "amd-ws Darwin workspace tools ${label}: expected exactly one fleet-darwin with toolProfile ${profile}"
      ++ lib.optional (map (worker: worker.ssh.remoteCommand or null) workers != [command])
      "amd-ws Darwin workspace tools ${label}: incorrect fleet-darwin remoteCommand";
    reject = label: workerEnabled: args:
      lib.optional (failedAssertions (fixture workerEnabled args) == [])
      "amd-ws Darwin workspace tools opt-in must fail an assertion when ${label}";
    canary = workersById on "tlamini";
  in
    lib.optional ((defaultOff.fleet.host.darwinWorkspaceTools or null) != false)
    "amd-ws fleet.host.darwinWorkspaceTools must default to false"
    ++ lib.optional ((weakerOptIn.fleet.host.darwinWorkspaceTools or null) != false)
    "amd-ws Darwin workspace tools default must beat a weaker host opinion"
    ++ check "default off" "none" shim defaultOff
    ++ check "explicit off" "none" shim explicitOff
    ++ check "opt-in" "workspace" (shim ++ ["--allow-darwin-vm-tools"]) on
    ++ lib.optional (map (worker: worker.isolationProfile or null) canary
      != ["darwin-canary-user"]
      || lib.any (worker: (worker.toolProfile or null) == "workspace") canary
      || map (worker: worker.ssh.remoteCommand or null) canary != [["pi-worker-shim" "--stdio"]])
    "amd-ws Darwin workspace tools opt-in changes the separate tlamini canary's isolation or tool access"
    ++ reject "darwinWorker is false" false allowed
    ++ reject "pi-config darwinTools is false" true (allowed // {capabilitiesOverride.darwinTools = false;})
    ++ reject "tlaminiDarwinVm.allowWorkspaceTools is absent" true (allowed // {omitDarwinField = "allowWorkspaceTools";})
    ++ reject "tlaminiDarwinVm.allowWorkspaceTools is false" true (allowed // {darwinVm.allowWorkspaceTools = false;});

  # Exercise the real nix-darwin module, but never activate it on the Linux runner.
  darwinVmPath = ./tlamini-fleet-darwin-vm.nix;
  darwinVmSource = ./sandboxvm/darwin;
  darwinVmFiles = [
    "net-sink-exec.c"
    "vsock-connect.c"
    "vsock-sshd-bridge.c"
    "fleet-darwin-adapt.sh"
    "fleet-darwin-boot.sh"
    "fleet-darwin-seal.sh"
  ];
  darwinVmKeys = {
    # Disposable public test keys; no production input is loaded.
    darwinWorker = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO93+9FQ9LkZCKJFwG0F/Lr3Uw52pZ1+vXDe0ofMcaIW darwin-worker-unit-fixture";
    agent = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG9LypPynvw1PvH/KtzMb/LrsCV2UMZZtdmgoohjrbuF agent-unit-fixture";
    admin = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEnHQQuNuuo0/T4M/XFX4FcylNHpSkW8EsJusNRy/WzR admin-unit-fixture";
    worker = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ8JX4SEjmhpuCdspXvD+FHVZfUl/AgDjitS/qRnjogT worker-unit-fixture";
    vmctl = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICGv6HIymnsWYcV1q/CBwt2kz+z3nL7BZIajJIhwq4i vmctl-unit-fixture";
    relay = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAP/IrwtWFltn6zykl0i33RkB2vQ5elCurGJhSnvjPt3 relay-unit-fixture";
  };
  darwinForbiddenRoles = ["vmctl" "relay" "agent" "admin" "worker"];
  darwinForbiddenPublicKeys = map (role: darwinVmKeys.${role}) darwinForbiddenRoles;
  darwinVmHostSettings = {
    authorizedKey = darwinVmKeys.agent;
    adminAuthorizedKey = darwinVmKeys.admin;
    fleetWorkerAuthorizedKey = darwinVmKeys.worker;
    agentUid = 502;
    fleetWorkerUid = 531;
  };
  darwinVmSecrets = {
    workerPublicKey = darwinVmKeys.darwinWorker;
    vmctlAuthorizedKey = darwinVmKeys.vmctl;
    relayAuthorizedKey = darwinVmKeys.relay;
  };
  # Match the worker shell fixture's macOptions, not the Linux option stub.
  darwinVmOptions.options = {
    inherit (commonStubs.options) assertions;
    users.knownUsers = listOption types.str;
    users.users = option (types.lazyAttrsOf types.raw) {};
    environment.etc = option (types.lazyAttrsOf types.raw) {};
    environment.systemPackages = commonStubs.options.environment.systemPackages;
    system.activationScripts.preActivation.text = option types.lines "";
    system.activationScripts.postActivation.text = option types.lines "";
  };
  mkDarwinVmInputs = {
    vm ? darwinVmSecrets,
    tlamini ? darwinVmHostSettings,
    old ? false,
    toolsCapability ? null,
  }: {
    nix-secrets = {inherit tlamini;} // lib.optionalAttrs (vm != null) {tlaminiDarwinVm = vm;};
    pi-config =
      {
        outPath = toString ./.;
        packages.${pkgs.stdenv.hostPlatform.system}.fleet-runtime = mockFleetRuntime;
      }
      // lib.optionalAttrs (!old) {
        fleetCapabilities = {darwinWorker = true;} // lib.optionalAttrs (toolsCapability != null) {darwinTools = toolsCapability;};
      };
  };
  runtimeTreeFixture = pkgs.runCommand "darwin-runtime-tree-fixture" {} ''
    mkdir -p "$out/bin" "$out/share/pi-config/fleet/worker-shim" "$out/share/pi-config/fleet/cli" \
      "$out/share/pi/node_modules/@earendil-works/pi-coding-agent/dist/bundle"
    printf 'runtime fixture\n' > "$out/bin/bun"
    touch "$out/share/pi-config/fleet/worker-shim/main.ts" "$out/share/pi-config/fleet/cli/bunfig.toml" \
      "$out/share/pi/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"
  '';
  evalDarwinVm = {
    inputs ? mkDarwinVmInputs {},
    enable ? null,
    testPkgs ? pkgs,
  }:
    lib.evalModules {
      specialArgs = {
        inherit inputs;
        pkgs = testPkgs;
      };
      modules =
        [darwinVmOptions darwinVmPath]
        ++ lib.optional (enable != null) {fleet.tlaminiDarwinVm.enable = enable;};
    };
  # These modules share one macOS account namespace. sysadminctl can silently
  # abort activation if two accounts have the same RealName (description).
  checkDarwinUniqueDescriptions = users: let
    names = builtins.attrNames (lib.filterAttrs (_: user: (user.uid or null) != null) users);
    description = name: users.${name}.description or null;
    valid = name: builtins.isString (description name) && lib.trim (description name) != "";
    groups = lib.groupBy description (builtins.filter valid names);
  in
    map (name: "missing or empty RealName: ${name}") (builtins.filter (name: !valid name) names)
    ++ map (accounts: "duplicate RealName: ${lib.concatStringsSep ", " accounts}")
    (builtins.filter (accounts: builtins.length accounts > 1) (builtins.attrValues groups));
  darwinRealNameViolations = let
    inputs = lib.recursiveUpdate (mkDarwinVmInputs {}) {pi-config.fleetCapabilities.llmProxy = true;};
    baseHost = import ./tlamini.nix {
      inherit inputs lib;
      pkgs = mockPkgs;
    };
    host =
      (lib.evalModules {
        specialArgs = {
          inherit inputs;
          pkgs = mockPkgs;
        };
        modules = [
          darwinVmOptions
          ./tlamini-fleet-worker.nix
          darwinVmPath
          {
            fleet.tlamini.enable = true;
            fleet.tlaminiDarwinVm.enable = true;
            inherit (baseHost) users;
          }
        ];
      }).config;
    users = host.users.users;
    duplicates = {
      canary = {
        uid = 501;
        description = "Shared fixture name";
      };
      relay = {
        uid = 502;
        description = "Shared fixture name";
      };
      unmanaged = {
        uid = null;
        description = "Shared fixture name";
      };
    };
    invalid = {
      missing.uid = 501;
      blank = {
        uid = 502;
        description = " ";
      };
      empty = {
        uid = 503;
        description = "";
      };
      nonString = {
        uid = 504;
        description = 0;
      };
      unmanaged.description = 0;
    };
  in
    map (message: "Fleet account fixture failed an assertion: ${message}") (failedAssertions host)
    ++ lib.concatMap (name: lib.optional ((users.${name}.uid or null) == null) "missing managed account: ${name}")
    ["agent" "fleet-worker" "fleet-darwin-relay" "fleet-darwin-vmctl"]
    ++ checkDarwinUniqueDescriptions users
    ++ lib.optional (checkDarwinUniqueDescriptions duplicates != ["duplicate RealName: canary, relay"])
    "duplicate RealName negative control did not report both managed accounts"
    ++ lib.optional (checkDarwinUniqueDescriptions invalid != map (name: "missing or empty RealName: ${name}") ["blank" "empty" "missing" "nonString"])
    "invalid RealName negative control did not report each invalid managed account";

  darwinGuestScriptViolations = let
    # Source-level regression guard, not a Bash parser. Recognize command
    # positions (including pipelines, substitutions and compound commands),
    # not mere mentions in identifiers or operands; skip full comment lines.
    commandStart = "(^|.*[;&|(`]|(^|.*[;&|(`])[[:blank:]]*(if|elif|then|else|do)[[:blank:]]+)[[:blank:]]*((command|exec|!)[[:blank:]]+)*";
    invokes = command: line: builtins.match (commandStart + command + "([[:blank:];&|)]|$).*") line != null;
    identifier = "[[:alpha:]_][[:alnum:]_]*";
    array = "[$][{](${identifier})[[]@[]]";
    unguardedArray = line: let
      # A bash 3.2 guard is safe only when it checks the array it expands.
      guard = array + "[+]\"" + array + "[}]\"[}]";
    in
      lib.any (part:
        if builtins.isString part
        then builtins.match (".*\"" + array + "[}]\".*") part != null
        else builtins.elemAt part 0 != builtins.elemAt part 1)
      (builtins.split guard line);
    scan = matches: source:
      lib.concatLists (lib.imap1 (number: line:
          lib.optional (builtins.match "[[:blank:]]*#.*" line == null && matches line) number)
        (lib.splitString "\n" source));
    checkDarwinBootNoDiskutilMount = scan (invokes "(/usr/sbin/)?diskutil[[:blank:]]+(mount|unmount|unmountDisk|eject)");
    checks = {
      install = scan (invokes "(/usr/bin/)?install");
      diskutil = checkDarwinBootNoDiskutilMount;
      "unguarded array expansion" = scan unguardedArray;
    };
    cases = [
      {
        rule = "install";
        source = ''
          # install -d /example
          install -d /example
          true && /usr/bin/install -m 0755 ./src ./dst
          mkdir -p /example
          echo install
        '';
        expected = [2 3];
      }
      {
        rule = "diskutil";
        source = ''
          # diskutil eject /dev/disk1
          diskutil list -plist
          diskutil mount readOnly /dev/disk3s1
          diskutil unmount force /dev/disk3s1
          if diskutil mount /dev/disk1; then true; fi
          true; /usr/sbin/diskutil unmount /dev/disk1
          true; /usr/sbin/diskutil unmountDisk /dev/disk1
          if result=$(diskutil eject /dev/disk1); then true; fi
          /sbin/umount /example
        '';
        expected = [3 4 5 6 7 8];
      }
      {
        rule = "unguarded array expansion";
        source = ''
          # exec shim "''${extra_args[@]}"
          exec shim "''${extra_args[@]}"
          exec shim ''${extra_args[@]+"''${extra_args[@]}"}
          exec shim ''${extra_args[@]+"''${other_args[@]}"}
          exec shim ''${extra_args[@]+"''${extra_args[@]}"} "''${other_args[@]}"
        '';
        expected = [2 4 5];
      }
    ];
    adapt = "fleet-darwin-adapt.sh";
    boot = "fleet-darwin-boot.sh";
    inspect = file: rule:
      map (number: "machines/sandboxvm/darwin/${file}:${toString number}: forbidden ${rule}")
      (checks.${rule} (builtins.readFile (darwinVmSource + "/${file}")));
  in
    lib.concatMap ({
      rule,
      source,
      expected,
    }:
      lib.optional (checks.${rule} source != expected) "${rule} source scanner failed its negative/positive control")
    cases
    ++ inspect adapt "install"
    ++ inspect boot "install"
    ++ inspect boot "diskutil"
    ++ inspect adapt "unguarded array expansion";
  darwinRetrospectiveViolations = darwinRealNameViolations ++ darwinGuestScriptViolations;

  darwinVmDefault = evalDarwinVm {inputs = {};};
  darwinVmEnabled = (evalDarwinVm {enable = true;}).config;
  darwinVmCustom =
    (evalDarwinVm {
      enable = true;
      inputs = mkDarwinVmInputs {
        vm =
          darwinVmSecrets
          // {
            vmctlUid = 501;
            relayUid = 540;
            vmUser = "_custom-vm.1";
            guestUser = "u1234567890123456789012345678901";
            stateDir = "/var/lib/fleet-darwin-alt";
          };
        tlamini = removeAttrs darwinVmHostSettings ["fleetWorkerAuthorizedKey"];
      };
    }).config;
  darwinVmOffViolations = label: cfg:
    lib.optional (cfg.users.knownUsers != [] || cfg.users.users != {}) "${label}: adds users"
    ++ lib.optional (cfg.environment.etc != {}) "${label}: adds sshd/other etc files"
    ++ lib.optional (cfg.environment.systemPackages != []) "${label}: adds packages"
    ++ lib.optional (cfg.system.activationScripts.preActivation.text != "" || cfg.system.activationScripts.postActivation.text != "")
    "${label}: adds activation text"
    ++ lib.optional (failedAssertions cfg != []) "${label}: fails an assertion";
  darwinVmOnViolations = label: uids: cfg:
    lib.optional (failedAssertions cfg != []) "${label}: valid configuration fails an assertion"
    ++ lib.concatMap (role: let
      name = "fleet-darwin-${role}";
      account = cfg.users.users.${name} or {};
      keys = account.openssh.authorizedKeys.keys or [];
      keyMatch =
        if builtins.length keys == 1
        then
          builtins.match
          "restrict,command=\"[^\"[:cntrl:]]+\" (ssh-ed25519 [A-Za-z0-9+/]+)([ \t]+[^\r\n]*)?" (builtins.head keys)
        else null;
      expectedKey = lib.concatStringsSep " " (lib.take 2 (lib.splitString " " darwinVmKeys.${role}));
    in
      lib.optional (!(lib.elem name cfg.users.knownUsers)) "${label}: ${name} is not a known user"
      ++ requireFields ("${label}: " + name) {
        uid = uids.${role};
        gid = 20;
        isHidden = true;
      }
      account
      ++ lib.optional (keyMatch == null || builtins.head keyMatch != expectedKey)
      "${label}: ${name} lacks the sole forced-command restricted fixture key") ["vmctl" "relay"]
    ++ lib.concatMap (package:
      lib.optional
      (!(lib.any (p: lib.getName p == package) cfg.environment.systemPackages))
      "${label}: missing ${package} system package") ["fleet-darwin-build-fleetrt" "fleet-darwin-seal"];
  invalidDarwinVmFields = {
    workerPublicKey =
      [null "ssh-rsa AAAA" "ssh-ed25519 AAAA"]
      ++ map (role:
        (lib.concatStringsSep " " (lib.take 2 (lib.splitString " " darwinVmKeys.${role}))) + " retagged")
      darwinForbiddenRoles;
    vmctlAuthorizedKey = ["ssh-rsa AAAA" "ssh-ed25519 AAAA" null (darwinVmKeys.vmctl + "\n")];
    relayAuthorizedKey = ["ssh-rsa AAAA" "ssh-ed25519 AAAA" null (darwinVmKeys.relay + "\r\n")];
    vmctlUid = [500 501.5 "504" 502 531 505];
    relayUid = [500 501.5 "505" 502 531 504];
    vmUser = ["" "root" "agent" "terrencelam" "fleet-worker" "fleet-darwin-vmctl" "fleet-darwin-relay" "Uppercase" "has space" "bad;name" "u12345678901234567890123456789012" 1];
    guestUser = ["" "root" "Uppercase" "has space" "bad;name" "u12345678901234567890123456789012" 1];
    vmctlUser = ["test-vmctl" null];
    relayUser = ["test-relay" null];
    stateDir = ["relative/path" "/nix/store" "/nix/store/fleet-darwin-fixture" "/nix/store-sibling/fleet-darwin-fixture" "/tmp/x" "/var/lib/../x" "/var/lib/./x" "/var/lib/a/b" ("/var/lib/" + lib.concatStrings (lib.replicate 48 "a")) 1];
  };
  invalidDarwinVm =
    [
      {
        label = "missing workerPublicKey";
        args.vm = removeAttrs darwinVmSecrets ["workerPublicKey"];
      }
      {
        label = "missing pi-config darwinWorker capability";
        args.old = true;
      }
      {
        label = "missing VM secrets record";
        args.vm = null;
      }
      {
        label = "non-record VM secrets";
        args.vm = "not a record";
      }
    ]
    ++ lib.concatMap (role: let
      field = "${role}AuthorizedKey";
      other =
        if role == "vmctl"
        then "relay"
        else "vmctl";
    in
      [
        {
          label = "missing ${field}";
          args.vm = removeAttrs darwinVmSecrets [field];
        }
      ]
      ++ map (reused: {
        label = "reused ${reused} key as ${field} (different comment)";
        args.vm =
          darwinVmSecrets
          // {
            ${field} = lib.concatStringsSep " " (lib.take 2 (lib.splitString " " darwinVmKeys.${reused})) + " renamed-fixture";
          };
      }) [other "agent" "admin" "worker"]) ["vmctl" "relay"]
    ++ lib.concatMap (field:
      lib.imap1 (idx: value: {
        label = "invalid ${field} case ${toString idx}";
        args.vm = darwinVmSecrets // {${field} = value;};
      })
      invalidDarwinVmFields.${field}) (builtins.attrNames invalidDarwinVmFields);
  tlaminiDarwinVmViolations =
    lib.optional (darwinVmDefault.options.fleet.tlaminiDarwinVm.enable.type.name
      != "bool"
      || darwinVmDefault.config.fleet.tlaminiDarwinVm.enable != false)
    "fleet.tlaminiDarwinVm.enable must be a boolean defaulting to false"
    ++ darwinVmOffViolations "default-off Darwin VM (no inputs)" darwinVmDefault.config
    ++ darwinVmOffViolations "explicitly disabled Darwin VM (valid inputs)" (evalDarwinVm {enable = false;}).config
    ++ darwinVmOnViolations "Darwin VM with defaults" {
      vmctl = 504;
      relay = 505;
    }
    darwinVmEnabled
    ++ darwinVmOnViolations "Darwin VM with overrides" {
      vmctl = 501;
      relay = 540;
    }
    darwinVmCustom
    ++ lib.concatMap ({
      label,
      args,
      exact ? null,
    }: let
      inputs = mkDarwinVmInputs args;
      errors =
        failedAssertions
        (evalDarwinVm {
          inherit inputs;
          enable = true;
        }).config;
    in
      lib.optional (
        if exact == null
        then errors == []
        else errors != exact
      )
      "Darwin VM did not fail the expected assertion(s) for ${label}"
      ++ darwinVmOffViolations "disabled Darwin VM with ${label}"
      (evalDarwinVm {
        inherit inputs;
        enable = false;
      }).config)
    invalidDarwinVm;

  tlaminiDarwinToolsViolations = let
    errors = settings: capabilities:
      failedAssertions
      (evalDarwinVm {
        enable = true;
        inputs = mkDarwinVmInputs (capabilities // {vm = darwinVmSecrets // settings;});
      }).config;
    allow = {allowWorkspaceTools = true;};
    supported = {toolsCapability = true;};
  in
    lib.optional (errors allow supported != []) "tlamini Darwin VM rejects a valid workspace tools opt-in"
    ++ lib.optional (errors {allowWorkspaceTools = false;} {toolsCapability = false;} != [])
    "tlamini Darwin VM rejects explicitly disabling workspace tools without the capability"
    ++ lib.optional (errors allow {} == []) "tlamini Darwin VM workspace tools opt-in does not reject a missing darwinTools capability"
    ++ lib.optional (errors allow {toolsCapability = false;} == [])
    "tlamini Darwin VM workspace tools opt-in does not reject darwinTools = false"
    ++ lib.concatMap (value:
      lib.optional (errors {allowWorkspaceTools = value;} supported == [])
      "tlaminiDarwinVm.allowWorkspaceTools accepts a non-boolean (${builtins.typeOf value})") ["true" 1 null];

  darwinVmBuildConfig = stateDir: tlamini: settings: runtimeTree: let
    inputs = mkDarwinVmInputs {
      vm = darwinVmSecrets // {inherit stateDir;} // settings;
      inherit tlamini;
      toolsCapability = true;
    };
  in
    (evalDarwinVm {
      enable = true;
      inputs = inputs // {pi-config = inputs.pi-config // {lib.mkFleetDarwinRuntime = _: {tree = runtimeTree;};};};
      testPkgs =
        pkgs
        // {
          stdenv = pkgs.stdenv // {hostPlatform = pkgs.stdenv.hostPlatform // {isDarwin = true;};};
          # The guest kit is real; only its macOS-only bridge is substituted.
          runCommandCC = name:
            if name == "vsock-sshd-bridge"
            then _: _: darwinTools
            else pkgs.runCommandCC name;
        };
    }).config;
  darwinVmBuild = stateDir: darwinVmBuildConfig stateDir darwinVmHostSettings {} runtimeTreeFixture;
  darwinVmBuildScript = build: lib.getExe (lib.findFirst (p: lib.getName p == "fleet-darwin-build-fleetrt") null build.environment.systemPackages);
  runtimeTreeWithMarker = pkgs.runCommand "darwin-runtime-tree-with-marker-fixture" {} ''
    mkdir -p "$out"
    cp -R ${runtimeTreeFixture}/. "$out/"
    chmod u+w "$out/share"
    touch "$out/share/darwin-vm-allow-tools"
  '';
  darwinVmWorkspaceToolsManifest = let
    state = "/var/lib/fleet-darwin";
    variant = runtimeTree: settings: {
      inherit runtimeTree;
      buildScript = darwinVmBuildScript (darwinVmBuildConfig state darwinVmHostSettings settings runtimeTree);
    };
  in
    pkgs.writeText "fleet-darwin-workspace-tools.json" (builtins.toJSON {
      default = variant runtimeTreeFixture {};
      enabled = variant runtimeTreeFixture {allowWorkspaceTools = true;};
      disabled = variant runtimeTreeWithMarker {allowWorkspaceTools = false;};
    });
  darwinVmDuplicateKeyBuild =
    darwinVmBuildConfig "/var/lib/fleet-darwin" (darwinVmHostSettings
      // {
        adminAuthorizedKey = "${darwinVmKeys.agent} duplicate-admin-fixture";
      }) {}
    runtimeTreeFixture;
  darwinVmActivation = cfg: vmUser: stateDir: let
    build = darwinVmBuild stateDir;
  in {
    inherit vmUser;
    inherit (darwinPairingSettings) guestUser;
    pre = cfg.system.activationScripts.preActivation.text;
    post = cfg.system.activationScripts.postActivation.text;
    allow = cfg.environment.etc."ssh/sshd_config.d/052-fleet-darwin-vm.conf".text or "";
    matches = cfg.environment.etc."ssh/sshd_config.d/901-fleet-darwin-vm.conf".text or "";
    packages = map lib.getExe build.environment.systemPackages;
    buildScript = darwinVmBuildScript build;
    guestKit = build.environment.etc."fleet-darwin/guest-kit".source;
    duplicateKeyKit = darwinVmDuplicateKeyBuild.environment.etc."fleet-darwin/guest-kit".source;
    inherit (darwinVmSecrets) workerPublicKey;
    forbiddenPublicKeys = darwinForbiddenPublicKeys;
    duplicateForbiddenPublicKeys = [darwinVmKeys.vmctl darwinVmKeys.relay darwinVmKeys.agent "${darwinVmKeys.agent} duplicate-admin-fixture" darwinVmKeys.worker];
    runtimeTree = runtimeTreeFixture;
  };
  darwinVmManifest = pkgs.writeText "fleet-darwin-vm-invariant.json" (builtins.toJSON [
    (darwinVmActivation darwinVmEnabled "fleet-vm" "/var/lib/fleet-darwin")
    (darwinVmActivation darwinVmCustom "_custom-vm.1" "/var/lib/fleet-darwin-alt")
  ]);
  darwinTools = pkgs.runCommand "fleet-darwin-behavior-stubs" {} ''
    mkdir -p "$out/bin"
    for tool in id dscl stat ls lockf cp chown install hdiutil launchctl sudo net-sink-exec tart \
      vsock-connect vsock-sshd-bridge diskutil plutil mount umount ifconfig netstat sync chmod mv dseditgroup visudo; do
      { printf '#!%s/bin/python3\n' ${pkgs.python3}; cat ${./fixtures/pi-config-darwin/darwin-tools.py}; } > "$out/bin/$tool"
      chmod 0755 "$out/bin/$tool"
    done
  '';
  # Inspect effective directive blocks and the actual staged sudoers content;
  # do not execute privileged activation or guest commands on the Linux runner.
  checkDarwinVm = pkgs.writeText "check-fleet-darwin-vm.cjs" ''
    const assert = require("node:assert/strict");
    const fs = require("node:fs");
    const { spawnSync } = require("node:child_process");
    const accounts = ["fleet-darwin-vmctl", "fleet-darwin-relay"];
    const sudoers = "/etc/sudoers.d/fleet-darwin-vm";
    const code = text => text.replace(/\\\n/g, " ").split("\n")
      .map(line => line.trim()).filter(line => line && !line.startsWith("#"));
    const words = line => line.split(/\s+/);
    function checkSsh(allow, matches) {
      let global = true;
      const granted = [];
      for (const [directive, ...args] of code(allow).map(words)) {
        if (/^match$/i.test(directive)) global = false;
        if (global && /^allowusers$/i.test(directive)) granted.push(...args);
      }
      assert.deepEqual(granted.sort(), accounts.toSorted(), "052: exact VM accounts must be granted globally");
      const blocks = new Map();
      let active;
      const lines = code(matches).map(words);
      assert.equal(lines.at(-1)?.join(" ").toLowerCase(), "match all", "901 must end with Match all");
      for (const [directive, ...args] of lines.slice(0, -1)) {
        if (/^match$/i.test(directive)) {
          assert.ok(args.length === 2 && /^user$/i.test(args[0]) && accounts.includes(args[1]),
            "901 must have separate per-account Match User blocks");
          assert.ok(!blocks.has(args[1]), "901 has a duplicate account block");
          active = new Map();
          blocks.set(args[1], active);
        } else {
          assert.ok(active, "901 has an unexpected pre-Match directive");
          const key = directive.toLowerCase();
          assert.ok(!active.has(key), "901 has duplicate directives in an account block");
          active.set(key, args.join(" "));
        }
      }
      for (const account of accounts) {
        const block = blocks.get(account);
        assert.ok(block, "901: missing Match for " + account);
        for (const [key, value] of Object.entries({ permittty: "no", permituserrc: "no", disableforwarding: "yes" })) {
          assert.equal(block.get(key)?.toLowerCase(), value, account + ": incorrect or missing " + key);
        }
        const cmd = block.get("forcecommand");
        assert.ok(cmd && !/^(?:none|internal-sftp)(?:\s|$)/i.test(cmd), account + ": missing forced helper command");
        const max = block.get("maxsessions");
        assert.ok(/^\d+$/.test(max) && Number(max) > 0 && Number(max) <= 2147483647,
          account + ": missing positive bounded OpenSSH MaxSessions");
      }
    }
    // Recognize a literal store source or a staged here-document; allow shell
    // quoting, command paths and flag ordering without executing postActivation.
    const shellWords = line => (line.match(/"[^"]*"|'[^']*'|[^\s"';]+/g) || [])
      .map(word => word.replace(/^["']|["']$/g, ""));
    const commandIndex = (args, name) => args.findIndex(arg => arg.split("/").at(-1) === name);
    function checkSudo(post, vmUser) {
      const lines = code(post);
      const installs = lines.map((line, index) => {
        const args = shellWords(line);
        const cmd = commandIndex(args, "install");
        return { index, args: cmd >= 0 ? args.slice(cmd + 1) : [] };
      }).filter(({ args }) => args.includes(sudoers));
      assert.equal(installs.length, 1, "postActivation must install the exact VM sudoers file once");
      const { args, index } = installs[0];
      const option = flag => args[args.indexOf(flag) + 1];
      assert.ok(args.includes("-m") && /^0?440$/.test(option("-m")), "sudoers install mode must be 0440");
      assert.ok(args.includes("-o") && option("-o") === "root", "sudoers must be installed as root");
      assert.ok(args.includes("-g") && option("-g") === "wheel", "sudoers must be installed as wheel");
      const staged = args[args.indexOf(sudoers) - 1];
      assert.ok(staged && staged !== sudoers, "sudoers must be staged before install");
      assert.ok(lines.slice(0, index).some(line => {
        const args = shellWords(line);
        const cmd = commandIndex(args, "visudo");
        const cf = args.indexOf("-cf");
        return cmd >= 0 && cf > cmd && args[cf + 1] === staged;
      }), "visudo -cf must validate the same staged sudoers file before installation");
      let source = staged;
      const name = staged.match(/^\$\{?(\w+)\}?$/)?.[1];
      if (name) {
        const assignment = lines.slice(0, index).find(line => line.startsWith(name + "="));
        source = assignment?.slice(name.length + 1).replace(/^["']|["']$/g, "");
      }
      let policy;
      if (source?.startsWith("/nix/store/")) {
        policy = fs.readFileSync(source, "utf8");
      } else {
        for (let i = 0; i < index; i++) {
          const here = lines[i].match(/<<-?\s*["']?(\w+)/);
          const redirect = lines[i].match(/(^|\s)>\s*("[^"]+"|'[^']+'|[^\s]+)/);
          if (here && redirect && shellWords(redirect[2])[0] === staged) {
            const end = lines.indexOf(here[1], i + 1);
            assert.ok(end > i && end < index, "unterminated staged sudoers here-document");
            policy = lines.slice(i + 1, end).join("\n");
            break;
          }
        }
      }
      assert.ok(policy, "cannot locate the staged sudoers policy in postActivation");
      const grants = code(policy);
      assert.ok(!/^\s*[@#]include/m.test(policy), "sudoers policy must not include other rules");
      assert.equal(grants.length, accounts.length, "sudoers must contain only the two exact VM rules");
      return accounts.map((account, i) => {
        const runAs = i === 0 ? "root" : vmUser;
        const helper = i === 0 ? "vmctl-root" : "vsock-relay";
        const rule = grants.find(line => line.startsWith(account + " "));
        const m = rule?.match(/^\S+\s+ALL\s*=\s*\(\s*([^\s:)]+)\s*\)\s*NOPASSWD:\s*(\/nix\/store\/[^\s,]+)\s+""$/);
        assert.ok(m && m[1] === runAs && (m[2].endsWith("/bin/" + helper) || m[2].endsWith("-" + helper)),
          account + ": expected sole exact zero-argument NOPASSWD sudo rule for " + runAs + " " + helper);
        return m[2];
      });
    }
    const checked = new Set();
    const helpers = [];
    for (const { allow, matches, pre, post, vmUser, buildScript } of JSON.parse(fs.readFileSync(process.argv[2]))) {
      checkSsh(allow, matches);
      const preflight = code(pre).join("\n");
      for (const account of [...accounts, vmUser]) {
        assert.ok(new RegExp("(?:^|[^\\w.-])" + account.replaceAll(".", "\\.") + "(?:$|[^\\w.-])", "m").test(preflight),
          "preActivation does not reference " + account);
      }
      assert.match(preflight, /\bUniqueID\b|\bdscacheutil\b.*\buid\b/, "preActivation missing UID ownership lookup");
      assert.match(preflight, /\badmin\b/, "preActivation missing admin group check");
      assert.match(preflight, /\b(?:dseditgroup|dsmemberutil)\b|\bid\b[^\n]*\s-[a-zA-Z]*[Gn]/, "preActivation missing group membership lookup");
      const commands = checkSudo(post, vmUser);
      helpers.push(commands);
      for (const script of [...commands, buildScript]) {
        if (checked.has(script)) continue;
        checked.add(script);
        for (const [tool, flags] of [["bash", ["-n"]], ["shellcheck", []]]) {
          const result = spawnSync(tool, [...flags, script], { stdio: "inherit" });
          assert.equal(result.status, 0, tool + " failed for generated " + script.split("/").at(-1));
        }
      }
    }
    fs.writeFileSync(process.argv[3], JSON.stringify(helpers));
  '';

  # Resolve the executable of a systemd command while preserving the build
  # dependency on the command or its script. NixOS script/postStop shorthands
  # are also supported by inspecting the exact shell text they would emit.
  commandExecutable = command: let
    args = execWords command;
  in
    builtins.appendContext (builtins.head args) (builtins.getContext (toString command));
  darwinProxyScript =
    if (darwinProxyService.script or "") != ""
    then pkgs.writeShellScript "darwin-proxy-test-start" darwinProxyService.script
    else commandExecutable darwinProxyService.serviceConfig.ExecStart;
  darwinCleanupCommands = lib.toList (darwinProxyService.serviceConfig.ExecStopPost or []);
  darwinCleanupScript = pkgs.writeText "darwin-proxy-test-cleanup" (darwinProxyService.postStop or "");
  darwinCleanupDirect = pkgs.writeText "darwin-proxy-test-exec-stop-post" (lib.concatMapStringsSep "\n" toString darwinCleanupCommands);
  darwinCleanupArtifacts = map commandExecutable (builtins.filter (command:
      lib.hasPrefix "${builtins.storeDir}/" (toString command)
      && !(lib.elem (builtins.baseNameOf (commandExecutable command)) ["rm" "bash" "sh"]))
    darwinCleanupCommands);
  darwinPolkitRules = pkgs.writeText "darwin-recycler-polkit.js" darwinRecyclerModes.triple.security.polkit.extraConfig;
  # Read only the real generated files, as build dependencies instead of IFD.
  readinessScript = windowsConfig.systemd.services.${windowsUnit}.serviceConfig.ExecStartPost;
  hubLauncher = mode: recyclerModes.${mode}.systemd.services.fleet-hub.serviceConfig.ExecStart;
  # Static properties are checked in Nix. The same pass identifies store
  # artifacts for the content rules, which cannot read derivations at eval time.
  checkFleetSystemdInvariants = label: name: unit: let
    service = unit.serviceConfig or {};
    startScript = shorthand "script";
    shorthand = field:
      lib.optional ((unit.${field} or "") != "")
      (pkgs.writeShellScript "${name}-${field}" unit.${field});
    start = commands "ExecStart" ++ startScript;
    commands = setting:
      lib.concatMap (command: let
        args = execWords command;
        executable = builtins.match "[-+!:@|]*(/.*)" (lib.head args);
        path = builtins.appendContext (lib.head executable) (builtins.getContext (toString command));
      in
        lib.optional (args != [] && executable != null && lib.hasPrefix "${builtins.storeDir}/" path) path)
      (lib.toList (service.${setting} or []));
    template = lib.hasSuffix "@" name;
    user = service.User or null;
    unsetUser = user == null || user == "";
    type =
      service.Type or (
        if (service.ExecStart or []) != [] || startScript != []
        then "simple"
        else null
      );
  in {
    violations =
      lib.optional (!template && lib.elem type ["simple" "notify"] && (service.PrivatePIDs or false) == true)
      "${label}/${name}: PrivatePIDs on long-lived service"
      ++ lib.concatMap (field:
        lib.optional (template && (service.DynamicUser or false) == true && unsetUser && (service.${field} or false) != true)
        "${label}/${name}: DynamicUser template needs ${field}")
      ["PrivatePIDs" "PrivateTmp" "PrivateIPC"];
    notifyScripts = lib.optionals (type == "notify" && (service.NotifyAccess or null) == "main" && !unsetUser && user != "root") start;
    scripts =
      start
      ++ lib.concatMap commands ["ExecCondition" "ExecStartPre" "ExecStartPost" "ExecReload" "ExecStop" "ExecStopPost"]
      ++ lib.concatMap shorthand ["preStart" "postStart" "reload" "preStop" "postStop"];
  };
  fleetServiceFixtures = {
    inherit enabled windowsConfig darwinProxy enabledWs proxyBehavior;
    inherit (recyclerModes) dual linuxOnly windowsOnly;
    inherit (darwinRecyclerModes) triple darwinOnly;
  };
  fleetServices = lib.concatLists (lib.mapAttrsToList (label: cfg:
      lib.mapAttrsToList (checkFleetSystemdInvariants label) cfg.systemd.services)
    fleetServiceFixtures);
  systemdProofViolations = let
    check = name: serviceConfig: (checkFleetSystemdInvariants "fixture" name {inherit serviceConfig;}).violations;
    longLived = [
      {Type = "simple";}
      {Type = "notify";}
      {ExecStart = "/non-store/start";}
    ];
    isolatedTemplate = {
      DynamicUser = true;
      PrivatePIDs = true;
      PrivateTmp = true;
      PrivateIPC = true;
    };
  in
    lib.concatMap (cfg:
      lib.optional (check "foo" (cfg // {PrivatePIDs = true;}) != ["fixture/foo: PrivatePIDs on long-lived service"])
      "systemd proof: accepted PrivatePIDs regression (${builtins.toJSON cfg})")
    longLived
    ++ lib.concatMap (field:
      lib.optional (check "foo@" (removeAttrs isolatedTemplate [field]) != ["fixture/foo@: DynamicUser template needs ${field}"])
      "systemd proof: accepted DynamicUser template missing ${field}")
    ["PrivatePIDs" "PrivateTmp" "PrivateIPC"]
    ++ lib.optional (check "foo@" {
        DynamicUser = true;
        User = "fixed-user";
      }
      != [])
    "systemd proof: rejected a template with an explicit user"
    ++ lib.optional (check "foo" {
        Type = "oneshot";
        PrivatePIDs = true;
      }
      != [])
    "systemd proof: rejected PrivatePIDs on a oneshot";

  unsafeNotifyFixture = pkgs.writeShellScript "fleet-invariant-unsafe-notify" ''
    systemd-notify --ready
  '';
  unsafeSocatFixture = pkgs.writeShellScript "fleet-invariant-unsafe-socat" ''
    socat -T 330 UNIX-LISTEN:/tmp/x EXEC:foo,nofork
  '';
  generatedFleetManifest = pkgs.writeText "generated-fleet-scripts.json" (builtins.toJSON {
    scripts = lib.unique (lib.concatMap (entry: entry.scripts) fleetServices ++ [darwinProxySsh]);
    notify = lib.unique (lib.concatMap (entry: entry.notifyScripts) fleetServices);
    notifyProof =
      (checkFleetSystemdInvariants "fixture" "foo" {
        serviceConfig = {
          Type = "notify";
          NotifyAccess = "main";
          User = "fixture-user";
          ExecStart = unsafeNotifyFixture;
        };
      }).notifyScripts;
    socatProof = unsafeSocatFixture;
  });
  inspectFleetScripts = pkgs.writeText "inspect-fleet-scripts.py" ''
    import json
    import re
    import shlex
    import subprocess
    import sys
    from pathlib import Path

    manifest, darwin, vm_helpers, shellcheck = sys.argv[1:]
    manifest, darwin, vm_helpers = [json.loads(Path(p).read_text()) for p in (manifest, darwin, vm_helpers)]
    store = re.escape(${builtins.toJSON builtins.storeDir})
    # Match standalone store artifacts referenced by a generated script (e.g.
    # the proxy monitor and relay), not executables inside dependency packages.
    store_file = rf"{store}/[0-9a-z]{{32}}-[\w.+?=-]+"
    references = re.compile(store_file + r"(?![\w.+?=/\-])")
    tools = r"(?:[^\s\"'();|&]+/)?(systemd-notify|socat)"
    invocation = re.compile(
        r"(?:^|[;|&()]|\b(?:then|do|else)\s)\s*(?:(?:exec|command)\s+)?"
        rf"[\"']?{tools}[\"']?(?=\s|$)"
    )
    proxy_command = re.compile(r"\bProxyCommand=([\"\x27])([^\n]*?)\1")

    def read_shell(path):
        path = Path(path)
        if not path.is_file():
            return None
        with path.open("rb") as file:
            head = file.readline(256)
            if not re.match(rb"^#!/(?:\S*/)?(?:env\s+(?:-S\s+)?)?(?:bash|sh)(?:\s|$)", head):
                return None
            return (head + file.read()).decode()

    def script_violations(text, *, notify=False):
        violations = set()
        for line in text.replace("\\\n", "").splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            commands = [line, *(match[2] for match in proxy_command.finditer(line))]
            for command in commands:
                for match in invocation.finditer(command):
                    # Scope options to this simple command, including quoted
                    # arguments; flags in a subsequent command do not count.
                    lexer = shlex.shlex(command[match.end():], posix=True, punctuation_chars="();|&<>")
                    lexer.whitespace_split = True
                    options = []
                    for token in lexer:
                        if token and all(c in lexer.punctuation_chars for c in token):
                            break
                        options.append(token)
                    if match[1] == "systemd-notify" and notify and "--ready" in options and "--exec" not in options:
                        violations.add("systemd-notify --ready without --exec")
                    if match[1] == "socat" and any(re.fullmatch(r"-T.*", arg) for arg in options) and any(
                        re.search(r",nofork(?:[=,]|$)", arg) for arg in options
                    ):
                        violations.add("socat -T with ,nofork")
        return violations

    assert len(manifest["notifyProof"]) == 1, "notify proof script was not selected"
    assert script_violations(read_shell(manifest["notifyProof"][0]), notify=True) == {"systemd-notify --ready without --exec"}
    assert script_violations(read_shell(manifest["socatProof"])) == {"socat -T with ,nofork"}
    assert script_violations("exec /bin/systemd-notify --ready \\\n --exec \\; -- /bin/monitor", notify=True) == set()
    assert script_violations("systemd-notify --ready; echo --exec", notify=True) == {"systemd-notify --ready without --exec"}
    assert script_violations("/bin/socat -T330 UNIX-LISTEN:/tmp/x \\\n 'EXEC:foo,nofork' &") == {"socat -T with ,nofork"}
    assert script_violations("socat -T 330 A B; socat A EXEC:foo,nofork") == set()

    pending = set(manifest["scripts"]) | set(manifest["notify"])
    for vm, helpers in zip(darwin, vm_helpers, strict=True):
        pending.update(vm["packages"])
        pending.update(helpers)
        pending.update(re.findall(r"^\s*ForceCommand (\S+)", vm["matches"], re.M))
    seen, checked = set(), 0
    while pending:
        path = min(pending)
        pending.remove(path)
        if path in seen:
            continue
        seen.add(path)
        text = read_shell(path)
        if text is None:
            continue
        issues = script_violations(text, notify=path in manifest["notify"])
        assert not issues, f"{Path(path).name}: {', '.join(sorted(issues))}"
        subprocess.run([shellcheck, "--", path], check=True)
        checked += 1
        pending.update(references.findall(text))
    assert checked, "no rendered Fleet shell scripts found"
    print(f"ShellCheck passed: {checked} distinct rendered Fleet shell scripts", flush=True)
  '';
  polkitRules = pkgs.writeText "dual-recycler-polkit.js" recyclerModes.dual.security.polkit.extraConfig;
  templatedPolkitRules = pkgs.writeText "templated-recycler-polkit.js" templatedRecycler.security.polkit.extraConfig;
  checkPolkit = pkgs.writeText "check-dual-recycler-polkit.js" ''
    const assert = require("node:assert/strict");
    const rules = [];
    globalThis.polkit = { addRule: rule => rules.push(rule), Result: { NO: "deny" } };
    require(process.argv[2]);
    const verdict = user => rules.map(rule => rule({}, {user})).find(value => value !== undefined);
    assert.equal(verdict("fleet-recycler"), polkit.Result.NO);
    assert.equal(verdict("fleet-recycler-windows"), polkit.Result.NO);
    assert.equal(verdict("fleet-recycler-darwin"), polkit.Result.NO);
    for (const user of process.argv.slice(3)) assert.equal(verdict(user), polkit.Result.NO, user);
    assert.equal(verdict("unrelated-fixture"), undefined);
  '';
  expectedKnownHosts = pkgs.writeText "expected-windows-known-hosts" "192.168.83.20 ${windowsVm.sshHostPublicKey}\n";

  violations =
    constructorViolations
    ++ declaredViolations
    ++ nonBooleanViolations
    ++ undeclaredRolloutViolations
    ++ windowsCapabilityViolations
    ++ darwinCapabilityViolations
    ++ windowsToolsCapabilityViolations
    ++ defaultViolations
    ++ hubResourceViolations
    ++ stage3BHubViolations
    ++ restoreEpochGuardViolations
    ++ amdWsStage3BViolations
    ++ stage4ServiceViolations
    ++ stage4HubViolations
    ++ amdWsStage4Violations
    ++ amdWsProxyPolicyViolations
    ++ amdWsMultiwireProxyViolations
    ++ amdWsLinuxWorker2Violations
    ++ amdWsRustVerifierVmChecks.violations
    ++ amdWsWindowsViolations
    ++ amdWsCheckedInViolations
    ++ amdWsDarwinViolations
    ++ darwinProxyViolations
    ++ socketViolations
    ++ lib.concatMap (entry: entry.violations) fleetServices
    ++ systemdProofViolations
    ++ fleetWindowsViolations
    ++ recyclerViolations
    ++ templatedRecyclerViolations
    ++ darwinHubKeyViolations
    ++ darwinRecyclerViolations
    ++ tlaminiDarwinVmViolations;
  darwinToolsViolations =
    lib.optional (!(builtins.elem "darwinWorkspaceTools" fleetHostOptionNames)) "Fleet host registry is missing darwinWorkspaceTools"
    ++ lib.optional ((defaults.fleet.host.darwinWorkspaceTools or null) != false) "fleet.host.darwinWorkspaceTools must default to false"
    ++ lib.optional (!(builtins.elem "darwinTools" capabilityNames)) "Fleet capability registry is missing darwinTools"
    ++ lib.optional (((compat (declaring {})).darwinTools or null) != false) "pi-config-compat must report darwinTools = false without tools markers"
    ++ amdWsDarwinToolsViolations
    ++ tlaminiDarwinToolsViolations;
in
  pkgs.runCommand "fleet-invariants" {nativeBuildInputs = [pkgs.jq pkgs.nodejs-slim pkgs.shellcheck pkgs.python3 pkgs.perl];} (
    assert lib.assertMsg (violations == [])
    "Fleet invariants violated: ${lib.concatStringsSep "; " violations}"; ''
      missing=0
      darwin_source=${darwinVmSource}
      for helper in ${lib.escapeShellArgs darwinVmFiles}; do
        if [[ ! -s "$darwin_source/$helper" ]]; then
          echo "missing or empty machines/sandboxvm/darwin/$helper" >&2
          missing=1
        fi
      done
      if (( missing )); then exit 1; fi

      ${lib.optionalString (darwinRetrospectiveViolations != []) ''
        printf 'Darwin guest/account invariant: %s\n' ${lib.escapeShellArgs darwinRetrospectiveViolations} >&2
        exit 1
      ''}

      for script in "$darwin_source"/*.sh; do
        bash -n "$script"
        shellcheck "$script"
      done
      cc_flags=(-O2 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-omit-frame-pointer)
      for helper in net-sink-exec vsock-connect; do
        ${pkgs.stdenv.cc}/bin/cc "''${cc_flags[@]}" "$darwin_source/$helper.c" -o "$helper"
      done
      ${pkgs.stdenv.cc}/bin/cc "''${cc_flags[@]}" -DRELAY_IDLE_TIMEOUT_MS=200 -DCONNECT_TIMEOUT_MS=200 \
        "$darwin_source/vsock-connect.c" -o vsock-connect-fast
      ${pkgs.stdenv.cc}/bin/cc "''${cc_flags[@]}" \
        -DFLEET_BRIDGE_UNIT_TEST -I "$darwin_source" \
        ${./fixtures/pi-config-darwin/bridge-unit.c} -o bridge-unit
      ASAN_OPTIONS=detect_leaks=0 UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 python3 ${./fixtures/pi-config-darwin/check-c-helpers.py}
      node ${checkDarwinVm} ${darwinVmManifest} vm-helpers.json
      python3 ${inspectFleetScripts} ${generatedFleetManifest} ${darwinVmManifest} vm-helpers.json ${pkgs.shellcheck}/bin/shellcheck
      ${lib.optionalString (darwinToolsViolations != []) ''
        printf 'Darwin workspace tools invariant: %s\n' ${lib.escapeShellArgs darwinToolsViolations} >&2
      ''}
      python3 ${./fixtures/pi-config-darwin/check-darwin-scripts.py} "$darwin_source" ${darwinVmManifest} vm-helpers.json \
        ${darwinTools} ${pkgs.openssh} ${pkgs.perl}/bin/perl ${pkgs.openssl}/bin/openssl ${darwinVmWorkspaceToolsManifest}
      python3 ${./fixtures/pi-config-darwin/check-proxy.py} ${proxyBehaviorManifest}

      for option in '-F /dev/null' 'ForwardAgent=no' 'ClearAllForwardings=yes' 'ConnectTimeout=2' 'head -c 65536'; do
        grep -Fq -- "$option" ${readinessScript} || { echo "readiness script lacks $option" >&2; exit 1; }
      done

      check_exports() {
        local launcher=$1 required=$2 forbidden=$3
        if ! grep -Eq "^[[:space:]]*export $required=" "$launcher" ||
          grep -Eq "^[[:space:]]*export $forbidden=" "$launcher"; then
          echo "$launcher must export $required, not $forbidden" >&2
          exit 1
        fi
      }
      check_exports ${hubLauncher "linuxOnly"} FLEET_RECYCLER_UID FLEET_RECYCLER_UIDS
      check_exports ${hubLauncher "dual"} FLEET_RECYCLER_UIDS FLEET_RECYCLER_UID
      check_exports ${hubLauncher "windowsOnly"} FLEET_RECYCLER_UIDS FLEET_RECYCLER_UID
      stage4_hub_uids=$(env -u FLEET_ORCHESTRATOR_UIDS ${hubOrchestratorLauncher})
      [[ $stage4_hub_uids == 4201 ]] || { echo "hub did not export the orchestrator fixture UID" >&2; exit 1; }
      stage4_hub_uids=$(env -u FLEET_ORCHESTRATOR_UIDS ${stage4HubExec (hubOrchestratorFixture [])})
      [[ $stage4_hub_uids == unset ]] || { echo "hub exported an orchestrator UID with no users configured" >&2; exit 1; }

      # Relocate only the fixed output file into the private build directory;
      # run the emitted launcher with real jq and the inert supervisor above.
      bash -n ${fvLauncher}
      shellcheck ${fvLauncher}
      fv_test_dir=$(mktemp -d)
      grep -Fq -- '${fvServerConfig}' ${fvLauncher} \
        || { echo "FV verifier launcher lacks the runtime config path" >&2; exit 1; }
      sed 's|${fvServerConfig}|./server-config.json|g' ${fvLauncher} > "$fv_test_dir/launcher"
      (
        cd "$fv_test_dir"
        FV_TEST_CONFIG=./server-config.json bash -x ./launcher > observed.json 2> trace
      ) || { echo "FV verifier launcher failed to start the fixture supervisor" >&2; exit 1; }
      grep -Fq -- '${pkgs.jq}/bin/jq ' "$fv_test_dir/trace" \
        || { echo "FV verifier launcher did not invoke jq" >&2; exit 1; }
      grep -Fq -- 'exec ${mockFvSupervisor}/bin/fleet-fv-supervisor vm-helper-serve --config ' "$fv_test_dir/trace" \
        || { echo "FV verifier launcher did not exec vm-helper-serve --config" >&2; exit 1; }
      jq -e --argjson vmArgs ${lib.escapeShellArg (builtins.toJSON fvSettings.vmArgs)} '
        .allowedUids == [4202]
        and .socketPath == "/run/fleet-fv-verifier/helper.sock"
        and .helper.vmProgram == "/run/current-system/sw/bin/qemu-system-x86_64"
        and .helper.vmArgs == $vmArgs
      ' "$fv_test_dir/observed.json" > /dev/null

      ${amdWsRustVerifierVmChecks.runtimeProof}

      rust_known_hosts=$(jq -er '.[] | select(.workerId == "fleet-rust-verifier") | .ssh.knownHostsFile | select(type == "string" and length > 0)' \
        ${stage4RustOn.services.fleetHub.workersJson})
      cmp ${expectedRustKnownHosts} "$rust_known_hosts"
      node ${checkPolkit} ${polkitRules}
      node ${checkPolkit} ${templatedPolkitRules} fleet-recycler-linux-2
      known_hosts=$(jq -er '.[] | select(.workerId == "fleet-windows") | .ssh.knownHostsFile' ${enabledWs.services.fleetHub.workersJson})
      cmp ${expectedKnownHosts} "$known_hosts"
      # Validate the emitted scripts without starting systemd or connecting to a host.
      for script in ${darwinProxyScript} ${darwinProxySsh}; do
        bash -n "$script"
        shellcheck "$script"
      done
      grep -vE '^[[:space:]]*#' ${darwinProxyScript} > darwin-proxy-code
      grep -vE '^[[:space:]]*#' ${darwinProxySsh} > darwin-ssh-code
      script_requires() {
        local script=$1 pattern=$2
        grep -Eq -- "$pattern" "$script" || { echo "$script lacks $pattern" >&2; exit 1; }
      }
      for option in 'StrictHostKeyChecking=yes' 'GlobalKnownHostsFile=/dev/null' \
        'IdentitiesOnly=yes' 'PreferredAuthentications=none' 'LogLevel=DEBUG1' \
        'INVOCATION_ID' '^[0-9a-f]{32}$' '${darwinKnownHosts}'; do
        grep -Fq -- "$option" darwin-proxy-code || { echo "Darwin proxy script lacks $option" >&2; exit 1; }
      done
      script_requires darwin-proxy-code '(^|[[:space:]/])mv([[:space:]"]|$)'
      script_requires darwin-proxy-code '(^|[[:space:]/])systemd-notify"?[[:space:]]+.*--ready([[:space:]"]|$)'
      for option in 'ProxyCommand' '${darwinSocket}'; do
        grep -Fq -- "$option" darwin-ssh-code || { echo "Darwin SSH wrapper lacks $option" >&2; exit 1; }
      done
      for script in darwin-proxy-code darwin-ssh-code; do
        script_requires "$script" '-F[[:space:]]+"?/dev/null"?([[:space:]]|$)'
      done
      script_requires darwin-ssh-code '^[[:space:]]*exec[[:space:]]+([^[:space:]]*/)?ssh([[:space:]"]|$)'
      for path in '${darwinKnownHosts}' '${darwinSocket}'; do
        grep -Fq -- "$path" ${darwinCleanupDirect} ${darwinCleanupScript} ${lib.escapeShellArgs darwinCleanupArtifacts} \
          || { echo "Darwin proxy ExecStopPost fails to reference $path" >&2; exit 1; }
      done
      grep -Eq '(^|[[:space:]/])rm([[:space:]]|$)' ${darwinCleanupDirect} ${darwinCleanupScript} ${lib.escapeShellArgs darwinCleanupArtifacts}

      check_uid_map() {
        local launcher=$1 expected=$2 actual
        actual=$(env -u FLEET_RECYCLER_UID -u FLEET_RECYCLER_UIDS "$launcher") \
          || { echo "Darwin recycler hub launcher failed with fixture UID lookup" >&2; exit 1; }
        if [[ $(tr ',' '\n' <<< "$actual" | sort) != "$expected" ]]; then
          echo "Darwin recycler launcher exported an incorrect worker-to-UID map" >&2
          exit 1
        fi
      }
      check_uid_map ${darwinRecyclerModes.triple.systemd.services.fleet-hub.serviceConfig.ExecStart} $'fleet-darwin=4103\nfleet-linux=4101\nfleet-windows=4102'
      check_uid_map ${darwinRecyclerModes.darwinOnly.systemd.services.fleet-hub.serviceConfig.ExecStart} 'fleet-darwin=4103'
      node ${checkPolkit} ${darwinPolkitRules}
      ${lib.optionalString (darwinToolsViolations != []) "exit 1"}
      touch "$out"
    ''
  )
