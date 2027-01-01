# Fleet capabilities of a pi-config input. A boolean in its `fleetCapabilities`
# output is authoritative; a capability it does not declare is detected from
# the source tree of older revisions.
{
  lib,
  piConfig,
}: let
  inherit (import ./fleet-common.nix {inherit lib;}) capabilityNames;

  declared =
    if builtins.isAttrs piConfig && piConfig ? fleetCapabilities
    then
      if builtins.isAttrs piConfig.fleetCapabilities
      then piConfig.fleetCapabilities
      else throw "pi-config: fleetCapabilities must be an attribute set."
    else {};

  capability = name: probe:
    if builtins.hasAttr name declared
    then
      if builtins.isBool declared.${name}
      then declared.${name}
      else throw "pi-config: fleetCapabilities.${name} must be a boolean."
    else probe;

  hasFile = file: builtins.pathExists "${piConfig}/${file}";
  fileMentions = file: text:
    hasFile file && lib.hasInfix text (builtins.readFile "${piConfig}/${file}");

  # The body of the `darwin-shareless-vm` entry in the hub's profile table, up to
  # its first `}`, so that another profile's `allowWorkspaceTools: true` never
  # counts. Empty unless the file has exactly one such entry.
  darwinProfile = let
    file = "fleet/hub/profile-policy.ts";
    parts = lib.splitString "'darwin-shareless-vm': Object.freeze({" (builtins.readFile "${piConfig}/${file}");
  in
    if hasFile file && builtins.length parts == 2
    then builtins.head (lib.splitString "}" (lib.last parts))
    else "";

  caps = {
    llmProxy = capability "llmProxy" (hasFile "fleet/llm-proxy/io.ts");
    recyclerSocket = capability "recyclerSocket" (fileMentions "fleet/recycler/main.ts" "FLEET_RECYCLER_RESTART_SOCKET");
    toolCatalog = capability "toolCatalog" (hasFile "agent/lib/fleet-protocol/tool-catalog.ts");
    autoRouteDailyLimit = capability "autoRouteDailyLimit" (fileMentions "fleet/hub/route.ts" "maxTasksPer24h");
    gitService = capability "gitService" (hasFile "fleet/git-service/main.ts");
    perWorkerRecyclerUids = capability "perWorkerRecyclerUids" (fileMentions "fleet/hub/main.ts" "FLEET_RECYCLER_UIDS");
    windowsWorker = capability "windowsWorker" (
      fileMentions "fleet/hub/main.ts" "FLEET_RECYCLER_UNITS"
      && fileMentions "fleet/hub/main.ts" "FLEET_RECYCLER_UIDS"
      && (fileMentions "fleet/hub/route.ts" "windows-shareless-vm" || fileMentions "fleet/hub/profile-policy.ts" "windows-shareless-vm")
      && builtins.isAttrs piConfig
      && piConfig ? lib
      && builtins.isAttrs piConfig.lib
      && piConfig.lib ? mkFleetWindowsRuntime
    );
    # Hub and shim markers are paired per source layout, without and with the
    # hub's profile policy table: `platform === 'win32'` alone proves nothing.
    windowsTools = capability "windowsTools" (
      (
        fileMentions "fleet/hub/hub.ts" "profile !== 'windows-shareless-vm'"
        && fileMentions "fleet/worker-shim/shim.ts" "platform !== 'win32'"
      )
      || (
        fileMentions "fleet/hub/hub.ts" "windows-shareless-vm"
        && fileMentions "fleet/hub/hub.ts" "allowsWorkspaceTools: true"
        && fileMentions "fleet/worker-shim/shim.ts" "platform === 'win32'"
      )
      || (
        fileMentions "fleet/hub/profile-policy.ts" "windows-shareless-vm"
        && fileMentions "fleet/hub/profile-policy.ts" "allowWorkspaceTools: true"
        && fileMentions "fleet/worker-shim/shim.ts" "platform === 'win32'"
      )
    );
    darwinWorker = capability "darwinWorker" (
      (fileMentions "fleet/hub/route.ts" "darwin-shareless-vm" || fileMentions "fleet/hub/profile-policy.ts" "darwin-shareless-vm")
      && fileMentions "fleet/recycler/systemd.ts" "sandboxvm-fleet-darwin.service"
      && fileMentions "agent/lib/fleet-protocol/validate.ts" "mountPolicy"
      && builtins.isAttrs piConfig
      && piConfig ? lib
      && builtins.isAttrs piConfig.lib
      && piConfig.lib ? mkFleetDarwinRuntime
    );
    darwinTools = capability "darwinTools" (
      lib.hasInfix "allowWorkspaceTools: true" darwinProfile
      && !(lib.hasInfix "allowWorkspaceTools: false" darwinProfile)
      && fileMentions "fleet/worker-shim/shim.ts" "darwinVm === 'tools-allowed'"
    );
    # Rollout flags have no source markers: off unless declared.
    roleCeilings = capability "roleCeilings" false;
    protocolV3 = capability "protocolV3" false;
    restoreEpochGuard = capability "restoreEpochGuard" false;
    decisionRecords = capability "decisionRecords" false;
    persistentPins = capability "persistentPins" false;
    recyclerTemplate = capability "recyclerTemplate" false;
    multiwireProxy = capability "multiwireProxy" false;
    fvVerifier = capability "fvVerifier" false;
    orchestrator = capability "orchestrator" false;
  };
in
  assert builtins.sort builtins.lessThan (builtins.attrNames caps)
  == builtins.sort builtins.lessThan capabilityNames; caps
