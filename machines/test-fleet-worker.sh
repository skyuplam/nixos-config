#!/usr/bin/env bash
# Offline Fleet contract suite (GNU/Linux). If the lock still pins an older
# pi-config, point FLEET_PI_CONFIG at a newer checkout for runtime checks.
# No activation, deployment, sudo, credentials, or running sshd/launchd required.
set -euo pipefail
export GIT_OPTIONAL_LOCKS=0 LC_ALL=C
unset BASH_ENV ENV CDPATH NIX_PATH
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
REPO_ROOT=$(pwd -P)
readonly REPO_ROOT
readonly launchd_probe=machines/capture-tlamini-launchd-fixture.sh
readonly launchd_transcripts=machines/fixtures/tlamini-launchd-transcripts.json
# shellcheck source=machines/sandboxvm/test-lib.sh disable=SC1091
source "$REPO_ROOT/machines/sandboxvm/test-lib.sh"
require_non_root
init_test_workspace fleet-worker-test 1

# Keep independent groups running after a failure, and report all skips last.
checks=0
failures=0
check() {
  local label=$1 child
  shift
  checks=$((checks + 1))
  ( "$@" ) &
  child=$!
  if ! wait "$child"; then
    failures=$((failures + 1))
    printf 'FAIL: %s\n' "$label" >&2
  fi
}
missing() {
  skip "$*"
  if [[ -n ${CI:-} ]]; then
    failures=$((failures + 1))
    printf 'FAIL: CI requires %s\n' "$*" >&2
  fi
}
nix_test() {
  nix --extra-experimental-features 'nix-command flakes' --option accept-flake-config false --option builders "" "$@"
}
find_tool() {
  local name=$1 package=$2 out
  if type -P "$name"; then return; fi
  # Only use a locally available output. No builders (including fixed-output
  # downloaders) may run, and --offline disables substituters.
  out=$(nix_test build --offline --no-write-lock-file --max-jobs 0 --no-link \
    --print-out-paths "$nixpkgs_ref#$package" 2>"$T/tool-$name.log") || return 1
  [[ -x $out/bin/$name ]] && printf '%s\n' "$out/bin/$name"
}
need() { command -v "$1" >/dev/null || fail "required harness command missing: $1"; }
for cmd in nix jq git bash awk realpath stat ssh-keygen timeout; do need "$cmd"; done
test_os=$(uname -s)
nixpkgs_ref=$(jq -er '
  .nodes[.nodes[.root].inputs.nixpkgs].locked
  | select(.type == "github" and .owner == "nixos" and .repo == "nixpkgs"
    and (.rev | test("^[0-9a-f]{40}$"))) | "github:nixos/nixpkgs/\(.rev)"
' flake.lock) || fail 'unrecognized nixpkgs lock entry'
export FLEET_TEST_NIXPKGS
FLEET_TEST_NIXPKGS=$(nix_test flake metadata --offline --no-write-lock-file \
  --json "$nixpkgs_ref" | jq -er .path) || fail 'pinned nixpkgs source is not available offline'

# Resolve the local flake input at the *locked* revision, not its working tree.
# An override can also supply the old revision via its local object database.
prepare_pi() {
  local ref pin src base
  ref=$(jq -er '.nodes[.nodes[.root].inputs["pi-config"]].locked.url' flake.lock) || return 1
  pin=$(jq -er '.nodes[.nodes[.root].inputs["pi-config"]].locked.rev | select(test("^[0-9a-f]{40}$"))' flake.lock) || return 1
  [[ $ref =~ ^file:([A-Za-z0-9_./-]+)(\?.*)?$ ]] || return 1
  base=${BASH_REMATCH[1]}
  [[ $base == /* ]] || base=$REPO_ROOT/$base
  for src in "$base" "${FLEET_PI_CONFIG:-}"; do
    [[ -d $src ]] || continue
    if git -C "$src" cat-file -e "$pin^{commit}" 2>/dev/null; then
      git -C "$src" archive --format=tar "$pin" > "$T/pi-locked.tar" || return 1
      tar -xf "$T/pi-locked.tar" -C "$T/pi-locked" || return 1
      locked_pi=$T/pi-locked
      break
    fi
  done
}
locked_pi="" old_pi="" current_pi=""
mkdir -- "$T/pi-locked" "$T/no-runtime" "$T/raw"
prepare_pi || fail 'cannot resolve the pi-config lock entry'
if [[ -n ${FLEET_PI_CONFIG:-} ]]; then
  current_pi=$(realpath -e -- "$FLEET_PI_CONFIG") || fail 'FLEET_PI_CONFIG is not a real source directory'
else
  current_pi=$locked_pi
fi
old_pi=$locked_pi
if [[ -n $locked_pi && -f $locked_pi/fleet/llm-proxy/io.ts ]]; then
  # The version-gate fixture only needs to lack the platform-binding file.
  mkdir -- "$T/pi-synthetic-old"
  old_pi=$T/pi-synthetic-old
fi
if [[ ! -f $current_pi/fleet/llm-proxy/io.ts || ! -f $current_pi/fleet/hub/main.ts ]]; then
  missing 'current pi-config source (set FLEET_PI_CONFIG; the locked source may be unavailable or older)'
  current_pi=
fi
[[ -n $old_pi ]] || missing 'locked pi-config source (no local Git object)'
shellcheck_bin=$(find_tool shellcheck shellcheck-minimal) || { shellcheck_bin=; missing ShellCheck; }
flock_bin=$(find_tool flock flock) || { flock_bin=; missing flock; }
bun_bin=$(find_tool bun bun) || { bun_bin=; missing 'Bun (hub imports bun:sqlite)'; }
sshd_bin=$(type -P sshd) || { sshd_bin=; missing sshd; }

# Only copy files needed for Fleet module evaluation. Do not copy real secrets,
# amend a lock, or instantiate a whole host's system closure.
fixture=$T/fixture
mkdir -p -- "$fixture"/{machines,lib,modules/services,users/terrencelam/config/git}
cp -- machines/{tlamini,tlamini-fleet-worker,tlamini-fleet-darwin-vm,amd-ws}.nix "$fixture/machines/"
mkdir -p -- "$fixture/machines/sandboxvm/windows"
cp -R -- machines/sandboxvm/darwin "$fixture/machines/sandboxvm/"
cp -- machines/sandboxvm/*.nix "$fixture/machines/sandboxvm/"
cp -R -- machines/fixtures "$fixture/machines/"
cp -- machines/sandboxvm/windows/install-vm.nix "$fixture/machines/sandboxvm/windows/"
cp -- lib/{ed25519,fleet-common}.nix "$fixture/lib/"
# The capability group diagnoses its absence in RED without stopping setup.
if [[ -f lib/pi-config-compat.nix ]]; then
  cp -- lib/pi-config-compat.nix "$fixture/lib/"
fi
# In RED the helper may not exist yet. Its own check reports the absence
# explicitly; unrelated groups still get to evaluate their fixtures.
if [[ -f lib/mkFleetSocket.nix ]]; then
  cp -- lib/mkFleetSocket.nix "$fixture/lib/"
fi
cp -- modules/services/{fleet-hub,fleet-recycler,fleet-darwin-proxy}.nix "$fixture/modules/services/"
if [[ -f modules/services/fleet-git-service.nix ]]; then
  cp -- modules/services/fleet-git-service.nix "$fixture/modules/services/"
fi
# RED must report the missing module without aborting independent groups.
if [[ -f modules/services/fleet-host-options.nix ]]; then
  cp -- modules/services/fleet-host-options.nix "$fixture/modules/services/"
fi
if [[ -f modules/services/fleet-orchestrator.nix ]]; then
  cp -- modules/services/fleet-orchestrator.nix "$fixture/modules/services/"
fi
if [[ -f modules/services/fleet-fv-verifier.nix ]]; then
  cp -- modules/services/fleet-fv-verifier.nix "$fixture/modules/services/"
fi
for key in worker agent admin host vmctl relay darwin-worker; do
  ssh-keygen -q -t ed25519 -N '' -C fixture -f "$T/$key" || fail 'could not generate public key fixture'
  cp -- "$T/$key.pub" "$fixture/$key.pub"
  if [[ $key == host ]]; then rm -- "$T/$key"; fi
done
cat > "$fixture/nix-secrets.nix" <<'NIX'
caseName: {
  tlamini = {
    authorizedKey = builtins.readFile ./agent.pub;
    adminAuthorizedKey = builtins.readFile ./admin.pub;
    agentUid = 502;
    host = if caseName == "bad-alias" then "-fixture"
      else if caseName == "non-string-alias" then { }
      else "tlamini-mock.example";
  } // (if caseName == "missing-worker" then {} else {
    fleetWorkerAuthorizedKey =
      if caseName == "invalid-worker" then "not a public key"
      else if caseName == "reuse" then builtins.readFile ./agent.pub + " alternate comment"
      else if caseName == "reuse-admin" then builtins.readFile ./admin.pub + " alternate comment"
      else builtins.readFile ./worker.pub;
  }) // (if caseName == "missing-host" then {} else {
    sshHostPublicKey = if caseName == "invalid-host" then "not a public key" else builtins.readFile ./host.pub;
  }) // (if caseName == "collision" then { fleetWorkerUid = 502; } else {});
  sandboxvmFleet = { name = "fleet-fixture"; guestAddress = "fleet-guest.fixture"; sshHostPublicKey = builtins.readFile ./host.pub; };
  fleetVertexProject = "fixture-project";
} // (if caseName == "with-repos" then {
  fleetRepos = { demo = "/srv/fleet-repos/demo"; };
} else {})
NIX
# Strip *only* ssh-keygen's final newline: multiline keys are forbidden.
for key in worker agent admin host vmctl relay darwin-worker; do
  printf '%s' "$(<"$fixture/$key.pub")" > "$fixture/$key.pub"
done
cat > "$fixture/eval.nix" <<'NIX'
{ source, caseName, query, toggles }:
let
  base = import (builtins.toPath (builtins.getEnv "FLEET_TEST_NIXPKGS")) {};
  pkgs = base // { pi = base.bash; };
  inherit (pkgs) lib;
  inherit (lib) mkOption types;
  system = pkgs.stdenv.hostPlatform.system;
  package = pkgs.emptyDirectory; # inert stand-in; never built or executed
  checkedInWs = toggles == null;
  checkedInWorkspace = caseName == "checked-in-workspace";
  darwinSshFixture = caseName == "darwin-sshd";
  shimCliFixture = caseName == "shim-cli";
  windowsFixture = checkedInWorkspace || shimCliFixture;
  inputs = {
    nix-secrets = import ./nix-secrets.nix caseName // lib.optionalAttrs checkedInWs {
      fleetDecisionAuthConfig = "/etc/fleet-hub/decision-auth.json";
      # Evaluation only; never instantiate the Lean verifier guest here.
      fleetFvVmProgram = "/fixture/fleet-fv-vm-launch";
      sandboxvmFleet2 = {
        name = "fleet-linux-2";
        guestAddress = "fleet-guest-2.fixture";
        sshHostPublicKey = builtins.readFile ./host.pub;
      };
      sandboxvmFleetRustVerifier = {
        name = "fleet-rust-verifier-fixture";
        guestAddress = "fleet-rust-verifier.fixture";
        sshHostPublicKey = builtins.readFile ./host.pub;
      };
    } // lib.optionalAttrs windowsFixture {
      sandboxvmFleetWindows = {
        id = "fleet-windows";
        guestAddress = "192.0.2.20";
        sshHostPublicKey = builtins.readFile ./host.pub;
      };
    } // lib.optionalAttrs (checkedInWorkspace || darwinSshFixture || shimCliFixture) {
      tlaminiDarwinVm = {
        vmctlAuthorizedKey = builtins.readFile ./vmctl.pub;
        relayAuthorizedKey = builtins.readFile ./relay.pub;
        workerPublicKey = builtins.readFile ./darwin-worker.pub;
      } // lib.optionalAttrs (checkedInWorkspace || shimCliFixture) {
        tlaminiHost = "darwin-host.fixture";
        tlaminiHostPublicKey = builtins.readFile ./host.pub;
      } // lib.optionalAttrs (checkedInWorkspace || shimCliFixture) { allowWorkspaceTools = true; };
    };
    pi-config = {
      __toString = _: source;
      lib = lib.optionalAttrs windowsFixture {
        mkFleetWindowsRuntime = _: throw "the Fleet worker test must not build a Windows runtime";
      };
      packages.${system} = { fleet-runtime = package; fleet-cli = package; fleet-git-service = package; }
        // lib.optionalAttrs checkedInWs {
          fleet-decision-auth = package;
          fleet-orchestrator = package;
          fleet-fv-supervisor = package;
        };
    } // lib.optionalAttrs (checkedInWs || checkedInWorkspace || darwinSshFixture || shimCliFixture) {
      fleetCapabilities = lib.optionalAttrs (checkedInWorkspace || darwinSshFixture || shimCliFixture) { darwinWorker = true; }
        // lib.optionalAttrs checkedInWorkspace { darwinTools = true; multiwireProxy = true; }
        // lib.optionalAttrs darwinSshFixture { llmProxy = true; }
        // lib.optionalAttrs (checkedInWs || checkedInWorkspace) { persistentPins = true; restoreEpochGuard = true; }
        // lib.optionalAttrs checkedInWs { recyclerTemplate = true; decisionRecords = true; orchestrator = true; fvVerifier = true; };
    };
  };
  eval = modules: (lib.evalModules { inherit modules; specialArgs = { inherit inputs lib pkgs; }; }).config;
  opt = type: default: mkOption { inherit type default; };
  attrs = opt (types.lazyAttrsOf types.raw) {};
  lines = opt types.lines "";
  assertions = opt (types.listOf types.raw) [];
  failed = cfg: map (v: v.message) (builtins.filter (v: !v.assertion) cfg.assertions);
  # Closed workstation registry, separate from the bare-metal tlamini option.
  # Omitted keys cannot inherit host opt-ins.
  inherit (import ./lib/fleet-common.nix { inherit lib; }) fleetHostOptionNames capabilityNames;
  hostKeys = lib.sort builtins.lessThan fleetHostOptionNames;
  hostOptionsPath = ./modules/services/fleet-host-options.nix;
  hostOptions = if builtins.pathExists hostOptionsPath then hostOptionsPath
    else throw "missing modules/services/fleet-host-options.nix in the evaluation fixture";
  proxyModule = ./modules/services/fleet-darwin-proxy.nix;
  workerModule = ./machines/tlamini-fleet-worker.nix;
  darwinVmModule = ./machines/tlamini-fleet-darwin-vm.nix;
  darwinVmSwitch = [ "fleet" "tlaminiDarwinVm" "enable" ];
  wsOverrides = lib.optionalAttrs (!checkedInWs) {
    fleet.host = lib.genAttrs hostKeys
      (key: lib.mkForce (toggles.${key} or false));
  };
  macOverrides = lib.optionalAttrs (toggles != null) {
    fleet.tlamini.enable = lib.mkForce (toggles.worker or false);
  };
  # Only the checked-in host scenario inherits the host VM setting.
  # Keep the bare-metal tests isolated and enable the VM explicitly for sshd.
  macVmOverrides =
    if checkedInWorkspace then {}
    else if darwinSshFixture then { fleet.tlaminiDarwinVm.enable = lib.mkForce true; }
    else { fleet.tlaminiDarwinVm.enable = lib.mkForce false; };
  # Evaluate the real Fleet module via mkIf/mkAfter and read its public outputs.
  # Isolate its activation fragments from the unrelated agent lifecycle.
  macOptions = {
    options = {
      inherit assertions;
      users.knownUsers = opt (types.listOf types.str) [];
      users.users = attrs;
      environment.etc = attrs;
      environment.systemPackages = opt (types.listOf types.package) [];
      system.activationScripts.preActivation.text = lines;
      system.activationScripts.postActivation.text = lines;
    };
  };
  macHost = {
    imports = assert builtins.elem workerModule darwinHost.imports;
      assert lib.assertMsg (builtins.elem darwinVmModule darwinHost.imports)
        "tlamini.nix must import tlamini-fleet-darwin-vm.nix";
      [ workerModule darwinVmModule ];
    inherit (rawHost) fleet;
    assertions = lib.optionals checkedInWorkspace rawHost.assertions;
  };
  mac = eval [ macOptions macHost macOverrides macVmOverrides {
    users.users.agent.uid = inputs.nix-secrets.tlamini.agentUid;
  } ];
  linux = args@{ config, ... }: let
    host = import ./machines/amd-ws.nix (args // { inherit pkgs lib inputs; });
    cfg = host.config or host;
    recycler = ./modules/services/fleet-recycler.nix;
    gitService = ./modules/services/fleet-git-service.nix;
    hasGitService = builtins.pathExists gitService;
    fvVerifier = ./modules/services/fleet-fv-verifier.nix;
  in {
    # Keep the host's actual Fleet definitions and imports. Exclude
    # unrelated hardware, desktop, personal and microVM configuration.
    imports = assert builtins.elem recycler host.imports;
      assert builtins.elem hostOptions host.imports;
      [ recycler hostOptions ] ++ lib.optionals hasGitService (assert builtins.elem gitService host.imports; [ gitService ])
      ++ (assert builtins.elem proxyModule host.imports; [ proxyModule ])
      ++ (assert builtins.elem fvVerifier host.imports; [ fvVerifier ]);
    fleet.host = cfg.fleet.host;
    inherit (cfg) assertions sops;
    services = { inherit (cfg.services) fleetHub fleetRecycler fleetDarwinProxy fleetFvVerifier; }
      // lib.optionalAttrs hasGitService { inherit (cfg.services) fleetGitService; };
    microvm.vms = lib.optionalAttrs (caseName != "missing-vm") { fleet-fixture = {}; }
      // lib.optionalAttrs checkedInWs {
        fleet-linux-2 = {};
        ${inputs.nix-secrets.sandboxvmFleetRustVerifier.name} = {};
      };
  } // lib.optionalAttrs windowsFixture {
    # The sandbox module that defines this service is excluded above.
    systemd.services = { sandboxvm-fleet-windows = {}; sandboxvm-fleet-darwin = {}; };
  };
  linuxOptions = {
    options = {
      inherit assertions;
      users.users = attrs;
      users.groups = attrs;
      microvm.vms = attrs;
      security.polkit.enable = opt types.bool false;
      security.polkit.extraConfig = lines;
      systemd.package = opt types.package pkgs.systemd;
      systemd.services = attrs;
      systemd.sockets = attrs;
      systemd.timers = attrs;
      systemd.slices = attrs;
      systemd.mounts = opt (types.listOf types.raw) [];
      sops.secrets = opt (types.attrsOf (types.submodule ({ name, ... }: {
        options = {
          # Supply fixture paths for host-declared credentials, including fleet-nixos-worker-2-key.
          path = opt types.str "/run/secrets/${name}";
          owner = opt types.str "root";
          group = opt types.str "root";
          mode = opt types.str "0400";
          restartUnits = opt (types.listOf types.str) [];
        };
      }))) {};
    };
  };
  wsConfig = eval [ linuxOptions linux wsOverrides { users.users.terrencelam.uid = 1000; } ];
  hostRegistry = let actual = builtins.attrNames wsConfig.fleet.host;
    in if actual == hostKeys then actual
       else throw "fleet.host registry differs from the override matrix: ${builtins.toJSON actual}";
  ws = assert hostRegistry == hostKeys; wsConfig;
  serviceSwitches = [
    [ "services" "fleetHub" "enable" ]
    [ "services" "fleetHub" "enableArtifacts" ]
    [ "services" "fleetHub" "enableDarwinProxy" ]
    [ "services" "fleetRecycler" "enable" ]
    [ "services" "fleetRecycler" "windows" "enable" ]
    [ "services" "fleetRecycler" "darwin" "enable" ]
    [ "services" "fleetDarwinProxy" "enable" ]
    [ "services" "fleetGitService" "enable" ]
  ];
  workerSwitch = [ "fleet" "tlamini" "enable" ];
  requireDefaultOff = paths: cfg: let
    unsafe = builtins.filter (path:
      if lib.hasAttrByPath path cfg then lib.getAttrFromPath path cfg != false
      else throw "missing default-off option: ${lib.concatStringsSep "." path}") paths;
  in if unsafe == [] then true
     else throw "Fleet default-off invariant violated: ${lib.concatStringsSep ", " (map (lib.concatStringsSep ".") unsafe)}";
  rawWs = let host = import ./machines/amd-ws.nix { config = ws; inherit pkgs lib inputs; };
    in host.config or host;
  drvOf = value: let drvs = builtins.attrNames (builtins.getContext (toString value));
    in assert builtins.length drvs == 1; builtins.head drvs;
  operatorUser = cfg: let user = cfg.users.users.fleet-operator or null; in
    if user == null then null else {
      inherit (user) isSystemUser group home;
      shell = toString user.shell;
    };
  dedicated = flag: recycler: allowedCount: operatorCount: eval [ linuxOptions ./modules/services/fleet-recycler.nix {
    services.fleetHub = {
      enable = true;
      vertexCredentialsFile = "/fixture/vertex";
      vertexProject = "fixture-project";
      allowedModelsJson = ./host.pub;
      workersJson = ./host.pub;
      allowedClientUids = builtins.genList (n: 1000 + n) allowedCount;
      operatorUids = builtins.genList (n: 1001 + n) operatorCount;
    } // lib.optionalAttrs (flag != null) { dedicatedOperatorUser = flag; };
    services.fleetRecycler = { enable = recycler; workerId = "fleet-fixture"; vmName = "fleet-fixture"; };
  } ];
  artifactHub = {
    enable = true;
    vertexCredentialsFile = "/fixture/vertex";
    vertexProject = "fixture-project";
    allowedModelsJson = ./host.pub;
    workersJson = ./host.pub;
    allowedClientUids = [ 1000 ];
  };
  gitServiceCase = hub: artifacts: enabled: gitPackage: overrides: eval [ linuxOptions ./modules/services/fleet-git-service.nix {
    services.fleetHub = artifactHub // { enable = hub; enableArtifacts = artifacts; };
    services.fleetGitService = {
      enable = enabled;
      package = gitPackage;
      maxConnections = 2;
      memoryMax = "128M";
      sliceMemoryMax = "256M";
      tasksMax = 32;
      runtimeMaxSec = 15;
    } // overrides;
  } ];
  defaultGitService = gitServiceCase true true true package {};
  fleetSocketViolations = sockets: let
    bounded = v: builtins.isInt v && v >= 1 && v <= 32;
  in lib.mapAttrs (_: socket: let
    cfg = socket.socketConfig;
    mode = cfg.SocketMode or null;
  in
    lib.optional (!bounded (cfg.Backlog or null)) "Backlog"
    ++ lib.optional (!bounded (cfg.MaxConnections or null)) "MaxConnections"
    ++ lib.optional ((cfg.RemoveOnStop or false) != true) "RemoveOnStop"
    ++ lib.optional (!(builtins.isString mode && builtins.match "^0[0-7]{2}0$" mode != null)) "SocketMode"
  ) (lib.filterAttrs (_: socket: (socket.socketConfig.Accept or false) == true) sockets);
  summary = cfg: let
    proxy = cfg.systemd.services.fleet-llm-proxy;
    hub = cfg.systemd.services.fleet-hub;
  in {
    errors = failed cfg;
    env = proxy.environment;
    credentials = proxy.serviceConfig.LoadCredential;
    workerCredentials = hub.serviceConfig.LoadCredential;
    secrets = builtins.attrNames cfg.sops.secrets;
  };
  provider = vertexFile: project: oauth: ssh: summary (eval [ linuxOptions ./modules/services/fleet-hub.nix {
    services.fleetHub = {
      enable = true;
      vertexCredentialsFile = vertexFile;
      vertexProject = project;
      copilotOAuthFile = oauth;
      sshKeyFiles = ssh;
      allowedModelsJson = ./host.pub;
      workersJson = ./host.pub;
      allowedClientUids = [ 1000 ];
    };
  } ]);
  enabled = mac.users.users ? fleet-worker;
  # The guest kit is a directory source, not a text sshd drop-in.
  dropins = lib.mapAttrs (_: v: v.text)
    (lib.filterAttrs (name: _: lib.hasPrefix "ssh/sshd_config.d/" name) mac.environment.etc);
  darwinHost = import ./machines/tlamini.nix { config = mac; inherit inputs lib pkgs; };
  rawHost = darwinHost.config or darwinHost;
  parse = import ./lib/ed25519.nix;
  pub = builtins.readFile ./worker.pub;
  payload = builtins.elemAt (lib.splitString " " pub) 1;
  length = builtins.stringLength payload;
in {
  workspaceKnownHosts = {
    linux = toString (pkgs.writeText "fleet-known-hosts"
      ("fleet-guest.fixture " + builtins.readFile ./host.pub + "\n"));
    darwin = toString (pkgs.writeText "fleet-tlamini-known-hosts"
      ("tlamini-mock.example " + builtins.readFile ./host.pub + "\n"));
  };
  hostToggleRegistry = hostRegistry;
  workstationToggles = ws.fleet.host;
  workstationFvVerifier = {
    inherit (ws.services.fleetFvVerifier) enable;
    hubEnvironment = ws.systemd.services.fleet-hub.environment;
  };
  workerToggle = mac.fleet.tlamini.enable;
  serviceDefaultsOff = requireDefaultOff serviceSwitches (eval [ linuxOptions
    ./modules/services/fleet-hub.nix ./modules/services/fleet-recycler.nix ./modules/services/fleet-git-service.nix proxyModule
  ]);
  hostDefaultsOff = requireDefaultOff (map (key: [ "fleet" "host" key ]) hostKeys) (eval [ hostOptions ]);
  workerDefaultOff = requireDefaultOff
    [ workerSwitch darwinVmSwitch ] (eval [ macOptions workerModule darwinVmModule ]);
  darwinVmToggle = mac.fleet.tlaminiDarwinVm.enable;
  defaultOffNegativeControl = requireDefaultOff [ workerSwitch ] (eval [{
    options.fleet.tlamini.enable = (lib.mkEnableOption "fixture worker") // { default = true; };
  }]);
  config = summary ws // {
    hostKeys = hostKeys;
    toggleValues = { host = ws.fleet.host; worker = mac.fleet.tlamini.enable; };
    macErrors = failed mac;
    recycleEnabled = ws.services.fleetRecycler.enable;
    recyclerPresent = ws.systemd.services ? fleet-recycler;
    hubExec = ws.systemd.services.fleet-hub.serviceConfig.ExecStart;
    hubEnv = ws.systemd.services.fleet-hub.environment;
    directHubExec = "${package}/bin/fleet-hub";
    users = builtins.attrNames ws.users.users;
    groups = builtins.attrNames ws.users.groups;
    polkit = { inherit (ws.security.polkit) enable extraConfig; };
    sockets = builtins.attrNames ws.systemd.sockets;
    restartHelperPresent = ws.systemd.services ? "fleet-vm-restart@";
    recycle = if ws.services.fleetRecycler.enable then {
      env = ws.systemd.services.fleet-recycler.environment;
      helperExec = ws.systemd.services."fleet-vm-restart@".serviceConfig.ExecStart;
      helperTimeoutStopSec = ws.systemd.services."fleet-vm-restart@".serviceConfig.TimeoutStopSec;
      tasksMax = ws.systemd.services.fleet-recycler.serviceConfig.TasksMax;
      inherit (ws.systemd.sockets.fleet-vm-restart) listenStreams socketConfig;
      systemctl = "${ws.systemd.package}/bin/systemctl";
      echo = "${pkgs.coreutils}/bin/echo";
    } else null;
    inherit enabled dropins;
    knownUsers = mac.users.knownUsers;
    packages = map lib.getName mac.environment.systemPackages;
    policy = ws.services.fleetHub.allowedModelsJson.text;
    workers = ws.services.fleetHub.workersJson.text;
    routePolicy = let policy = ws.services.fleetHub.routePolicyJson; in
      if policy == null then null else { path = toString policy; inherit (policy) text; };
  };
  workerShimCommands = {
    errors = failed ws;
    workers = ws.services.fleetHub.workersJson.text;
  };
  darwinHubKey = let
    expected = builtins.readFile ./darwin-worker.pub;
    forbidden = map builtins.readFile [ ./vmctl.pub ./relay.pub ./agent.pub ./admin.pub ./worker.pub ];
    cfg = eval [ linuxOptions ./modules/services/fleet-hub.nix proxyModule {
      services.fleetHub = artifactHub // {
        enableDarwinProxy = caseName != "forbidden-only";
        # The second variant tests content-based separation without the
        # expected-key mismatch masking a missing denylist comparison.
        darwinExpectedWorkerPublicKey = if caseName == "forbidden-only" then null else expected;
        darwinForbiddenPublicKeys = forbidden;
        sshKeyFiles.fleet-darwin-worker-key = "/fixture/fleet-darwin-worker-key";
      };
      services.fleetDarwinProxy = {
        enable = true;
        hostAlias = "darwin-host.fixture";
        hostPublicKey = builtins.readFile ./host.pub;
        workerPublicKey = expected;
        vmctlKeyFile = "/fixture/vmctl-key";
        relayKeyFile = "/fixture/relay-key";
      };
    } ];
    check = cfg.systemd.services.fleet-hub.serviceConfig.ExecStartPre;
  in {
    errors = failed cfg;
    drv = drvOf check;
    path = toString check;
  };
  darwinSsh = {
    errors = failed mac;
    ssh = dropins;
    authorized = lib.genAttrs [ "fleet-darwin-vmctl" "fleet-darwin-relay" ]
      (account: mac.users.users.${account}.openssh.authorizedKeys.keys);
  };
  artifacts = let
    ssh = dropins."ssh/sshd_config.d/900-fleet-worker.conf";
    forceLine = lib.findFirst (lib.hasPrefix "ForceCommand ") (throw "ForceCommand missing")
      (map lib.trim (lib.splitString "\n" ssh));
    cmd = lib.removePrefix "ForceCommand " forceLine;
    reset = lib.findFirst (p: lib.getName p == "fleet-worker-reset") (throw "reset package missing")
      mac.environment.systemPackages;
  in {
    shimDrv = let drvs = builtins.attrNames (builtins.getContext ssh);
      in assert builtins.length drvs == 1; builtins.head drvs;
    shimPath = cmd;
    authorizedKeys = mac.users.users.fleet-worker.openssh.authorizedKeys.keys;
    workerRefs = builtins.attrNames (builtins.getContext ws.services.fleetHub.workersJson.text);
    workers = ws.services.fleetHub.workersJson.text;
    reset = reset.text;
    pre = mac.system.activationScripts.preActivation.text;
    post = mac.system.activationScripts.postActivation.text;
    proxy = ws.systemd.services.fleet-llm-proxy.serviceConfig.ExecStart.text;
    ssh = dropins // {
      "ssh/sshd_config.d/050-tlamini.conf" = rawHost.environment.etc."ssh/sshd_config.d/050-tlamini.conf".text;
    };
  };
  dedicatedOperator = let
    args = lib.splitString ":" caseName;
    mode = builtins.elemAt args 0;
    cfg = dedicated (if mode == "default" then null else mode == "on")
      (builtins.elemAt args 1 == "recycler")
      (builtins.fromJSON (builtins.elemAt args 2))
      (builtins.fromJSON (builtins.elemAt args 3));
    hub = cfg.systemd.services.fleet-hub;
    direct = "${package}/bin/fleet-hub";
  in {
    inherit (cfg.services.fleetHub) dedicatedOperatorUser;
    errors = failed cfg;
    user = operatorUser cfg;
    launcher = if toString hub.serviceConfig.ExecStart == direct then null else drvOf hub.serviceConfig.ExecStart;
    environment = hub.environment;
    coreutils = toString pkgs.coreutils;
    inherit direct;
  };
  artifactRequiresGit = failed (eval [ linuxOptions ./modules/services/fleet-hub.nix {
    services.fleetHub = artifactHub // { enableArtifacts = true; };
  } ]);
  repoPrincipalSeparation = let
    model = "anthropic-vertex/claude-sonnet-5-5";
    projectScope = "proj:operator-repo";
    routePolicy = builtins.toFile "fleet-repo-policy-fixture.json" (builtins.toJSON {
      maxTasksPer24h = 50;
      grants = [{
        inherit model projectScope;
        uid = 1000;
        taskClasses = [ "repo-workspace" ];
        repos = [{ repoId = "demo"; refs = [ "HEAD" ]; }];
      }];
    });
    legacy = builtins.elem caseName [ "client-policy" "operator-policy" ];
    cfg = eval [ linuxOptions ./modules/services/fleet-git-service.nix {
      services.fleetHub = artifactHub // {
        dedicatedOperatorUser = caseName != "no-dedicated";
        enableArtifacts = caseName != "no-artifacts";
        operatorUids = lib.optional (caseName == "operator-policy") 1000;
      } // lib.optionalAttrs legacy { routePolicyJson = routePolicy; }
        // lib.optionalAttrs (!legacy && caseName != "bad-key") {
          operatorRepoGrants = [{
            inherit model projectScope;
            repos = [ (if caseName == "unknown-repo" then "missing" else "demo") ];
            refs = [ "HEAD" ];
            maxTasksPer24h = 50;
          }];
        };
      services.fleetGitService = { enable = true; }
        // lib.optionalAttrs (!legacy) {
          repos = {
            ${if caseName == "bad-key" then "../bad" else "demo"} =
              if caseName == "root-path" then "/" else
              if caseName == "relative-path" then "srv/demo" else
              if caseName == "home-repo" then "/home/repo-owner/demo" else "/srv/demo";
          };
        };
    } ];
    errors = failed cfg;
    job = cfg.systemd.services."fleet-git-service@";
    hub = cfg.systemd.services.fleet-hub;
  # Like a NixOS toplevel, refuse failed module assertions before exposing outputs.
  in if errors != [] then throw ("Failed Fleet assertions:\n" + lib.concatStringsSep "\n" errors)
     else if legacy then { policyUnchanged = hub.environment.FLEET_HUB_ROUTE_POLICY == toString routePolicy; }
     else {
       repos = job.environment.FLEET_GIT_SERVICE_REPOS;
       inherit (job.serviceConfig) BindReadOnlyPaths ProtectHome;
       launcher = drvOf hub.serviceConfig.ExecStart;
     };
  fleetRegistries = { inherit fleetHostOptionNames capabilityNames; };
  piConfigCompat = let
    compat = import ./lib/pi-config-compat.nix;
    declaration = builtins.fromJSON caseName;
    root = /. + source;
    piConfig = if declaration == null then root else { outPath = root; }
      // builtins.removeAttrs declaration [ "windowsRuntime" "darwinRuntime" ]
      // lib.optionalAttrs ((declaration.windowsRuntime or false) || (declaration.darwinRuntime or false)) {
        lib = (declaration.lib or {}) // lib.optionalAttrs (declaration.windowsRuntime or false) {
          mkFleetWindowsRuntime = _: throw "compatibility probe must not call the Windows runtime builder";
        } // lib.optionalAttrs (declaration.darwinRuntime or false) {
          mkFleetDarwinRuntime = _: throw "compatibility probe must not call the Darwin runtime builder";
        };
      };
    result = compat { inherit lib piConfig; };
  in builtins.tryEval (builtins.deepSeq result result);
  mkFleetSocket = let
    mkSocket = import ./lib/mkFleetSocket.nix;
    good = { description = "Fixture socket"; listenStream = "/run/x.sock"; socketGroup = "g"; maxConnections = 2; backlog = 4; };
    cases = {
      valid = good;
      lower-bound = good // { backlog = 1; maxConnections = 1; };
      upper-bound = good // { backlog = 32; maxConnections = 32; };
      missing-backlog = builtins.removeAttrs good [ "backlog" ];
      zero-backlog = good // { backlog = 0; };
      oversized-backlog = good // { backlog = 33; };
      zero-connections = good // { maxConnections = 0; };
      oversized-connections = good // { maxConnections = 33; };
      world-writable = good // { socketMode = "0666"; };
      world-readable = good // { socketMode = "0664"; };
      relative-listener = good // { listenStream = "run/x.sock"; };
      override-Backlog = good // { extraSocketConfig.Backlog = 8; };
      override-Accept = good // { extraSocketConfig.Accept = false; };
      override-MaxConnections = good // { extraSocketConfig.MaxConnections = 3; };
      override-SocketMode = good // { extraSocketConfig.SocketMode = "0640"; };
      override-RemoveOnStop = good // { extraSocketConfig.RemoveOnStop = false; };
    };
    socket = mkSocket cases.${caseName};
  in {
    inherit socket;
    limitsAreIntegers = builtins.isInt socket.socketConfig.MaxConnections && builtins.isInt socket.socketConfig.Backlog;
  };
  fleetSocketInvariant = {
    recycler = fleetSocketViolations ws.systemd.sockets;
    git = fleetSocketViolations defaultGitService.systemd.sockets;
    missingBacklog = fleetSocketViolations {
      synthetic.socketConfig = { Accept = true; MaxConnections = 2; RemoveOnStop = true; SocketMode = "0660"; };
    };
  };
  gitBacklog = let
    cfg = gitServiceCase true true true package { backlog = builtins.fromJSON caseName; };
    backlog = cfg.systemd.sockets.fleet-git-service.socketConfig.Backlog;
  in { inherit backlog; isInteger = builtins.isInt backlog; };
  gitService = let
    cfg = defaultGitService;
    unit = cfg.systemd.services."fleet-git-service@";
    hub = cfg.systemd.services.fleet-hub;
    socket = cfg.systemd.sockets.fleet-git-service;
  in {
    errors = failed cfg;
    disabled = failed (gitServiceCase true true false package {});
    noHub = failed (gitServiceCase false false true package {});
    noPackage = failed (gitServiceCase true false true null {});
    groupExists = cfg.users.groups ? fleet-hub-git;
    hubGroups = cfg.users.users.fleet-hub.extraGroups;
    hubEnvironment = hub.environment;
    hubSupplementaryGroups = hub.serviceConfig.SupplementaryGroups;
    inherit (hub) after requires;
    inherit (socket) socketConfig wantedBy;
    listenStreams = socket.listenStreams or [];
    inherit (cfg.systemd.slices.fleet-git-service) sliceConfig;
    service = unit.serviceConfig;
    serviceEnvironment = unit.environment or {};
    launcher = drvOf unit.serviceConfig.ExecStart;
  };
  amdArtifacts = {
    errors = failed ws;
    inherit (ws.fleet.host) artifacts;
    inherit (ws.services.fleetHub) enableArtifacts operatorRepoGrants;
    gitEnabled = ws.services.fleetGitService.enable;
    gitRepos = ws.services.fleetGitService.repos;
    gitProtectHome = ws.systemd.services."fleet-git-service@".serviceConfig.ProtectHome or null;
    inherit (ws.systemd.services.fleet-hub) environment;
  };
  amdOperator = {
    dedicatedOperatorUser = ws.services.fleetHub.dedicatedOperatorUser or false;
    inherit (ws.services.fleetHub) operatorUids allowedClientUids;
    user = operatorUser ws;
  };
  amdFleetWrapper = drvOf (lib.findFirst (p: lib.getName p == "fleet")
    (throw "amd-ws: fleet wrapper missing") rawWs.environment.systemPackages);
  amdSudo = let
    # Evaluate the host's sudo fragments with the pinned NixOS option schema,
    # rather than making local stand-in options that would accept typos.
    security = (import (base.path + "/nixos/lib/eval-config.nix") {
      inherit system;
      modules = [{ security = lib.filterAttrs (name: _: builtins.elem name ["sudo" "sudo-rs"]) (rawWs.security or {}); }];
    }).config.security;
  in {
    sudo = security.sudo.extraConfig;
    # Option evaluation is not proof that sudo-rs's parser accepts the line.
    sudoRs = security.sudo-rs.extraConfig or null;
  };
  providers = {
    vertex = provider "/fixture/vertex" "fixture-project" null {};
    copilot = provider null null "/fixture/oauth" {};
    both = provider "/fixture/vertex" "fixture-project" "/fixture/oauth" {};
    neither = { errors = (provider null null null {}).errors; };
    halfFile = { errors = (provider "/fixture/vertex" null "/fixture/oauth" {}).errors; };
    halfProject = { errors = (provider null "fixture-project" null {}).errors; };
  };
  credentialPath = let
    paths = {
      etc = "/etc/fleet-fixture/key";
      run = "/run/secrets/fleet-fixture/key";
      sibling = "/nix/store-credentials/fleet-fixture/key";
      root = "/nix/store";
      store = "/nix/store/fixture/key";
      context = builtins.appendContext paths.run (builtins.getContext "${package}");
    };
    select = name: fallback: let parts = lib.splitString ":" caseName; in
      if builtins.head parts == name then paths.${builtins.elemAt parts 1} else fallback;
    cfg = provider (select "vertexCredentialsFile" paths.etc) "fixture-project"
      (select "copilotOAuthFile" paths.etc) { fixture = select "sshKeyFiles" paths.etc; };
  in {
    inherit (cfg) credentials workerCredentials;
  };
  keys = {
    inherit payload;
    plain = parse ("ssh-ed25519 " + payload);
    comment = parse pub;
    nullKey = parse null;
    rsa = parse ("ssh-rsa " + payload);
    multiline = parse (pub + "\nsecond");
    options = parse ("restrict " + pub);
    short = parse ("ssh-ed25519 " + builtins.substring 0 (length - 1) payload);
    long = parse ("ssh-ed25519 " + payload + "A");
    badChar = parse ("ssh-ed25519 " + builtins.substring 0 25 payload + "!" + builtins.substring 26 (length - 26) payload);
  };
}.${query}
NIX

evaluate() {
  FLEET_SOURCE=$1 FLEET_CASE=$2 FLEET_QUERY=$3 FLEET_TOGGLES="${4-null}" \
    nix_test eval --offline --impure --json --file "$fixture/eval.nix" --apply 'f: f {
      source = builtins.getEnv "FLEET_SOURCE"; caseName = builtins.getEnv "FLEET_CASE";
      query = builtins.getEnv "FLEET_QUERY";
      toggles = builtins.fromJSON (builtins.getEnv "FLEET_TOGGLES");
    }'
}
# Only the named 2^3 dimensions may be enabled in the base matrix.
matrix_toggles() {
  jq -cn --argjson w "$1" --argjson r "$2" --argjson c "$3" \
    '{worker:($w == 1), tlamini:($r == 1), copilot:($c == 1)}'
}
workspace_toggles() {
  jq -cn --argjson remote "$1" --argjson recycle "$2" --argjson route "${3:-0}" \
    '{tlamini:($remote == 1), autoRecycle:($recycle == 1), workspaceTools:true, autoRoute:($route == 1)}'
}

pi_config_compat_case() {
  local label=$1 source=$2 declaration=$3 expected=$4
  evaluate "$source" "$declaration" piConfigCompat | jq -e --argjson expected "$expected" '
    if .success and (.value | has("windowsTools") | not) then error("missing windowsTools capability")
    elif .success and (.value | has("darwinWorker") | not) then error("missing darwinWorker capability")
    elif .success and (.value | has("darwinTools") | not) then error("missing darwinTools capability")
    else . == (if $expected == null then {success:false,value:false}
               else {success:true,value:$expected} end) end
  ' >/dev/null || fail "pi-config-compat: $label"
}
pi_config_compat() {
  [[ -f $fixture/lib/pi-config-compat.nix ]] || fail 'missing lib/pi-config-compat.nix'
  local dir=$T/pi-compat name path text isolated declaration expected value
  local -a cases=(
    'llmProxy:fleet/llm-proxy/io.ts:'
    'recyclerSocket:fleet/recycler/main.ts:FLEET_RECYCLER_RESTART_SOCKET'
    'toolCatalog:agent/lib/fleet-protocol/tool-catalog.ts:'
    'autoRouteDailyLimit:fleet/hub/route.ts:maxTasksPer24h'
    'gitService:fleet/git-service/main.ts:'
    'perWorkerRecyclerUids:fleet/hub/main.ts:FLEET_RECYCLER_UIDS'
  )
  local -a rollout_names=(
    roleCeilings protocolV3 restoreEpochGuard decisionRecords persistentPins
    recyclerTemplate multiwireProxy fvVerifier orchestrator
  )
  local registry none all
  registry=$(evaluate "$T/no-runtime" good fleetRegistries) || fail 'cannot evaluate Fleet registries'
  # Make the existing absence cases require every rollout key, even if the
  # registry and helper were to drop the same key.
  none=$(jq -ce --args '(.capabilityNames + $ARGS.positional) | map({key:.,value:false}) | from_entries' \
    "${rollout_names[@]}" <<< "$registry")
  all=$none
  mkdir -p -- "$dir"/{empty,legacy,wrong-symbol}
  for isolated in "${cases[@]}"; do
    IFS=: read -r name path text <<< "$isolated"
    all=$(jq -ce --arg name "$name" 'if has($name) then .[$name] = true else error("unknown legacy capability") end' <<< "$all")
    mkdir -p -- "$dir/legacy/${path%/*}" "$dir/$name/${path%/*}"
    printf '%s\n' "$text" > "$dir/legacy/$path"
    cp -- "$dir/legacy/$path" "$dir/$name/$path"
    if [[ -n $text ]]; then
      mkdir -p -- "$dir/wrong-symbol/${path%/*}"
      printf '%s\n' 'export const oldInterface = true;' > "$dir/wrong-symbol/$path"
    fi
  done
  pi_config_compat_case 'empty legacy path' "$dir/empty" null "$none"
  pi_config_compat_case 'complete legacy path' "$dir/legacy" null "$all"
  pi_config_compat_case 'flake input without declarations' "$dir/legacy" '{}' "$all"
  pi_config_compat_case 'empty declaration falls back per capability' "$dir/legacy" '{"fleetCapabilities":{}}' "$all"
  pi_config_compat_case 'files without the required symbols' "$dir/wrong-symbol" null "$none"
  for isolated in "${cases[@]}"; do
    name=${isolated%%:*}
    expected=$(jq -c --arg name "$name" '.[$name] = true' <<< "$none")
    pi_config_compat_case "only $name legacy evidence" "$dir/$name" null "$expected"
    declaration=$(jq -cn --arg name "$name" '{fleetCapabilities:{($name):true}}')
    pi_config_compat_case "$name declared true with no legacy files" "$dir/empty" "$declaration" "$expected"
    expected=$(jq -c --arg name "$name" '.[$name] = false' <<< "$all")
    declaration=$(jq -cn --arg name "$name" '{fleetCapabilities:{($name):false}}')
    pi_config_compat_case "$name declared false despite legacy evidence" "$dir/legacy" "$declaration" "$expected"
    for value in '"yes"' 1; do
      declaration=$(jq -cn --arg name "$name" --argjson value "$value" '{fleetCapabilities:{($name):$value}}')
      pi_config_compat_case "$name rejects non-boolean declaration ($value)" "$dir/legacy" "$declaration" null
    done
  done
  for name in "${rollout_names[@]}"; do
    expected=$(jq -c --arg name "$name" '.[$name] = true' <<< "$none")
    declaration=$(jq -cn --arg name "$name" '{fleetCapabilities:{($name):true}}')
    pi_config_compat_case "$name declared true with no legacy files" "$dir/empty" "$declaration" "$expected"
    declaration=$(jq -cn --arg name "$name" '{fleetCapabilities:{($name):false}}')
    pi_config_compat_case "$name declared false on the legacy tree" "$dir/legacy" "$declaration" "$all"
    for value in '"yes"' 1 null; do
      declaration=$(jq -cn --arg name "$name" --argjson value "$value" '{fleetCapabilities:{($name):$value}}')
      pi_config_compat_case "$name rejects non-boolean declaration ($value)" "$dir/legacy" "$declaration" null
    done
  done
  local windows=$fixture/machines/fixtures/pi-config-windows runtime='{"windowsRuntime":true}' uids tools full
  uids=$(jq -c '.perWorkerRecyclerUids = true' <<< "$none")
  tools=$(jq -c '.windowsTools = true' <<< "$uids")
  full=$(jq -c '.windowsWorker = true' <<< "$tools")
  pi_config_compat_case 'all Windows prerequisites' "$windows/full" "$runtime" "$full"
  pi_config_compat_case 'Windows markers on a plain path' "$windows/full" null "$tools"
  pi_config_compat_case 'no Windows runtime builder' "$windows/full" '{}' "$tools"
  pi_config_compat_case 'no recycler unit map' "$windows/no-units" "$runtime" "$uids"
  pi_config_compat_case 'no recycler UID map' "$windows/no-uids" "$runtime" "$none"
  pi_config_compat_case 'no Windows isolation profile' "$windows/no-profile" "$runtime" "$uids"
  pi_config_compat_case 'Windows explicitly disabled' "$windows/full" \
    '{"windowsRuntime":true,"fleetCapabilities":{"windowsWorker":false}}' "$tools"
  pi_config_compat_case 'no Windows tools hub marker' "$windows/no-hub-marker" null "$none"
  pi_config_compat_case 'no Windows tools shim marker' "$windows/no-shim-marker" null "$none"
  expected=$(jq -c '.windowsTools = false' <<< "$full")
  pi_config_compat_case 'Windows tools explicitly disabled despite both markers' "$windows/full" \
    '{"windowsRuntime":true,"fleetCapabilities":{"windowsTools":false}}' "$expected"
  expected=$(jq -c '.windowsTools = true' <<< "$none")
  pi_config_compat_case 'Windows tools explicitly enabled with no markers' "$dir/empty" \
    '{"fleetCapabilities":{"windowsTools":true}}' "$expected"
  for value in '"yes"' 1 null; do
    declaration=$(jq -cn --argjson value "$value" '{fleetCapabilities:{windowsTools:$value}}')
    pi_config_compat_case "windowsTools rejects non-boolean declaration ($value)" "$windows/full" "$declaration" null
  done
  local darwin=$fixture/machines/fixtures/pi-config-darwin darwin_runtime='{"darwinRuntime":true}'
  pi_config_compat_case 'Windows tools policy table and shim marker' "$darwin/policy-table" '{}' "$(jq -c '.windowsTools = true' <<< "$none")"
  pi_config_compat_case 'Windows tools policy table without the shim marker' "$darwin/policy-table-no-shim-marker" '{}' "$none"
  expected=$(jq -c '.darwinWorker = true' <<< "$none")
  pi_config_compat_case 'all four Darwin prerequisites' "$darwin/full" "$darwin_runtime" "$expected"
  pi_config_compat_case 'Darwin markers without runtime builder' "$darwin/full" '{}' "$none"
  for name in profile unit mount-policy; do
    pi_config_compat_case "Darwin marker absent: $name" "$darwin/no-$name" "$darwin_runtime" "$none"
  done
  pi_config_compat_case 'Darwin explicitly disabled despite all four markers' "$darwin/full" \
    '{"darwinRuntime":true,"fleetCapabilities":{"darwinWorker":false}}' "$none"
  pi_config_compat_case 'Darwin explicitly enabled without markers' "$dir/empty" \
    '{"fleetCapabilities":{"darwinWorker":true}}' "$expected"
  for value in '"yes"' 1 null; do
    declaration=$(jq -cn --argjson value "$value" '{darwinRuntime:true,fleetCapabilities:{darwinWorker:$value}}')
    pi_config_compat_case "darwinWorker rejects non-boolean declaration ($value)" "$darwin/full" "$declaration" null
  done
  # No route.ts or legacy hub.ts: each result must come from profile-policy.ts.
  local policy=$dir/profile-policy both_runtime='{"windowsRuntime":true,"darwinRuntime":true}'
  mkdir -p -- "$policy"/{fleet/{hub,recycler,worker-shim},agent/lib/fleet-protocol}
  cp -- "$windows/full/fleet/hub/main.ts" "$policy/fleet/hub/"
  cp -- "$darwin/policy-table/fleet/worker-shim/shim.ts" "$policy/fleet/worker-shim/"
  cp -- "$darwin/full/fleet/recycler/systemd.ts" "$policy/fleet/recycler/"
  cp -- "$darwin/full/agent/lib/fleet-protocol/validate.ts" "$policy/agent/lib/fleet-protocol/"
  pi_config_compat_case 'no profile policy or legacy markers' "$policy" "$both_runtime" "$uids"
  printf '%s\n' 'export const profilePolicy = {' \
    '  "windows-shareless-vm": { allowWorkspaceTools: true },' \
    '  "darwin-shareless-vm": { allowWorkspaceTools: false },' \
    '};' > "$policy/fleet/hub/profile-policy.ts"
  expected=$(jq -c '.darwinWorker = true' <<< "$full")
  pi_config_compat_case 'profile-policy.ts fallback for Windows tools and both workers' "$policy" "$both_runtime" "$expected"
  # A tools marker in the Windows policy must not authorize the Darwin profile.
  local shim=$policy/fleet/worker-shim/shim.ts darwin_tools
  printf "%s\n" "const darwinTools = options.darwinVm === 'tools-allowed';" >> "$shim"
  local allowed
  for allowed in false true; do
    cat > "$policy/fleet/hub/profile-policy.ts" <<TS
export const profilePolicy = {
  'windows-shareless-vm': Object.freeze({ allowWorkspaceTools: true }),
  'darwin-shareless-vm': Object.freeze({
    platform: 'darwin',
    allowWorkspaceTools: $allowed,
  }),
};
TS
    if [[ $allowed == false ]]; then
      pi_config_compat_case 'Darwin shim with the Darwin profile disabled and Windows tools enabled' "$policy" "$both_runtime" "$expected"
    fi
  done
  darwin_tools=$(jq -c '.darwinTools = true' <<< "$expected")
  pi_config_compat_case 'Darwin tools policy and shim fallback' "$policy" "$both_runtime" "$darwin_tools"
  pi_config_compat_case 'Darwin tools declared false despite both markers' "$policy" \
    '{"windowsRuntime":true,"darwinRuntime":true,"fleetCapabilities":{"darwinTools":false}}' "$expected"
  cp -- "$darwin/policy-table/fleet/worker-shim/shim.ts" "$shim"
  pi_config_compat_case 'Darwin policy without the Darwin shim marker' "$policy" "$both_runtime" "$expected"
  pi_config_compat_case 'Darwin tools declared true without source markers' "$dir/empty" \
    '{"fleetCapabilities":{"darwinTools":true}}' "$(jq -c '.darwinTools = true' <<< "$none")"
  for value in '"yes"' 1 null; do
    declaration=$(jq -cn --argjson value "$value" '{fleetCapabilities:{darwinTools:$value}}')
    pi_config_compat_case "darwinTools rejects non-boolean declaration ($value)" "$dir/empty" "$declaration" null
  done
  pass 'pi-config-compat: exact capabilities, per-key precedence and fallback, non-boolean rejection'
}
pi_config_compat_consumers() {
  local file invalid=0
  for file in flake.nix machines/amd-ws.nix machines/tlamini-fleet-worker.nix; do
    # Source policy guard, not a Nix parser: inspect calls across line breaks
    # and resolve the simple local input/path aliases used by legacy probes.
    if ! awk '
      /(^|[^[:xdigit:]])(8a6ee9e|4a86d9e)[[:xdigit:]]*([^[:xdigit:]]|$)/ { sha = 1 }
      !/^[[:space:]]*#/ { src = src " " $0 }
      END {
        ws = "[[:space:]]*"
        boundary = "([^[:alnum:]_.-]|$)"
        pi = "inputs" ws "[.]" ws "pi-config" boundary
        exists = "builtins" ws "[.]" ws "pathExists" ws
        readFile = "builtins" ws "[.]" ws "readFile" ws
        operand = "[(\"{$[:space:]]*"
        infix = "lib" ws "[.]" ws "hasInfix" ws "\"[^\"]*\"" operand "(" readFile ")?"
        if (src !~ /(^|[^[:alnum:]_.-])import[[:space:](]+"?[.][.]?\/lib\/pi-config-compat[.]nix([^[:alnum:]_.-]|$)/) {
          print FILENAME ": missing pi-config-compat import" > "/dev/stderr"
          bad = 1
        }
        probe = src ~ ("(" exists "|" infix ")" operand pi)
        rest = src
        binding = "[[:alpha:]_][[:alnum:]_-]*" ws "=" operand pi
        while (match(rest, binding)) {
          name = substr(rest, RSTART, RLENGTH)
          rest = substr(rest, RSTART + RLENGTH)
          sub(/[^[:alnum:]_-].*$/, "", name)
          if (src ~ ("(" exists "|" infix ")" operand name boundary)) probe = 1
        }
        if (probe) {
          print FILENAME ": ad-hoc pi-config source probe" > "/dev/stderr"
          bad = 1
        }
        if (sha) {
          print FILENAME ": obsolete hardcoded pi-config commit" > "/dev/stderr"
          bad = 1
        }
        exit bad
      }
    ' "$file"; then
      invalid=1
    fi
  done
  (( invalid == 0 )) || return 1
  pass 'all pi-config consumers import the capability helper without ad-hoc probes or obsolete SHAs'
}

default_off() {
  local query status=0 invalid=0
  local out=$T/default-off.json err=$T/default-off.err
  evaluate "$T/no-runtime" good defaultOffNegativeControl > "$out" 2> "$err" || status=$?
  if [[ $status != 1 || -s $out ]] ||
    ! grep -Eq '^[[:space:]]*error: Fleet default-off invariant violated: fleet\.tlamini\.enable$' "$err"; then
    fail "default-off negative control did not reject a true option default (exit $status)"
  fi
  pass 'default-off invariant rejects a synthetic option with a true default'
  for query in serviceDefaultsOff hostDefaultsOff workerDefaultOff; do
    if ! evaluate "$T/no-runtime" good "$query" | jq -e '. == true' >/dev/null; then
      printf 'FAIL: default-off invariant: %s\n' "$query" >&2
      invalid=1
    fi
  done
  (( invalid == 0 )) || return 1
  pass 'standalone Fleet service, host, and worker options all default to false'
}
host_toggle_registry() {
  local registry expected
  registry=$(evaluate "$T/no-runtime" good fleetRegistries) || fail 'cannot evaluate Fleet registries'
  expected=$(jq -ce '.fleetHostOptionNames | sort' <<< "$registry")
  evaluate "$T/no-runtime" good hostToggleRegistry | jq -e --argjson expected "$expected" '
    . == $expected
  ' >/dev/null || fail 'fleet.host registry must match the override matrix one-for-one'
  pass 'fleet.host registry matches every workstation override key one-for-one'
}
checked_in_toggles() {
  local registry keys worker vm
  registry=$(evaluate "$T/no-runtime" good fleetRegistries) || fail 'cannot evaluate Fleet registries'
  keys=$(jq -ce '.fleetHostOptionNames' <<< "$registry") || fail 'missing Fleet host option names'
  evaluate "$T/no-runtime" good workstationToggles | jq -e --argjson expected "$keys" '
    type == "object" and (($expected - keys) == []) and
    all(.[]; type == "boolean") and any(.[]; . == true) and
    (.linuxWorker2 == true and .autoRecycle == true and .persistentPins == true and .restoreEpochGuard == true) and
    (.decisionRecords == true) and
    (.rustVerifierVm == true and .fvVerifier == true and .orchestrator == true) and
    ((.autoRoute | not) or (.autoRecycle and .workspaceTools)) and
    ((.windowsWorkspaceTools | not) or .windowsWorker) and
    ((.darwinWorkspaceTools | not) or .darwinWorker)
  ' >/dev/null || fail 'checked-in amd-ws Fleet opt-ins have invalid keys, values, or prerequisites'
  evaluate "$T/no-runtime" good workstationFvVerifier | jq -e '
    .enable == true and
    (.hubEnvironment | .FLEET_FV_VERIFIER_SOCKET == "/run/fleet-fv-verifier/helper.sock" and
      .FLEET_FV_VERIFIER_SOURCE_ID == "fleet-fv-verifier" and
      .FLEET_FV_VERIFIER_TIMEOUT_MS == "720000")
  ' >/dev/null || fail 'checked-in amd-ws FV verifier helper or hub environment is incorrect'
  worker=$(evaluate "$T/no-runtime" good workerToggle) || fail 'cannot evaluate checked-in tlamini worker opt-in'
  vm=$(evaluate "$T/no-runtime" checked-in-workspace darwinVmToggle) || fail 'cannot evaluate checked-in tlamini Darwin VM opt-in'
  jq -se 'length == 2 and all(.[]; type == "boolean") and any(.[]; . == true)' \
    <<< "$worker"$'\n'"$vm" >/dev/null || fail 'checked-in tlamini must opt in to at least one Fleet worker mode'
  pass 'checked-in amd-ws and tlamini choose host-specific opt-ins'
}

artifacts() {
  local cfg=$T/raw/artifacts.json name drv
  evaluate "${current_pi:-$T/no-runtime}" good artifacts '{"worker":true,"tlamini":true,"copilot":true}' > "$cfg" || fail 'Fleet script evaluation'
  drv=$(jq -er '.shimDrv | select(test("^/nix/store/[a-z0-9]+-[A-Za-z0-9._+-]+\\.drv$"))' "$cfg")
  nix_test derivation show --offline "$drv" | jq -erj '
    (.derivations // .) | to_entries | if length != 1 then error("expected one shim derivation") else .[0].value end
    | .structuredAttrs.text // .env.text // (.env.__json | fromjson | .text) | select(type == "string" and length > 0)
  ' > "$T/raw/shim" || fail 'cannot extract generated forced command'
  for name in reset proxy; do jq -erj --arg name "$name" '.[$name]' "$cfg" > "$T/raw/$name"; done
  for name in pre post; do
    { printf '#!/usr/bin/env bash\n'; jq -erj --arg name "$name" '.[$name]' "$cfg"; } > "$T/raw/$name"
  done
}

# Closed-world relocation: the table has exact counts by path family (including
# comments and PATH entries), longest prefixes first. Any new path or syntax
# needs review before the harness can execute the artifact. Never run raw text.
scan_relocated() {
  awk -v root="$2" '
    NR == 1 && /^#!(\/usr\/bin\/env bash|\/nix\/store\/[a-z0-9]+-[A-Za-z0-9._+-]+\/bin\/bash)$/ { next }
    {
      s = $0
      if (s ~ /(^|\/)\.\.([\/"\047[:space:]]|$)/) bad = 1
      while (i = index(s, root "/")) {
        a = substr(s, 1, i - 1); b = substr(s, i + length(root) + 1)
        sub(/^[A-Za-z0-9_.\/-]*/, "", b); s = a "@" b
      }
      gsub(/\/dev\/null([^A-Za-z0-9_.\/-]|$)/, "@", s)
      # These are suffixes of validated fixture paths or the launchd domain,
      # not filesystem roots. Do not ignore arbitrary variable-prefixed paths.
      gsub(/\$home\/(\.ipc|\.tmp)/, "@", s)
      gsub(/\$point\//, "@", s)
      gsub(/user\/\$uid/, "@", s)
      if (s ~ /\//) bad = 1
      if (bad) { printf "unrelocated or unsafe path at line %d\n", NR > "/dev/stderr"; exit 1 }
    }
  ' "$1"
}
relocate() {
  local name=$1 root=$2 run=$3 counts
  case $name in
    # store tools (not shebang), Data prefix, Users, var/db, var/empty,
    # usr/bin, usr/sbin, bin, sbin, literal mount root
    reset) counts='2 1 18 2 0 17 3 5 1 1' ;;
    shim)  counts='2 0 5 1 2 9 1 2 1 0' ;;
    pre)   counts='0 0 3 0 0 4 0 0 0 0' ;;
    post)  counts='0 0 9 2 0 5 4 1 0 0' ;;
    *) fail 'no relocation profile' ;;
  esac
  awk -v root="$root" -v counts="$counts" -v name="$name" '
    BEGIN { split(counts, expected) }
    NR == 1 && /^#!/ { print; next }
    {
      # A sentinel avoids re-replacing the /bin component of /usr/bin or
      # of an interpolated Nix store package. Process every match on a line.
      if (index($0, "@FLEET@")) exit 2
      n[1] += gsub(/\/nix\/store\/[a-z0-9]+-empty-directory\/bin\/pi-worker-shim/, "@FLEET@/runtime/pi-worker-shim")
      n[1] += gsub(/\/nix\/store\/[a-z0-9]+-bash-[A-Za-z0-9._+-]+\/bin:/, "@FLEET@/pi~bin:")
      n[1] += gsub(/\/nix\/store\/[a-z0-9]+-(coreutils|flock)-[A-Za-z0-9._+-]+\/bin:/, "@FLEET@/path:")
      n[2] += gsub(/\/System\/Volumes\/Data/, "@FLEET@/System/Volumes/Data")
      n[3] += gsub(/\/Users/, "@FLEET@/Users")
      n[4] += gsub(/\/var\/db/, "@FLEET@/var/db")
      n[5] += gsub(/\/var\/empty/, "@FLEET@/var/empty")
      n[6] += gsub(/\/usr\/bin/, "@FLEET@~usr~bin")
      n[7] += gsub(/\/usr\/sbin/, "@FLEET@~usr~sbin")
      n[8] += gsub(/\/bin/, "@FLEET@/bin")
      n[9] += gsub(/\/sbin/, "@FLEET@/sbin")
      n[10] += gsub(/ on \/ \(/, " on @FLEET@/ (")
      gsub(/~usr~sbin/, "/usr/sbin"); gsub(/~usr~bin/, "/usr/bin")
      gsub(/~bin/, "/bin")
      gsub(/@FLEET@/, root)
      print
    }
    END {
      for (i = 1; i <= 10; i++) if (n[i]+0 != expected[i]) {
        printf "%s: relocation count %d got %d expected %d\n", name, i, n[i], expected[i] > "/dev/stderr"
        err = 1
      }
      if (err) exit 1
    }
  ' "$T/raw/$name" > "$root/$name.$run.ready" || fail "relocation count changed: $name"
  scan_relocated "$root/$name.$run.ready" "$root" || fail "refusing to execute $name"
}

guard_test() {
  local path
  for path in /etc/passwd /usr/bin/kill /dev/null/extra / /tmp/other; do
    printf '#!/usr/bin/env bash\nprintf "%%s" "%s"\n' "$path" > "$T/unrelocated"
    if scan_relocated "$T/unrelocated" "$T/example" 2>"$T/guard.err"; then
      fail 'relocation guard accepted an unrelocated path'
    fi
    grep -Fxq 'unrelocated or unsafe path at line 2' "$T/guard.err" || fail 'guard failed for wrong reason'
  done
  pass 'relocation guard rejects unrelocated paths before execution'
}

# One recording dispatcher for the macOS interfaces. Only the harness calls
# real Linux rm/chmod/install, on fixed canonical fixture paths. No live
# process, Directory Services, launchd, mount, ownership or sudo operations.
make_dispatcher() {
  local command
  {
    printf '#!%s\n' "$BASH"
    printf 'export PATH=%q\n' "$PATH"
    cat <<'STUB'
set -euo pipefail
(( EUID != 0 )) || exit 99
home=$R/Users/fleet-worker
marker=$R/var/db/fleet-worker-resetting
name=${0##*/}
log=$R/log.$RUN
domain=$R/domain.$RUN
dying=$domain.dying
bad() { printf 'unexpected stub usage: %s\n' "$name" >> "$R/invalid"; exit 99; }
match() { [[ $* == "$want" ]] || bad; }
mark() {
  local marker_state=absent
  [[ ! -f $marker || -L $marker ]] || marker_state=present
  printf '%s %s\n' "$marker_state" "$*" >> "$log"
}
plain() { [[ -O $1 && ! -L $1 && $(realpath -e -- "$1") == "$1" ]]; }
# A dying domain still answers print and still has a process until a time
# tick. Both launchctl verbs can create the domain when it is absent.
create_domain() { printf 'launchctl[%s] %s\n' "$1" "$2" > "$domain"; }
finish_teardown() {
  if [[ -f $dying ]]; then rm -f -- "$domain" "$dying"; fi
}
print_launchd_replay() {
  local replay=$R/launchd-replay line bootout_pid old_pid rc
  [[ -s $domain.bootout-pid && -s $replay.old-pid && -s $replay.status && -f $replay.lines ]] || bad
  bootout_pid=$(<"$domain.bootout-pid")
  old_pid=$(<"$replay.old-pid")
  rc=$(<"$replay.status")
  mark print replay
  if [[ $rc == 0 ]]; then
    # A successful print observes a domain; it needs a later bootout.
    : > "$domain"
    rm -f -- "$dying"
  else
    finish_teardown
  fi
  while IFS= read -r line; do
    line=${line//<PROBE_PID>/$$}
    line=${line//<BOOTOUT_PID>/$bootout_pid}
    line=${line//<OLD_PID>/$old_pid}
    printf '%s\n' "$line" >> "$replay.rendered"
    printf '%s\n' "$line"
  done < "$replay.lines"
  return "$rc"
}
bootout() {
  local phase=first seed pid outcome
  if [[ $CASE == launch-fixture-* ]]; then
    printf '%s\n' "$$" > "$domain.bootout-pid"
    if [[ -f $domain ]]; then : > "$dying"; fi
    return 0
  fi
  if grep -Fxq 'present worker-own' "$log"; then phase=second; fi
  seed=$domain.seed.$phase
  if [[ ! -f $seed ]]; then
    : > "$seed"
    # PPID belongs to the reset shell, not a launchctl started by either call.
    # Seed late arrivals only once the next bootout is issued, after quiescence.
    case $CASE:$phase in
      good:*|launch-fast:*|launch-delayed:first) create_domain "$PPID" existing ;;
      launch-late:second) create_domain "$PPID" late ;;
      launch-other-pid:first) create_domain "$PPID" unrelated ;;
      launch-pid-prefix:first)
        pid=$$
        [[ ${#pid} -gt 1 ]] || bad
        create_domain "${pid%?}" prefix ;;
      launch-pid-extension:first) create_domain "${BASHPID}0" extension ;;
      launch-stale-pid:second)
        [[ -s $domain.first-pid ]] || bad
        create_domain "$(<"$domain.first-pid")" stale ;;
      launch-bootout-error:first) return 5 ;;
    esac
  fi
  if [[ ! -f $domain ]]; then
    create_domain "$$" bootout-created
    if [[ $CASE:$phase == launch-stale-pid:first && ! -f $domain.first-pid ]]; then
      printf '%s\n' "$$" > "$domain.first-pid"
    fi
  fi
  read -r _ outcome < "$domain"
  case $outcome in unrelated|prefix|extension|stale) return 0 ;; esac
  : > "$dying"
}
worker_uid=503; [[ $CASE != wrong-uid ]] || worker_uid=504
case $name in
  id)
    case $* in
      '-u fleet-worker') echo "$worker_uid" ;;
      '-u terrencelam') if [[ $CASE == admin-uid ]]; then echo 503; else echo 501; fi ;;
      '-u')
        if [[ $ROLE == reset ]]; then
          if [[ $CASE == non-root ]]; then echo 1000; else echo 0; fi
        else echo "$worker_uid"; fi ;;
      '-un') if [[ $CASE == wrong-user ]]; then echo outsider; else echo fleet-worker; fi ;;
      '-Gn fleet-worker')
        case $CASE in admin-listed) echo 'staff admin';; empty-groups) :;; group-error) exit 2;; *) echo staff;; esac ;;
      *) bad ;;
    esac ;;
  dscl)
    case $* in
      ". -list $R/Users UniqueID")
        printf 'agent 502\nterrencelam 501\n'
        [[ $CASE == no-account || $CASE == other-owner ]] || printf 'fleet-worker %s\n' "$worker_uid"
        if [[ $CASE == shared-uid || $CASE == other-owner ]]; then echo 'outsider 503'; fi ;;
      ". -read $home NFSHomeDirectory")
        if [[ $CASE == wrong-home ]]; then printf 'NFSHomeDirectory: %s/elsewhere\n' "$R"
        else printf 'NFSHomeDirectory: %s\n' "$home"; fi ;;
      ". -passwd $home fixture-only") mark passwd ;;
      *) bad ;;
    esac ;;
  dseditgroup) case $* in
    '-o checkmember -m fleet-worker admin') [[ $CASE == admin ]] ;;
    '-o read com.apple.access_ssh') [[ -f $R/access-group ]] ;;
    '-o checkmember -m fleet-worker com.apple.access_ssh') [[ -f $R/access-member ]] ;;
    '-o edit -a fleet-worker -t user com.apple.access_ssh')
      [[ -f $R/access-group ]] || bad
      mark ssh-grant; : > "$R/access-member" ;;
    *) bad ;;
  esac ;;
  openssl) want='rand -base64 33'; match "$@"; echo fixture-only ;;
  stat)
    [[ $# == 3 && $1 == -f ]] || bad
    case $2:$3 in
      "%u:$R/Users"|"%u:$R/var/db/fleet-worker-reset.lock"|"%u:$marker") echo 0 ;;
      "%u:$home") if [[ -f $R/root-owned ]]; then echo 0; else echo "$worker_uid"; fi ;;
      "%u %Lp:$home"|"%u %Lp:$home/.ipc"|"%u %Lp:$home/.tmp")
        printf '%s %s\n' "$worker_uid" "$(stat -c '%a' -- "$3")" ;;
      *) bad ;;
    esac ;;
  ls)
    want="-lde $home"; match "$@"
    echo 'drwx------ fleet-worker staff home'
    if [[ $CASE == acl ]]; then echo ' 0: fixture ACL entry'; fi ;;
  crontab)
    case $* in
      '-r -u fleet-worker')
        mark cron-remove
        if [[ $CASE == pause ]]; then
          : > "$R/paused"
          released=0
          for ((i=0; i<200 && ! released; i++)); do
            if [[ -f $R/release ]]; then released=1; else sleep .025; fi
          done
          (( released )) || bad
        fi ;;
      '-l -u fleet-worker')
        case $CASE in
          crontab-present) echo fixture-crontab ;;
          crontab-error) echo 'crontab: permission denied' >&2; exit 1 ;;
          cron-late)
            if grep -Fq ' no-processes' "$log" && [[ $(grep -c ' cron-remove$' "$log") -lt 3 ]]; then
              mark cron-reappeared; echo fixture-crontab; exit 0
            fi ;;
        esac
        mark cron-absent; echo 'crontab: no crontab for fleet-worker' >&2; exit 1 ;;
      *) bad ;;
    esac ;;
  launchctl)
    case $* in
      'bootout user/503') mark bootout; bootout ;;
      'print user/503')
        if [[ $CASE == launch-fixture-* ]]; then print_launchd_replay; exit $?; fi
        euid=0 rc=0
        case $CASE in
          launch-112)
            finish_teardown
            mark print absent
            echo 'com.apple.fixture-launchctl-private: no domain' >&2
            exit 112 ;;
          launch-fast) finish_teardown ;;
          launch-nonroot) euid=503 ;;
          launch-error) rc=5 ;;
        esac
        [[ -f $domain ]] || create_domain "$$" created
        read -r creator outcome < "$domain"
        if [[ $CASE == launch-other-creator ]]; then creator="fixture[$$]"; fi
        mark print "$outcome"
        printf 'user/503 = {\n'
        case $CASE in
          launch-no-creator|launch-creator-after-services) : ;;
          launch-duplicate-creator) printf '\tcreator = %s\n\tcreator = %s\n' "$creator" "$creator" ;;
          *) printf '\tcreator = %s\n' "$creator" ;;
        esac
        case $CASE in
          launch-no-euid) : ;;
          launch-duplicate-euid) printf '\tcreator euid = %s\n\tcreator euid = %s\n' "$euid" "$euid" ;;
          *) printf '\tcreator euid = %s\n' "$euid" ;;
        esac
        printf '\tservices = {\n'
        if [[ $CASE == launch-creator-after-services ]]; then printf '\t\tcreator = %s\n' "$creator"; fi
        printf '\t\t0 com.apple.fixture-launchctl-private\n\t}\n}\n'
        echo 'com.apple.fixture-launchctl-private: print diagnostic' >&2
        exit "$rc" ;;
      *) bad ;;
    esac ;;
  pkill) want='-9 -u 503'; match "$@"; mark pkill ;;
  kill) mark kill; bad ;;
  pgrep)
    want='-u 503'; match "$@"
    finish_teardown
    if [[ -f $domain ]]; then mark domain-process; exit 0; fi
    case $CASE in
      process-present) mark process-present; exit 0 ;;
      process-error) mark process-error; exit 2 ;;
      process-late|process-delayed)
        if [[ $(grep -Ec ' print (bootout-created|created)$' "$log") -ge 2 ]]; then
          # The transient process is still visible on the first 19 polls.
          if [[ $CASE == process-late || $(grep -c ' process-reappeared$' "$log") -lt 19 ]]; then
            mark process-reappeared; exit 0
          fi
        fi ;;
    esac
    mark no-processes; exit 1 ;;
  mount)
    [[ $# == 0 ]] || bad
    printf 'fixture-root on %s/ (apfs, local)\n' "$R"
    case $CASE in
      mount-exact) printf 'fixture-home on %s (apfs, local)\n' "$home" ;;
      mount-users) printf 'fixture-child on %s/child (apfs, local)\n' "$home" ;;
      mount-data) printf 'fixture-child on %s/System/Volumes/Data%s/child (apfs, local)\n' "$R" "$home" ;;
    esac ;;
  chown)
    plain "$home" || bad
    case $* in
      "-h root:wheel $home") mark root-own; : > "$R/root-owned" ;;
      "-h 503:20 $home") mark worker-own; rm -- "$R/root-owned" ;;
      *) bad ;;
    esac ;;
  chmod)
    plain "$home" || bad
    case $* in "-h 0700 $home"|"0700 $home") mark chmod-home; chmod 0700 -- "$home";; *) bad;; esac ;;
  rm)
    case $* in
      "-rfx -- $home") plain "$home" || bad; mark delete-home; rm -rf --one-file-system -- "$home" ;;
      "-f -- $marker") [[ ! -L $marker ]] || bad; mark clear-marker; rm -f -- "$marker" ;;
      *) bad ;;
    esac ;;
  install|sudo)
    plain "$R/Users" || bad
    case $name:$* in
      "install:-d -m 0700 -o root -g wheel $home")
        [[ ! -e $home && ! -L $home ]] || bad
        mark create-home; install -d -m 0700 -- "$home"; : > "$R/root-owned" ;;
      "install:-d -m 0700 -o 503 -g 20 $home/.ipc $home/.tmp")
        plain "$home" && [[ ! -L $home/.ipc && ! -L $home/.tmp ]] || bad
        mark create-private; install -d -m 0700 -- "$home/.ipc" "$home/.tmp" ;;
      "sudo:-n -u fleet-worker -- $R/usr/bin/install -d -m 0700 $home/".ipc|\
      "sudo:-n -u fleet-worker -- $R/usr/bin/install -d -m 0700 $home/".tmp)
        plain "$home" && [[ ! -L ${!#} ]] || bad
        mark prepare-private; install -d -m 0700 -- "${!#}" ;;
      *) bad ;;
    esac ;;
  sleep)
    case $* in
      0.5)
        if [[ $CASE == launch-delayed && ! -f $domain.delay-elapsed ]]; then
          : > "$domain.delay-elapsed"
        else
          finish_teardown
        fi ;;
      1) finish_teardown ;;
      *) bad ;;
    esac ;;
  *) bad ;;
esac
STUB
  } > "$T/dispatch"
  chmod 0700 -- "$T/dispatch"
  for command in env awk realpath; do ln -s -- "$(type -P "$command")" "$T/host-$command"; done
  cat > "$T/shim.body" <<'STUB'
set -eu
# Linux exposes the exact inherited env, not Bash's synthesized shell env.
# Write observations beside the relocated cwd even when the env was cleared.
printf '%s\n' "$PWD" > ../../shim.cwd
printf '%s\0' "$@" > ../../shim.argv
while IFS= read -r -d '' entry; do printf '%s\n' "$entry"; done < "/proc/$$/environ" > ../../shim.env
STUB
}

sandbox() {
  R=$(mktemp -d -- "$T/mac.XXXXXX")
  H=$R/Users/fleet-worker M=$R/var/db/fleet-worker-resetting L=$R/var/db/fleet-worker-reset.lock
  mkdir -p -- "$H"/{.ipc,.tmp} "$R"/{bin,sbin,usr/bin,usr/sbin,path,runtime,pi/bin,var/db,var/empty}
  printf 'old data\n' > "$H/old"
  printf 'ipc sentinel\n' > "$H/.ipc/old"
  printf 'tmp sentinel\n' > "$H/.tmp/old"
  local cmd
  for cmd in usr/bin/{id,dscl,stat,pgrep,pkill,kill,crontab,install,sudo,openssl} \
    usr/sbin/{dseditgroup,chown} bin/{ls,launchctl,chmod,rm,kill} sbin/mount path/sleep; do
    ln -s -- "$T/dispatch" "$R/$cmd"
  done
  for cmd in env awk; do ln -s -- "$T/host-$cmd" "$R/usr/bin/$cmd"; done
  ln -s -- "$T/host-realpath" "$R/path/realpath"
  if [[ -n $flock_bin ]]; then ln -s -- "$flock_bin" "$R/path/flock"; fi
  { printf '#!%s\n' "$BASH"; cat -- "$T/shim.body"; } > "$R/runtime/pi-worker-shim"
  chmod 0700 -- "$R/runtime/pi-worker-shim"
}
invoke() {
  local script=$1 scenario=$2 run=$3 status=0
  shift 3
  require_non_root
  relocate "$script" "$R" "$run"
  # The recording shim's cwd must be selected by the wrapper, not the test.
  (
    cd -- "$R"
    "$R/usr/bin/env" -i LC_ALL=C PATH="$R/path" R="$R" ROLE="$script" CASE="$scenario" RUN="$run" \
      SSH_ORIGINAL_COMMAND='inert test input' FLEET_TEST_INJECTED='inert test input' \
      "$BASH" -euo pipefail "$R/$script.$run.ready" "$@"
  ) > "$R/out.$run" 2> "$R/err.$run" || status=$?
  [[ ! -e $R/invalid ]] || fail "stub contract violated by $script/$scenario"
  if [[ $script == reset ]] && grep -Fq 'com.apple.fixture-launchctl-private' "$R/out.$run" "$R/err.$run"; then
    fail "reset/$scenario leaked launchctl print output"
  fi
  return "$status"
}
# Every expected refusal must take its own error path, not an overlapping guard.
refusal() {
  local script=$1 scenario=$2 status=$3 run=${4:-main} reason
  case $script/$scenario in
    reset/non-root) reason='must run as root' ;;
    reset/arguments) reason='usage: fleet-worker-reset' ;;
    reset/lock-symlink) reason='missing or is not a regular file' ;;
    reset/wrong-uid) reason='unexpected uid' ;;
    reset/admin-uid) reason='shares its uid with the admin account' ;;
    reset/shared-uid) reason='and no other account' ;;
    reset/wrong-home) reason="home directory of 'fleet-worker' is not" ;;
    reset/home-symlink|shim/home-symlink) reason='/fleet-worker is not a plain directory' ;;
    reset/process-*) reason='are still running, or pgrep failed' ;;
    reset/crontab-*|reset/cron-late) reason="crontab of 'fleet-worker' could not be removed or verified" ;;
    reset/launch-*) reason='cannot prove that the old user domain' ;;
    reset/mount-*) reason='mounted at or below' ;;
    reset/concurrent) reason='another fleet-worker-reset is probably running' ;;
    shim/arguments) reason='no arguments are accepted' ;;
    shim/marker*) reason='a reset is running or has failed' ;;
    shim/wrong-user) reason='must run as fleet-worker' ;;
    shim/wrong-uid) reason='unexpected uid' ;;
    shim/shared-uid) reason='must belong to exactly one account' ;;
    shim/home-mode) reason='/fleet-worker must be owned by this user with mode 0700' ;;
    shim/acl) reason='has an access control list' ;;
    shim/ipc-missing|shim/ipc-symlink) reason='/.ipc is not a plain directory' ;;
    shim/tmp-missing|shim/tmp-symlink) reason='/.tmp is not a plain directory' ;;
    shim/ipc-mode) reason='/.ipc must be owned by this user with mode 0700' ;;
    shim/tmp-mode) reason='/.tmp must be owned by this user with mode 0700' ;;
    pre/other-owner) reason='another account already has uid' ;;
    pre/wrong-uid) reason='does not have uid' ;;
    pre/home-symlink|post/home-symlink) reason='must not be a symlink' ;;
    */admin|*/admin-listed) reason='must not be in the admin group' ;;
    */empty-groups|*/group-error) reason='cannot determine the groups' ;;
    *) fail "missing refusal expectation for $script/$scenario" ;;
  esac
  if [[ $script/$scenario == reset/arguments ]]; then
    [[ $status == 2 ]] || fail "$script/$scenario did not refuse (status $status)"
  else
    [[ $status == 1 ]] || fail "$script/$scenario did not refuse (status $status)"
  fi
  grep -Fq -- "$reason" "$R/err.$run" || fail "$script/$scenario stderr omitted: $reason"
}
expect() {
  local wanted=$1 script=$2 scenario=$3 status=0
  shift 3
  invoke "$script" "$scenario" main "$@" || status=$?
  if [[ $wanted == refuse ]]; then
    refusal "$script" "$scenario" "$status"
  else
    [[ $status == 0 ]] || fail "$script/$scenario did not succeed (status $status)"
  fi
}
snapshot() {
  ( cd -- "$R"; find "$@" -printf '%p %y %m %i %l\n' | sort
    find "$@" -type f -print0 | sort -z | xargs -0r sha256sum -- )
}
arrange() {
  case $1 in
    arguments) argv=(unexpected) ;;
    lock-symlink) ln -s -- "$R/missing" "$L" ;;
    home-symlink) mv -- "$H" "$R/original"; ln -s -- "$R/original" "$H" ;;
    marker) : > "$M" ;;
    marker-dangling) ln -s -- "$R/missing" "$M" ;;
    home-mode) chmod 0755 -- "$H" ;;
    ipc-missing|tmp-missing) mv -- "$H/.${1%-*}" "$R/saved" ;;
    ipc-symlink|tmp-symlink)
      mv -- "$H/.${1%-*}" "$R/saved"; ln -s -- "$R/saved" "$H/.${1%-*}" ;;
    ipc-mode|tmp-mode) chmod 0755 -- "$H/.${1%-*}" ;;
  esac
}
reset_refusals() {
  local scenario before
  local -a argv=()
  for scenario in non-root arguments lock-symlink wrong-uid shared-uid admin-uid admin admin-listed \
    empty-groups group-error wrong-home home-symlink; do
    sandbox
    argv=()
    [[ $scenario == lock-symlink ]] || : > "$L"
    arrange "$scenario"
    before=$(snapshot Users var/db)
    expect refuse reset "$scenario" "${argv[@]}"
    [[ $(snapshot Users var/db) == "$before" && ! -s $R/log.main ]] || fail "reset/$scenario changed state"
  done
  pass 'reset: identity, group and home refusals leave home, lock and marker untouched'
}
assert_old_home_kept() {
  local scenario=$1 before=$2
  [[ -f $M && ! -L $M && $(snapshot Users) == "$before" ]] || fail "reset/$scenario lost marker or changed home"
  ! grep -Eq 'delete-home|clear-marker' "$R/log.main" || fail "reset/$scenario attempted deletion"
}
reset_failures() {
  local scenario before
  for scenario in process-present process-error crontab-present crontab-error mount-exact mount-users mount-data; do
    sandbox
    before=$(snapshot Users)
    expect refuse reset "$scenario"
    assert_old_home_kept "$scenario" "$before"
    case $scenario in
      process-present)
        [[ $(grep -c ' process-present$' "$R/log.main") == 20 ]] || fail 'reset did not stop after 20 positive process polls' ;;
      process-error)
        [[ $(grep -Ec ' (process-error|no-processes|domain-process)$' "$R/log.main") == 1 ]] || fail 'reset polled again after a pgrep error' ;;
    esac
  done
  pass 'reset: process timeout, immediate pgrep error and five other refusals retain marker and old home'
}
assert_launch_refusal_attempts() {
  local scenario=$1 phase=$2
  awk -v phase="$phase" '
    $2 == "worker-own" { second = 1 }
    ($2 == "bootout" || $2 == "print") && (phase == "second" ? second : !second) {
      if ($2 != (n % 2 == 0 ? "bootout" : "print")) exit 1
      if ($2 == "print" && $3 == "stale") stale++
      n++
    }
    END { if (n != 40 || (phase == "second" ? stale != 20 : second)) exit 1 }
  ' "$R/log.main" || fail "reset/$scenario did not refuse after 20 bootout/print attempts in the $phase removal"
}
assert_recreated_home() {
  [[ $(find "$H" -printf '%P:%y:%m\n' | sort) == $'.ipc:d:700\n.tmp:d:700\n:d:700' ]] \
    || fail 'reset did not recreate exactly three empty 0700 directories'
}
expect_probe_reject() {
  local label=$1 status=0
  shift
  timeout --kill-after=2 10 "$launchd_probe" "$@" > "$T/launchd-probe.log" 2>&1 || status=$?
  case $status in
    0) fail "launchd capture probe accepted $label" ;;
    124|125|126|127|137) fail "launchd capture probe did not complete for $label (exit $status)" ;;
  esac
}
launchd_capture_contract() {
  local dir=$T/capture-probe input uid
  [[ -f $launchd_probe ]] || fail "missing capture probe: $launchd_probe"
  [[ -x $launchd_probe ]] || fail "capture probe is not executable: $launchd_probe"
  "$BASH" -n "$launchd_probe" || fail 'capture probe failed bash -n'
  [[ -f $launchd_transcripts ]] || fail "missing launchd fixture: $launchd_transcripts"
  timeout --kill-after=2 10 "$launchd_probe" --validate "$launchd_transcripts" > "$T/launchd-probe.log" 2>&1 \
    || fail 'capture probe rejected the checked-in launchd fixture'

  mkdir -- "$dir"
  printf '%s\n' '{"schemaVersion":' > "$dir/malformed.json"
  jq 'del(.schemaVersion)' "$launchd_transcripts" > "$dir/no-version.json"
  jq '.provenance = 42' "$launchd_transcripts" > "$dir/invalid-provenance.json"
  jq '(.cases.absent_recreated_by_print.headerLines) |= (
    (map(test("^[[:space:]]*services = [{][[:space:]]*$")) | index(true)) as $boundary
    | ["\t\t0      0      com.apple.fleet-fixture-private"] as $raw
    | if $boundary == null then . + ["\tservices = {"] + $raw
      else .[:$boundary + 1] + $raw + .[$boundary + 1:] end
  )' "$launchd_transcripts" > "$dir/raw-service.json" 2>"$T/launchd-probe.log" \
    || fail 'cannot prepare raw-service validation input'
  for input in malformed no-version invalid-provenance raw-service; do
    expect_probe_reject "$input fixture" --validate "$dir/$input.json"
  done
  for uid in 0 500 abc -1; do
    expect_probe_reject "UID $uid" --uid "$uid" --out "$dir/invalid-uid.json"
  done
  if [[ $test_os != Darwin ]]; then
    expect_probe_reject 'live capture off-Darwin' --uid 599 --out "$T/probe.json"
    [[ ! -e $T/probe.json && ! -L $T/probe.json ]] || fail 'off-Darwin capture created --out'
  fi
  pass 'launchd capture probe: valid fixture accepted, invalid inputs and off-Darwin capture refused where applicable'
}
reset_launchd_fixture_replay() {
  local scenario before line status
  [[ -f $launchd_transcripts ]] || fail "missing launchd fixture: $launchd_transcripts"
  jq -se '
    def transcript:
      (.exitCode | type == "number" and floor == . and . >= 0 and . <= 255)
      and (.headerLines | type == "array" and all(.[];
        type == "string" and (explode | all(. != 0 and . != 10 and . != 13))));
    ["absent_recreated_by_print", "absent_recreated_by_bootout", "absent_exit_112",
     "dying_old_domain", "nonroot_creator", "spoofed_creator_after_services"] as $required
    | length == 1 and (.[0] | .schemaVersion == 1
        and (.provenance | type == "string" and length > 0)
        and (.cases | type == "object" and
          (. as $cases | all($required[]; . as $name | $cases[$name] | transcript))))
  ' "$launchd_transcripts" >/dev/null 2>&1 || fail 'launchd fixture schema or required cases'
  jq -e '.cases | [.absent_recreated_by_print.exitCode, .absent_recreated_by_bootout.exitCode,
    .absent_exit_112.exitCode] == [0, 0, 112]' "$launchd_transcripts" >/dev/null \
    || fail 'launchd fixture must distinguish both exit-0 absent domains from exit 112 (940f43a regression)'
  jq -e '
    def has_creator($pid): any(.headerLines[];
      gsub("^[[:space:]]+|[[:space:]]+$"; "") == ("creator = launchctl[" + $pid + "]"));
    .cases | (.absent_recreated_by_print | has_creator("<PROBE_PID>"))
      and (.absent_recreated_by_bootout | has_creator("<BOOTOUT_PID>"))
  ' "$launchd_transcripts" >/dev/null 2>&1 \
    || fail 'launchd fixture must distinguish print-created from bootout-created domains'

  for scenario in absent_recreated_by_print absent_recreated_by_bootout absent_exit_112 \
    nonroot_creator spoofed_creator_after_services; do
    sandbox
    jq -r --arg case "$scenario" '.cases[$case].headerLines[]' "$launchd_transcripts" > "$R/launchd-replay.lines"
    jq -r --arg case "$scenario" '.cases[$case].exitCode' "$launchd_transcripts" > "$R/launchd-replay.status"
    # The test shell stays alive throughout invoke, so OLD_PID cannot equal a probe or bootout PID.
    printf '%s\n' "$BASHPID" > "$R/launchd-replay.old-pid"
    : > "$R/launchd-replay.rendered"
    before=$(snapshot Users)
    status=0
    invoke reset "launch-fixture-$scenario" main || status=$?
    grep -Fxq 'present print replay' "$R/log.main" || fail "reset/$scenario did not consume the fixture transcript"
    case $scenario in
      absent_*)
        [[ $status == 0 ]] || fail "reset/$scenario did not succeed (status $status)"
        [[ ! -e $M && ! -L $M && -f $L && ! -L $L && ! -e $R/domain.main ]] \
          || fail "reset/$scenario did not clear marker and domain and retain lock"
        assert_recreated_home
        # Replaying in only the first removal cannot verify the domain after ownership handover.
        awk '$2 == "worker-own" { home = 1 } home && $2 == "print" && $3 == "replay" { seen = 1 }
             END { exit !seen }' "$R/log.main" || fail "reset/$scenario did not replay after home handover" ;;
      *)
        if [[ $status == 0 ]] || ! grep -Fq 'cannot prove that the old user domain' "$R/err.main"; then
          fail "reset/$scenario did not refuse at launchd proof (status $status)"
        fi
        assert_old_home_kept "$scenario" "$before" ;;
    esac
    while IFS= read -r line; do
      # Trim indentation so reformatting a leaked line does not hide it. A
      # brace or blank line alone isn't evidence of a transcript disclosure.
      line=${line#"${line%%[![:space:]]*}"}
      if [[ $line == *[[:alnum:]]* ]] && grep -Fq -- "$line" "$R/out.main" "$R/err.main"; then
        fail "reset/$scenario leaked launchctl transcript output"
      fi
    done < "$R/launchd-replay.rendered"
  done
  pass 'reset: launchd fixture replay accepts exit-0/112 absent domains and rejects spoofed or nonroot creators without leaking'
}
reset_launch_proof_failures() {
  local scenario before
  for scenario in launch-other-pid launch-pid-prefix launch-pid-extension launch-no-creator launch-other-creator \
    launch-nonroot launch-duplicate-creator launch-creator-after-services launch-no-euid launch-duplicate-euid launch-error; do
    sandbox
    before=$(snapshot Users)
    expect refuse reset "$scenario"
    assert_old_home_kept "$scenario" "$before"
    assert_launch_refusal_attempts "$scenario" first
  done
  sandbox
  expect refuse reset launch-stale-pid
  assert_launch_refusal_attempts launch-stale-pid second
  # By the second proof the original home has already been replaced. Refusing
  # now must preserve the recreated home and keep the reset gate in place.
  [[ -f $M && ! -L $M ]] || fail 'reset/launch-stale-pid lost marker'
  ! grep -q ' clear-marker$' "$R/log.main" || fail 'reset/launch-stale-pid attempted to clear the marker'
  assert_recreated_home
  pass 'reset: eleven first-removal refusals and a second-removal stale PID refuse after 20 attempts without leaking print output'
}
assert_reset_result() {
  local run=$1 actions
  [[ ! -e $M && ! -L $M && -f $L && ! -L $L ]] || fail 'reset did not clear marker and retain lock'
  assert_recreated_home
  # Both removals must prove absence, boot out once more, and leave the domain
  # gone: never print after that last bootout. Recheck after home and quiescence.
  awk '
    $2 == "worker-own" { home = NR }
    home && !recheck && ($2 == "bootout" || $2 == "cron-remove") { recheck = NR }
    $2 == "cron-remove" { cr = NR }
    $2 == "cron-absent" { cv = NR }
    $2 == "bootout" {
      if (proof && lr > proof) exit 1
      lr = NR; last_launch = $2
    }
    $2 == "print" {
      if (last_launch != "bootout" || proof) exit 1
      last_launch = $2
      if ($3 == "created" || $3 == "bootout-created" || $3 == "absent") proof = NR
    }
    $2 == "pkill" && !killed {
      if (!(cr && cv > cr && proof && lr > proof && last_launch == "bootout")) exit 1
      killed = 1; proof = 0
    }
    $2 == "no-processes" && killed {
      if (home && !recheck) quiet = NR
      final = NR
    }
    END {
      if (!(home && quiet > home && recheck > quiet && cr >= recheck && cv > cr &&
            proof > quiet && lr > proof && last_launch == "bootout" && final > cv && final > lr)) exit 1
    }
  ' "$R/log.$run" || fail 'reset scheduler removal/proof, final bootout or process-check ordering'
  # These are observed effects, not private helper calls. All modifications
  # must see the marker, and ownership handover follows child creation.
  if grep -q '^absent ' "$R/log.$run"; then fail 'reset modified the fixture with no marker'; fi
  actions=$(grep -E ' (root-own|delete-home|create-home|create-private|worker-own|clear-marker)$' "$R/log.$run")
  [[ $actions == $'present root-own\npresent delete-home\npresent create-home\npresent create-private\npresent worker-own\npresent clear-marker' \
    && $(tail -n1 -- "$R/log.$run") == 'present clear-marker' ]] || fail 'reset ownership, deletion, or final marker ordering'
}
reset_success() {
  local scenario lock_id outcome
  for scenario in good launch-fast launch-no-domain launch-112 launch-delayed launch-bootout-error process-delayed; do
    sandbox
    expect ok reset "$scenario"
    assert_reset_result main
    case $scenario in
      good)
        [[ $(awk '$2 == "print" { print $3 }' "$R/log.main") == $'existing\nbootout-created\nexisting\nbootout-created' ]] \
          || fail 'reset/good did not retry past the unrelated creator and prove the bootout creator in both removals' ;;
      launch-fast|launch-no-domain)
        outcome=created
        if [[ $scenario == launch-no-domain ]]; then outcome=bootout-created; fi
        [[ $(awk '$2 == "print" { print $3 }' "$R/log.main") == "$outcome"$'\n'"$outcome" ]] \
          || fail "reset/$scenario did not prove the expected creator on the first attempt of both removals" ;;
      launch-delayed)
        [[ $(grep -c '^present print existing$' "$R/log.main") == 2 ]] || fail 'delayed launchd fixture did not require the extra retry' ;;
      launch-bootout-error)
        grep -Fxq 'note: launchctl bootout exited 5; later checks decide' "$R/err.main" \
          || fail 'reset did not report bootout status 5 as a note' ;;
      process-delayed)
        [[ $(grep -c ' process-reappeared$' "$R/log.main") == 19 ]] || fail 'reset did not keep polling until the process exited' ;;
    esac
  done
  sandbox
  expect refuse reset process-error
  [[ -f $M ]] || fail 'rerun setup did not leave the marker'
  lock_id=$(stat -c '%d:%i' -- "$L")
  invoke reset good retry || fail 'reset did not recover from a failed run'
  assert_reset_result retry
  [[ $(stat -c '%d:%i' -- "$L") == "$lock_id" ]] || fail 'successful rerun replaced the lock inode'
  pass 'reset: async and fast teardown, initially absent domain, status 112, bootout note, delayed polls and recovery; marker removed last'
}
reset_rechecks() {
  local scenario event status
  for scenario in cron-late launch-late process-late; do
    sandbox
    status=0
    invoke reset "$scenario" main || status=$?
    case $scenario in
      cron-late) event=cron-reappeared ;;
      launch-late) event='print late' ;;
      process-late) event=process-reappeared ;;
    esac
    grep -Fxq "present $event" "$R/log.main" || fail "reset/$scenario never detected the late state"
    if [[ $scenario == launch-late || ( $status == 0 && $scenario != process-late ) ]]; then
      [[ $status == 0 ]] || fail "reset/$scenario did not succeed after retry (status $status)"
      assert_reset_result main
    else
      refusal reset "$scenario" "$status"
      if [[ ! -f $M || -L $M ]] || grep -q ' clear-marker$' "$R/log.main"; then
        fail "reset/$scenario cleared the marker after failed verification"
      fi
      if [[ $scenario == process-late ]]; then
        [[ $(grep -c ' process-reappeared$' "$R/log.main") == 20 ]] || fail 'reset did not stop after 20 late process polls'
      fi
    fi
  done
  pass 'reset: detects late crontab, retries a reappearing launchd domain, and refuses after 20 late process polls'
}
concurrency() {
  local child i second=0 first=0 before after
  sandbox
  invoke reset pause first &
  child=$!
  for ((i=0; i<200; i++)); do
    [[ ! -f $R/paused ]] || break
    sleep .025
  done
  [[ -f $R/paused && -f $M ]] || { : > "$R/release"; wait "$child" || :; fail 'first reset did not reach the gate'; }
  before=$(snapshot Users var/db)
  invoke reset good second || second=$?
  after=$(snapshot Users var/db)
  : > "$R/release"
  wait "$child" || first=$?
  refusal reset concurrent "$second" second
  [[ $before == "$after" && ! -s $R/log.second ]] \
    || fail 'concurrent reset did not reject without disturbing first reset marker/home'
  [[ $first == 0 ]] || fail 'first concurrent reset did not finish'
  assert_reset_result first
  pass 'reset: two processes contend on the real flock; only first modifies state'
}
wrapper() {
  local scenario
  local -a argv=()
  for scenario in arguments marker marker-dangling wrong-user wrong-uid shared-uid admin-listed empty-groups group-error \
    home-symlink home-mode acl ipc-missing ipc-symlink ipc-mode tmp-missing tmp-symlink tmp-mode; do
    sandbox
    argv=()
    arrange "$scenario"
    expect refuse shim "$scenario" "${argv[@]}"
    [[ ! -s $R/out.main && ! -e $R/shim.argv ]] || fail "wrapper/$scenario spoke on stdout or entered shim"
  done
  sandbox
  expect ok shim good
  [[ ! -s $R/out.main && $(<"$R/shim.cwd") == "$R/var/empty" ]] || fail 'wrapper success: protocol stdout or cwd'
  printf '%s\0' --stdio --ipc-base-dir "$H/.ipc" | cmp -s -- - "$R/shim.argv" || fail 'wrapper passed wrong argv'
  printf '%s\n' "HOME=$H" USER=fleet-worker LOGNAME=fleet-worker LC_ALL=C "TMPDIR=$H/.tmp" \
    PI_TELEMETRY=0 PI_SKIP_VERSION_CHECK=1 "PATH=$R/pi/bin:$R/usr/bin:$R/bin:$R/usr/sbin:$R/sbin" \
    | sort | cmp -s -- - <(sort -- "$R/shim.env") || fail 'wrapper passed an incorrect or unsanitized environment'
  pass 'wrapper: 18 silent refusals and exact exec argv, environment and cwd'
}
activation() {
  local scenario before
  for scenario in other-owner wrong-uid admin-listed empty-groups group-error home-symlink; do
    sandbox; arrange "$scenario"
    expect refuse pre "$scenario"
  done
  sandbox; expect ok pre no-account
  sandbox; expect ok pre good
  for scenario in admin admin-listed empty-groups group-error home-symlink; do
    sandbox; arrange "$scenario"; : > "$R/access-group"
    expect refuse post "$scenario"
    if [[ -e $R/access-member ]] || { [[ -e $R/log.main ]] && grep -Eq ' (ssh-grant|passwd)$' "$R/log.main"; }; then
      fail "post/$scenario granted access_ssh or changed the password"
    fi
  done
  sandbox; arrange marker
  chmod 0755 -- "$H/.ipc" "$H/.tmp"
  before=$(snapshot Users/fleet-worker/.ipc Users/fleet-worker/.tmp)
  expect ok post good
  [[ $(snapshot Users/fleet-worker/.ipc Users/fleet-worker/.tmp) == "$before" && -f $M ]] \
    || fail 'postActivation touched private dirs or marker during reset'
  sandbox
  chmod 0755 -- "$H/.ipc" "$H/.tmp"
  expect ok post good
  [[ $(stat -c '%a' -- "$H/.ipc" "$H/.tmp") == $'700\n700' ]] || fail 'postActivation did not normally prepare dirs'
  [[ ! -e $R/access-member ]] || fail 'postActivation granted membership in an absent group'
  sandbox; : > "$R/access-group"
  expect ok post good
  [[ -f $R/access-member && $(grep -c ' ssh-grant$' "$R/log.main") == 1 ]] \
    || fail 'postActivation did not grant access_ssh exactly once'
  invoke post good member || fail 'postActivation failed for a current access_ssh member'
  ! grep -q ' ssh-grant$' "$R/log.member" || fail 'postActivation re-added a current access_ssh member'
  pass 'activation: account preflight, fail-closed postflight, idempotent SSH grant, and private-dir reset gate'
}

nix_keys() {
  evaluate "$T/no-runtime" good keys | jq -e '
    .plain == .payload and .comment == .payload and
    ([.nullKey,.rsa,.multiline,.options,.short,.long,.badChar] == [null,null,null,null,null,null,null])
  ' >/dev/null || fail 'Ed25519 parser accept/reject matrix'
  pass 'Ed25519 parser accepts plain/commented keys and rejects seven malformed inputs'
}
provider_config() {
  evaluate "$T/no-runtime" good providers | jq -e '
    def vertex: {GOOGLE_APPLICATION_CREDENTIALS:"%d/vertex-sa",
                 ANTHROPIC_VERTEX_PROJECT_ID:"fixture-project", CLOUD_ML_REGION:"global"};
    def copilot: {FLEET_COPILOT_OAUTH_FILE:"%d/copilot-oauth"};
    def env: .env | del(.FLEET_LLM_PROXY_POLICY,.FLEET_LLM_PROXY_SOCKET);
    def good($env; $creds): .errors == [] and env == $env and .credentials == $creds;
    def half: .errors == ["services.fleetHub: vertexCredentialsFile and vertexProject must both be set when Vertex is enabled."];
    (.vertex | good(vertex; ["vertex-sa:/fixture/vertex"])) and
    (.copilot | good(copilot; ["copilot-oauth:/fixture/oauth"])) and
    (.both | good(vertex + copilot; ["vertex-sa:/fixture/vertex","copilot-oauth:/fixture/oauth"])) and
    (.neither.errors == ["services.fleetHub: at least one provider must be configured (vertexCredentialsFile + vertexProject, and/or copilotOAuthFile)."]) and
    (.halfFile | half) and (.halfProject | half)
  ' >/dev/null || fail 'fleet-hub upstream option/credential/environment matrix'
  pass 'hub: Vertex-only, Copilot-only, dual, neither and both half-configurations'
}
credential_paths() {
  local option kind prefix stderr=$T/credential.err
  for option in vertexCredentialsFile copilotOAuthFile sshKeyFiles; do
    for kind in etc run sibling store root context; do
      case $kind in
        etc|run|sibling)
          case $kind in etc) prefix=/etc;; run) prefix=/run/secrets;; sibling) prefix=/nix/store-credentials;; esac
          evaluate "$T/no-runtime" "$option:$kind" credentialPath | \
            jq -e --arg option "$option" --arg path "$prefix/fleet-fixture/key" '
              def pick($name): if $name == $option then $path else "/etc/fleet-fixture/key" end;
              .credentials == ["vertex-sa:" + pick("vertexCredentialsFile"), "copilot-oauth:" + pick("copilotOAuthFile")] and
              .workerCredentials == ["fixture:" + pick("sshKeyFiles")]
            ' >/dev/null || fail "$option rejected or rewrote the $kind credential path" ;;
        store|root|context)
          if evaluate "$T/no-runtime" "$option:$kind" credentialPath >/dev/null 2>"$stderr"; then
            fail "$option accepted the $kind credential path"
          fi
          grep -F 'not of type' "$stderr" | grep -Fq "services.fleetHub.$option" \
            || fail "$option/$kind did not produce the expected Nix option type error" ;;
      esac
    done
  done
  pass 'hub: all three credential options accept external paths, reject the store root, descendants and context'
}
script_from_drv() {
  local drv=$1
  [[ $drv =~ ^/nix/store/[a-z0-9]+-[A-Za-z0-9._+-]+\.drv$ ]] || fail 'invalid script derivation path'
  nix_test derivation show --offline "$drv" | jq -erj '
    (.derivations // .) | to_entries | if length != 1 then error("expected one script derivation") else .[0].value end
    | .structuredAttrs.text // .env.text // (.env.__json | fromjson | .text) | select(type == "string" and length > 0)
  '
}
dedicated_disabled() {
  local mode=$1
  evaluate "$T/no-runtime" "$mode:standalone:64:16" dedicatedOperator | jq -e '
    .dedicatedOperatorUser == false and .user == null and .launcher == null and .errors == [] and
    (.environment.FLEET_OPERATOR_UIDS == ([range(1001;1017) | tostring] | join(",")))
  ' >/dev/null || fail "$mode: expected no dedicated user or launcher and legacy UID caps"
  pass "dedicated operator user: $mode preserves standalone behavior at the old limits"
}
launcher_env() {
  local dir=$1 cfg=$2 uid=$3
  local -a service_env
  # Pass exactly the relevant systemd env entries, preserving unset vs empty.
  mapfile -t service_env < <(jq -r '.environment | to_entries[] |
    select(.key == "FLEET_HUB_ALLOWED_UIDS" or .key == "FLEET_OPERATOR_UIDS") | "\(.key)=\(.value)"' "$cfg")
  timeout 10 env -i PATH="$dir/bin:$PATH" LOOKUP_UID="$uid" LOOKUP_LOG="$dir/lookup" \
    "${service_env[@]}" "$BASH" "$dir/launcher"
}
dedicated_launcher() {
  local mode=$1 count=$2 dir=$T/launcher-$1-$2 cfg drv script id hub uid want extra seen status
  cfg=$dir/config.json
  mkdir -p -- "$dir/bin"
  evaluate "$T/no-runtime" "on:$mode:2:$count" dedicatedOperator > "$cfg" \
    || fail "$mode: dedicated operator module evaluation"
  jq -e '
    .dedicatedOperatorUser == true and .errors == [] and
    (.user | .isSystemUser == true and .group == "fleet-hub" and .home == "/var/empty" and (.shell | endswith("/nologin")))
  ' "$cfg" >/dev/null || fail "$mode: fleet-operator account settings"
  drv=$(jq -er .launcher "$cfg") || fail "$mode: service does not use a launcher"
  script=$(script_from_drv "$drv") || fail "$mode: cannot read service launcher"
  id=$(jq -er '.coreutils + "/bin/id"' "$cfg")
  hub=$(jq -er .direct "$cfg")
  # Only redirect dependency paths in the approved Nix-generated script.
  # The real launcher's UID resolution, validation and exports run unchanged.
  script=${script//"$id"/"$dir/bin/id"}
  printf '%s\n' "${script//"$hub"/"$dir/bin/fleet-hub"}" > "$dir/launcher"
  cat > "$dir/bin/id" <<'SH'
#!/usr/bin/env bash
[[ $# == 3 && $1 == -u && $2 == -- ]] || exit 99
printf '%s\n' "$3" >> "$LOOKUP_LOG"
case $3 in
  fleet-operator) printf '%s\n' "$LOOKUP_UID" ;;
  fleet-recycler) printf '%s\n' 4243 ;;
  *) exit 99 ;;
esac
SH
  cat > "$dir/bin/fleet-hub" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FLEET_HUB_ALLOWED_UIDS-unset}" "${FLEET_OPERATOR_UIDS-unset}" "${FLEET_RECYCLER_UID-unset}"
SH
  chmod +x -- "$dir/bin/"{id,fleet-hub}
  extra='unset'
  [[ $mode != recycler ]] || extra=4243
  for uid in 4242 1001; do
    want=$'1000,1001'
    [[ $uid == 1001 ]] || want+=,$uid
    want+=$'\n'
    if [[ $count == 1 && $uid != 1001 ]]; then want+=1001,; fi
    want+="$uid"$'\n'"$extra"
    : > "$dir/lookup"
    seen=$(launcher_env "$dir" "$cfg" "$uid") || fail "$mode: launcher rejected a valid UID"
    if [[ $seen != "$want" ]] || ! grep -Fxq 'fleet-operator' "$dir/lookup"; then
      fail "$mode: launcher did not resolve and append the UID exactly once to both lists"
    fi
  done
  for uid in '' not-a-uid 0; do
    : > "$dir/lookup"
    status=0
    launcher_env "$dir" "$cfg" "$uid" > "$dir/stdout" 2> "$dir/stderr" || status=$?
    if (( status == 0 || status >= 124 )) || [[ -s $dir/stdout ]] || ! grep -Fxq 'fleet-operator' "$dir/lookup"; then
      fail "$mode: launcher did not fail closed on invalid UID (${uid:-empty})"
    fi
  done
  pass "dedicated operator user: $mode, $count configured operators; launch env, deduplication and invalid UIDs"
}
dedicated_bounds() {
  local counts
  for counts in 63:15 64:15 63:16; do
    evaluate "$T/no-runtime" "on:standalone:$counts" dedicatedOperator | jq -e --arg counts "$counts" '
      .dedicatedOperatorUser == true and ((.errors == []) == ($counts == "63:15"))
    ' >/dev/null || fail "dedicated UID capacity at allowed:operator counts $counts"
  done
  pass 'dedicated operator user: allows 63/15, rejects 64 allowed or 16 operator UIDs independently'
}
amd_operator() {
  evaluate "$T/no-runtime" good amdOperator '{}' | jq -e '
    .dedicatedOperatorUser == true and .operatorUids == [] and .allowedClientUids == [1000] and .user != null
  ' >/dev/null || fail 'amd-ws did not opt in or split client and operator UIDs'
  pass 'dedicated operator user: amd-ws UID configuration'
}
amd_operator_wrapper() {
  local drv
  drv=$(evaluate "$T/no-runtime" good amdFleetWrapper '{}' | jq -er .) || fail 'amd-ws wrapper evaluation'
  script_from_drv "$drv" > "$T/amd-fleet-wrapper" || fail 'cannot read amd-ws fleet wrapper'
  grep -Exq "[[:space:]]*export[[:space:]]+FLEET_OPERATOR_USER=(fleet-operator|'fleet-operator'|\"fleet-operator\")[[:space:]]*" \
    "$T/amd-fleet-wrapper" || fail 'amd-ws fleet wrapper does not export the operator user'
  pass 'dedicated operator user: amd-ws fleet wrapper export'
}
amd_operator_sudo() {
  evaluate "$T/no-runtime" good amdSudo '{}' | jq -e '
    def active: gsub("\\\\\\n"; "") | split("\n") | map(sub("#.*$"; ""));
    def timeout: any(active[]; test("^\\s*Defaults>fleet-operator\\s+timestamp_timeout=0\\s*$"));
    def no_nopasswd: all(active[]; (contains("fleet-operator") and test("NOPASSWD\\s*:")) | not);
    (.sudoRs | . == null or (type == "string" and no_nopasswd)) and
    (.sudo | timeout and no_nopasswd)
  ' >/dev/null || fail 'amd-ws sudo needs an uncached password and no fleet-operator NOPASSWD rule'
  pass 'dedicated operator user: amd-ws NixOS sudo option evaluation'
}
config_state() {
  local w=$1 r=$2 c=$3 state=$1$2$3 cfg=$T/config-$1$2$3.json src toggles old=false
  src=${current_pi:-${old_pi:-$T/no-runtime}}
  [[ -n $current_pi ]] || old=true
  toggles=$(matrix_toggles "$w" "$r" "$c")
  evaluate "$src" good config "$toggles" > "$cfg" || fail "cannot evaluate state $state"
  jq -e --argjson w "$w" --argjson r "$r" --argjson c "$c" --argjson old "$old" '
    def enabled($n; $v): if $n == 1 then [$v] else [] end;
    (.hostKeys | length >= 17) and
    .toggleValues == {host: ((.hostKeys | map({key: ., value: false}) | from_entries)
      + {copilot:($c == 1), tlamini:($r == 1)}), worker:($w == 1)} and
    (.errors | length) == (if $old then $r + $c else 0 end) and
    (.macErrors | length) == (if $old then $w else 0 end) and
    .recycleEnabled == false and .recyclerPresent == false and .restartHelperPresent == false and
    .hubExec != .directHubExec and
    (.hubEnv | keys) == ["FLEET_HUB_ALLOWED_UIDS","FLEET_HUB_DB","FLEET_HUB_LLM_PROXY_SOCKET",
      "FLEET_HUB_RECEIPTS_DIR","FLEET_HUB_SOCKET","FLEET_HUB_WORKERS"] and
    .hubEnv.FLEET_HUB_ALLOWED_UIDS == "1000" and
    .users == ["fleet-hub","fleet-llm-proxy","fleet-operator","terrencelam"] and .groups == ["fleet-hub","fleet-hub-llm","fleet-llm-proxy"] and
    .polkit == {enable:false,extraConfig:""} and .sockets == [] and
    .enabled == ($w == 1) and .knownUsers == enabled($w; "fleet-worker") and
    .packages == enabled($w; "fleet-worker-reset") and
    (.dropins | length) == ($w * 2) and
    .secrets == (["fleet-nixos-worker-key"] + enabled($r; "fleet-tlamini-worker-key") + enabled($c; "fleet-copilot-oauth") | sort) and
    .workerCredentials == (["fleet_linux_ssh:/run/secrets/fleet-nixos-worker-key"] + enabled($r; "fleet_tlamini_ssh:/run/secrets/fleet-tlamini-worker-key")) and
    .credentials == (["vertex-sa:/etc/fleet-secrets/vertex-sa.json"] + enabled($c; "copilot-oauth:/run/secrets/fleet-copilot-oauth")) and
    .env == ({FLEET_LLM_PROXY_SOCKET:"/run/fleet-llm-proxy/proxy.sock", FLEET_LLM_PROXY_POLICY:.env.FLEET_LLM_PROXY_POLICY,
      GOOGLE_APPLICATION_CREDENTIALS:"%d/vertex-sa", ANTHROPIC_VERTEX_PROJECT_ID:"fixture-project", CLOUD_ML_REGION:"global"}
      + if $c == 1 then {FLEET_COPILOT_OAUTH_FILE:"%d/copilot-oauth"} else {} end) and
    (.workers | fromjson | map(.workerId)) == (["fleet-linux"] + enabled($r; "tlamini")) and
    (.policy | fromjson | .allowedModels | map(.provider + "/" + .modelId) | sort) ==
      (["anthropic-vertex/claude-opus-5-5","anthropic-vertex/claude-sonnet-5-5"]
        + enabled($c; "github-copilot/claude-opus-5.6") + enabled($c; "github-copilot/claude-sonnet-5.6")) and
    (.policy | fromjson | .allowedModels | map(select(.provider == "github-copilot") | [.modelId, .upstreamModelId]) | sort) ==
      (enabled($c; ["claude-opus-5.6","claude-opus-5.6"]) + enabled($c; ["claude-sonnet-5.6","claude-sonnet-5.6"])) and
    (.workers | fromjson | map(select(.workerId == "tlamini") | .ssh | del(.knownHostsFile))) ==
      enabled($r; {hostAlias:"tlamini-mock.example", user:"fleet-worker",
        identityFile:"/run/credentials/fleet-hub.service/fleet_tlamini_ssh", connectTimeoutSec:3,
        remoteCommand:["pi-worker-shim","--stdio"]})
  ' "$cfg" >/dev/null || fail "toggle outputs for state $state"
  pass "Fleet toggles (worker/hub/Copilot): $state"
}
assertions() {
  local case_name mac hub src=${current_pi:-${old_pi:-$T/no-runtime}}
  local key='tlamini.fleetWorkerAuthorizedKey must be a valid single-line ssh-ed25519 public key.'
  local host='tlamini.sshHostPublicKey must be a valid single-line ssh-ed25519 public key.'
  for case_name in missing-worker invalid-worker missing-host invalid-host reuse reuse-admin collision bad-alias non-string-alias; do
    mac="" hub=""
    case $case_name in
      missing-worker|invalid-worker) mac=$key ;;
      missing-host|invalid-host) hub=$host ;;
      reuse|reuse-admin) mac='tlamini: the fleet-worker key must differ from the agent and admin keys.' ;;
      bad-alias|non-string-alias) hub="tlamini.host must match [A-Za-z0-9][A-Za-z0-9._-]{0,127}, the hub's host alias grammar." ;;
      collision) mac='tlamini.fleetWorkerUid must be an integer >= 501 that differs from agentUid.' ;;
    esac
    evaluate "$src" "$case_name" config '{"worker":true,"tlamini":true,"copilot":true}' | jq -e --arg mac "$mac" --arg hub "$hub" '
      def list($s): if $s == "" then [] else [$s] end;
      def no_version: map(select(contains("needs a pi-config input") | not));
      (.macErrors | no_version) == list($mac) and (.errors | no_version) == list($hub)
    ' >/dev/null || fail "expected exact assertion message for $case_name"
  done
  pass 'host assertions: missing/invalid keys, agent/admin key reuse, colliding UID, malformed/non-string alias'
}
old_assertions() {
  local state=$1 w=${1:0:1} r=${1:1:1} c=${1:2:1}
  local toggles
  toggles=$(matrix_toggles "$w" "$r" "$c")
  evaluate "$old_pi" good config "$toggles" | jq -e --arg w "$w" --arg r "$r" --arg c "$c" '
    def gated($n; $msg): if $n == "1" then [$msg + " needs a pi-config input with llmProxy support."] else [] end;
    .macErrors == gated($w; "tlamini: enableFleetWorker") and
    (.errors | sort) == (gated($r; "amd-ws: enableFleetTlamini") + gated($c; "amd-ws: enableFleetCopilot") | sort)
  ' >/dev/null || fail "old pi-config assertion(s) missing or incorrect for state $state"
  pass "old pi-config gates (worker/hub/Copilot): $state"
}
recycle_toggle() {
  # Historical interface: a recycler exists but cannot request this socket.
  local pre_socket=$T/pre-socket socket_capable=$T/socket-capable source gate='amd-ws: enableFleetAutoRecycle needs a pi-config input whose recycler uses the restart socket (FLEET_RECYCLER_RESTART_SOCKET in fleet/recycler/main.ts).'
  mkdir -p -- "$pre_socket/fleet/recycler" "$socket_capable/fleet/recycler"
  printf '%s\n' 'export const oldInterface = true;' > "$pre_socket/fleet/recycler/main.ts"
  for source in "$pre_socket" "$T/no-runtime"; do
    evaluate "$source" good config '{"autoRecycle":true}' | jq -e --arg gate "$gate" '
      .recycleEnabled == true and .recyclerPresent == true and .errors == [$gate]
    ' >/dev/null || fail 'missing or incompatible pi-config recycle assertion missing or incorrect'
  done
  # Isolate the missing-VM assertion from the independent version gate.
  printf '%s\n' 'export const socketEnv = "FLEET_RECYCLER_RESTART_SOCKET";' > "$socket_capable/fleet/recycler/main.ts"
  evaluate "$socket_capable" missing-vm config '{"autoRecycle":true}' | jq -e '
    .errors == ["amd-ws: enableFleetAutoRecycle needs the sandboxvmFleet VM in microvm.vms."]
  ' >/dev/null || fail 'missing VM recycle assertion missing or incorrect'
  pass 'amd-ws recycler: absent or pre-socket pi-config and missing VM refused'
}
recycle_enabled() {
  evaluate "$current_pi" good config '{"autoRecycle":true}' | jq -e '
    .errors == [] and .recycleEnabled and .recyclerPresent and .restartHelperPresent and
    .hubEnv.FLEET_RECYCLER_WORKERS == "fleet-linux=microvm@fleet-fixture.service" and
    .recycle.env.FLEET_RECYCLER_WORKER == "fleet-linux" and
    .recycle.env.FLEET_RECYCLER_UNIT == "microvm@fleet-fixture.service" and
    .recycle.env.FLEET_RECYCLER_RESTART_SOCKET == "/run/fleet-vm-restart.sock" and
    .recycle.helperTimeoutStopSec == 5 and .recycle.tasksMax == 256 and
    (.recycle | .helperExec == [(.systemctl + " --quiet --no-ask-password --no-pager --job-mode=fail try-restart -- microvm@fleet-fixture.service"),
      (.echo + " ok")] and .listenStreams == ["/run/fleet-vm-restart.sock"] and
      (.socketConfig | .SocketUser == "root" and .SocketGroup == "fleet-recycler" and .SocketMode == "0660" and
        .Backlog == 4 and .MaxConnections == 1))
  ' >/dev/null || fail 'enabled recycler environment, helper ExecStart, service limits or socket ownership/mode/limits differ from contract'
  pass 'amd-ws recycler: exact worker, VM, root commands and socket permissions'
}
workspace_off() {
  local state=$1 file=$T/workspace-off-$1 known linux darwin recycle toggles
  known=$(evaluate "$locked_pi" good workspaceKnownHosts)
  linux=$(jq -er .linux <<< "$known")
  darwin=$(jq -er .darwin <<< "$known")
  # Frozen pre-toggle bytes (except for the per-run key-derived store paths).
  printf '%s' '[{"agentRole":"worker","ssh":{"connectTimeoutSec":10,"hostAlias":"fleet-guest.fixture","identityFile":"/run/credentials/fleet-hub.service/fleet_linux_ssh","knownHostsFile":"'"$linux"'","remoteCommand":["pi-worker-shim","--stdio"],"user":"agent"},"workerId":"fleet-linux"}' > "$file.expected"
  if [[ $state == 1 ]]; then
    printf '%s' ',{"agentRole":"worker","isolationProfile":"darwin-canary-user","ssh":{"connectTimeoutSec":3,"hostAlias":"tlamini-mock.example","identityFile":"/run/credentials/fleet-hub.service/fleet_tlamini_ssh","knownHostsFile":"'"$darwin"'","remoteCommand":["pi-worker-shim","--stdio"],"user":"fleet-worker"},"workerId":"tlamini"}' >> "$file.expected"
  fi
  printf ']' >> "$file.expected"
  for recycle in 0 1; do
    toggles=$(jq -cn --argjson remote "$state" --argjson recycle "$recycle" \
      '{tlamini:($remote == 1), autoRecycle:($recycle == 1)}')
    evaluate "$locked_pi" good config "$toggles" | jq -erj '
      if .errors == [] then .workers else error("old-lock host assertions failed") end
    ' > "$file.actual"
    cmp -s -- "$file.expected" "$file.actual" || fail 'workspace-off workers JSON is not byte-identical to the old-lock artifact'
  done
  pass 'workspace off: exact workers JSON bytes with old lock'
}
workspace_checked_in() {
  local config
  # Use the real pi-config source so the worker and tools prerequisites are checked.
  # The Linux workers omit toolProfile in their default (none) mode.
  config=$(evaluate "$current_pi" checked-in-workspace config) || fail 'cannot evaluate checked-in Fleet toggles'
  jq -e '.errors == [] and .macErrors == []' <<< "$config" >/dev/null \
    || fail 'checked-in Fleet toggles have failed assertions'
  jq -e '
    def profile($on): if $on then "workspace" else "none" end;
    def worker($id): map(select(.workerId == $id));
    def linux_profiles($id): worker($id) | map(if has("toolProfile") then .toolProfile else "none" end);
    .toggleValues.host as $toggles |
    .workers | fromjson |
    linux_profiles("fleet-linux") == [profile($toggles.workspaceTools)] and
    linux_profiles("fleet-linux-2") == (if $toggles.linuxWorker2 then [profile($toggles.workspaceTools)] else [] end) and
    linux_profiles("fleet-rust-verifier") == (if $toggles.rustVerifierVm then [profile($toggles.workspaceTools)] else [] end) and
    (worker("fleet-windows") | map(.toolProfile)) ==
      (if $toggles.windowsWorker then [profile($toggles.windowsWorkspaceTools)] else [] end) and
    (worker("fleet-darwin") | map(.toolProfile)) ==
      (if $toggles.darwinWorker then [profile($toggles.darwinWorkspaceTools)] else [] end) and
    (worker("tlamini") | map(has("toolProfile"))) == (if $toggles.tlamini then [false] else [] end) and
    all(.[]; .workerId == "fleet-linux" or .workerId == "fleet-linux-2" or .workerId == "fleet-rust-verifier"
      or .workerId == "fleet-windows" or .workerId == "fleet-darwin" or (has("toolProfile") | not))
  ' <<< "$config" >/dev/null || fail 'checked-in workers JSON does not match the evaluated Fleet host toggles'
  pass 'workspace as checked in: no failed assertions; workers and tool profiles follow Fleet host toggles'
}
workspace_on() {
  local toggles
  toggles=$(workspace_toggles 1 1)
  evaluate "$current_pi" good config "$toggles" | jq -e '
    .errors == [] and
    (.workers | fromjson | map([.workerId, has("toolProfile"), .toolProfile])) ==
      [["fleet-linux", true, "workspace"], ["tlamini", false, null]]
  ' >/dev/null || fail 'expected workspace only on fleet-linux, never on tlamini'
  pass 'workspace on: fleet-linux only, both prerequisites satisfied'
}
workspace_gates() {
  local enabled disabled
  local no_catalog=$T/workspace-gates/no-catalog missing_recycle missing_catalog missing_both
  mkdir -p -- "$no_catalog/fleet/recycler"
  # Deliberately hold the existing recycler compatibility gate open in this input.
  printf '%s\n' FLEET_RECYCLER_RESTART_SOCKET > "$no_catalog/fleet/recycler/main.ts"
  enabled=$(workspace_toggles 0 1)
  disabled=$(workspace_toggles 0 0)
  missing_recycle=$(evaluate "$current_pi" good config "$disabled" | jq -ce '.errors')
  missing_catalog=$(evaluate "$no_catalog" good config "$enabled" | jq -ce '.errors')
  missing_both=$(evaluate "$no_catalog" good config "$disabled" | jq -ce '.errors')
  jq -en --argjson recycle "$missing_recycle" --argjson catalog "$missing_catalog" --argjson both "$missing_both" '
    def fixed_message: startswith("amd-ws: enableFleetWorkspaceTools needs") and
      length > ("amd-ws: enableFleetWorkspaceTools needs" | length);
    ($recycle | length == 1 and all(.[]; fixed_message)) and
    ($catalog | length == 1 and all(.[]; fixed_message)) and $recycle != $catalog and
    ($both | sort) == (($recycle + $catalog) | sort)
  ' >/dev/null || fail 'expected two independent, distinct and stable workspace prerequisite assertions'
  pass 'workspace prerequisite assertions: independently absent recycler and catalog, then both'
}
auto_route_outputs() {
  local route_on workspace_on_route_off toggles
  workspace_on_route_off=$(workspace_toggles 1 1)
  route_on=$(workspace_toggles 1 1 1)
  evaluate "$current_pi" good config "$route_on" | jq -e '
    .errors == [] and
    (.routePolicy.path | startswith("/nix/store/")) and
    .hubEnv.FLEET_HUB_ROUTE_POLICY == .routePolicy.path and
    (.routePolicy.text | fromjson) == {
      maxTasksPer24h: 500,
      grants: [{uid: 1000, projectScope: "proj:auto-route", taskClasses: ["text", "scratch-workspace"],
        model: "anthropic-vertex/claude-sonnet-5-5"}]
    } and
    (.workers | fromjson | map([.workerId, has("platform"), .platform])) ==
      [["fleet-linux", true, "linux"], ["tlamini", false, null]]
  ' >/dev/null || fail 'auto-routing policy environment, JSON limit/grants, or worker platform differs from contract'
  for toggles in '{"tlamini":true}' "$workspace_on_route_off"; do
    evaluate "$current_pi" good config "$toggles" | jq -e '
      .errors == [] and
      .routePolicy == null and (.hubEnv | has("FLEET_HUB_ROUTE_POLICY") | not) and
      (.workers | fromjson | all(.[]; has("platform") | not))
    ' >/dev/null || fail "auto-route artifacts leaked into a routing-off configuration: $toggles"
  done
  pass 'auto-routing: exact policy and hub environment, platform only on fleet-linux, no effects when off'
}
auto_route_gates() {
  local root=$T/route-gates case_name source errors expected workspace recycle toggles
  mkdir -p -- "$root"
  for case_name in enabled no-recycle no-workspace old-route no-route; do
    source=$root/source-$case_name
    mkdir -p -- "$source"/{fleet/{hub,recycler},agent/lib/fleet-protocol}
    printf '%s\n' FLEET_RECYCLER_RESTART_SOCKET > "$source/fleet/recycler/main.ts"
    touch -- "$source/agent/lib/fleet-protocol/tool-catalog.ts"
    # Exercise both an older route.ts and a source that predates the file entirely.
    case $case_name in
      old-route) printf '%s\n' 'export const routeSupport = true;' > "$source/fleet/hub/route.ts" ;;
      no-route) ;;
      *) printf '%s\n' 'export const maxTasksPer24h = 500;' > "$source/fleet/hub/route.ts" ;;
    esac
    recycle=true workspace=true
    expected=''
    case $case_name in
      no-recycle)
        recycle=false
        expected=enableFleetAutoRecycle ;;
      no-workspace)
        workspace=false
        expected=enableFleetWorkspaceTools ;;
      old-route|no-route) expected=pi-config ;;
    esac
    toggles=$(jq -cn --argjson recycle "$recycle" --argjson workspace "$workspace" \
      '{autoRecycle:$recycle, workspaceTools:$workspace, autoRoute:true}')
    errors=$(evaluate "$source" good config "$toggles" | jq -ce '
      .errors | map(select(startswith("amd-ws: enableFleetAutoRoute needs ")))
    ') || fail "cannot evaluate auto-route prerequisites: $case_name"
    jq -e --arg expected "$expected" '
      if $expected == "" then . == [] else length == 1 and (.[0] | contains($expected)) end
    ' <<< "$errors" >/dev/null || fail "auto-route prerequisite not independently enforced: $case_name"
  done
  pass 'auto-routing prerequisites: independently missing recycler, workspace, the route file, or daily-limit support'
}
artifact_requires_git() {
  evaluate "$T/no-runtime" good artifactRequiresGit | jq -e '
    . == ["services.fleetHub: enableArtifacts = true requires services.fleetGitService.enable = true."]
  ' >/dev/null || fail 'enableArtifacts must assert when fleetGitService is absent'
  pass 'hub artifacts require the Git service'
}
mk_fleet_socket_contract() {
  local case_name backlog max_connections status
  [[ -f $fixture/lib/mkFleetSocket.nix ]] || fail 'missing lib/mkFleetSocket.nix in the evaluation fixture'
  for case_name in valid lower-bound upper-bound; do
    case $case_name in
      valid) backlog=4; max_connections=2 ;;
      lower-bound) backlog=1; max_connections=1 ;;
      upper-bound) backlog=32; max_connections=32 ;;
    esac
    evaluate "$T/no-runtime" "$case_name" mkFleetSocket | \
      jq -e --argjson backlog "$backlog" --argjson connections "$max_connections" '
        .limitsAreIntegers and (.socket == {
          description:"Fixture socket", wantedBy:["sockets.target"], listenStreams:["/run/x.sock"],
          socketConfig:{Accept:true, SocketUser:"root", SocketGroup:"g", SocketMode:"0660",
            MaxConnections:$connections, Backlog:$backlog, RemoveOnStop:true}})
      ' >/dev/null || fail "mkFleetSocket/$case_name did not return the expected socket definition"
  done
  for case_name in missing-backlog zero-backlog oversized-backlog zero-connections oversized-connections \
    world-writable world-readable relative-listener override-{Backlog,Accept,MaxConnections,SocketMode,RemoveOnStop}; do
    status=0
    evaluate "$T/no-runtime" "$case_name" mkFleetSocket \
      > "$T/mkFleetSocket.out" 2> "$T/mkFleetSocket.err" || status=$?
    [[ $status == 1 && ! -s $T/mkFleetSocket.out ]] \
      || fail "mkFleetSocket/$case_name did not fail Nix evaluation (exit $status)"
  done
  pass 'mkFleetSocket: exact safe defaults and bounds, invalid inputs and reserved overrides rejected'
}
git_socket_hardening() {
  local wrong
  wrong=$(evaluate "$T/no-runtime" good gitService | jq -r '
    [ (if .listenStreams == ["/run/fleet-git-service/git.sock"] then empty else "listenStreams" end),
      (if (.socketConfig | has("ListenStream")) then "legacy socketConfig.ListenStream" else empty end),
      (if .socketConfig.Backlog == 8 then empty else "Backlog" end),
      (if .socketConfig.RemoveOnStop == true then empty else "RemoveOnStop" end) ] | join(", ")
  ') || fail 'cannot evaluate default Git service socket'
  [[ -z $wrong ]] || fail "fleet-git-service.socket missing or incorrect: $wrong"
  pass 'fleet-git-service.socket: singleton listener, explicit backlog 8, and removal on stop'
}
git_backlog_bounds() {
  local value status stderr=$T/git-backlog.err
  for value in 1 32 0 33 8.5 '"8"'; do
    status=0
    evaluate "$T/no-runtime" "$value" gitBacklog > "$T/git-backlog.json" 2> "$stderr" || status=$?
    case $value in
      1|32)
        if (( status != 0 )) && grep -F 'services.fleetGitService.backlog' "$stderr" | grep -Fq 'does not exist'; then
          fail 'missing services.fleetGitService.backlog option'
        fi
        if [[ $status != 0 ]] || ! jq -e --argjson value "$value" \
          '. == {isInteger:true, backlog:$value}' "$T/git-backlog.json" >/dev/null; then
          fail "fleetGitService.backlog=$value did not reach socketConfig.Backlog"
        fi
        ;;
      *)
        if [[ $status != 1 ]] || ! grep -F 'not of type' "$stderr" | grep -Fq 'services.fleetGitService.backlog'; then
          fail "fleetGitService.backlog=$value did not produce the expected Nix option type error"
        fi
        ;;
    esac
  done
  pass 'fleetGitService.backlog propagates 1 and 32, rejects 0, 33, fractions and strings'
}
fleet_socket_invariant() {
  local sockets violations
  sockets=$(evaluate "$T/no-runtime" good fleetSocketInvariant '{"autoRecycle":true}') || fail 'cannot evaluate Fleet socket invariants'
  jq -e '.missingBacklog == {synthetic:["Backlog"]}' <<< "$sockets" >/dev/null \
    || fail 'Fleet socket invariant must reject an Accept=true socket missing only Backlog'
  pass 'Fleet socket invariant rejects the synthetic socket missing Backlog'
  jq -e '(.recycler | has("fleet-vm-restart")) and (.git | has("fleet-git-service"))' <<< "$sockets" >/dev/null \
    || fail 'Fleet socket invariant did not observe both expected Accept=true sockets'
  violations=$(jq -r '[.recycler, .git][] | to_entries[] | select(.value != []) | "\(.key): \(.value | join(", "))"' <<< "$sockets")
  [[ -z $violations ]] || fail "Fleet Accept=true socket invariant violations: $violations"
  pass 'every Fleet Accept=true socket has bounded integer limits, removal on stop, and no world access'
}
git_service_contract() {
  local cfg=$T/git-service.json launcher
  [[ -f $fixture/modules/services/fleet-git-service.nix ]] || fail 'missing modules/services/fleet-git-service.nix'
  evaluate "$T/no-runtime" good gitService > "$cfg" || fail 'Git service module evaluation'
  jq -e '
    .errors == [] and
    .disabled == ["services.fleetHub: enableArtifacts = true requires services.fleetGitService.enable = true."] and
    .noHub == ["services.fleetGitService requires services.fleetHub.enable = true."] and
    .noPackage == ["services.fleetGitService: package is required (update pi-config input to a revision providing fleet-git-service)."] and
    .groupExists and (.hubGroups | index("fleet-hub-git")) != null and
    (.hubSupplementaryGroups | index("fleet-hub-git")) != null and
    (.after | index("fleet-git-service.socket")) != null and
    (.requires | index("fleet-git-service.socket")) != null and
    .hubEnvironment.FLEET_GIT_SERVICE_SOCKET == "/run/fleet-git-service/git.sock" and
    .hubEnvironment.FLEET_ARTIFACT_DIR == "/var/lib/fleet-hub/artifacts" and
    (.hubEnvironment | has("FLEET_GIT_BIN") | not) and (.serviceEnvironment | has("FLEET_GIT_BIN") or has("FLEET_GIT_SERVICE_REPOS") | not) and
    (.wantedBy | index("sockets.target")) != null and
    (.socketConfig | contains({Accept:true,
      SocketUser:"root", SocketGroup:"fleet-hub-git", SocketMode:"0660", DirectoryMode:"0750",
      MaxConnections:2, MaxConnectionsPerSource:2, TriggerLimitIntervalSec:0}) and
      (.ExecStartPre | test("^/nix/store/[a-z0-9]+-coreutils[^/ ]*/bin/install -d -m 0750 -o root -g fleet-hub-git -- /run/fleet-git-service$"))) and
    (.sliceConfig | contains({MemoryMax:"256M", MemorySwapMax:"0", TasksMax:256, CPUQuota:"200%"})) and
    (.service | (has("User") or has("Group") | not) and
      ((.Environment // [] | tostring) | contains("FLEET_GIT_BIN") | not) and
      .PrivatePIDs == true and .KeyringMode == "private" and
      .TemporaryFileSystem == "/run/fleet-git-service-jobs:ro" and
      contains({DynamicUser:true, Slice:"fleet-git-service.slice", StandardInput:"socket",
        StandardOutput:"socket", StandardError:"journal", RuntimeDirectory:"fleet-git-service-jobs/%i",
        RuntimeDirectoryMode:"0700", PrivateNetwork:true, PrivateTmp:true, PrivateDevices:true, PrivateIPC:true,
        ProtectSystem:"strict", ProtectHome:true, ProtectProc:"invisible", ProcSubset:"pid",
        NoNewPrivileges:true, RestrictNamespaces:true, LockPersonality:true, RestrictSUIDSGID:true,
        CapabilityBoundingSet:"", AmbientCapabilities:"", ProtectKernelTunables:true, ProtectKernelModules:true,
        ProtectKernelLogs:true, ProtectControlGroups:true, ProtectClock:true, ProtectHostname:true,
        RestrictRealtime:true, RemoveIPC:true, SystemCallArchitectures:"native", SystemCallErrorNumber:"EPERM",
        MemoryMax:"128M", MemorySwapMax:"0", TasksMax:32, LimitNOFILE:256, RuntimeMaxSec:15,
        KillMode:"control-group", TimeoutStartSec:"15s", TimeoutStopSec:"5s", UMask:"0077"}) and
      .RestrictAddressFamilies == ["AF_UNIX"] and
      (.InaccessiblePaths | sort) == (["-/var/lib/fleet-hub", "-/run/fleet-hub", "-/run/fleet-llm-proxy",
        "-/run/fleet-git-service", "-/run/credentials"] | sort) and
      (.SystemCallFilter | if type == "array" then . else split("\n") end |
        map((startswith("~")) as $deny | sub("^~"; "") |
          [splits("\\s+") | select(length > 0) | if $deny then "~" + . else . end]) | add | sort) ==
        (["@system-service", "~@privileged", "~@resources", "~@mount", "~@reboot", "~@swap",
          "~@raw-io", "~@debug", "~@obsolete"] | sort))
  ' "$cfg" >/dev/null || fail 'Git service assertions, hub/socket wiring, or sandbox options'
  launcher=$(jq -er .launcher "$cfg")
  script_from_drv "$launcher" > "$T/git-service-launcher" || fail 'cannot read Git service launcher'
  if grep -Fq 'FLEET_GIT_BIN' "$T/git-service-launcher"; then fail 'module launcher must not set FLEET_GIT_BIN'; fi
  pass 'Git service assertions, socket and slice limits, hub wiring, and hardening'
}
amd_artifacts_wiring() {
  local invalid=0
  if evaluate "${current_pi:-$T/no-runtime}" good amdArtifacts null | jq -e '
    .artifacts == true and .enableArtifacts == true and .gitEnabled == true
  ' >/dev/null; then
    pass 'amd-ws checked-in default enables artifacts and the Git service'
  else
    printf '%s\n' 'FAIL: amd-ws checked-in default must enable artifacts and the Git service' >&2
    invalid=1
  fi
  if evaluate "$T/no-runtime" with-repos amdArtifacts '{}' | jq -e '
    .errors == [] and .enableArtifacts == false and .gitEnabled == false and
    .gitRepos == {} and .operatorRepoGrants == [] and
    (.environment | has("FLEET_GIT_SERVICE_SOCKET") or has("FLEET_ARTIFACT_DIR") or has("FLEET_GIT_BIN") | not)
  ' >/dev/null; then
    pass 'amd-ws empty override disables both services without wiring repos or grants'
  else
    printf '%s\n' 'FAIL: amd-ws empty override must disable both services without wiring repos or grants' >&2
    invalid=1
  fi
  if evaluate "$T/no-runtime" with-repos amdArtifacts '{"artifacts":true}' | jq -e '
    .errors == [] and .enableArtifacts == true and .gitEnabled == true and
    .gitRepos == {demo:"/srv/fleet-repos/demo"} and .gitProtectHome == true and
    (.operatorRepoGrants | map({projectScope, repos, refs, maxTasksPer24h})) ==
      [{projectScope:"proj:operator-repo", repos:["demo"], refs:["HEAD", "main"], maxTasksPer24h:500}]
  ' >/dev/null; then
    pass 'amd-ws wires fixture repos and the operator grant while keeping ProtectHome=true'
  else
    printf '%s\n' 'FAIL: amd-ws must wire fixture repos and the operator grant while keeping ProtectHome=true' >&2
    invalid=1
  fi
  if evaluate "$T/no-runtime" good amdArtifacts '{"artifacts":true}' | jq -e '
    .errors == [] and .enableArtifacts == true and .gitEnabled == true and
    .gitRepos == {} and .operatorRepoGrants == [] and
    .environment.FLEET_GIT_SERVICE_SOCKET == "/run/fleet-git-service/git.sock" and
    (.environment | has("FLEET_GIT_BIN") | not)
  ' >/dev/null; then
    pass 'amd-ws artifacts work without fleetRepos, leaving repos and grants empty'
  else
    printf '%s\n' 'FAIL: amd-ws artifacts must work without fleetRepos, leaving repos and grants empty' >&2
    invalid=1
  fi
  return "$invalid"
}
repo_principal_separation() {
  local case_name expected status rejected=0 cfg=$T/repo-principal.json err=$T/repo-principal.err launcher
  for case_name in client-policy no-dedicated no-artifacts unknown-repo bad-key root-path relative-path; do
    case $case_name in
      client-policy) expected='repo-workspace grants may only target operatorUids or operatorRepoGrants' ;;
      no-dedicated) expected='operatorRepoGrants requires dedicatedOperatorUser = true' ;;
      no-artifacts) expected='operatorRepoGrants requires enableArtifacts = true' ;;
      unknown-repo) expected='operatorRepoGrants references unknown repoId' ;;
      *) expected='' ;; # The contract does not prescribe repos assertion wording.
    esac
    status=0
    evaluate "$T/no-runtime" "$case_name" repoPrincipalSeparation > "$cfg" 2> "$err" || status=$?
    if [[ $status == 1 && ! -s $cfg ]] && grep -Fq 'error: Failed Fleet assertions:' "$err" &&
      { [[ -z $expected ]] || grep -Fq "$expected" "$err"; }; then
      continue
    fi
    rejected=1
    if (( status == 0 )); then
      printf 'FAIL: repo principal/%s was accepted by Nix evaluation\n' "$case_name" >&2
    elif grep -Eq "services\.fleet(Hub\.operatorRepoGrants|GitService\.repos).+does not exist" "$err"; then
      printf 'FAIL: repo principal/%s: required Nix option is not implemented\n' "$case_name" >&2
    else
      printf 'FAIL: repo principal/%s did not reach the expected module assertion (exit %s)\n' "$case_name" "$status" >&2
    fi
  done
  evaluate "$T/no-runtime" operator-policy repoPrincipalSeparation | jq -e '.policyUnchanged == true' >/dev/null \
    || fail 'explicitly configured operator UID lost the direct route policy'
  if evaluate "$T/no-runtime" valid repoPrincipalSeparation > "$cfg" 2> "$err"; then
    jq -e '(.repos | fromjson) == {demo:"/srv/demo"} and .BindReadOnlyPaths == ["/srv/demo"]' \
      "$cfg" >/dev/null || fail 'expected exact Git service repo allowlist and read-only bind for /srv/demo'
    launcher=$(jq -er .launcher "$cfg") || fail 'missing hub launcher derivation'
    script_from_drv "$launcher" > "$T/repo-principal-launcher" || fail 'cannot read hub launcher'
    if ! grep -Fq '/bin/jq' "$T/repo-principal-launcher" ||
      ! grep -Fq '/run/fleet-hub/route-policy.json' "$T/repo-principal-launcher" ||
      ! grep -Fq 'FLEET_HUB_ROUTE_POLICY' "$T/repo-principal-launcher"; then
      fail 'expected jq policy merge and hub route policy export'
    fi
  else
    fail 'valid repo principal configuration did not evaluate'
  fi
  (( rejected == 0 )) || fail 'one or more repo principal assertions were not enforced'
  evaluate "$T/no-runtime" home-repo repoPrincipalSeparation | jq -e '
    (.repos | fromjson) == {demo:"/home/repo-owner/demo"} and
    .ProtectHome == "tmpfs" and .BindReadOnlyPaths == ["/home/repo-owner/demo"]
  ' >/dev/null || fail 'expected ProtectHome=tmpfs and an exact read-only bind for the home repo'
  pass 'home repo uses ProtectHome=tmpfs and an exact read-only bind'
  jq -e '.ProtectHome == true' "$cfg" >/dev/null || fail '/srv/demo must keep ProtectHome=true'
  pass 'repo principal separation: denied client, operator prerequisites, repo validation and launcher wiring'
}
workspace_parser() {
  local toggles
  toggles=$(workspace_toggles 1 1)
  evaluate "$current_pi" good config "$toggles" | jq -erj '.workers' > "$T/workspace-workers.json"
  cat > "$T/workspace-parser.ts" <<'TS'
import { deepStrictEqual } from 'node:assert';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
const [, , source, workersFile] = process.argv;
const { parseWorkerConfigs } = await import(pathToFileURL(join(source, 'fleet/hub/main.ts')).href);
const workers = parseWorkerConfigs(JSON.parse(readFileSync(workersFile, 'utf8')));
deepStrictEqual(workers.map(({ workerId, isolationProfile, toolProfile }) => [workerId, isolationProfile, toolProfile]), [
  ['fleet-linux', 'shareless-vm', 'workspace'], ['tlamini', 'darwin-canary-user', 'none'],
]);
TS
  timeout 30 "$bun_bin" "$T/workspace-parser.ts" "$current_pi" "$T/workspace-workers.json" \
    || fail 'real pi-config rejected or did not preserve the generated workspace profile'
  pass 'real pi-config worker parser accepts workspace-enabled generated JSON'
}
worker_shim_cli() {
  local pi_config=$current_pi dir=$T/worker-shim-cli runtime=$T/worker-shim-cli/runtime
  local tools toggles state marker=$runtime/share/darwin-vm-allow-tools
  mkdir -p -- "$runtime/bin" "$runtime/share" "$dir/empty"
  for tools in false true; do
    toggles=$(jq -cn --argjson tools "$tools" \
      '{darwinWorker:true,darwinWorkspaceTools:$tools,windowsWorker:true,tlamini:true,autoRecycle:true}')
    evaluate "$pi_config" shim-cli workerShimCommands "$toggles" | jq -erj '
      if .errors == [] then .workers else error(.errors | join("; ")) end
    ' > "$dir/workers-$tools.json" || fail "cannot evaluate amd-ws worker commands (Darwin tools=$tools)"
  done

  # Run only the emitted ForceCommand, not the guest adaptation script. Rebase
  # its two host paths into the private workspace and record Bun's argv verbatim.
  awk '
    index($0, "cat >\"$LIBEXEC/pi-worker-shim-exec\" <<\047SHIM_EOF\047") == 1 { ++found; body = 1; next }
    body && $0 == "SHIM_EOF" { ++closed; body = 0; next }
    body { print }
    END { if (found != 1 || closed != 1) exit 1 }
  ' machines/sandboxvm/darwin/fleet-darwin-adapt.sh | \
    sed -e "s|/Volumes/FLEETRT/|$runtime/|g" -e "s|^cd /var/empty$|cd $dir/empty|" > "$dir/shim" \
    || fail 'cannot extract the guest pi-worker-shim-exec heredoc'
  {
    printf '#!%s\n' "$BASH"
    cat <<'SH'
printf '%s\0' "$@"
SH
  } > "$runtime/bin/bun"
  chmod 0700 -- "$runtime/bin/bun"
  : > "$runtime/share/fixture-target"
  for state in absent symlink regular; do
    case $state in
      symlink) ln -s -- fixture-target "$marker" ;;
      regular) rm -- "$marker"; : > "$marker" ;;
    esac
    timeout 10 env -i PATH="$dir/empty" "$BASH" "$dir/shim" > "$dir/guest-$state.argv" \
      || fail "guest pi-worker-shim-exec failed (marker=$state)"
  done

  cat > "$dir/check.ts" <<'TS'
import { deepStrictEqual, ok, strictEqual, throws } from 'node:assert';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
const [, , source, dir] = process.argv;
const { parseWorkerShimArgs } = await import(pathToFileURL(join(source, 'fleet/worker-shim/main.ts')).href);
for (const [tools, darwinMode] of [[false, 'text-only'], [true, 'tools-allowed']] as const) {
  const workers = JSON.parse(readFileSync(join(dir, `workers-${tools}.json`), 'utf8'));
  deepStrictEqual(workers.map(({ workerId }) => workerId).sort(),
    ['fleet-darwin', 'fleet-linux', 'fleet-windows', 'tlamini'], `worker IDs (Darwin tools=${tools})`);
  for (const { workerId, ssh: { remoteCommand } } of workers) {
    const label = `${workerId} (Darwin tools=${tools})`;
    ok(Array.isArray(remoteCommand) && remoteCommand.every(arg => typeof arg === 'string'), `${label}: invalid argv`);
    strictEqual(remoteCommand[0], 'pi-worker-shim', `${label}: command`);
    strictEqual(parseWorkerShimArgs(remoteCommand.slice(1), {}).darwinVm,
      workerId === 'fleet-darwin' ? darwinMode : undefined, `${label}: parsed Darwin mode`);
  }
}
const main = join(dir, 'runtime/share/pi-config/fleet/worker-shim/main.ts');
for (const [state, expected] of [['absent', 'text-only'], ['symlink', 'text-only'], ['regular', 'tools-allowed']]) {
  const captured = readFileSync(join(dir, `guest-${state}.argv`), 'utf8').split('\0');
  strictEqual(captured.pop(), '', `${state}: missing argv terminator`);
  const mainIndex = captured.indexOf(main);
  ok(mainIndex >= 0, `${state}: guest did not invoke the worker shim main.ts`);
  strictEqual(parseWorkerShimArgs(captured.slice(mainIndex + 1), {}).darwinVm, expected, `${state}: parsed Darwin mode`);
}
// Phase 4.4 regression: the old spelling is rejected, not an alias or fallback.
throws(() => parseWorkerShimArgs(['--stdio', '--darwin-vm', '--darwin-vm-allow-tools'], {}), Error);
TS
  (cd -- "$dir" && timeout 30 env -u BUN_OPTIONS "$bun_bin" --no-env-file --no-install \
    --config="$pi_config/agent/scripts/bunfig.toml" "$dir/check.ts" "$pi_config" "$dir") \
    || fail 'real pi-config worker shim parser disagreed with the generated CLI arguments'
  pass 'worker shim CLI: eight workstation commands, three guest marker states, and historical typo rejected'
}
parse_runtime() {
  cat > "$T/parse.ts" <<'TS'
import { strict as assert } from 'node:assert';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
const [, , source, ...configs] = process.argv;
const { parseWorkerConfigs } = await import(pathToFileURL(join(source, 'fleet/hub/main.ts')).href);
const { parseProxyPolicyConfig } = await import(pathToFileURL(join(source, 'fleet/llm-proxy/policy.ts')).href);
for (const file of configs) {
  const state = /config-([01]{3})\.json$/.exec(file)?.[1];
  assert.ok(state);
  const cfg = JSON.parse(readFileSync(file, 'utf8'));
  const workers = parseWorkerConfigs(JSON.parse(cfg.workers));
  assert.deepEqual(workers.map(({workerId, isolationProfile}: {workerId: string; isolationProfile: string}) =>
    [workerId, isolationProfile]), [['fleet-linux', 'shareless-vm'], ...(state[1] === '1' ? [['tlamini', 'darwin-canary-user']] : [])]);
  const policy = parseProxyPolicyConfig(JSON.parse(cfg.policy));
  assert.equal(policy.allowedModels.length, state[2] === '1' ? 4 : 2);
}
TS
  timeout 30 "$bun_bin" "$T/parse.ts" "$current_pi" "$T"/config-{000,001,010,011,100,101,110,111}.json \
    || fail 'current pi-config rejected a generated JSON document or isolation profile'
  pass 'real pi-config parsers accept both artifacts for all eight toggle states and apply exact isolation profiles'
}
static_scripts() {
  local name
  for name in reset shim pre post proxy; do "$BASH" -n "$T/raw/$name" || fail "bash -n: $name"; done
  pass 'bash -n: five generated Fleet script artifacts'
}
check_shellcheck() {
  "$shellcheck_bin" "$T/raw/"{reset,shim,pre,post,proxy} || fail 'ShellCheck warning or error'
  pass 'ShellCheck: no warnings or errors across five generated Fleet scripts'
}
darwin_hub_key() {
  local mode cfg drv script installed key expected credential=$T/darwin-credentials/fleet-darwin-worker-key
  mkdir -m 0700 -- "${credential%/*}"
  ssh-keygen -q -t ed25519 -N '' -f "$T/wrong-darwin" || fail 'generate wrong-key fixture'
  ssh-keygen -q -t rsa -b 2048 -N '' -f "$T/rsa-darwin" || fail 'generate non-ed25519 fixture'
  for mode in expected forbidden-only; do
    cfg=$(evaluate "$T/no-runtime" "$mode" darwinHubKey) || fail 'evaluate hub key preflight fixture'
    jq -e '.errors == []' <<< "$cfg" >/dev/null || fail 'hub key preflight fixture has failed module assertions'
    drv=$(jq -er '.drv | select(test("^/nix/store/[a-z0-9]+-fleet-hub-darwin-key-check\\.drv$"))' <<< "$cfg")
    script=$(jq -er '.path' <<< "$cfg")
    installed=$(nix_test build --offline --no-link --print-out-paths "$drv^out") || fail 'build generated hub key preflight'
    [[ $script == "$installed" && -x $script ]] || fail 'hub ExecStartPre did not resolve to the generated executable'
    for key in darwin-worker vmctl relay admin agent worker; do
      # Model PID 1 placing each private credential at the same path. A file
      # copy must not hide that its public key belongs to a host account.
      install -m 0600 -- "$T/$key" "$credential"
      if [[ $key == darwin-worker ]]; then
        CREDENTIALS_DIRECTORY=${credential%/*} "$script" || fail 'expected Darwin worker rejected'
      else
        expected='does not match darwinExpectedWorkerPublicKey'
        if [[ $mode == forbidden-only ]]; then expected='is a forbidden'; fi
        if CREDENTIALS_DIRECTORY=${credential%/*} "$script" > "$T/hub-key-out" 2>&1; then
          fail "reused host credential accepted by $mode preflight ($key)"
        else
          [[ $? == 1 ]] || fail "wrong exit status for reused host credential ($mode/$key)"
          grep -Fq -- "$expected" "$T/hub-key-out" || fail "wrong refusal for reused host credential ($mode/$key)"
        fi
      fi
    done
    if [[ $mode == expected ]]; then
      for key in wrong-darwin rsa-darwin missing unreadable; do
        rm -f -- "$credential"
        case $key in
          wrong-darwin) expected='does not match darwinExpectedWorkerPublicKey'; install -m 0600 -- "$T/$key" "$credential" ;;
          rsa-darwin) expected='is not an ssh-ed25519 key'; install -m 0600 -- "$T/$key" "$credential" ;;
          missing) expected='cannot read the Darwin worker key' ;;
          unreadable) expected='cannot read the Darwin worker key'; install -m 0000 -- "$T/darwin-worker" "$credential" ;;
        esac
        if CREDENTIALS_DIRECTORY=${credential%/*} "$script" > "$T/hub-key-out" 2>&1; then
          fail "invalid Darwin worker credential accepted ($key)"
        else
          [[ $? == 1 ]] || fail "wrong Darwin preflight exit status ($key)"
          grep -Fq -- "$expected" "$T/hub-key-out" || fail "wrong Darwin preflight refusal ($key)"
        fi
      done
    fi
  done
  pass 'hub ExecStartPre: real disposable keys, expected key, forbidden copies, wrong type, missing and unreadable key'
}

worker_keys() {
  local cfg=$T/raw/artifacts.json shim key known drv
  shim=$(jq -er .shimPath "$cfg")
  # The fixture key's algorithm and blob are authorized; comments are not part of the key.
  key=$(awk '{ print $1 " " $2 }' "$fixture/worker.pub")
  jq -e --arg line "restrict,command=\"$shim\" $key" '.authorizedKeys == [$line]' "$cfg" >/dev/null \
    || fail 'worker authorized_keys line differs from the exact restricted wrapper command and key'

  known=$(jq -er '.workers | fromjson | .[] | select(.workerId == "tlamini") | .ssh.knownHostsFile
    | select(test("^/nix/store/[a-z0-9]+-[A-Za-z0-9._+-]+$"))' "$cfg")
  # Read the derivation that produces the exact path passed to SSH; do not
  # build it or assume its name. Other referenced outputs (e.g. the VM pin)
  # cannot satisfy the comparison.
  while IFS= read -r drv; do
    [[ $drv =~ ^/nix/store/[a-z0-9]+-[A-Za-z0-9._+-]+\.drv$ ]] || fail 'unexpected worker reference'
    nix_test derivation show --offline "$drv" || fail 'cannot inspect worker reference'
  done < <(jq -er '.workerRefs[]' "$cfg") | jq -se --arg output "$known" \
    --arg alias 'tlamini-mock.example' --arg key "$(<"$fixture/host.pub")" '
      def fields: [scan("[^ \t]+")] | .[:3];
      [.[] | (.derivations // .)[]
        | select(.outputs.out.path == $output or .outputs.out.path == ($output | split("/") | last))
        | (.structuredAttrs.text // .env.text // (.env.__json | fromjson | .text))
        | sub("\n$"; "") | split("\n") | map(fields)] == [[[$alias] + ($key | fields | .[:2])]]
    ' >/dev/null || fail 'tlamini worker known-hosts file did not pin the exact mock key under its alias'
  pass 'worker SSH keys: exact authorized_keys restrictions and alias-pinned known-hosts file'
}
ssh_config() {
  local cfg=$T/raw/artifacts.json sshroot=$T/ssh name user shim
  mkdir -p -- "$sshroot/on" "$sshroot/off"
  for name in 050-tlamini 051-fleet-worker 900-fleet-worker; do
    jq -erj --arg path "ssh/sshd_config.d/$name.conf" '.ssh[$path]' "$cfg" > "$sshroot/on/$name.conf"
  done
  cp -- "$sshroot/on/050-tlamini.conf" "$sshroot/off/"
  ssh-keygen -q -t ed25519 -N '' -C fixture -f "$sshroot/key"
  for name in on off; do printf 'HostKey %s/key\nInclude %s/%s/*.conf\n' "$sshroot" "$sshroot" "$name" > "$sshroot/$name.conf"; done
  for user in fleet-worker agent terrencelam; do
    "$sshd_bin" -T -f "$sshroot/on.conf" -C "user=$user,host=fixture,addr=192.0.2.1" > "$sshroot/$user.on"
    [[ $(awk 'tolower($1)=="allowusers"{for(i=2;i<=NF;i++) print $i}' "$sshroot/$user.on" | sort) == $'agent\nfleet-worker\nterrencelam' ]] \
      || fail "sshd AllowUsers for $user"
    if [[ $user == fleet-worker ]]; then
      shim=$(jq -er .shimPath "$cfg")
      for name in "forcecommand $shim" 'permittty no' 'disableforwarding yes' 'permituserrc no' 'maxsessions 1'; do
        grep -Fixq -- "$name" "$sshroot/$user.on" || fail "sshd worker effective setting: ${name%% *}"
      done
    else
      "$sshd_bin" -T -f "$sshroot/off.conf" -C "user=$user,host=fixture,addr=192.0.2.1" > "$sshroot/$user.off"
      cmp -s -- <(grep -iv '^allowusers ' "$sshroot/$user.on") <(grep -iv '^allowusers ' "$sshroot/$user.off") \
        || fail "worker Match leaked settings to $user"
    fi
  done
  # OpenSSH's effective config, not just text matching: compare both SSH
  # Match families in isolation to the same users with both drop-ins loaded.
  local darwin=$T/darwin-sshd.json expected command role compare
  evaluate "$T/no-runtime" darwin-sshd darwinSsh '{"worker":true}' > "$darwin"
  jq -e '.errors == []' "$darwin" >/dev/null || fail 'Darwin SSH fixture has failed module assertions'
  mkdir -p -- "$sshroot/both" "$sshroot/darwin"
  cp -- "$sshroot/on/"*.conf "$sshroot/both/"
  cp -- "$sshroot/off/050-tlamini.conf" "$sshroot/darwin/"
  for name in 052-fleet-darwin-vm 901-fleet-darwin-vm; do
    jq -erj --arg path "ssh/sshd_config.d/$name.conf" '.ssh[$path]' "$darwin" > "$sshroot/both/$name.conf"
    cp -- "$sshroot/both/$name.conf" "$sshroot/darwin/"
  done
  for name in both darwin; do
    printf 'HostKey %s/key\nInclude %s/%s/*.conf\n' "$sshroot" "$sshroot" "$name" > "$sshroot/$name.conf"
  done
  for user in fleet-darwin-vmctl fleet-darwin-relay fleet-worker agent terrencelam; do
    "$sshd_bin" -T -f "$sshroot/both.conf" -C "user=$user,host=fixture,addr=192.0.2.1" > "$sshroot/$user.both"
    expected=$'agent\nfleet-darwin-relay\nfleet-darwin-vmctl\nfleet-worker\nterrencelam'
    [[ $(awk 'tolower($1)=="allowusers"{for(i=2;i<=NF;i++) print $i}' "$sshroot/$user.both" | sort) == "$expected" ]] \
      || fail "sshd combined AllowUsers for $user"
    case $user in
      fleet-darwin-*)
        role=${user#fleet-darwin-}
        command=$(jq -er --arg account "$user" '
          .authorized[$account] | select(length == 1) | .[0] |
          capture("^restrict,command=\"(?<command>[^\"]+)\" ssh-ed25519 ").command
        ' "$darwin")
        [[ $command == */*-"$user"-force ]] || fail "wrong forced helper role for $user"
        [[ $(awk 'tolower($1)=="forcecommand"{sub(/^[^ ]+ /, ""); print}' "$sshroot/$user.both") == "$command" ]] \
          || fail "sshd ForceCommand differs from authorized_keys for $user"
        expected=1
        [[ $role != relay ]] || expected=4
        for name in "maxsessions $expected" 'permittty no' 'disableforwarding yes' 'permituserrc no'; do
          grep -Fixq -- "$name" "$sshroot/$user.both" || fail "sshd Darwin account effective setting: $user / $name"
        done
        "$sshd_bin" -T -f "$sshroot/darwin.conf" -C "user=$user,host=fixture,addr=192.0.2.1" > "$sshroot/$user.darwin"
        compare=$sshroot/$user.darwin
        ;;
      *) compare=$sshroot/$user.on ;;
    esac
    cmp -s -- <(grep -iv '^allowusers ' "$sshroot/$user.both") <(grep -iv '^allowusers ' "$compare") \
      || fail "900/901 Match settings leaked to $user"
  done
  pass 'sshd -T: exact AllowUsers and forced commands, separate worker/VM-control/relay restrictions, no 900/901 leakage'
}

# Inspect evaluated builders as data; do not execute their shell bodies or
# instantiate/build the VM tests just to determine the static checks' wiring.
flake_checks_and_devshell() {
  local script lint system out=$T/slice5-flake.json err=$T/slice5-flake.err
  local root=$T/slice5-flake command
  mkdir -- "$root"
  cp -R -- "$fixture"/. "$root/"
  cp -- flake.nix statix.toml "$root/"
  if [[ -f machines/test-fleet-invariants.nix ]]; then
    cp -- machines/test-fleet-invariants.nix "$root/machines/"
  fi
  find machines -type f -name '*.sh' -print0 > "$T/slice5-scripts"
  while IFS= read -r -d '' script; do
    mkdir -p -- "$root/${script%/*}"
    cp -- "$script" "$root/$script"
  done < "$T/slice5-scripts"
  cat > "$root/flake-wiring.nix" <<'NIX'
let
  src = builtins.toPath (builtins.getEnv "FLEET_TEST_NIXPKGS");
  lib = import (src + "/lib");
  expected = {
    x86_64-linux = [ "statix" "deadnix" "shellcheck" "fleet-invariants" "fast" ];
    aarch64-darwin = [ "statix" "deadnix" "shellcheck" "fast" ];
  };
  systems = builtins.attrNames expected;
  nixpkgs = {
    inherit lib;
    outPath = src;
    legacyPackages = lib.genAttrs systems (system: import src { inherit system; });
  };
  outputs = (import ./flake.nix).outputs {
    inherit nixpkgs;
    self = outputs // { outPath = ./.; };
    nixpkgs-stable = { };
    darwin = { };
    home-manager = { };
    disko = { };
    sops-nix = { };
    noctalia = { };
    lanzaboote = { };
    nil = { };
    nix-secrets = { };
    playwright = { };
    microvm = { };
    pi-agent = { };
    rex = { };
    pi-config.outPath = builtins.toPath (builtins.getEnv "FLEET_SLICE5_EMPTY_PI");
  };
  checks = system: outputs.checks.${system} or { };
  devShell = system: outputs.devShells.${system}.default or null;
  validCheckApp = system: let
    app = outputs.apps.${system}.check or null;
    program = if builtins.isAttrs app then app.program or null else null;
  in builtins.isAttrs app && (app.type or null) == "app"
    && builtins.isString program && program != "" && lib.hasSuffix "/bin/nixos-config-check" program;
  invalidApps = map (system: "apps.${system}.check") (builtins.filter (system: !validCheckApp system) systems);
  missing = lib.concatMap (system:
    map (name: "checks.${system}.${name}") (builtins.filter
      (name: !lib.isDerivation ((checks system).${name} or null)) expected.${system})
    ++ lib.optional (!lib.isDerivation (devShell system)) "devShells.${system}.default"
  ) systems;
  builderText = drv: lib.concatStringsSep "\n" (lib.concatMap
    (name: lib.optional (builtins.isString (drv.${name} or null)) drv.${name})
    [ "buildCommand" "buildPhase" "checkPhase" "installPhase" ]);
in {
  inherit missing invalidApps;
  systems = if missing != [ ] then { } else lib.genAttrs systems (system: let shell = devShell system; in {
    # Nixpkgs can report the upstream package name ShellCheck for the
    # shellcheck tool. Keep the other package names exact.
    tools = map (pkg: let name = lib.getName pkg; in
      if name == "ShellCheck" then "shellcheck" else name
    ) ((shell.nativeBuildInputs or [ ]) ++ (shell.buildInputs or [ ]));
    commands = lib.genAttrs [ "statix" "deadnix" "shellcheck" ]
      (name: builderText (checks system).${name});
  });
}
NIX
  FLEET_SLICE5_EMPTY_PI=$T/no-runtime nix_test eval --offline --impure --json \
    --file "$root/flake-wiring.nix" > "$out" 2> "$err" \
    || fail 'flake wiring evaluation failed before producing a result'
  if ! jq -e '.missing == []' "$out" >/dev/null; then
    # Only the harness's fixed attribute names can appear in the diagnostic.
    jq -r '.missing[] | "  missing derivation: " + .' "$out" >&2
    fail 'expected static-check and devShell derivations for both platforms'
  fi
  if ! jq -e '.invalidApps == []' "$out" >/dev/null; then
    jq -r '.invalidApps[] | "  missing or invalid check app: " + .' "$out" >&2
    fail 'expected check apps with a program ending in /bin/nixos-config-check for both platforms'
  fi
  for system in x86_64-linux aarch64-darwin; do
    jq -e --arg system "$system" '
      (["statix","deadnix","shellcheck","alejandra","jq"] - .systems[$system].tools) == []
    ' "$out" >/dev/null || {
      jq -r --arg system "$system" '
        (["statix","deadnix","shellcheck","alejandra","jq"] - .systems[$system].tools)[] | "  missing tool: " + .
      ' "$out" >&2
      fail "$system devShell is missing required tools"
    }
    for lint in statix deadnix shellcheck; do
      command=$(jq -er --arg system "$system" --arg lint "$lint" '.systems[$system].commands[$lint]' "$out")
      # Join shell continuations; ignore comments. A config mention elsewhere
      # in the derivation does not satisfy the statix command contract.
      command=$(awk '{ if (sub(/\\$/, "")) { printf "%s", $0; next } print }' <<< "$command" |
        grep -vE '^[[:space:]]*#') || fail "$system $lint has no inspectable lint command"
      case $lint in
        statix)
          grep -Eq '(^|[[:space:]/";])statix["'"'"']?[[:space:]]+check[[:space:]]+([^;|]*[[:space:]])?(-c[[:space:]]+|--config([[:space:]]+|=))[^[:space:];]*statix\.toml(["'"'"']|[[:space:];]|$)' <<< "$command" \
            || fail "$system statix check does not use statix.toml"
          ;;
        deadnix)
          grep -Eq '(^|[[:space:]/";])deadnix["'"'"']?[[:space:]]+([^;|]*[[:space:]])?--fail([[:space:];|]|$)' <<< "$command" \
            || fail "$system deadnix check does not pass --fail"
          ;;
        shellcheck)
          grep -Eq '(^|[[:space:]/";])shellcheck["'"'"']?[[:space:]]' <<< "$command" \
            || fail "$system is not invoking ShellCheck"
          # A recursive source selector covers future scripts as well. Accept
          # a concrete manifest too, but then demand all actual script paths.
          if ! grep -Eq '(^|[[:space:];/])find[[:space:]]+[^;|]*machines([/"'"'"'[:space:]]|$)[^;|]*-name[[:space:]]+["'"'"']?\*\.sh(["'"'"'[:space:]]|$)' <<< "$command" &&
            ! { grep -Eq 'shopt[[:space:]]+-s[[:space:]]+([^;]*[[:space:]])?globstar([[:space:];]|$)' <<< "$command" &&
              grep -Fq 'machines/**/*.sh' <<< "$command"; }; then
            while IFS= read -r -d '' script; do
              grep -Fq -- "$script" <<< "$command" || fail "$system ShellCheck omits a checked-in machines shell script"
            done < "$T/slice5-scripts"
          fi
          ;;
      esac
    done
  done
  pass 'both flake check sets (including fast), check apps, and devShell static lint inputs'
}

slice5_invariant_eval() {
  FLEET_SLICE5_MUTATION=$2 nix_test eval --offline --impure --json --file "$1/invariant-probe.nix" \
    > "$T/slice5-invariants.json" 2> "$T/slice5-invariants.err"
}

slice5_invariant_accepts() {
  if ! slice5_invariant_eval "$1" none ||
    ! jq -e 'type == "string" and test("^/nix/store/[^/]+\\.drv$")' "$T/slice5-invariants.json" >/dev/null; then
    fail "Fleet invariant check did not produce a derivation: $2"
  fi
}

slice5_invariant_rejects() {
  local status=0
  slice5_invariant_eval "$1" "$2" || status=$?
  [[ $status == 1 && ! -s $T/slice5-invariants.json ]] || fail "Fleet invariant check did not reject: $3"
}

fleet_invariants_flake_check() {
  local root=$T/slice5-invariants
  [[ -f machines/test-fleet-invariants.nix ]] || fail 'missing machines/test-fleet-invariants.nix'
  mkdir -- "$root"
  cp -R -- "$fixture"/. "$root/"
  cp -- machines/test-fleet-invariants.nix "$root/machines/"
  cat > "$root/invariant-probe.nix" <<'NIX'
let
  pkgs = import (builtins.toPath (builtins.getEnv "FLEET_TEST_NIXPKGS")) { system = "x86_64-linux"; };
  check = import ./machines/test-fleet-invariants.nix { inherit pkgs; inherit (pkgs) lib; };
in assert pkgs.lib.isDerivation check; check.drvPath
NIX
  slice5_invariant_accepts "$root" 'unchanged modules and helpers'

  # A passing derivation alone is insufficient: independently disable each
  # safety behavior in its dependency. All mutations stay in the fixture.
  mv -- "$root/lib/mkFleetSocket.nix" "$root/lib/mkFleetSocket-original.nix"
  cat > "$root/lib/mkFleetSocket.nix" <<'NIX'
args: let
  mutation = builtins.getEnv "FLEET_SLICE5_MUTATION";
  mutate =
    if mutation == "missing-backlog" && !(args ? backlog) then { backlog = 1; }
    else if mutation == "invalid-backlog" && args ? backlog && builtins.isInt args.backlog
      && (args.backlog < 1 || args.backlog > 32) then { backlog = 1; }
    else if mutation == "world-socket" && args ? socketMode
      && builtins.isString args.socketMode && builtins.match "0[0-7]{2}[1-7]" args.socketMode != null
      then { socketMode = "0660"; }
    else { };
in import ./mkFleetSocket-original.nix (args // mutate)
NIX
  slice5_invariant_accepts "$root" 'transparent socket constructor wrapper'
  slice5_invariant_rejects "$root" missing-backlog 'a constructor that accepts missing backlog'
  slice5_invariant_rejects "$root" invalid-backlog 'a constructor that accepts out-of-range backlog'
  slice5_invariant_rejects "$root" world-socket 'a constructor that accepts world access'
  mv -- "$root/lib/mkFleetSocket-original.nix" "$root/lib/mkFleetSocket.nix"

  mv -- "$root/lib/pi-config-compat.nix" "$root/lib/pi-config-compat-original.nix"
  cat > "$root/lib/pi-config-compat.nix" <<'NIX'
args@{ lib, piConfig }: let
  mutation = builtins.getEnv "FLEET_SLICE5_MUTATION";
  declared = piConfig.fleetCapabilities or null;
  mutate =
    if mutation == "ignore-declarations" then lib.filterAttrs (_: v: !builtins.isBool v) declared
    else if mutation == "allow-non-boolean" then builtins.mapAttrs (_: v: if builtins.isBool v then v else false) declared
    else declared;
  input = if builtins.isAttrs declared then piConfig // { fleetCapabilities = mutate; } else piConfig;
in import ./pi-config-compat-original.nix (args // { piConfig = input; })
NIX
  slice5_invariant_accepts "$root" 'transparent pi-config compatibility wrapper'
  slice5_invariant_rejects "$root" ignore-declarations 'a compatibility helper that ignores declared booleans'
  slice5_invariant_rejects "$root" allow-non-boolean 'a compatibility helper that accepts non-boolean declarations'
  mv -- "$root/lib/pi-config-compat-original.nix" "$root/lib/pi-config-compat.nix"

  # Inject a socket into the real module graph, not into a duplicate of the
  # check. The positive control distinguishes invariant rejection from a
  # malformed module fixture or a missing module argument.
  mv -- "$root/modules/services/fleet-recycler.nix" "$root/modules/services/fleet-recycler-original.nix"
  cat > "$root/modules/services/fleet-recycler.nix" <<'NIX'
{ config, lib, ... }: {
  imports = [ ./fleet-recycler-original.nix ];
  config = lib.mkIf config.services.fleetRecycler.enable {
    systemd.sockets.slice5-invariant-control = {
      listenStreams = [ "/run/slice5-invariant-control.sock" ];
      socketConfig = {
        Accept = true;
        Backlog = 1;
        MaxConnections = 1;
        RemoveOnStop = true;
        SocketMode = "0660";
      };
    };
  };
}
NIX
  slice5_invariant_accepts "$root" 'synthetic Accept=true socket with valid Backlog'
  sed -i '/^        Backlog = 1;$/d' "$root/modules/services/fleet-recycler.nix"
  slice5_invariant_rejects "$root" none 'synthetic Accept=true socket without Backlog'

  mv -- "$root/modules/services/fleet-recycler-original.nix" "$root/modules/services/fleet-recycler.nix"
  mv -- "$root/modules/services/fleet-host-options.nix" "$root/modules/services/fleet-host-options-original.nix"
  cat > "$root/modules/services/fleet-host-options.nix" <<'NIX'
args@{ lib, ... }: (import ./fleet-host-options-original.nix args) // {
  options.fleet.host = (import ./fleet-host-options-original.nix args).options.fleet.host // {
    artifacts = (lib.mkEnableOption "Slice 5 synthetic default") // { default = false; };
  };
}
NIX
  slice5_invariant_accepts "$root" 'synthetic false option default'
  sed -i 's/default = false;/default = true;/' "$root/modules/services/fleet-host-options.nix"
  slice5_invariant_rejects "$root" none 'synthetic true option default'
  pass 'Fleet invariant derivation rejects regressions in helpers, sockets, and opt-in defaults'
}

verify_nixos_config_skill() {
  local dir=.pi/skills/verify-nixos-config file paths python site
  local features=0
  for file in .pi .pi/skills "$dir" "$dir/features"; do
    [[ -d $file && ! -L $file ]] || fail "missing or symlinked skill directory: $file"
  done
  for file in "$dir/SKILL.md" "$dir/features/README.md"; do
    [[ -f $file && ! -L $file ]] || fail "missing or symlinked skill document: $file"
  done
  for file in "$dir/"* "$dir/features/"*; do
    [[ ! -L $file ]] || fail 'the skill directory contains a symlink'
  done
  for file in "$dir/features/"*; do
    if [[ $file == *.md && $file != "$dir/features/README.md" ]]; then
      [[ -f $file ]] || fail 'a skill feature document is not a regular file'
      features=$((features + 1))
    fi
  done
  (( features >= 3 )) || fail 'expected at least three skill feature documents besides README.md'

  # Use a real YAML parser from pinned nixpkgs; no installation, downloads,
  # or execution of any shell examples in the skill is permitted here.
  # The interpolations in this expression belong to Nix, not Bash.
  # shellcheck disable=SC2016
  paths=$(nix_test eval --offline --impure --json --expr '
    let pkgs = import (builtins.toPath (builtins.getEnv "FLEET_TEST_NIXPKGS")) {};
    in { python = "${pkgs.python3}/bin/python3";
         site = "${pkgs.python3Packages.pyyaml}/${pkgs.python3.sitePackages}"; }
  ') || fail 'cannot resolve the pinned YAML parser'
  python=$(jq -er .python <<< "$paths")
  site=$(jq -er .site <<< "$paths")
  [[ -x $python && -d $site ]] || fail 'pinned Python and PyYAML must be available offline to validate SKILL.md'
  PYTHONNOUSERSITE=1 PYTHONPATH="$site" "$python" -P - "$dir/SKILL.md" <<'PYTHON' || fail 'invalid verify-nixos-config skill content'
import re
import sys

import yaml


def require(condition, message):
    if not condition:
        sys.exit(message)


class FrontmatterLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        mapping = super().construct_mapping(node, deep=deep)
        require(len(mapping) == len(node.value), "Duplicate YAML frontmatter key")
        return mapping


with open(sys.argv[1], encoding="utf-8") as source:
    text = source.read(65537)
require(len(text) <= 65536, "SKILL.md exceeds the validation size limit")
front = re.match(r"\A---[ \t]*\n(.*?)\n---[ \t]*\n", text, re.S)
require(front is not None, "Missing delimited YAML frontmatter")
try:
    require(not any(isinstance(t, (yaml.AliasToken, yaml.AnchorToken))
                    for t in yaml.scan(front[1])), "Frontmatter may not use YAML aliases or anchors")
    meta = yaml.load(front[1], Loader=FrontmatterLoader)
except (yaml.YAMLError, RecursionError):
    sys.exit("Invalid YAML frontmatter")
require(isinstance(meta, dict) and meta.get("name") == "verify-nixos-config"
        and isinstance(meta.get("description"), str) and meta["description"].strip(),
        "Wrong skill name or missing YAML description")
require(not re.search(r"\b(?:TODO|TBD)\b|<app>", text, re.I), "Placeholder marker in SKILL.md")
body = text[front.end():]
headings = list(re.finditer(r"^#{1,6}[ \t]+(.+)$", body, re.M))
sections = [(h[1].lower(), body[h.end():headings[i + 1].start() if i + 1 < len(headings) else len(body)])
            for i, h in enumerate(headings)]
for title, terms, label in (
    (r"safety|trust", (r"untrusted",), "untrusted-repository safety gate"),
    (r"static|eval|lint", (r"\bnix flake check\b",), "static/eval checks"),
    (r"offline|suite", (r"\bCI=1\b", r"machines/test-fleet-worker\.sh",
                         r"machines/sandboxvm/test-share-isolation\.sh"), "offline Fleet and SandboxVM suites"),
    (r"kvm|vm checks|virtual", (r"\bKVM\b", r"fleet-recycler", r"fleet-git-service"), "KVM Fleet checks"),
    (r"evidence|bundle", (r"\bumask 077\b", r"SHA[ -]?256|sha256sum|shasum\s+-a\s+256"), "evidence bundling"),
    (r"clean[ -]?up", (), "cleanup"),
):
    section = "\n".join(heading + "\n" + content for heading, content in sections
                        if re.search(title, heading) and content.strip())
    require(section and all(re.search(term, section, re.I) for term in terms), "Missing grounded section: " + label)
PYTHON
  pass 'verification skill paths, YAML metadata, sections, and placeholder policy'
}

runbook_and_readme_hygiene() {
  local bad=0 disko_locked=0
  if ! awk '
    BEGIN {
      count = split("fleet.tlamini.enable fleet.host.copilot fleet.host.tlamini fleet.host.autoRecycle fleet.host.workspaceTools fleet.host.autoRoute", options)
    }
    /enableFleet(Worker|Copilot|Tlamini|AutoRecycle|WorkspaceTools|AutoRoute|Artifacts)/ {
      printf "%s:%d: obsolete private Fleet toggle\n", FILENAME, FNR > "/dev/stderr"
      bad = 1
    }
    /8a6ee9e|4a86d9e/ {
      printf "%s:%d: obsolete hardcoded pi-config commit\n", FILENAME, FNR > "/dev/stderr"
      bad = 1
    }
    {
      for (i in options) {
        option = options[i]
        gsub(/[.]/, "[.]", option)
        if ($0 ~ ("(^|[^[:alnum:]_.-])" option "([^[:alnum:]_.-]|$)")) seen[i] = 1
      }
    }
    END {
      for (i = 1; i <= count; i++) if (!seen[i]) {
        printf "%s: missing typed option %s\n", FILENAME, options[i] > "/dev/stderr"
        bad = 1
      }
      exit bad
    }
  ' machines/tlamini.md; then bad=1; fi

  # A README can use this checkout's lock instead of duplicating a revision.
  if jq -e '.nodes[.nodes[.root].inputs.disko].locked
    | ((.rev // "") | test("^[0-9a-f]{40}$")) or ((.narHash // "") | test("^sha256-[A-Za-z0-9+/]{43}=$"))' \
    flake.lock >/dev/null 2>&1; then disko_locked=1; fi

  # Static Markdown guard: inspect commands and references as data only.
  if ! awk -v disko_locked="$disko_locked" '
    function violation(message) {
      printf "%s:%d: %s\n", FILENAME, FNR, message > "/dev/stderr"
      bad = 1
    }
    function inspect(block, unchecked) {
      gsub(/\\[ \t]*\n[ \t]*/, " ", block)
      if (block ~ /(^|\n)[ \t]*(sudo[ \t]+)?nix[ \t]+[^\n;|]*run[ \t]+[^\n;|]*github:nix-community\/disko([#"\047[:space:]]|$)/) {
        print FILENAME ": nix run uses a disko flake without a ref" > "/dev/stderr"
        bad = 1
      }
      # Only excuse a mutable archive when its own fetch specifies the hash.
      unchecked = block
      if (gsub(hashed_fetch, "", unchecked)) pinned = 1
      if (unchecked ~ /disko\/archive\/(refs\/heads\/)?master[.]tar[.]gz/) {
        print FILENAME ": unpinned disko master archive" > "/dev/stderr"
        bad = 1
      }
      if (block ~ ("github:nix-community/disko(/(" ref ")|[?&](rev|ref)=(refs/tags/)?(" ref "))" endref) ||
          block ~ ("github[.]com/nix-community/disko/archive/(refs/tags/)?(" ref ")[.](tar[.]gz|zip)" endref) ||
          (disko_locked && block ~ /(^|[^[:alnum:]_-])disko([^[:alnum:]_-]|$)/ && block ~ /flake[.]lock/)) pinned = 1
      if (block ~ /(^|[^[:alnum:]_-])nix[[:space:]]+(flake[[:space:]]+check|develop)([^[:alnum:]_-]|$)/) dev = 1
    }
    BEGIN {
      ref = "[[:xdigit:]]{40}|v?[0-9]+[.][0-9]+([.][0-9]+)?([-+][[:alnum:].-]+)?"
      endref = "([^[:alnum:]_./-]|$)"
      url = "url[[:space:]]*=[[:space:]]*\"https://github[.]com/nix-community/disko/"
      hash = "(sha256|hash)[[:space:]]*=[[:space:]]*\"(sha256-[A-Za-z0-9+/]{43}=|[0-9a-z]{52}|[[:xdigit:]]{64})\""
      fetch = "fetchTarball[[:space:]]*[{][^{}]*"
      hashed_fetch = fetch "(" url "[^{}]*" hash "|" hash "[^{}]*" url ")[^{}]*[}]"
    }
    /nixos-23[.]11/ { violation("stale NixOS 23.11 ISO reference") }
    /raw[.]githubusercontent[.]com\/[^\/[:space:]]+\/[^\/[:space:]]+\/(refs\/heads\/)?main\// {
      violation("mutable raw GitHub main URL")
    }
    /^[[:space:]]*$/ { inspect(paragraph); paragraph = ""; next }
    { paragraph = paragraph $0 "\n" }
    END {
      inspect(paragraph)
      if (!pinned) { print FILENAME ": missing disko pin or lock-backed instructions" > "/dev/stderr"; bad = 1 }
      if (!dev) { print FILENAME ": missing nix flake check or nix develop" > "/dev/stderr"; bad = 1 }
      exit bad
    }
  ' README.md; then bad=1; fi

  (( bad == 0 )) || return 1
  pass 'runbook and README hygiene: typed options, current install references, pinned disko, and verification entry point'
}

check 'runbook and README hygiene' runbook_and_readme_hygiene
check 'flake checks and devShell wiring' flake_checks_and_devshell
check 'fleet-invariants flake check' fleet_invariants_flake_check
check 'verify-nixos-config skill structure' verify_nixos_config_skill
check 'Fleet module default-off invariant' default_off
check 'fleet.host override registry' host_toggle_registry
check 'checked-in Fleet host opt-ins' checked_in_toggles
check 'path guard' guard_test
check 'Ed25519 grammar' nix_keys
check 'hub providers' provider_config
check 'hub credential paths' credential_paths
check 'hub artifact prerequisite' artifact_requires_git
check 'Git service assertions and wiring' git_service_contract
check 'amd-ws artifact and repo wiring' amd_artifacts_wiring
check 'repo-workspace principal separation' repo_principal_separation
check 'mkFleetSocket constructor' mk_fleet_socket_contract
check 'Git service socket hardening' git_socket_hardening
check 'Git service backlog option' git_backlog_bounds
check 'Fleet Accept=true socket invariant' fleet_socket_invariant
check 'dedicated operator user (default)' dedicated_disabled default
check 'dedicated operator user (explicit false)' dedicated_disabled off
check 'dedicated operator user (without recycler)' dedicated_launcher standalone 1
check 'dedicated operator user (with recycler)' dedicated_launcher recycler 0
check 'dedicated operator user (UID bounds)' dedicated_bounds
check 'dedicated operator user (amd-ws)' amd_operator
check 'dedicated operator user (amd-ws wrapper)' amd_operator_wrapper
check 'dedicated operator user (amd-ws sudo)' amd_operator_sudo
check 'host assertions' assertions
check 'pi-config-compat' pi_config_compat
check 'pi-config-compat consumers' pi_config_compat_consumers
for state in 000 001 010 011 100 101 110 111; do
  check "toggle state $state" config_state "${state:0:1}" "${state:1:1}" "${state:2:1}"
  if [[ -n $old_pi ]]; then check "old input state $state" old_assertions "$state"; fi
done
check 'amd-ws recycler compatibility gates' recycle_toggle
if [[ -n $current_pi && -f $current_pi/fleet/recycler/main.ts ]] &&
  grep -Fq 'FLEET_RECYCLER_RESTART_SOCKET' "$current_pi/fleet/recycler/main.ts"; then
  check 'amd-ws recycler enabled' recycle_enabled
else
  missing 'recycler enable-success case (set FLEET_PI_CONFIG to a socket-capable checkout)'
fi
check 'workspace off (Linux only)' workspace_off 0
check 'workspace off (with tlamini)' workspace_off 1
if [[ -n $current_pi && -f $current_pi/agent/lib/fleet-protocol/tool-catalog.ts ]]; then
  check 'checked-in workspace profile' workspace_checked_in
  check 'workspace on, never on tlamini' workspace_on
  check 'workspace prerequisite assertions' workspace_gates
  if [[ -n $bun_bin ]]; then check 'workspace real worker parser' workspace_parser; fi
else
  missing 'current pi-config workspace catalog (set FLEET_PI_CONFIG)'
fi
if [[ -n $current_pi ]]; then check 'amd-ws auto-route outputs' auto_route_outputs; fi
if [[ -n $bun_bin && -n $current_pi && -f $current_pi/fleet/worker-shim/main.ts &&
      -f $current_pi/agent/scripts/bunfig.toml ]]; then
  check 'worker shim CLI flags across repositories' worker_shim_cli
else
  missing 'worker shim CLI contract prerequisites (Bun and a current FLEET_PI_CONFIG checkout)'
fi
check 'amd-ws auto-route prerequisites' auto_route_gates
if [[ -n $bun_bin && -n $current_pi ]]; then
  matrix_ready=true
  for state in 000 001 010 011 100 101 110 111; do
    if [[ ! -s $T/config-$state.json ]]; then matrix_ready=false; break; fi
  done
  if [[ $matrix_ready == true ]]; then check 'runtime parsers' parse_runtime
  else skip 'runtime parsers (toggle matrix did not produce all JSON artifacts)'; fi
fi
check 'launchd capture probe & fixture schema' launchd_capture_contract
stubbed_mac_checks=()
check_stubbed_mac() {
  stubbed_mac_checks+=("$1")
  check "$@"
}
prior_failures=$failures
check 'Darwin hub worker key preflight' darwin_hub_key
check 'generate Fleet script artifacts' artifacts
if (( failures == prior_failures )); then
  check 'worker SSH keys' worker_keys
  make_dispatcher
  check 'bash syntax' static_scripts
  if [[ -n $shellcheck_bin ]]; then check ShellCheck check_shellcheck; fi
  if [[ -n $sshd_bin ]]; then check sshd ssh_config; fi
  if [[ -n $flock_bin ]]; then
    check_stubbed_mac 'concurrent reset' concurrency
    check_stubbed_mac 'reset refusals' reset_refusals
    check_stubbed_mac 'reset failures' reset_failures
    check_stubbed_mac 'reset launchd proof refusals' reset_launch_proof_failures
    check_stubbed_mac 'reset late rechecks' reset_rechecks
    check_stubbed_mac 'reset success and rerun' reset_success
    check_stubbed_mac 'reset launchd fixture replay' reset_launchd_fixture_replay
  fi
  check_stubbed_mac 'forced wrapper' wrapper
  check_stubbed_mac 'activation' activation
else
  blocked=('worker SSH keys' 'bash syntax' 'forced wrapper' activation)
  if [[ -n $shellcheck_bin ]]; then blocked+=(ShellCheck); fi
  if [[ -n $sshd_bin ]]; then blocked+=(sshd); fi
  if [[ -n $flock_bin ]]; then
    blocked+=('concurrent reset' 'reset refusals' 'reset failures' 'reset launchd proof refusals' 'reset late rechecks' 'reset success and rerun' 'reset launchd fixture replay')
  fi
  for label in "${blocked[@]}"; do skip "$label (script artifact generation failed)"; done
fi
report_skips
if [[ $test_os != Darwin ]]; then
  printf '%s\n' 'Stubbed (off-macOS, not verified on real launchd):'
  if (( ${#stubbed_mac_checks[@]} )); then
    printf '  - %s\n' "${stubbed_mac_checks[@]}"
  else
    printf '%s\n' '  - no macOS check groups ran'
  fi
  # JSON-quote provenance before emitting fixture-supplied text to a terminal.
  if ! provenance=$(jq -sea 'if length == 1 then .[0].provenance | select(type == "string" and length > 0) else empty end' \
    "$launchd_transcripts" 2>/dev/null); then
    provenance='unavailable (fixture missing or invalid)'
  fi
  printf '  - fixture provenance: %s\n' "$provenance"
fi
printf 'Fleet: %d check groups, %d failures, %d skips, %ds\n' \
  "$checks" "$failures" "$(if [[ -f $T/skipped ]]; then wc -l < "$T/skipped"; else echo 0; fi)" "$SECONDS"
(( failures == 0 ))
