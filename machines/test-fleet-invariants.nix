# Fleet safety invariants. Evaluate the module contracts without IFD, then
# inspect the generated artifacts at build time.
{
  pkgs,
  lib ? pkgs.lib,
}: let
  rejects = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  bounded = v: builtins.isInt v && v >= 1 && v <= 32;

  inherit (lib) types;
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
      sockets = attrsOption;
      mounts = listOption types.anything;
      tmpfiles.rules = listOption types.str;
    };
    users.users = attrsOption;
    users.groups = attrsOption;
  };
  failedAssertions = cfg: map (entry: entry.message) (builtins.filter (entry: !entry.assertion) cfg.assertions);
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
  capabilities = [
    "autoRouteDailyLimit"
    "gitService"
    "llmProxy"
    "recyclerSocket"
    "toolCatalog"
    "perWorkerRecyclerUids"
    "windowsTools"
    "windowsWorker"
  ];

  # Static source fixtures each omit exactly one marker; probing is pure.
  windowsPiConfig = {
    source ? ./fixtures/pi-config-windows/full,
    runtime ? true,
  }: {
    outPath = source;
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
  # A declared boolean is authoritative: the source tree is never read.
  declaredViolations =
    lib.concatMap (value: let
      declared = lib.genAttrs capabilities (_: value);
      piConfig = {
        outPath = throw "pi-config-compat probed the source tree for a declared capability";
        fleetCapabilities = declared;
      };
    in
      lib.optional (compat piConfig != declared)
      "pi-config-compat ignores capabilities declared ${lib.boolToString value}")
    [true false];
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
    capabilities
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
      modules = [
        ../modules/services/fleet-hub.nix
        ../modules/services/fleet-recycler.nix
        ../modules/services/fleet-git-service.nix
        ../modules/services/fleet-host-options.nix
        ./tlamini-fleet-worker.nix
        {
          options.systemd.sockets = lib.mkOption {
            type = lib.types.lazyAttrsOf lib.types.raw;
            default = {};
          };
          config._module.check = false;
        }
        settings
      ];
    }).config;

  # Every Fleet feature is opt-in.
  defaults = evalFleet {};
  hostSwitches = builtins.attrNames defaults.fleet.host;
  serviceSwitches = [
    ["services" "fleetHub" "enable"]
    ["services" "fleetHub" "enableArtifacts"]
    ["services" "fleetRecycler" "enable"]
    ["services" "fleetRecycler" "windows" "enable"]
    ["services" "fleetGitService" "enable"]
    ["fleet" "tlamini" "enable"]
  ];
  switches = serviceSwitches ++ map (name: ["fleet" "host" name]) hostSwitches;
  defaultViolations =
    lib.optional (defaults.fleet.host.windowsWorker != false) "fleet.host.windowsWorker does not default to false"
    ++ lib.optional ((defaults.fleet.host.windowsWorkspaceTools or null) != false)
    "fleet.host.windowsWorkspaceTools is missing or does not default to false"
    ++ map (path: "${lib.concatStringsSep "." path} does not default to false")
    (builtins.filter (path: lib.getAttrFromPath path defaults != false) switches);

  # Every `Accept=true` socket is bounded, removed on stop and closed to others.
  enabled = evalFleet {
    services = {
      fleetHub = {
        enable = true;
        enableArtifacts = true;
      };
      fleetRecycler.enable = true;
      fleetGitService.enable = true;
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
  hostSandbox = evalSandboxVm {
    sandboxModules = [./sandboxvm/default.nix];
    inputs = {
      microvm.nixosModules.host.options.microvm.vms = attrsOption;
      nix-secrets = {
        sandboxvm =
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

  # Evaluate the public hub/recycler options and their generated service
  # configuration without realizing the runtime package or loading host secrets.
  evalRecycler = settings:
    (lib.evalModules {
      specialArgs = {
        inherit pkgs;
        inputs = {};
      };
      modules = [
        ../modules/services/fleet-recycler.nix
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
        {
          users.users.notifyuser = {};
          services =
            lib.recursiveUpdate {
              fleetHub = {
                enable = true;
                vertexCredentialsFile = "/run/secrets/test-vertex.json";
                vertexProject = "test-proj";
                allowedModelsJson = mockModelsJson;
                workersJson = mockWorkersJson;
                allowedClientUids = [1000];
                package = mockFleetRuntime;
              };
            }
            settings;
        }
      ];
    }).config;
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
    requireFields = label: expected: actual:
      lib.concatMap (field:
        lib.optional ((actual.${field} or null) != expected.${field}) "${label}: incorrect or missing ${field}")
      (builtins.attrNames expected);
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

  # Evaluate the real amd-ws host module and Fleet services, not the whole
  # desktop or its private inputs. Only the surrounding NixOS options needed
  # to observe Fleet outputs are stubbed.
  evalAmdWs = {
    hostOverrides ? {},
    capabilitiesOverride ? {},
    provisioned ? true,
    windowsOverrides ? {},
    windowsService ? (hostOverrides.windowsWorker or true),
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
              packages.${pkgs.stdenv.hostPlatform.system}.fleet-runtime = pkgs.hello;
            };
          nix-secrets = {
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
            tlamini.sshHostPublicKey = windowsVm.sshHostPublicKey;
            fleetVertexProject = "fixture-project";
          };
        };
      };
      modules = [
        (args @ {config, ...}: let
          host = import ./amd-ws.nix {
            inherit pkgs lib config;
            inherit (args) inputs;
          };
          fleetModules = [
            ../modules/services/fleet-git-service.nix
            ../modules/services/fleet-host-options.nix
            ../modules/services/fleet-hub.nix
            ../modules/services/fleet-recycler.nix
          ];
        in
          host // {imports = builtins.filter (path: lib.elem path fleetModules) host.imports;})
        commonStubs
        {
          options = {
            microvm.vms = attrsOption;
            sops.secrets = option (types.attrsOf (types.submodule ({name, ...}: {
              freeformType = types.attrsOf types.anything;
              options.path = option types.str "/run/secrets/${name}";
            }))) {};
          };
          config =
            {
              _module.check = false;
              microvm.vms.fleet-linux-fixture = {};
              fleet.host =
                {
                  artifacts = false;
                  autoRoute = false;
                  copilot = false;
                  tlamini = false;
                  workspaceTools = false;
                }
                // hostOverrides;
            }
            // lib.optionalAttrs windowsService {
              # This fixture excludes ./sandboxvm, which normally defines the unit.
              systemd.services.sandboxvm-fleet-windows = {};
            };
        }
      ];
    }).config;
  enabledWs = evalAmdWs {
    hostOverrides = {
      windowsWorker = true;
      windowsWorkspaceTools = false;
    };
  };
  amdWsWindowsViolations = let
    defaultWs = evalAmdWs {};
    disabledWs = evalAmdWs {
      hostOverrides = {
        windowsWorker = false;
        windowsWorkspaceTools = false;
      };
    };
    workersById = cfg: id:
      builtins.filter (worker: worker.workerId == id)
      (builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.services.fleetHub.workersJson.text));
    windowsWorkers = cfg: workersById cfg "fleet-windows";
    enabledWsTools = evalAmdWs {
      hostOverrides = {
        windowsWorker = true;
        windowsWorkspaceTools = true;
        tlamini = true;
      };
      capabilitiesOverride.llmProxy = true;
    };
    tlaminiWorkers = workersById enabledWsTools "tlamini";
    toolsPrerequisite = args: message: let
      evaluate = on: evalAmdWs (args // {hostOverrides = args.hostOverrides // {windowsWorkspaceTools = on;};});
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
    ++ lib.optional (defaultWs.fleet.host.windowsWorker != true) "amd-ws fleet.host.windowsWorker is not on by default"
    ++ lib.optional ((defaultWs.fleet.host.windowsWorkspaceTools or null) != true)
    "amd-ws fleet.host.windowsWorkspaceTools is missing or not on by default"
    ++ lib.optional (map (worker: worker.toolProfile or null) (windowsWorkers defaultWs) != ["workspace"])
    "amd-ws must register exactly one fleet-windows worker with toolProfile workspace by default"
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
    ++ map (message: "amd-ws default fixture failed an assertion: ${message}") (failedAssertions defaultWs)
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
        evalAmdWs (args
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

  # Read only the real generated files, as build dependencies instead of IFD.
  readinessScript = windowsConfig.systemd.services.${windowsUnit}.serviceConfig.ExecStartPost;
  hubLauncher = mode: recyclerModes.${mode}.systemd.services.fleet-hub.serviceConfig.ExecStart;
  polkitRules = pkgs.writeText "dual-recycler-polkit.js" recyclerModes.dual.security.polkit.extraConfig;
  checkPolkit = pkgs.writeText "check-dual-recycler-polkit.js" ''
    const assert = require("node:assert/strict");
    const rules = [];
    globalThis.polkit = { addRule: rule => rules.push(rule), Result: { NO: "deny" } };
    require(process.argv[2]);
    const verdict = user => rules.map(rule => rule({}, {user})).find(value => value !== undefined);
    assert.equal(verdict("fleet-recycler"), polkit.Result.NO);
    assert.equal(verdict("fleet-recycler-windows"), polkit.Result.NO);
    assert.equal(verdict("unrelated-fixture"), undefined);
  '';
  expectedKnownHosts = pkgs.writeText "expected-windows-known-hosts" "192.168.83.20 ${windowsVm.sshHostPublicKey}\n";

  violations =
    constructorViolations
    ++ declaredViolations
    ++ nonBooleanViolations
    ++ windowsCapabilityViolations
    ++ windowsToolsCapabilityViolations
    ++ defaultViolations
    ++ amdWsWindowsViolations
    ++ socketViolations
    ++ fleetWindowsViolations
    ++ recyclerViolations;
in
  pkgs.runCommand "fleet-invariants" {nativeBuildInputs = [pkgs.jq pkgs.nodejs-slim];} (
    assert lib.assertMsg (violations == [])
    "Fleet invariants violated: ${lib.concatStringsSep "; " violations}"; ''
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
      node ${checkPolkit} ${polkitRules}
      known_hosts=$(jq -er '.[] | select(.workerId == "fleet-windows") | .ssh.knownHostsFile' ${enabledWs.services.fleetHub.workersJson})
      cmp ${expectedKnownHosts} "$known_hosts"
      touch "$out"
    ''
  )
