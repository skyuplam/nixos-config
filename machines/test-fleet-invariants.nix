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
  hasWindowsWorkerCapability = (compat ./.) ? windowsWorker;
  capabilities =
    ["autoRouteDailyLimit" "gitService" "llmProxy" "recyclerSocket" "toolCatalog"]
    ++ lib.optional hasWindowsWorkerCapability "windowsWorker";

  # The flake check only receives pkgs and lib. Use a minimal pi-config flake
  # shape and real source files, with one prerequisite removed at a time.
  windowsPiConfig = {
    runtime ? true,
    recyclerUnits ? true,
    isolationProfile ? true,
  }: {
    outPath = pkgs.runCommand "pi-config-windows-probe-source" {} ''
      mkdir -p "$out/fleet/hub"
      printf '%s\n' '${lib.optionalString recyclerUnits "FLEET_RECYCLER_UNITS"}' > "$out/fleet/hub/main.ts"
      printf '%s\n' '${lib.optionalString isolationProfile "windows-shareless-vm"}' > "$out/fleet/hub/route.ts"
    '';
    lib = lib.optionalAttrs runtime {
      mkFleetWindowsRuntime = _: throw "capability probing must not call mkFleetWindowsRuntime";
    };
  };
  windowsCapabilityViolations =
    if !hasWindowsWorkerCapability
    then ["pi-config-compat.nix is missing windowsWorker capability"]
    else let
      supported = windowsPiConfig {};
      unsupported = {
        "no runtime builder" = windowsPiConfig {runtime = false;};
        "no FLEET_RECYCLER_UNITS" = windowsPiConfig {recyclerUnits = false;};
        "no windows-shareless-vm" = windowsPiConfig {isolationProfile = false;};
        "explicit opt-out" = supported // {fleetCapabilities.windowsWorker = false;};
      };
    in
      lib.optional ((compat supported).windowsWorker != true)
      "pi-config-compat does not detect Windows worker support"
      ++ lib.concatMap (name:
        lib.optional ((compat unsupported.${name}).windowsWorker != false)
        "pi-config-compat detects Windows worker support with ${name}")
      (builtins.attrNames unsupported);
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

  hostOptions = lib.evalModules {modules = [../modules/services/fleet-host-options.nix];};
  hasWindowsWorkerOption = hostOptions.options.fleet.host ? windowsWorker;
  windowsHostOptionViolations =
    if !hasWindowsWorkerOption
    then ["fleet-host-options.nix is missing windowsWorker"]
    else
      lib.optional (hostOptions.config.fleet.host.windowsWorker != false)
      "fleet.host.windowsWorker does not default to false";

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
        # 240s guest readiness + 40s startup headroom + 20s stop = 300s,
        # within the recycler root restart helper's 320s timeout.
        TimeoutStartSec = "280s";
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
      ++ lib.optional (config.sandboxvm.vms.fleet-win-fixture.fleetWindows.readyTimeoutSec != 240)
      "fleet-windows readyTimeoutSec does not default to 240"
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

  # Evaluate the public hub/recycler options and their generated service
  # configuration without realizing the runtime package or loading host secrets.
  evalRecycler = settings: let
    inherit (lib) types;
    option = type: default: lib.mkOption {inherit type default;};
    attrsOption = option (types.attrsOf types.anything) {};
  in
    lib.evalModules {
      specialArgs = {
        inherit pkgs;
        inputs = {};
      };
      modules = [
        ../modules/services/fleet-recycler.nix
        {
          options = {
            assertions = option (types.listOf (types.submodule {
              options = {
                assertion = lib.mkOption {type = types.bool;};
                message = lib.mkOption {type = types.str;};
              };
            })) [];
            systemd = {
              package = option types.package pkgs.systemd;
              services = attrsOption;
              sockets = attrsOption;
              mounts = option (types.listOf types.anything) [];
            };
            users.users = attrsOption;
            users.groups = attrsOption;
            security.polkit = {
              enable = option types.bool false;
              extraConfig = option types.lines "";
            };
            environment.systemPackages = option (types.listOf types.package) [];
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
                allowedModelsJson = pkgs.writeText "models.json" "[]";
                workersJson = pkgs.writeText "workers.json" "[]";
                allowedClientUids = [1000];
                package = pkgs.runCommand "mock-fleet-runtime" {} "mkdir -p $out/bin";
              };
            }
            settings;
        }
      ];
    };

  recyclerViolations =
    # The Red baseline does not declare this option. Do not evaluate Windows
    # settings until the option exists, so this fails with a specific violation.
    if !((evalRecycler {}).options.services.fleetRecycler ? windows)
    then ["services.fleetRecycler.windows option is missing"]
    else let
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
      evaluate = settings: (evalRecycler settings).config;
      dual = evaluate {fleetRecycler = linux // {inherit windows;};};
      linuxOnly = evaluate {fleetRecycler = linux // {windows.enable = false;};};
      windowsOnly = evaluate {
        fleetRecycler = {
          enable = false;
          inherit windows;
        };
      };
      failedAssertions = config: builtins.filter (entry: !entry.assertion) config.assertions;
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
          User = "fleet-recycler";
          Group = name;
          SupplementaryGroups = ["fleet-hub"];
          PrivatePIDs = true;
          PrivateIPC = true;
        }
        serviceConfig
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
        map (entry: "${name} recycler fixture failed an assertion: ${entry.message}")
        (failedAssertions {inherit dual linuxOnly windowsOnly;}.${name}))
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
      ++ lib.concatMap (name:
        lib.optional (failedAssertions (evaluate invalid.${name}) == [])
        "recycler fixture did not reject ${name} with a failed assertion")
      (builtins.attrNames invalid);

  # Evaluate the real amd-ws host module and Fleet services, not the whole
  # desktop or its private inputs. Only the surrounding NixOS options needed
  # to observe Fleet outputs are stubbed.
  evalAmdWs = {
    hostOverrides ? {},
    windowsCapability ? true,
    provisioned ? true,
    windowsService ? (hostOverrides.windowsWorker or false),
  }: let
    inherit (lib) types;
    option = type: default: lib.mkOption {inherit type default;};
    attrsOption = option (types.attrsOf types.anything) {};
    vm = fleetWindowsFixture.vms.fleet-win-fixture;
  in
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
                // lib.optionalAttrs (!windowsCapability) {windowsWorker = false;};
              packages.${pkgs.stdenv.hostPlatform.system}.fleet-runtime = pkgs.hello;
            };
          nix-secrets = {
            sandboxvm.name = "agent-fixture";
            sandboxvmFleet = {
              name = "fleet-linux-fixture";
              guestAddress = "192.0.2.10";
              inherit (vm) sshHostPublicKey;
            };
            sandboxvmFleetWindows =
              if provisioned
              then removeAttrs vm ["fleetWindows"] // vm.fleetWindows // {name = "fleet-windows";}
              else null;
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
          # evalModules collects imports before applying disabledModules.
          unrelated = [./hardware/amd-ws.nix ./linux-shared.nix ./disko-config-ws.nix ./tlamini-host.nix ./sandboxvm];
        in
          host // {imports = builtins.filter (path: !lib.elem path unrelated) host.imports;})
        {
          options = {
            assertions = option (types.listOf (types.submodule {
              options = {
                assertion = lib.mkOption {type = types.bool;};
                message = lib.mkOption {type = types.str;};
              };
            })) [];
            microvm.vms = attrsOption;
            sops.secrets = option (types.attrsOf (types.submodule ({name, ...}: {
              freeformType = types.attrsOf types.anything;
              options.path = option types.str "/run/secrets/${name}";
            }))) {};
            systemd = {
              package = option types.package pkgs.systemd;
              services = attrsOption;
            };
            users.users = attrsOption;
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
  amdWsWindowsViolations = let
    defaultWs = evalAmdWs {};
    windowsWorkers = cfg:
      builtins.filter (worker: worker.workerId == "fleet-windows")
      # Inspect the generated JSON without realizing its known_hosts paths.
      (builtins.fromJSON (builtins.unsafeDiscardStringContext cfg.services.fleetHub.workersJson.text));
    hub = cfg: cfg.systemd.services.fleet-hub;
    windowsCredentials = cfg:
      builtins.filter (lib.hasPrefix "fleet_windows_ssh:") (hub cfg).serviceConfig.LoadCredential;
    failed = cfg: builtins.filter (entry: !entry.assertion) cfg.assertions;
    enabledWs = evalAmdWs {hostOverrides.windowsWorker = true;};
    missingWindowsService = evalAmdWs {
      hostOverrides.windowsWorker = true;
      windowsService = false;
    };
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
    prerequisites = {
      "old pi-config" = {windowsCapability = false;};
      "autoRecycle disabled" = {hostOverrides.autoRecycle = false;};
      "sandboxvmFleetWindows unset" = {provisioned = false;};
    };
  in
    lib.optional (windowsWorkers defaultWs != []) "amd-ws registers a Windows worker by default"
    ++ lib.optional (defaultWs.sops.secrets ? fleet-windows-worker-key) "amd-ws adds a Windows worker secret by default"
    ++ lib.optional (windowsCredentials defaultWs != []) "amd-ws loads a Windows worker credential by default"
    ++ lib.optional (defaultWs.systemd.services ? fleet-recycler-windows) "amd-ws defines fleet-recycler-windows by default"
    ++ lib.optional ((hub defaultWs).environment ? FLEET_RECYCLER_UNITS) "amd-ws emits FLEET_RECYCLER_UNITS by default"
    ++ lib.optionals hasWindowsWorkerOption (
      lib.optional (defaultWs.fleet.host.windowsWorker != false) "amd-ws fleet.host.windowsWorker is not off by default"
      ++ lib.optional (failed defaultWs != []) "amd-ws default fixture fails an assertion"
      ++ lib.optional (failed enabledWs != []) "amd-ws provisioned Windows worker fails an assertion"
      ++ lib.optional (!(lib.any (entry:
          entry.message == "amd-ws: enableFleetWindows needs sandboxvm-fleet-windows.service to be configured.")
        (failed missingWindowsService)))
      "amd-ws did not report the missing sandboxvm-fleet-windows.service for a provisioned Windows worker"
      ++ lib.optional (lib.length workers != 1) "amd-ws opt-in does not register exactly one fleet-windows worker"
      ++ lib.concatMap (field:
        lib.optional ((worker.${field} or null) != contract.${field}) "amd-ws fleet-windows has incorrect ${field}")
      (builtins.attrNames contract)
      ++ lib.optional ((worker.ssh.remoteCommand or null) != ["pi-worker-shim" "--stdio"])
      "amd-ws fleet-windows has incorrect SSH remoteCommand"
      ++ lib.optional (!(enabledWs.sops.secrets ? fleet-windows-worker-key)) "amd-ws opt-in lacks fleet-windows-worker-key"
      ++ lib.optional (windowsCredentials enabledWs != ["fleet_windows_ssh:/run/secrets/fleet-windows-worker-key"])
      "amd-ws opt-in lacks the correct fleet_windows_ssh credential"
      ++ lib.optional (!(enabledWs.systemd.services ? fleet-recycler-windows)
        || !(enabledWs.systemd.services.fleet-recycler-windows.enable or true))
      "amd-ws opt-in does not enable fleet-recycler-windows"
      ++ lib.optional (((hub enabledWs).environment.FLEET_RECYCLER_UNITS or null)
        != "fleet-linux=fleet-recycler.service,fleet-windows=fleet-recycler-windows.service")
      "amd-ws opt-in has incorrect FLEET_RECYCLER_UNITS"
      ++ lib.concatMap (name: let
        args = prerequisites.${name};
        enable = on: evalAmdWs (args // {hostOverrides = (args.hostOverrides or {}) // {windowsWorker = on;};});
      in
        lib.optional (failed (enable false) != []) "amd-ws rejects ${name} even with Windows opted out"
        ++ lib.optional (failed (enable true) == []) "amd-ws accepts Windows opt-in with ${name}")
      (builtins.attrNames prerequisites)
    );

  violations =
    constructorViolations
    ++ declaredViolations
    ++ nonBooleanViolations
    ++ windowsCapabilityViolations
    ++ defaultViolations
    ++ windowsHostOptionViolations
    ++ amdWsWindowsViolations
    ++ socketViolations
    ++ fleetWindowsViolations
    ++ recyclerViolations;
in
  pkgs.runCommand "fleet-invariants" {} (
    assert lib.assertMsg (violations == [])
    "Fleet invariants violated: ${lib.concatStringsSep "; " violations}"; ''
      touch "$out"
    ''
  )
