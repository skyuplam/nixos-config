# Fleet safety invariants, checked while Nix computes this derivation; building
# it only creates `$out`. Exposed as `checks.x86_64-linux.fleet-invariants`.
{
  pkgs,
  lib ? pkgs.lib,
}: let
  rejects = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  bounded = v: builtins.isInt v && v >= 1 && v <= 32;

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
  capabilities = ["autoRouteDailyLimit" "gitService" "llmProxy" "recyclerSocket" "toolCatalog"];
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
      lib.concatMap (value:
        lib.optional (!rejects (compat (declaring {${name} = value;})).${name})
        "pi-config-compat accepts a non-boolean ${name}")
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
  switches =
    [
      ["services" "fleetHub" "enable"]
      ["services" "fleetHub" "enableArtifacts"]
      ["services" "fleetRecycler" "enable"]
      ["services" "fleetGitService" "enable"]
      ["fleet" "tlamini" "enable"]
    ]
    ++ map (name: ["fleet" "host" name]) hostSwitches;
  defaultViolations =
    lib.optional (hostSwitches == []) "no fleet.host options found"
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
  fleetWindowsModule = ./sandboxvm/fleet-windows-guest.nix;
  hasFleetWindowsModule = builtins.pathExists fleetWindowsModule;
  evalSandboxVm = {
    sandboxPkgs ? pkgs,
    inputs ? {},
  }: extraConfig: let
    attrsOption = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {};
    };
    listOption = type:
      lib.mkOption {
        type = lib.types.listOf type;
        default = [];
      };
  in
    (lib.evalModules {
      specialArgs = {
        inherit inputs;
        pkgs = sandboxPkgs;
        utils = import (sandboxPkgs.path + "/nixos/lib/utils.nix") {
          inherit lib;
          pkgs = sandboxPkgs;
          config = {};
        };
      };
      modules =
        [
          ./sandboxvm/options.nix
          ./sandboxvm/network.nix
          ./sandboxvm/host-keys.nix
          ./sandboxvm/share-isolation.nix
          ./sandboxvm/windows-guest.nix
          {
            options = {
              assertions = listOption (lib.types.submodule {
                options = {
                  assertion = lib.mkOption {type = lib.types.bool;};
                  message = lib.mkOption {type = lib.types.str;};
                };
              });
              sops.secrets = attrsOption;
              programs.ssh.knownHosts = attrsOption;
              boot.kernel.sysctl = attrsOption;
              systemd.services = attrsOption;
              systemd.network = attrsOption;
              systemd.tmpfiles.rules = listOption lib.types.str;
              networking.nftables.tables = attrsOption;
              users.users = attrsOption;
              users.groups = attrsOption;
              environment.systemPackages = listOption lib.types.package;
            };
            config = {
              _module.check = false;
              sops.secrets.fleet-windows-ssh-host-key.path = "/run/secrets/fleet-windows-ssh-host-key";
            };
          }
          extraConfig
        ]
        ++ lib.optional hasFleetWindowsModule fleetWindowsModule;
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
  failedSandboxAssertions = config:
    builtins.deepSeq config.sandboxvm.vms.fleet-win-fixture (
      builtins.filter (assertion: !assertion.assertion) config.assertions
    );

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

  fleetWindowsViolations =
    # The Red baseline does not declare this guest type at all. Report that
    # directly instead of evaluating an unsupported OS enum value.
    if !hasFleetWindowsModule
    then ["fleet-windows-guest.nix is missing"]
    else let
      config = evalFleetWindows {} {};
      failedAssertions = failedSandboxAssertions config;
      services = config.systemd.services;
      unit = "sandboxvm-fleet-windows";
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
        TimeoutStartSec = "320s";
        TimeoutStopSec = "20s";
      };
      filterRules = config.networking.nftables.tables."pi-agent-isolation".content or "";
      mockPkgs = pkgs // {pi = pkgs.hello;};
      mkFleetWindowsRuntime = {
        pkgs,
        piPackage,
      }: {
        disk = assert piPackage == mockPkgs.pi; pkgs.runCommand "mock-fleetrt" {} "mkdir $out";
      };
      mockRuntime = mkFleetWindowsRuntime {
        pkgs = mockPkgs;
        piPackage = mockPkgs.pi;
      };
      fallbackConfig = evalFleetWindows {
        sandboxPkgs = mockPkgs;
        inputs.pi-config.lib = {inherit mkFleetWindowsRuntime;};
      } {fleetWindows.runtimeDisk = null;};
      fallbackDisks = map (lib.splitString ",") (diskArgs (execWords (fallbackConfig.systemd.services.${unit}.serviceConfig.ExecStart or "")));
      mockRuntimePath = path: path == "${mockRuntime.disk}/fleet-windows-runtime.raw";
      invalidVms = {
        inputDir = {inputDir = "/srv/input";};
        piDir = {piDir = "/srv/pi";};
        gcloudDir = {gcloudDir = "/srv/gcloud";};
        "store baseImage" = {fleetWindows.baseImage = "/nix/store/fake-base.raw";};
        "null runtimeDisk without pi-config" = {fleetWindows.runtimeDisk = null;};
        "hybrid SSH host key" = {sshHostPublicKey = "ssh-mldsa44-ed25519 U3ludGhldGljSHlicmlkS2V5 fleet-win-fixture";};
      };
    in
      map (failure: "fleet-windows valid fixture failed an assertion: ${failure.message}") failedAssertions
      ++ lib.optional (!(services ? ${unit})) "fleet-windows main service is missing"
      ++ lib.optionals (services ? ${unit}) (
        lib.optional (!lib.hasInfix " --seccomp true " " ${execStart} ")
        "fleet-windows ExecStart lacks --seccomp true"
        ++ lib.optional (!diskHasOption disks (lib.hasSuffix "/disk.raw") "image_type" "raw")
        "fleet-windows ExecStart lacks a raw disk.raw disk"
        ++ lib.optional (!diskHasOption disks (path: path == "/var/lib/sandboxvm/fleet-windows/test-runtime.raw") "readonly" "on")
        "fleet-windows runtime disk is missing or is not read-only"
        ++ lib.optional (!diskHasOption disks (lib.hasSuffix "/hostkey.raw") "readonly" "on")
        "fleet-windows host-key disk is missing or is not read-only"
        ++ lib.concatMap (flag:
          lib.optional (lib.hasInfix flag execStart) "fleet-windows ExecStart contains ${flag}")
        ["--fs" "shared=on" "virtiofs"]
        ++ lib.concatMap (field: needsUnits field (main.${field} or []) ["${unit}-tap.service" "${unit}-disk.service" hostkeyUnit])
        ["requires" "after"]
        ++ lib.concatMap (field:
          lib.optional ((serviceConfig.${field} or null) != hardening.${field})
          "fleet-windows main service has incorrect ${field}") (builtins.attrNames hardening)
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
      ++ needsUnits "host-key staging requiredBy" (staging.requiredBy or []) [hostkeyUnit]
      ++ needsUnits "host-key staging before" (staging.before or []) [hostkeyUnit]
      ++ lib.optional (!lib.hasInfix ''iifname "br-test" ip saddr 192.168.83.20 counter drop'' filterRules)
      "fleet-windows forwarding drop from the guest is missing"
      ++ lib.optional (!lib.hasInfix ''oifname "br-test" ip daddr 192.168.83.20 counter drop'' filterRules)
      "fleet-windows forwarding drop to the guest is missing"
      ++ map (failure: "fleet-windows runtime fallback failed an assertion: ${failure.message}")
      (failedSandboxAssertions fallbackConfig)
      ++ lib.optional (!(diskHasOption fallbackDisks mockRuntimePath "image_type" "raw"
        && diskHasOption fallbackDisks mockRuntimePath "readonly" "on"))
      "fleet-windows ExecStart does not attach the mock runtime disk as raw and read-only"
      ++ lib.concatMap (name: let
        invalid = evalFleetWindows {} invalidVms.${name};
        accepted = builtins.tryEval (
          failedSandboxAssertions invalid
          == []
          && builtins.seq (invalid.systemd.services.${unit}.serviceConfig.ExecStart or "") true
        );
      in
        lib.optional (accepted.success && accepted.value) "fleet-windows accepts ${name}")
      (builtins.attrNames invalidVms);

  violations =
    constructorViolations
    ++ declaredViolations
    ++ nonBooleanViolations
    ++ defaultViolations
    ++ socketViolations
    ++ fleetWindowsViolations;
in
  pkgs.runCommand "fleet-invariants" {} (
    assert lib.assertMsg (violations == [])
    "Fleet invariants violated: ${lib.concatStringsSep "; " violations}"; ''
      touch "$out"
    ''
  )
