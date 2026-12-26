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
  declaredViolations = lib.concatMap (value: let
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

  violations =
    constructorViolations
    ++ declaredViolations
    ++ nonBooleanViolations
    ++ defaultViolations
    ++ socketViolations;
in
  pkgs.runCommand "fleet-invariants" {} (
    assert lib.assertMsg (violations == [])
    "Fleet invariants violated: ${lib.concatStringsSep "; " violations}"; ''
      touch "$out"
    ''
  )
