# Fleet capabilities of a pi-config input. A boolean in its `fleetCapabilities`
# output is authoritative; a capability it does not declare is detected from
# the source tree of older revisions.
{
  lib,
  piConfig,
}: let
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
in {
  llmProxy = capability "llmProxy" (hasFile "fleet/llm-proxy/io.ts");
  recyclerSocket = capability "recyclerSocket" (fileMentions "fleet/recycler/main.ts" "FLEET_RECYCLER_RESTART_SOCKET");
  toolCatalog = capability "toolCatalog" (hasFile "agent/lib/fleet-protocol/tool-catalog.ts");
  autoRouteDailyLimit = capability "autoRouteDailyLimit" (fileMentions "fleet/hub/route.ts" "maxTasksPer24h");
  gitService = capability "gitService" (hasFile "fleet/git-service/main.ts");
  perWorkerRecyclerUids = capability "perWorkerRecyclerUids" (fileMentions "fleet/hub/main.ts" "FLEET_RECYCLER_UIDS");
  windowsWorker = capability "windowsWorker" (
    fileMentions "fleet/hub/main.ts" "FLEET_RECYCLER_UNITS"
    && fileMentions "fleet/hub/main.ts" "FLEET_RECYCLER_UIDS"
    && fileMentions "fleet/hub/route.ts" "windows-shareless-vm"
    && builtins.isAttrs piConfig
    && piConfig ? lib
    && builtins.isAttrs piConfig.lib
    && piConfig.lib ? mkFleetWindowsRuntime
  );
  windowsTools = capability "windowsTools" (
    fileMentions "fleet/hub/hub.ts" "profile !== 'windows-shareless-vm'"
    && fileMentions "fleet/worker-shim/shim.ts" "platform !== 'win32'"
  );
}
