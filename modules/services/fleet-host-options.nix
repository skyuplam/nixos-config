# Fleet hub features that each host turns on for itself. All default to off.
{lib, ...}: let
  inherit (import ../../lib/fleet-common.nix {inherit lib;}) fleetHostOptionNames;
  hostOptions = {
    copilot = lib.mkEnableOption "the Copilot upstream for the Fleet LLM proxy";
    tlamini = lib.mkEnableOption "the `tlamini` canary worker on the Fleet hub";
    autoRecycle = lib.mkEnableOption "automatic recycling of `fleet-linux`";
    workspaceTools = lib.mkEnableOption "workspace tools for `fleet-linux`";
    autoRoute = lib.mkEnableOption "automatic routing to `fleet-linux`";
    artifacts = lib.mkEnableOption "isolated artifact staging via `fleet-git-service`";
    windowsWorker = lib.mkEnableOption "the shareless `fleet-windows` worker on the Fleet hub";
    windowsWorkspaceTools = lib.mkEnableOption "workspace tools for `fleet-windows`";
    darwinWorker = lib.mkEnableOption "unattended macOS Tart VM Fleet worker on tlamini (via local proxy unit)";
    darwinWorkspaceTools = lib.mkEnableOption "workspace tools for the shareless `fleet-darwin` Tart VM worker on `tlamini`";
    multiwireProxy = lib.mkEnableOption "multi-wire Copilot models (openai-responses and openai-completions) on the Fleet LLM proxy";
    linuxWorker2 = lib.mkEnableOption "second shareless Linux microVM Fleet worker (`fleet-linux-2`) with templated recycler and 6 proxy streams";
    restoreEpochGuard = lib.mkEnableOption "external restore-epoch guard on fleet-hub (remains active when rolling back decisionRecords)";
    decisionRecords = lib.mkEnableOption "native Rust FIDO2 + ML-DSA-65 decision verification on fleet-hub";
    persistentPins = lib.mkEnableOption "persistent goal bundle pins (FLEET_PIN_DIR) on fleet-hub";
    orchestrator = lib.mkEnableOption "the Fleet goal orchestrator daemon (`fleet-orchestrator`)";
    fvVerifier = lib.mkEnableOption "the isolated FV verifier VM helper and its fleet-hub client";
    rustVerifierVm = lib.mkEnableOption "the `fleet-rust-verifier` microVM worker (`rust-verifier-vm`) with its templated recycler";
  };
in
  assert builtins.sort builtins.lessThan (builtins.attrNames hostOptions)
  == builtins.sort builtins.lessThan fleetHostOptionNames; {
    options.fleet.host = hostOptions;
  }
