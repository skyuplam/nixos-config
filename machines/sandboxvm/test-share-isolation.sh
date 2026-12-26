#!/usr/bin/env bash
set -euo pipefail
export GIT_OPTIONAL_LOCKS=0 LC_ALL=C

if [[ -n ${CI:-} ]]; then : "${REQUIRE_STRACE=1}"; fi

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
REPO_ROOT=$(pwd -P)
readonly REPO_ROOT
source "$REPO_ROOT/machines/sandboxvm/test-lib.sh"
require_non_root
init_test_workspace sandboxvm-share-test 1

nix_test() { NIX_PATH='' nix --extra-experimental-features 'nix-command flakes' "$@"; }

# Run independent contract checks in subshells with errexit still active.
check_contract() {
  ( "$@" ) &
  local child=$!
  if ! wait "$child"; then
    printf 'FAIL: contract check %s\n' "$1" >&2
    : > "$T/contract-failed"
  fi
}

# Treat the selected lockfile nodes as data. Validate the entire document
# before producing any Nix source (JSON quoting alone does not stop ${...}).
render_fixture_inputs() {
  jq -ers '
    def ident: type == "string" and test("\\A[A-Za-z][A-Za-z0-9_-]*\\z");
    def safe_string: type == "string" and test("\\A[A-Za-z0-9._/@:+-]+\\z");
    def originals:
      (if .type == "github" then ["owner", "repo", "ref", "rev", "dir", "host"]
       elif .type == "git" then ["url", "ref", "rev", "dir"]
       elif .type == "tarball" then ["url", "dir"]
       else [] end) as $fields
      | ($fields | length) > 0
        and all(to_entries[]; .key as $key
          | if $key == "flake" then (.value | type == "boolean")
            elif $key == "type" or ($fields | index($key)) != null then (.value | safe_string)
            else false end);
    def node_inputs($nodes; $root):
      type == "object" and all(to_entries[]; (.key | ident) and (.value
        | if type == "array" then length > 0 and all(.[]; ident)
          else ident and (. as $ref | $ref != $root and ($nodes | has($ref))) end));
    def valid_lock:
      .nodes as $nodes | .root as $root
      | ($root | ident) and ($nodes | type == "object")
        and ($nodes | has($root))
        and ($nodes[$root].inputs | type == "object" and length > 0 and all(.[]; type == "string"))
        and all($nodes | to_entries[]; .key as $name
          | ($name | ident) and (.value | type == "object"
            and (if $name == $root then (has("original") | not) else (.original | type == "object" and originals) end)
            and (if has("inputs") then (.inputs | node_inputs($nodes; $root)) else true end)));
    if length != 1 or (.[0] | valid_lock | not) then error("invalid fixture lockfile") else .[0] end
    | .nodes as $nodes
    | $nodes[.root].inputs | to_entries[]
    | (.key | @json) as $name | $nodes[.value] as $node
    | ($node.original | to_entries[] | "    \($name).\(.key | @json) = \(.value | @json);"),
      ($node.inputs // {} | to_entries[] | select(.value | type == "array")
       | "    \($name).inputs.\(.key | @json).follows = \(.value | join("/") | @json);")
  ' -- "$1"
}

test_fixture_inputs() (
  local tmp=$T/renderer fixture=$T/renderer/valid.lock
  mkdir -- "$tmp"
  cat > "$fixture" <<'JSON'
{
  "root": "root",
  "nodes": {
    "root": {"inputs": {"alpha": "alpha_1", "beta": "beta"}},
    "alpha_1": {"original": {"type": "github", "owner": "fixture", "repo": "alpha"}},
    "beta": {
      "original": {"type": "git", "url": "https://example.invalid/beta.git", "flake": false},
      "inputs": {"dep": ["alpha", "nested-name"]}
    }
  }
}
JSON
  cat > "$tmp/expected" <<'NIX'
    "alpha"."type" = "github";
    "alpha"."owner" = "fixture";
    "alpha"."repo" = "alpha";
    "beta"."type" = "git";
    "beta"."url" = "https://example.invalid/beta.git";
    "beta"."flake" = false;
    "beta".inputs."dep".follows = "alpha/nested-name";
NIX
  render_fixture_inputs "$fixture" > "$tmp/rendered" || fail 'renderer rejected the valid fixture'
  cmp -s -- "$tmp/expected" "$tmp/rendered" || fail 'renderer did not emit the expected fixture inputs'

  reject_lock() {
    local label=$1
    shift
    jq "$@" "$fixture" > "$tmp/invalid.lock" || fail "cannot construct renderer fixture: $label"
    if render_fixture_inputs "$tmp/invalid.lock" > "$tmp/rendered" 2> "$tmp/error"; then
      fail "renderer accepted $label"
    fi
    [[ ! -s $tmp/rendered ]] || fail "renderer emitted partial Nix syntax for $label"
  }
  # Inert interpolation marker: these cases are fed only to jq, never to Nix.
  local field bad marker='${fixture_marker}'
  for field in owner ref; do
    reject_lock "interpolation in $field" --arg field "$field" --arg marker "$marker" \
      '.nodes.alpha_1.original[$field] = $marker'
  done
  reject_lock 'interpolation in url' --arg marker "$marker" '.nodes.beta.original.url += $marker'
  reject_lock 'invalid original key' '.nodes.beta.original["foo = \"bar\"; evil"] = "value"'
  reject_lock 'unknown original key' '.nodes.beta.original.unknown = "value"'
  reject_lock 'github-only key on git' '.nodes.beta.original.owner = "fixture"'
  reject_lock 'invalid lock node name' '.nodes["bad node"] = .nodes.beta'
  reject_lock 'invalid top-level input name' '.nodes.root.inputs["bad input"] = "beta"'
  reject_lock 'top-level input pointing back to root' '.nodes.root.inputs.badref = "root"'
  reject_lock 'invalid follows key' '.nodes.beta.inputs["bad key"] = ["alpha"]'
  reject_lock 'invalid follows segment' '.nodes.beta.inputs.dep += ["bad/segment"]'
  reject_lock 'trailing newline in original value' '.nodes.beta.original.url += "\n"'
  for bad in '$' '{' '}' '"' '\' "'" '`' ' ' $'\t' $'\x1b'; do
    reject_lock 'forbidden character in original value' --arg bad "$bad" '.nodes.beta.original.url += $bad'
  done
  reject_lock 'wrong scalar type' '.nodes.beta.original.flake = "false"'
  pass 'fixture input renderer accepts the safe grammar; rejects unsafe keys and values without emitting Nix source'
)

test_nix_assertions() (
  local tmp=$T/nix fixture=$T/nix/fixture runtime=$T/runtime
  mkdir -p -- "$tmp"
  # Build a small evaluation flake from the public inputs pinned by this repo.
  # Neither evaluation nor the guard build reads or fetches real nix-secrets.
  mkdir -- "$fixture"
  printf '{}\n' > "$fixture/secrets.yaml"
  # Retain the five public inputs and their transitive lock nodes (including follows).
  jq -e --argjson names '["nixpkgs", "microvm", "sops-nix", "pi-agent", "playwright"]' '
    def reachable($nodes): ., ($nodes[.].inputs // {} | .[] | strings | reachable($nodes));
    .nodes[.root].inputs |= with_entries(select(.key as $name | $names | index($name)))
    | . as $lock
    | [$lock.root | reachable($lock.nodes)] as $keep
    | .nodes |= with_entries(select(.key as $name | $keep | index($name)))
  ' flake.lock > "$fixture/flake.lock" || fail 'jq could not parse or filter flake.lock'
  render_fixture_inputs "$fixture/flake.lock" > "$tmp/inputs.nix" 2> /dev/null \
    || fail 'jq could not validate and render inputs from the filtered flake.lock'
  {
    printf '{\n  inputs = {\n'
    cat -- "$tmp/inputs.nix"
    printf '  };\n'
    cat <<'NIX'
  outputs = flakeInputs@{ nixpkgs, ... }: let
    root = builtins.getEnv "SANDBOXVM_TEST_REPO";
    run = builtins.getEnv "SANDBOXVM_TEST_PATHS";
    linux = {
      name = "linux-agent"; tap = "tap-linux"; mac = "02:00:00:00:00:01";
      bridge = "br-sandbox"; subnet = "10.42.0.0/24"; hostAddress = "10.42.0.1";
      prefixLength = 24; egressInterface = "eth0"; guestAddress = "10.42.0.2";
      vcpu = 2; memoryMiB = 1024;
      sshHostPublicKey = "ssh-ed25519 Zml4dHVyZS1saW51eA==";
      authorizedKey = "ssh-ed25519 Zml4dHVyZS1hdXRob3JpemVk";
      agentUid = 1000; agentGid = 1000; vsockCid = 3;
      varDiskMiB = 1024; workDiskMiB = 1024; nixStoreMiB = 1024;
      inputDir = "${run}/linux-input"; piDir = "${run}/linux-pi"; gcloudDir = "${run}/linux-gcloud";
    };
    inherit (nixpkgs) lib;
    owner = lib.toInt (builtins.getEnv "SANDBOXVM_TEST_UID");
    winNoOwner = {
      name = "win-agent"; id = "win-agent"; tap = "tap-win"; mac = "02:00:00:00:00:02";
      guestAddress = "10.42.0.3"; vcpu = 2; memoryMiB = 2048;
      sshHostPublicKey = "ssh-ed25519 Zml4dHVyZS13aW5kb3dz";
      inputDir = "${run}/win-input"; piDir = "${run}/win-pi-parent/pi"; gcloudDir = "${run}/win-gcloud";
    };
    win = winNoOwner // { piOwnerUid = owner; };
    secondWindows = {
      os = "windows"; id = "win-other"; tap = "tap-other"; mac = "02:00:00:00:00:03";
      guestAddress = "10.42.0.4"; vcpu = 2; memoryMiB = 2048;
      sshHostPublicKey = "ssh-ed25519 Zml4dHVyZS13aW4tb3RoZXI=";
      sshHostKeySecret = "win-other-key";
      inputDir = "${run}/other-input"; piDir = "${run}/other-pi"; gcloudDir = win.gcloudDir;
    };
    evaluateWithInputs = extraInputs: linuxOverrides: windows: extraModule: (lib.nixosSystem {
      system = builtins.currentSystem;
      specialArgs.inputs = flakeInputs // extraInputs // {
        nix-secrets = { sandboxvm = linux // linuxOverrides; sandboxvmWindows = windows; };
      };
      modules = [
        (root + "/machines/sandboxvm")
        flakeInputs.sops-nix.nixosModules.sops
        extraModule
        ({ ... }: {
          nixpkgs.overlays = [(_final: prev: { pi = flakeInputs.pi-agent.packages.${prev.stdenv.hostPlatform.system}.default; })];
          sops.defaultSopsFile = ./secrets.yaml;
          sops.age.keyFile = "/dev/null";
          fileSystems."/" = { device = "/dev/null"; fsType = "ext4"; };
          boot.loader.grub.enable = false;
          system.stateVersion = "25.05";
        })
      ];
    }).config;
    evaluateWith = evaluateWithInputs {};
    evaluate = linuxOverrides: windows: evaluateWith linuxOverrides windows {};
    withSecond = overrides: evaluateWith {} win ({options, ...}: {
      # Supply the fixture UID as soon as the option exists without making
      # all other scenarios unevaluable against the pre-change baseline.
      sandboxvm.vms.win-other = secondWindows // overrides // lib.optionalAttrs
        ((options.sandboxvm.vms.type.getSubOptions ["sandboxvm" "vms" "<name>"]).windows ? piOwnerUid)
        { windows.piOwnerUid = owner; };
    });
    secondLinuxModule = overrides: {
      sandboxvm.vms.linux-other = {
        os = "nixos"; tap = "tap-linux2"; mac = "02:00:00:00:00:04";
        guestAddress = "10.42.0.4";
        inherit (linux) vcpu memoryMiB;
        sshHostPublicKey = "ssh-ed25519 Zml4dHVyZS1saW51eC1vdGhlcg==";
        inputDir = "${run}/linux2-input"; piDir = "${run}/linux2-pi"; gcloudDir = "${run}/linux2-gcloud";
        nixos = { inherit (linux) authorizedKey agentUid agentGid varDiskMiB workDiskMiB nixStoreMiB; vsockCid = 4; };
      } // overrides;
    };
    withSecondLinux = overrides: evaluateWith {} win (secondLinuxModule overrides);
    failed = cfg: map (v: v.message) (builtins.filter (v: !v.assertion) cfg.assertions);
    leanFixture = nixpkgs.legacyPackages.x86_64-linux.writeText "lean-toolchain-fixture" "fixture";
    leanInputs.pi-config.packages.x86_64-linux.lean-toolchain = leanFixture;
    leanMissingPackage.pi-config.packages.x86_64-linux = {};
    enableLean = enabled: { sandboxvm.vms.linux-agent.nixos.enableLean = enabled; };
    leanDefault = evaluateWithInputs leanInputs {} win {};
    leanOff = evaluateWithInputs leanInputs {} win (enableLean false);
    leanOn = evaluateWithInputs leanInputs {} win (lib.recursiveUpdate (enableLean true) (secondLinuxModule {}));
    guestPackages = cfg: name: map (p: p.drvPath) cfg.microvm.vms.${name}.config.config.environment.systemPackages;
    leanGuest = cfg: { assertions = failed cfg; packages = guestPackages cfg "linux-agent"; };
    good = evaluate {} win;
    winSharedInput = win // { inputDir = linux.inputDir; };
    sharedInput = evaluate {} winSharedInput;
    sharedGcloud = evaluate {} (win // { gcloudDir = linux.gcloudDir; });
    prefixSibling = evaluate {} (win // { piDir = "${run}/win-input2"; });
    # The same overlapping writable inputs fail when the Windows guest is
    # present (negative.linuxInputUnderLinuxPi); Linux-only must still work.
    linuxOnly = evaluate { inputDir = "${linux.piDir}/input"; } null;
    shareService = cfg: share: cfg.systemd.services."sandboxvm-win-agent-virtiofsd-${share}".serviceConfig;
    linuxUnit = good.systemd.services."microvm-virtiofsd@linux-agent" or {};
    hostGuards = cfg: builtins.filter (p: nixpkgs.lib.getName p == "sandboxvm-win-check-pi") cfg.environment.systemPackages;
    hostGuardInfo = p: { drv = p.drvPath; executable = lib.getExe p; };
    linuxVirtiofsd = cfg: let
      vm = cfg.microvm.vms.linux-agent.config.config.microvm;
    in {
      drv = vm.virtiofsd.package.drvPath;
      executable = "${vm.virtiofsd.package}/bin/virtiofsd";
      wrapperConfigured = vm.virtiofsd.package.drvPath != vm.vmHostPackages.virtiofsd.drvPath;
    };
    pinnedGitleaks = nixpkgs.legacyPackages.${builtins.currentSystem}.gitleaks.drvPath;
    hasGitleaks = cfg: builtins.any (p: (p.drvPath or null) == pinnedGitleaks) cfg.environment.systemPackages;
  in {
    checksForTest = {
      lean = {
        fixture = leanFixture.drvPath;
        default = leanGuest leanDefault;
        off = leanGuest leanOff;
        on = leanGuest leanOn;
        secondPackages = guestPackages leanOn "linux-other";
        # Read only host assertions: forcing the guest packages would need the missing input.
        noInput = failed (evaluateWith {} win (enableLean true));
        noPackage = failed (evaluateWithInputs leanMissingPackage {} win (enableLean true));
      };
      hasGitleaks = hasGitleaks good;
      hasShareIsolationCheck = good.sandboxvm ? mkShareIsolationCheck;
      failedAssertions = failed good;
      sharedGcloudFailedAssertions = failed sharedGcloud;
      sharedInput = {
        failedAssertions = failed sharedInput;
        linuxVirtiofsd = linuxVirtiofsd sharedInput;
        windowsInput = (shareService sharedInput "input").ExecStart;
      };
      twoLinuxDisjoint = failed (withSecondLinux {});
      inherit (good.sandboxvm) guestWritableDirs trustedPiDirs readOnlyShareDirs;
      inherit (good.systemd.tmpfiles) rules;
      guard = {
        drv = good.sandboxvm.shareIsolationScript.drvPath;
        executable = "${good.sandboxvm.shareIsolationScript}/bin/sandboxvm-check-share-isolation";
      };
      hostGuards = map hostGuardInfo (hostGuards good);
      wrongUidHostGuards = map hostGuardInfo (hostGuards (evaluate {} (win // { piOwnerUid = owner + 1; })));
      inherit owner;
      inherit (good.sandboxvm) pinnedShareDir;
      linuxVirtiofsd = linuxVirtiofsd good;
      multiWindowsSharedGcloud = failed (withSecond {});
      windowsShares = builtins.listToAttrs (map (share: let
        service = shareService good share;
      in {
        name = share;
        value = {
          inherit (service) ExecStart PrivateTmp;
          post = toString service.ExecStartPost;
          postDrvs = builtins.attrNames (builtins.getContext (toString service.ExecStartPost));
          pre = nixpkgs.lib.toList (service.ExecStartPre or []);
          writable = service.ReadWritePaths or [];
        };
      }) ["pi" "input" "gcloud" "hostkey"]);
      linuxSharePre = lib.toList ((linuxUnit.serviceConfig or {}).ExecStartPre or []);
      hostKeyRuntimeDirs = {
        linux = good.systemd.services.pi-agent-ssh-host-key.serviceConfig.RuntimeDirectory;
        windows = good.systemd.services.win-agent-ssh-host-key.serviceConfig.RuntimeDirectory;
      };
      prefixSiblingFailedAssertions = failed prefixSibling;
      inherit (good.sandboxvm) shareIsolationLockDir;
      linuxOnly = {
        virtiofsd = linuxVirtiofsd linuxOnly;
        hostGuardCount = builtins.length (hostGuards linuxOnly);
        hasGitleaks = hasGitleaks linuxOnly;
        hasLinuxGuest = linuxOnly.microvm.vms ? linux-agent;
        inherit (linuxOnly.sandboxvm) trustedPiDirs;
        inherit (linuxOnly.systemd.tmpfiles) rules;
        pre = linuxOnly.systemd.services."microvm-virtiofsd@linux-agent".serviceConfig.ExecStartPre or [];
        failedAssertions = failed linuxOnly;
      };

      negative = {
        omittedPiOwnerUid = failed (evaluate {} winNoOwner);
        overlappingWindowsPi = failed (withSecond { piDir = "${win.piDir}/nested"; });
        winEqualsInput = failed (evaluate {} (win // { piDir = win.inputDir; }));
        winUnderInput = failed (evaluate {} (win // { piDir = "${win.inputDir}/pi"; }));
        inputUnderWin = failed (evaluate {} (win // { inputDir = "${win.piDir}/input"; }));
        duplicatePi = failed (evaluate {} (win // { piDir = linux.piDir; }));
        winUnderLinux = failed (evaluate {} (win // { piDir = "${linux.piDir}/pi"; }));
        winUnderLinuxInput = failed (evaluate {} (win // { piDir = "${linux.inputDir}/pi"; }));
        linuxPiEqualsInput = failed (evaluate { piDir = win.inputDir; } win);
        linuxPiEqualsSharedInput = failed (evaluate { piDir = linux.inputDir; } winSharedInput);
        linuxPiUnderSharedInput = failed (evaluate { piDir = "${linux.inputDir}/pi"; } winSharedInput);
        secondLinuxEqualsPi = failed (withSecondLinux { piDir = linux.piDir; });
        secondLinuxUnderPi = failed (withSecondLinux { piDir = "${linux.piDir}/nested"; });
        winPiEqualsSharedInput = failed (evaluate {} (winSharedInput // { piDir = linux.inputDir; }));
        winPiUnderSharedInput = failed (evaluate {} (winSharedInput // { piDir = "${linux.inputDir}/pi"; }));
        gcloudEqualsSharedInput = failed (evaluate {} (winSharedInput // { gcloudDir = linux.inputDir; }));
        gcloudUnderSharedInput = failed (evaluate {} (winSharedInput // { gcloudDir = "${linux.inputDir}/gcloud"; }));
        hostKeyEqualsSharedInput = failed (evaluate { inputDir = "/run/win-agent-ssh-host-key"; }
          (win // { inputDir = "/run/win-agent-ssh-host-key"; }));
        hostKeyContainsSharedInput = failed (evaluate { inputDir = "/run/win-agent-ssh-host-key/input"; }
          (win // { inputDir = "/run/win-agent-ssh-host-key/input"; }));
        winInputUnderLinuxInput = failed (evaluate {} (win // { inputDir = "${linux.inputDir}/win"; }));
        linuxInputUnderLinuxPi = failed (evaluate { inputDir = "${linux.piDir}/input"; } win);
        linuxGcloudUnderWinPi = failed (evaluate { gcloudDir = "${win.piDir}/gcloud"; } win);
        winGcloudAtWinPi = failed (evaluate {} (win // { gcloudDir = win.piDir; }));
        winGcloudUnderWinPi = failed (evaluate {} (win // { gcloudDir = "${win.piDir}/gcloud"; }));
        winInputUnderGcloud = failed (evaluate {} (win // { inputDir = "${win.gcloudDir}/input"; }));
        linuxInputAtWinHostKey = failed (evaluate { inputDir = "/run/win-agent-ssh-host-key"; } win);
      };
    };
  };
}
NIX
  } > "$fixture/flake.nix"
  local uid
  uid=$(id -u)
  export SANDBOXVM_TEST_REPO=$REPO_ROOT SANDBOXVM_TEST_PATHS=$runtime SANDBOXVM_TEST_UID=$uid
  nix_test eval --impure --no-update-lock-file --json "path:$fixture#checksForTest" > "$tmp/eval.json" \
    || fail 'NixOS evaluation failed'
  jq -e '.lean | .fixture as $lean |
    .default.assertions == [] and .off.assertions == []
    and .default.packages == .off.packages
    and (.default.packages | index($lean) == null)
  ' "$tmp/eval.json" > /dev/null \
    || fail 'enableLean default and explicit false must keep the same guest packages without the fixture toolchain'
  jq -e '.lean | .fixture as $lean |
    .on.assertions == []
    and ([.on.packages[] | select(. == $lean)] == [$lean])
    and ([.on.packages[] | select(. != $lean)] == .default.packages)
  ' "$tmp/eval.json" > /dev/null || fail 'enableLean must add exactly the fixture toolchain to the guest packages'
  jq -e '.lean | .secondPackages == .default.packages' "$tmp/eval.json" > /dev/null \
    || fail 'enableLean changed the second NixOS VM without the option'
  local lean_case
  for lean_case in noInput noPackage; do
    jq -e --arg case "$lean_case" '.lean[$case] |
      length == 1 and (.[0] | contains("linux-agent") and contains("enableLean") and contains("lean-toolchain"))
    ' "$tmp/eval.json" > /dev/null || fail "enableLean $lean_case must have one assertion naming linux-agent, enableLean and lean-toolchain"
  done
  pass 'enableLean (off by default; exact per-VM fixture toolchain; missing input and package refused)'
  jq -e '.failedAssertions == []' "$tmp/eval.json" > /dev/null || fail 'disjoint NixOS configuration has failed assertions'
  jq -e '.sharedGcloudFailedAssertions == []' "$tmp/eval.json" > /dev/null || fail 'Linux and Windows cannot share a disjoint gcloudDir'
  jq -e '.prefixSiblingFailedAssertions == []' "$tmp/eval.json" > /dev/null || fail 'prefix siblings produced NixOS assertion failures'
  jq -e --arg paths "$runtime" '
    (.guestWritableDirs | sort == ([$paths + "/linux-input", $paths + "/win-input", $paths + "/linux-pi"] | sort))
    and (.trustedPiDirs == [$paths + "/win-pi-parent/pi"])
    and ((.readOnlyShareDirs | sort) == ([$paths + "/win-pi-parent/pi", $paths + "/win-gcloud", $paths + "/linux-gcloud",
      "/run/win-agent-ssh-host-key", "/run/pi-agent-ssh-host-key"] | sort))
    and (.shareIsolationLockDir == "/run/sandboxvm-share-isolation")
    and (.rules | index("d /run/sandboxvm-share-isolation 0700 root root -") != null)
  ' "$tmp/eval.json" > /dev/null || fail 'configured writable, read-only, or trusted exports or the isolation tmpfiles rule are wrong'
  jq -e '.hostGuards | length == 1' "$tmp/eval.json" > /dev/null || fail 'Windows host must install sandboxvm-win-check-pi once'
  jq -e '.hasGitleaks == true and .linuxOnly.hasGitleaks == false' "$tmp/eval.json" > /dev/null \
    || fail 'pinned pkgs.gitleaks must be installed for Windows guests only'
  jq -e '.linuxOnly |
      .hasLinuxGuest and .trustedPiDirs == [] and .failedAssertions == [] and .hostGuardCount == 0
      and all(.pre[]; contains("sandboxvm-check-share-isolation") | not)
      and all(.rules[]; test("^\\s*\\S+\\s+/run/sandboxvm-share-isolation(\\s|$)") | not)
  ' "$tmp/eval.json" > /dev/null || fail 'Linux-only host gained Windows isolation wiring or rejected overlapping Linux exports'
  jq -e '.hostKeyRuntimeDirs == {linux: "pi-agent-ssh-host-key", windows: "win-agent-ssh-host-key"}' \
    "$tmp/eval.json" > /dev/null || fail 'host-key units must stage keys in their derived hostKeyShareDir'
  # The fixture paths and all tested flags are simple space-free tokens. Nix
  # can still quote them for systemd; remove a single enclosing quote pair.
  jq -e --arg paths "$runtime" '
    def argv: split(" ") | map(select(length > 0) |
      if (startswith("\"") and endswith("\"")) or (startswith("\u0027") and endswith("\u0027"))
      then .[1:-1] else . end);
    def guard_args($exe; $mode; $targets; $against; $peers):
      . as $args
      | ($args | index("--against")) as $separator
      | (if $mode == "writable" then "--writable-peers" else "--readonly-peers" end) as $peer_flag
      | ($args | index($peer_flag)) as $peer_start
      | $separator != null
        and (if ($peers | length) == 0 then $peer_start == null
             else $peer_start != null and $peer_start > $separator
               and ($args[$peer_start+1:] | sort) == ($peers | sort)
             end)
        and $args[:6] == [$exe, "--lock-file", "/run/sandboxvm-share-isolation/lock", "--mode", $mode, "--target"]
        and ($args[6:$separator] | sort) == ($targets | sort)
        and ($args[$separator+1:($peer_start // ($args | length))] | sort) == ($against | sort);
    def without_owner:
      (index("--require-exclusive-owner")) as $i
      | if $i == null then . else .[:$i] + .[$i+2:] end;
    def win_guard($exe; $share; $mode; $targets; $against; $peers):
      ("/run/sandboxvm-win-agent/virtiofs-" + $share + ".sock") as $socket
      | "/tmp/sandboxvm-pinned-share" as $pin
      | (.ExecStart | argv) as $start
      | ($start | index("--pin-and-exec")) as $p
      | .PrivateTmp == true and (.writable | index("/run/sandboxvm-share-isolation") != null)
        and any(.pre[] | argv; (.[0] | endswith("/rm")) and .[1:] == ["-f", $socket])
        and $p != null and ($start[:$p] | (if $share == "pi" then without_owner else . end) | guard_args($exe; $mode; $targets; $against; $peers))
        and $start[$p:($p + 3)] == ["--pin-and-exec", $pin, "--"]
        and ($start[$p+3] | endswith("/virtiofsd"))
        and ($start[$p+4:] | index("--shared-dir=" + $pin) != null and index("--socket-path=" + $socket) != null)
        and ($start[$p+4:] | (index("--readonly") != null) == ($mode != "writable"))
        and ($share != "pi" or ($start[$p+4:] | index("--cache=never") != null));
    .guard.executable as $exe
    | ($paths + "/win-pi-parent/pi") as $pi
    | ($paths + "/win-input") as $input
    | [$paths + "/linux-input", $paths + "/linux-pi"] as $linux
    | .readOnlyShareDirs as $read_only
    | .guestWritableDirs as $writable
    | [$paths + "/win-gcloud", $paths + "/linux-gcloud", "/run/win-agent-ssh-host-key", "/run/pi-agent-ssh-host-key"] as $pi_peers
    | (.windowsShares.pi | win_guard($exe; "pi"; "trusted"; [$pi]; $writable; $pi_peers))
      and (.windowsShares.input | win_guard($exe; "input"; "writable"; [$input]; $read_only; $linux))
      and (.windowsShares.gcloud | win_guard($exe; "gcloud"; "readonly"; [$paths + "/win-gcloud"]; $writable; [$pi]))
      and (.windowsShares.hostkey | win_guard($exe; "hostkey"; "readonly"; ["/run/win-agent-ssh-host-key"]; $writable; [$pi]))
  ' "$tmp/eval.json" > /dev/null || fail 'Windows share flags, isolation guard arguments/ordering, or lock access are wrong'
  assert_no_linux_precheck() {
    jq -e 'all(.linuxSharePre[]; contains("sandboxvm-check-share-isolation") | not)' "$tmp/eval.json" > /dev/null \
      || fail 'Linux virtiofsd still has a redundant share-isolation ExecStartPre'
    pass 'Linux virtiofsd has no redundant share-isolation ExecStartPre'
  }
  check_contract assert_no_linux_precheck
  assert_nix_failure() {
    jq -e --arg case "$1" --arg expected "$2" '.negative[$case] | index($expected) != null' \
      "$tmp/eval.json" > /dev/null || fail "NixOS assertion missing for $1"
  }
  assert_nix_failure winEqualsInput "sandboxvm: Windows piDir $runtime/win-input overlaps guest-writable directory $runtime/win-input."
  assert_nix_failure winUnderInput "sandboxvm: Windows piDir $runtime/win-input/pi overlaps guest-writable directory $runtime/win-input."
  assert_nix_failure inputUnderWin "sandboxvm: Windows piDir $runtime/win-pi-parent/pi overlaps guest-writable directory $runtime/win-pi-parent/pi/input."
  assert_nix_failure duplicatePi 'sandboxvm: each VM needs its own piDir.'
  assert_nix_failure duplicatePi "sandboxvm: Windows piDir $runtime/linux-pi overlaps guest-writable directory $runtime/linux-pi."
  assert_nix_failure winUnderLinux "sandboxvm: Windows piDir $runtime/linux-pi/pi overlaps guest-writable directory $runtime/linux-pi."
  assert_nix_failure winUnderLinuxInput "sandboxvm: Windows piDir $runtime/linux-input/pi overlaps guest-writable directory $runtime/linux-input."
  assert_writable_overlap() {
    local a=$2 b=$3
    jq -e --arg case "$1" --arg a "$a" --arg b "$b" '
      .negative[$case] | any(. == "sandboxvm: guest-writable directories \($a) and \($b) must not overlap."
                           or . == "sandboxvm: guest-writable directories \($b) and \($a) must not overlap.")
    ' "$tmp/eval.json" > /dev/null || fail "NixOS pairwise writable assertion missing for $1"
  }
  assert_shared_input_accepted() {
    local count
    count=$(jq -er '.sharedInput.failedAssertions | length' "$tmp/eval.json")
    if [[ $count != 0 ]]; then
      if jq -e --arg dir "$runtime/linux-input" '
        .sharedInput.failedAssertions == ["sandboxvm: guest-writable directories \($dir) and \($dir) must not overlap."]
      ' "$tmp/eval.json" > /dev/null; then
        fail 'identical Linux and Windows inputDir rejected by pairwise writable-overlap assertion (expected zero failed assertions)'
      fi
      fail "identical Linux and Windows inputDir produced $count failed assertions (expected zero)"
    fi
    pass 'identical Linux and Windows inputDir evaluates with zero failed assertions'
  }
  assert_windows_shared_input_flag() {
    # The fixture paths are space-free. Limit the search to guard argv, not
    # the virtiofsd argv after the pin-and-exec separator.
    jq -e '
      (.sharedInput.windowsInput | split(" ") | map(select(length > 0) | gsub("^[\"\u0027]|[\"\u0027]$"; ""))) as $args
      | ($args | index("--pin-and-exec")) as $stop
      | $stop != null and ($args[:$stop] | any(. == "--allow-shared-target"))
    ' "$tmp/eval.json" > /dev/null || fail 'shared Windows input unit does not pass --allow-shared-target to the guard'
    pass 'shared Windows input unit passes --allow-shared-target to the guard'
  }
  check_contract assert_shared_input_accepted
  check_contract assert_windows_shared_input_flag
  jq -e '.twoLinuxDisjoint == []' "$tmp/eval.json" > /dev/null || fail 'disjoint configuration with two Linux VMs and one Windows VM has failed assertions'
  assert_writable_overlap linuxPiEqualsInput "$runtime/win-input" "$runtime/win-input"
  assert_writable_overlap linuxPiEqualsSharedInput "$runtime/linux-input" "$runtime/linux-input"
  assert_writable_overlap linuxPiUnderSharedInput "$runtime/linux-input" "$runtime/linux-input/pi"
  assert_nix_failure secondLinuxEqualsPi 'sandboxvm: each VM needs its own piDir.'
  assert_writable_overlap secondLinuxUnderPi "$runtime/linux-pi" "$runtime/linux-pi/nested"
  assert_nix_failure winPiEqualsSharedInput "sandboxvm: Windows piDir $runtime/linux-input overlaps guest-writable directory $runtime/linux-input."
  assert_nix_failure winPiUnderSharedInput "sandboxvm: Windows piDir $runtime/linux-input/pi overlaps guest-writable directory $runtime/linux-input."
  assert_nix_failure gcloudEqualsSharedInput "sandboxvm: read-only share $runtime/linux-input overlaps guest-writable directory $runtime/linux-input."
  assert_nix_failure gcloudUnderSharedInput "sandboxvm: read-only share $runtime/linux-input/gcloud overlaps guest-writable directory $runtime/linux-input."
  assert_nix_failure hostKeyEqualsSharedInput 'sandboxvm: read-only share /run/win-agent-ssh-host-key overlaps guest-writable directory /run/win-agent-ssh-host-key.'
  assert_nix_failure hostKeyContainsSharedInput 'sandboxvm: read-only share /run/win-agent-ssh-host-key overlaps guest-writable directory /run/win-agent-ssh-host-key/input.'
  assert_writable_overlap winInputUnderLinuxInput "$runtime/linux-input" "$runtime/linux-input/win"
  assert_writable_overlap linuxInputUnderLinuxPi "$runtime/linux-pi/input" "$runtime/linux-pi"
  local pi_path=$runtime/win-pi-parent/pi
  assert_nix_failure linuxGcloudUnderWinPi "sandboxvm: Windows piDir $pi_path overlaps read-only share $pi_path/gcloud."
  assert_nix_failure winGcloudAtWinPi "sandboxvm: Windows piDir $pi_path overlaps read-only share $pi_path."
  assert_nix_failure winGcloudUnderWinPi "sandboxvm: Windows piDir $pi_path overlaps read-only share $pi_path/gcloud."
  assert_nix_failure winInputUnderGcloud "sandboxvm: read-only share $runtime/win-gcloud overlaps guest-writable directory $runtime/win-gcloud/input."
  assert_nix_failure linuxInputAtWinHostKey 'sandboxvm: read-only share /run/win-agent-ssh-host-key overlaps guest-writable directory /run/win-agent-ssh-host-key.'
  assert_pi_owner_required() {
    jq -e '.negative.omittedPiOwnerUid | any(contains("piOwnerUid"))' "$tmp/eval.json" > /dev/null \
      || fail 'omitting windows.piOwnerUid produced no NixOS assertion mentioning piOwnerUid'
  }
  assert_pi_owner_in_exec_start() {
    jq -e '
      (.owner | tostring) as $uid
      | (.windowsShares.pi.ExecStart | split(" ") | map(select(length > 0) | gsub("^[\"\u0027]|[\"\u0027]$"; ""))) as $args
      | ($args | index("--pin-and-exec")) as $stop
      | [range(0; $stop) | select($args[.] == "--require-exclusive-owner") | $args[.+1]] == [$uid]
    ' "$tmp/eval.json" > /dev/null || fail 'Windows Pi ExecStart does not require the configured exclusive-owner UID'
  }
  assert_linux_package_selection() {
    jq -e '.linuxOnly.virtiofsd.wrapperConfigured == false' "$tmp/eval.json" > /dev/null \
      || fail 'Linux-only virtiofsd did not keep its upstream package'
    jq -e '.linuxVirtiofsd.wrapperConfigured == true' "$tmp/eval.json" > /dev/null \
      || fail 'Linux virtiofsd kept the upstream package on a host with a Windows VM'
  }
  assert_retired_share_check() {
    local status=0 failed=0
    if ! jq -e '.hasShareIsolationCheck == false' "$tmp/eval.json" > /dev/null; then
      printf '%s\n' 'FAIL: config.sandboxvm still exposes mkShareIsolationCheck' >&2
      failed=1
    fi
    grep -rlFw --include='*.nix' -- mkShareIsolationCheck machines/sandboxvm > "$tmp/retired-share-check-hits" || status=$?
    if [[ $status != 1 ]]; then
      printf '%s\n' "FAIL: production module still references mkShareIsolationCheck or scan failed (grep exit $status)" >&2
      failed=1
    fi
    (( failed == 0 ))
  }
  assert_windows_socket_wait() {
    local share=$1 drv script socket fixture dead_pid which status failed=0
    local work=$tmp/socket-wait-$1
    drv=$(jq -er --arg share "$share" '.windowsShares[$share].postDrvs[] | select(test("^/nix/store/[^ /]+[.]drv$"))' "$tmp/eval.json") \
      || fail "cannot identify Windows $share ExecStartPost derivation"
    nix_test build --no-link "$drv^out" || fail "cannot build Windows $share socket waiter"
    script=$(jq -er --arg share "$share" '.windowsShares[$share].post' "$tmp/eval.json")
    socket=/run/sandboxvm-win-agent/virtiofs-$share.sock
    fixture=$work/wait
    mkdir -p -- "$work/bin"
    grep -Fq -- "$socket" "$script" || fail "cannot locate Windows $share socket in built waiter"
    # Relocate only the socket path. Do not start a VM, touch a live /run
    # socket or let the artifact change permissions outside this fixture.
    sed "s|/run/sandboxvm-win-agent/virtiofs-${share}[.]sock|$work/socket|g" "$script" > "$fixture"
    bash -n -- "$fixture" || fail "built Windows $share socket waiter does not parse"
    cat > "$work/bin/chgrp" <<'SH'
#!/usr/bin/env bash
printf '%s\n' unexpected > "$WAITER_ACL_CALLS"
exit 99
SH
    cp -- "$work/bin/chgrp" "$work/bin/chmod"
    chmod u+x -- "$fixture" "$work/bin/chgrp" "$work/bin/chmod"
    run_waiter() {
      local limit=$1; shift
      env -u MAINPID "PATH=$work/bin:$PATH" "WAITER_ACL_CALLS=$work/acl-calls" "$@" \
        timeout --kill-after=0.1s "$limit" "$fixture" > "$work/wait.log" 2>&1
    }
    # Positive control: with a live process and still no socket, it waits
    # instead of immediately refusing every invocation.
    status=0
    run_waiter 0.3s "MAINPID=$$" || status=$?
    [[ $status == 124 ]] || fail "Windows $share waiter did not wait for a live MAINPID (exit $status)"
    (exit 0) &
    dead_pid=$!
    wait "$dead_pid"
    if kill -0 "$dead_pid" 2>/dev/null; then fail "Windows $share dead-PID fixture invalid"; fi
    for which in dead unset; do
      local -a mainpid=()
      if [[ $which == dead ]]; then mainpid=("MAINPID=$dead_pid"); fi
      status=0
      run_waiter 2.8s "${mainpid[@]}" || status=$?
      if (( status == 0 || status >= 124 )); then
        printf 'FAIL: Windows %s waiter did not refuse %s MAINPID within 3 seconds (exit %s)\n' "$share" "$which" "$status" >&2
        failed=1
      fi
    done
    [[ ! -e $work/acl-calls ]] || fail "Windows $share waiter changed permissions with no socket"
    (( failed == 0 )) || fail "Windows $share MAINPID contract failed"
    awk '
      /^[[:space:]]*#/ { next }
      /^[[:space:]]*(for|while|until)[[:space:]]/ { loop = 1 }
      /^[[:space:]]*done([[:space:];]|$)/ { loop = 0 }
      loop && /kill[[:space:]]+-0[[:space:]]+(--[[:space:]]+)?"?[$]([{]MAINPID[}]|MAINPID)"?([[:space:];&|]|$)/ { found = 1 }
      END { exit !found }
    ' "$script" || fail "Windows $share ExecStartPost does not probe MAINPID with kill -0 inside its socket wait loop"
    pass "Windows $share ExecStartPost refuses dead and unset MAINPID within 3 seconds"
  }
  assert_two_windows() {
    jq -e '.multiWindowsSharedGcloud == []' "$tmp/eval.json" > /dev/null \
      || fail 'two disjoint Windows VMs cannot share their gcloudDir'
    jq -e --arg pi "$pi_path" '
      .negative.overlappingWindowsPi | any(contains("overlap") and contains($pi) and contains($pi + "/nested"))
    ' "$tmp/eval.json" > /dev/null || fail 'two Windows VMs with nested piDir paths produced no overlap assertion'
    pass 'two Windows VMs (nested Pi paths refused; disjoint VMs sharing a gcloudDir accepted)'
  }
  check_contract assert_pi_owner_required
  check_contract assert_pi_owner_in_exec_start
  check_contract assert_linux_package_selection
  check_contract assert_retired_share_check
  local share
  for share in pi input gcloud hostkey; do check_contract assert_windows_socket_wait "$share"; done
  check_contract assert_two_windows
  pass 'real NixOS module (disjoint/prefix siblings and shared gcloudDir; Linux-only; four Windows guards; host-key runtime dirs; Pi, writable, gcloud, and host-key overlaps)'
)

test_runtime_guard() (
  local tmp=$T/runtime-checks runtime=$T/runtime eval_json=$T/nix/eval.json
  local pi=$runtime/win-pi-parent/pi input=$runtime/win-input linux_pi=$runtime/linux-pi
  local guard_drv guard_out guard
  mkdir -- "$tmp"
  guard_drv=$(jq -er '.guard.drv | select(test("^/nix/store/[^ /]+[.]drv$"))' "$eval_json") \
    || fail 'could not identify the shareIsolationScript derivation'
  # Building the real writeShellApplication includes its syntax and ShellCheck checks.
  guard_out=$(nix_test build --no-link --print-out-paths "$guard_drv^out") \
    || fail 'could not build the real share isolation guard'
  guard=$guard_out/bin/sandboxvm-check-share-isolation
  [[ -x $guard && $guard == "$(jq -er '.guard.executable' "$eval_json")" ]] \
    || fail 'built guard does not match the evaluated executable'
  reset_paths() {
    rm -rf -- "$runtime"
    mkdir -p -- "$pi" "$input" "$runtime/linux-input" "$linux_pi"
  }
  run_guard() { "$guard" --lock-file "$T/isolation.lock" "$@"; }
  run_trusted() { run_guard --mode trusted --target "$1" --against "$input" "$runtime/linux-input" "$linux_pi"; }
  run_writable() { run_guard --mode writable --target "$@" --against "$pi"; }
  assert_guard_status() {
    local expected=$1 name=$2 diagnostic=$3 status=0
    shift 3
    "$@" > "$tmp/guard.log" 2>&1 || status=$?
    [[ $status == "$expected" ]] || fail "runtime guard: $name (expected exit $expected, got $status)"
    grep -Fq -- "$diagnostic" "$tmp/guard.log" \
      || fail "runtime guard: $name (exit $status without expected diagnostic: $diagnostic)"
  }
  assert_guard_failure() { assert_guard_status 1 "$@"; }

  test_host_guard() {
    local drv out exe shim=$tmp/host-guard-shim
    drv=$(jq -er '.hostGuards[0].drv | select(test("^/nix/store/[^ /]+[.]drv$"))' "$eval_json") || fail 'cannot find host guard derivation'
    out=$(nix_test build --no-link --print-out-paths "$drv^out") || fail 'could not build sandboxvm-win-check-pi'
    exe=$out/bin/sandboxvm-win-check-pi
    [[ -x $exe && $exe == "$(jq -er '.hostGuards[0].executable' "$eval_json")" ]] || fail 'built host guard does not match systemPackages'
    assert_guard_status 2 'missing destination argument' 'usage: sandboxvm-win-check-pi <vm-id> <dest-dir>' "$exe" win-agent
    local status=0
    "$exe" unknown-agent "$pi" > "$tmp/guard.log" 2>&1 || status=$?
    (( status != 0 )) && grep -Fq 'not a configured Windows VM id' "$tmp/guard.log" \
      || fail "runtime guard: unknown VM ID not refused as such (exit $status)"
    assert_guard_failure 'configured VM ID without sudo' 'must run as root' "$exe" win-agent "$pi"

    # Exercise the built program with actual stat and ownership. Only relocate
    # the lock, double id -u, and record the real downstream guard invocation.
    mkdir -- "$shim"
    printf '%s\n' '#!/usr/bin/env bash' '[[ $# == 1 && $1 == -u ]] || exit 98' 'printf "0\n"' > "$shim/id"
    cat > "$shim/record-guard" <<'SH'
#!/usr/bin/env bash
set -eu
: > "$HOST_GUARD_CALLED"
exec "$REAL_SHARE_GUARD" "$@"
SH
    chmod u+x -- "$shim/id" "$shim/record-guard"
    adapt_host_guard() {
      awk -v shim="$shim" -v lock="$T/isolation.lock" -v guard="$guard" '
        /^export PATH=/ { print; print "export PATH=\"" shim ":$PATH\""; path++; next }
        {
          edits += sub("/run/sandboxvm-share-isolation/lock", lock)
          if ((pos = index($0, guard)) != 0) {
            $0 = substr($0, 1, pos-1) shim "/record-guard" substr($0, pos+length(guard))
            recording++
          }
          print
        }
        END { if (edits != 1 || path != 1 || recording != 1) exit 1 }
      ' "$1" > "$2" || fail 'cannot adapt host guard for non-root fixture'
      chmod u+x -- "$2"
    }
    local HOST_GUARD_CALLED=$shim/called REAL_SHARE_GUARD=$guard
    export HOST_GUARD_CALLED REAL_SHARE_GUARD
    adapt_host_guard "$exe" "$shim/run"
    reset_paths
    SUDO_UID=$EUID assert_guard_failure 'mismatched destination' 'is not the configured piDir' "$shim/run" win-agent /tmp/wrong-pi
    SUDO_UID=$EUID "$shim/run" win-agent "$pi" || fail 'host guard did not validate the configured VM directory'
    [[ -f $HOST_GUARD_CALLED ]] || fail 'host guard positive control did not reach the share guard'
    assert_sudo_uid_refused() {
      local uid=$1 expected_stderr=${2:-} status=0
      rm -f -- "$HOST_GUARD_CALLED"
      SUDO_UID=$uid "$shim/run" win-agent "$pi" > "$shim/stdout" 2> "$shim/stderr" || status=$?
      [[ $status == 1 ]] || fail "host guard did not refuse SUDO_UID=$(printf %q "$uid") with exit 1 (got $status)"
      if [[ -n $expected_stderr ]]; then
        grep -Fq -- "$expected_stderr" "$shim/stderr" || fail "host guard stderr missing: $expected_stderr (SUDO_UID=$(printf %q "$uid"))"
      fi
      [[ ! -e $HOST_GUARD_CALLED ]] || fail "host guard consulted the trusted share guard for SUDO_UID=$(printf %q "$uid")"
      pass "host guard refused SUDO_UID=$(printf %q "$uid") before checking the share"
    }
    assert_configured_uid_mismatch() {
      local wrong=$((EUID + 1)) wrong_drv wrong_out status=0
      wrong_drv=$(jq -er '.wrongUidHostGuards[0].drv | select(test("^/nix/store/[^ /]+[.]drv$"))' "$eval_json") \
        || fail 'cannot find host guard derivation for another configured UID'
      wrong_out=$(nix_test build --no-link --print-out-paths "$wrong_drv^out") || fail 'cannot build host guard for another configured UID'
      adapt_host_guard "$wrong_out/bin/sandboxvm-win-check-pi" "$shim/run-wrong-uid"
      (unset SUDO_UID; "$shim/run-wrong-uid" win-agent "$pi") > "$shim/stdout" 2> "$shim/stderr" || status=$?
      [[ $status == 1 ]] || fail "host guard did not refuse the wrong configured owner with SUDO_UID unset (exit $status)"
      grep -Eq "(owned by uid|owner UID).*expected (root or )?(uid )?$wrong([^0-9]|$)" "$shim/stderr" \
        || fail 'host guard with SUDO_UID unset did not diagnose a mismatch with the configured owner UID'
    }
    check_contract assert_sudo_uid_refused abc 'invalid SUDO_UID'
    check_contract assert_sudo_uid_refused '' 'invalid SUDO_UID'
    check_contract assert_sudo_uid_refused "$((EUID + 1))"
    check_contract assert_configured_uid_mismatch
    ln -s -- "$input" "$pi/unsafe-link"
    SUDO_UID=$EUID assert_guard_failure 'configured VM ID with unsafe Pi tree' 'contains on-disk symlink' "$shim/run" win-agent "$pi"
    pass 'built sandboxvm-win-check-pi (missing destination, unknown ID, unprivileged caller and mismatched destination denied; exact trusted directory accepted with simulated root and relocated lock)'
  }

  test_guard_cli_and_lock() {
    reset_paths
    local target mode holder status stale=$T/stale.lock
    local lock=$T/contention.lock ready=$tmp/lock-held start=$tmp/guard-started release=$tmp/lock-releasing
    assert_guard_usage() { assert_guard_status 2 "$1" 'usage:' run_guard "${@:2}"; }
    assert_guard_status 2 'relative target' 'not absolute' run_guard --mode trusted --target rel/path
    for target in /a/../b /a/./b //a/b; do
      assert_guard_status 2 "non-normalized target $target" 'not normalized' run_guard --mode trusted --target "$target"
    done
    local pin=/tmp/sandboxvm-pinned-share
    assert_guard_usage 'wrong pin mountpoint' --mode trusted --target "$pi" --pin-and-exec "$tmp/not-the-pin" -- true
    assert_guard_usage 'missing pin command separator' --mode trusted --target "$pi" --pin-and-exec "$pin" true arg
    assert_guard_usage 'empty pin command' --mode trusted --target "$pi" --pin-and-exec "$pin" --
    assert_guard_usage 'multiple pin targets' --mode writable --target "$pi" "$input" --pin-and-exec "$pin" -- true
    assert_guard_usage 'unknown flag' --mode trusted --target "$pi" --bogus
    assert_guard_usage 'invalid mode' --mode invalid --target "$pi"
    for mode in trusted readonly; do
      assert_guard_usage "shared target in $mode mode" --mode "$mode" --target "$pi" --allow-shared-target
    done
    assert_guard_usage 'multiple shared targets' --mode writable --target "$input" "$linux_pi" --allow-shared-target
    pass 'shared-target CLI rejects trusted mode, readonly mode, and multiple targets with usage exit 2'
    assert_guard_usage 'duplicate mode' --mode trusted --mode trusted --target "$pi"
    assert_guard_usage 'two trusted targets' --mode trusted --target "$pi" "$input"
    assert_guard_usage 'writable peers in trusted mode' --mode trusted --target "$pi" --writable-peers /tmp/x
    assert_guard_usage 'readonly peers in writable mode' --mode writable --target "$input" --readonly-peers /tmp/x
    assert_guard_usage 'self-socket in readonly mode' --mode readonly --target "$pi" --allow-self-socket /run/x.sock
    assert_guard_usage 'exclusive owner in readonly mode' --mode readonly --target "$pi" --require-exclusive-owner 1000
    assert_guard_usage 'nonnumeric exclusive owner' --mode trusted --target "$pi" --require-exclusive-owner notanumber
    assert_guard_usage 'missing target' --mode trusted --against "$input"
    assert_guard_usage 'missing readonly target' --mode readonly --against "$input"
    assert_guard_usage 'writable peers in readonly mode' --mode readonly --target "$pi" --writable-peers /tmp/x
    assert_guard_status 2 'relative lock file' 'not absolute' "$guard" --lock-file rel.lock --mode trusted --target "$pi"
    assert_guard_failure 'unopenable lock file' 'cannot open lock file' \
      "$guard" --lock-file "$tmp/no-such-directory/lock" --mode trusted --target "$pi"
    # The CLI admits only normalized paths with at least one segment, as do
    # the Nix path options. Post-resolution root checks are defense-in-depth.
    for mode in trusted readonly writable; do
      assert_guard_status 2 "root target in $mode mode" 'not normalized' run_guard --mode "$mode" --target /
    done

    wait_for_marker() {
      local i
      for ((i=0; i<1000; i++)); do
        [[ ! -e $1 ]] || return 0
        sleep 0.01
      done
      return 1
    }
    (
      flock -x 9 || exit 1
      : > "$ready"
      # Arm the hold interval only when the foreground is ready to call the guard.
      wait_for_marker "$start" || exit 1
      sleep 0.5
      touch -- "$release" || exit 1
      exec 9>&-
    ) 9> "$lock" &
    holder=$!
    wait_for_marker "$ready" || fail 'flock holder did not acquire the contention lock'
    : > "$start"
    status=0
    timeout 10s "$guard" --lock-file "$lock" --mode trusted --target "$pi" --against "$input" \
      > "$tmp/guard.log" 2>&1 || status=$?
    # Observe the release marker before joining the holder, not an elapsed-time floor.
    if [[ ! -e $release ]]; then
      wait "$holder" || fail 'flock holder failed'
      fail 'guard finished while the exclusive lock was still held'
    fi
    wait "$holder" || fail 'flock holder failed'
    [[ $status == 0 ]] || fail "guard failed or timed out under real flock contention (exit $status)"
    # An empty file left by a dead process is not itself a held lock.
    : > "$stale"
    for target in "$runtime/gcloud" "$runtime/hostkey"; do
      mkdir -- "$target"
      status=0
      timeout 10s "$guard" --lock-file "$stale" --mode readonly --target "$target" --against "$input" \
        > "$tmp/guard.log" 2>&1 || status=$?
      [[ $status == 0 ]] || fail "readonly guard failed using an unlocked stale lock for ${target##*/} (exit $status)"
    done
    pass 'built guard CLI and real flock (release marker preceded completion; stale lock accepted)'
  }

  test_guard_real_paths() {
    reset_paths
    run_trusted "$pi" || fail 'trusted guard rejected disjoint real directories'
    mkdir -- "$runtime/win-input2"
    run_trusted "$runtime/win-input2" || fail 'trusted guard rejected real prefix-sibling directories'
    rmdir -- "$pi"
    assert_guard_failure 'missing Pi directory' 'missing or not a directory' run_trusted "$pi"
    mkdir -- "$runtime/disjoint-target"
    ln -s -- "$runtime/disjoint-target" "$pi"
    assert_guard_failure 'Pi directory symlink to disjoint path' 'has symlink component' run_trusted "$pi"
    reset_paths
    rmdir -- "$pi"
    mkdir -- "$input/inside"
    ln -s -- "$input/inside" "$pi"
    assert_guard_failure 'Pi directory symlink into input' 'has symlink component' run_trusted "$pi"
    reset_paths
    rmdir -- "$pi" "${pi%/*}"
    mkdir -p -- "$input/inside/pi"
    ln -s -- "$input/inside" "${pi%/*}"
    assert_guard_failure 'Pi ancestor symlink into input' 'has symlink component' run_trusted "$pi"
    reset_paths
    rmdir -- "$input"
    ln -s -- "${pi%/*}" "$input"
    assert_guard_failure 'input directory symlink to Pi parent' "overlaps guest-writable directory ${pi%/*}" run_trusted "$pi"
    reset_paths
    rmdir -- "$pi" "${pi%/*}"
    mkdir -p -- "$linux_pi/inside/pi"
    ln -s -- "$linux_pi/inside" "${pi%/*}"
    assert_guard_failure 'Pi ancestor symlink into Linux Pi directory' 'has symlink component' run_trusted "$pi"
    reset_paths
    rmdir -- "$input"
    ln -s -- "$pi" "$input"
    assert_guard_failure 'input directory resolving to Pi directory' "overlaps guest-writable directory $pi" run_trusted "$pi"
    reset_paths
    rmdir -- "$input"
    mkdir -- "$pi/sub"
    ln -s -- "$pi/sub" "$input"
    assert_guard_failure 'input directory resolving under Pi directory' "overlaps guest-writable directory $pi/sub" run_trusted "$pi"

    # The final resolved endpoint passes, but the path used
    # to reach it crosses a guest-writable directory via two symlinks.
    reset_paths
    local real_pi=$runtime/real-pi link_parent=$runtime/linked-parent
    mkdir -p -- "$real_pi/repo"
    ln -s -- "$real_pi" "$input/hop"
    ln -s -- "$input/hop" "$link_parent"
    [[ $(realpath -e -- "$link_parent/repo") == "$real_pi/repo" ]] || fail 'trusted symlink hop fixture has the wrong endpoint'
    run_trusted "$real_pi/repo" || fail 'trusted guard rejected the disjoint symlink-hop endpoint itself'
    assert_guard_failure 'Pi reached through and back out of input' 'has symlink component' run_trusted "$link_parent/repo"

    # Trimming trailing newlines would change the writable
    # path to its existing, non-overlapping prefix sibling.
    reset_paths
    local newline_path="$runtime/dir_nl"$'\n'
    mkdir -p -- "$runtime/dir_nl" "$newline_path/pi"
    rmdir -- "$input"
    ln -s -- "$runtime/dir_nl" "$input"
    run_trusted "$newline_path/pi" || fail 'trusted guard confused the newline path with its prefix sibling'
    unlink -- "$input"
    ln -s -- "$newline_path" "$input"
    assert_guard_failure 'resolved writable parent ending in a newline' 'overlaps guest-writable directory' run_trusted "$newline_path/pi"
    reset_paths
    printf '%s\n' 'synthetic file' > "$runtime/outside-file"
    ln -- "$runtime/outside-file" "$pi/inside-file"
    assert_guard_failure 'trusted Pi contains a hard-linked file' 'hard-linked file' run_trusted "$pi"
    rm -- "$runtime/outside-file"
    [[ -f $pi/inside-file ]] || fail 'hard-link fixture lost the file in Pi'
    run_trusted "$pi" || fail 'trusted guard rejected the same file after unlinking its outside name'
    # Both a linked hooks directory and a link nested in a real hooks directory
    # must be refused even though the exported root itself is disjoint.
    reset_paths
    mkdir -- "$input/evil-hooks"
    : > "$input/hook"
    ln -s -- "$input/evil-hooks" "$pi/hooks"
    assert_guard_failure 'trusted Pi contains a symlinked hooks directory' 'contains on-disk symlink' run_trusted "$pi"
    unlink -- "$pi/hooks"
    run_trusted "$pi" || fail 'trusted guard still refused Pi after removing the hooks directory link'
    mkdir -- "$pi/hooks"
    ln -s -- "$input/hook" "$pi/hooks/pre-receive"
    assert_guard_failure 'trusted Pi contains a nested symlinked hook' 'contains on-disk symlink' run_trusted "$pi"
    unlink -- "$pi/hooks/pre-receive"
    run_trusted "$pi" || fail 'trusted guard still refused Pi after removing the nested hook link'

    # Explicit UTF-8 bytes keep this test independent of the runner's C locale.
    reset_paths
    local bidi=$'\xe2\x80\xae' tag=$'\xf3\xa0\x80\x81' bad_name escaped_name
    local alm=$'\xd8\x9c' shy=$'\xc2\xad' mvs=$'\xe1\xa0\x8e' vs16=$'\xef\xb8\x8f' iaa=$'\xef\xbf\xb9'
    bad_name=$'control-\r\n\x1b[2J\x1b]8;;x\x07\x1b]52;c;x\x07'"$bidi$tag$alm$shy$mvs$vs16$iaa"
    escaped_name='control-\u{d}\u{a}\u{1b}[2J\u{1b}]8;;x\u{7}\u{1b}]52;c;x\u{7}\u{202e}\u{e0001}\u{61c}\u{ad}\u{180e}\u{fe0f}\u{fff9}'
    mkdir -- "$pi/$bad_name"
    rmdir -- "$input"
    ln -s -- "$pi/$bad_name" "$input"
    local status=0 grep_status=0
    run_trusted "$pi" > "$tmp/escape.out" 2> "$tmp/escape.err" || status=$?
    [[ $status == 1 ]] || fail "runtime guard: overlapping control-byte path (expected exit 1, got $status)"
    printf 'piDir %s overlaps guest-writable directory %s/%s\n' "$pi" "$pi" "$escaped_name" > "$tmp/escape.expected"
    cmp -s -- "$tmp/escape.expected" "$tmp/escape.err" || fail 'runtime guard: overlap diagnostic did not exactly escape the path'
    grep -aqF -e $'\r' -e $'\x1b' -e $'\x07' -e "$bidi" -e "$tag" -e "$alm" -e "$shy" -e "$mvs" -e "$vs16" -e "$iaa" \
      "$tmp/escape.err" || grep_status=$?
    [[ $grep_status == 1 ]] || fail "runtime guard: raw control or invisible bytes in stderr, or inspection error (grep exit $grep_status)"
    pass 'built guard, trusted mode (real disjoint, prefix-sibling, newline, symlink-hop, on-disk symlinks, hard links, and escaped diagnostics)'

    # Hard-link rejection applies only to trusted Pi, not either other mode.
    reset_paths
    mkdir -- "$pi/sub" "$runtime/disjoint-target"
    printf '%s\n' 'synthetic file' > "$runtime/outside-file"
    ln -- "$runtime/outside-file" "$input/inside-file"
    run_writable "$input" "$linux_pi" || fail 'writable guard rejected disjoint real directories with a hard-linked file'
    local readonly_path=$runtime/readonly-link gcloud_parent=$runtime/gcloud-parent
    mkdir -- "$runtime/disjoint-target/linux-gcloud"
    ln -- "$runtime/outside-file" "$runtime/disjoint-target/linux-gcloud/inside-file"
    ln -s -- "$runtime/disjoint-target/linux-gcloud" "$readonly_path"
    ln -s -- "$runtime/disjoint-target" "$linux_pi/exit-hop"
    ln -s -- "$linux_pi/exit-hop" "$gcloud_parent"
    [[ $(realpath -e -- "$gcloud_parent/linux-gcloud") == "$runtime/disjoint-target/linux-gcloud" ]] \
      || fail 'Linux gcloudDir symlink hop fixture has the wrong endpoint'
    run_guard --mode readonly --target "$runtime/disjoint-target/linux-gcloud" --against "$input" "$linux_pi" \
      || fail 'readonly guard rejected a disjoint real target containing a hard-linked file'
    assert_guard_failure 'symlinked readonly target' 'has symlink component' \
      run_guard --mode readonly --target "$readonly_path" --against "$input" "$linux_pi"
    assert_guard_failure 'Linux gcloudDir through and back out of a writable export' 'has symlink component' \
      run_guard --mode readonly --target "$gcloud_parent/linux-gcloud" --against "$input" "$runtime/linux-input" "$linux_pi"
    assert_guard_failure 'real readonly target overlaps a writable directory' 'overlaps guest-writable directory' \
      run_guard --mode readonly --target "$input" --against "$input"
    mkdir -- "$runtime/disjoint-target/hostkey"
    run_guard --mode readonly --target "$runtime/disjoint-target/linux-gcloud" "$runtime/disjoint-target/hostkey" \
      --against "$input" "$linux_pi" || fail 'readonly guard rejected two disjoint targets'
    assert_guard_failure 'second readonly target overlaps a writable directory' 'overlaps guest-writable directory' \
      run_guard --mode readonly --target "$runtime/disjoint-target/linux-gcloud" "$input" --against "$input" "$linux_pi"
    pass 'built guard, readonly mode (disjoint single/multiple targets accepted, including hard link; symlink target, Linux gcloudDir hop, and overlap denied)'
    # The opposite start order must also fail closed.
    local target
    for target in "$pi" "$pi/sub" "${pi%/*}"; do
      assert_guard_failure "writable export $target overlapping trusted Pi" 'overlaps trusted/read-only export' run_writable "$target"
    done
    ln -s -- "$pi" "$runtime/writable-link"
    assert_guard_failure 'writable export symlinked to trusted Pi' 'has symlink component' run_writable "$runtime/writable-link"
    ln -s -- "$pi/sub" "$runtime/writable-ancestor"
    ln -s -- "$runtime/disjoint-target" "$pi/sub/hop"
    [[ $(realpath -e -- "$runtime/writable-ancestor/hop") == "$runtime/disjoint-target" ]] \
      || fail 'writable symlink hop fixture has the wrong endpoint'
    run_writable "$runtime/disjoint-target" || fail 'writable guard rejected the disjoint symlink-hop endpoint itself'
    assert_guard_failure 'writable ancestor symlink into trusted Pi with disjoint endpoint' 'has symlink component' \
      run_writable "$runtime/writable-ancestor/hop"
    pass 'built guard, writable mode (disjoint exports with hard links accepted; overlaps and symlink aliases denied)'
  }

  test_guard_readonly_peers() {
    reset_paths
    local nested=$pi/gcloud disjoint=$runtime/linux-gcloud
    mkdir -- "$nested" "$disjoint"
    run_guard --mode trusted --target "$pi" --readonly-peers "$disjoint" \
      || fail 'trusted guard rejected a disjoint configured gcloudDir'
    run_guard --mode readonly --target "$disjoint" --readonly-peers "$pi" \
      || fail 'readonly guard rejected a disjoint configured piDir'
    assert_guard_failure 'piDir started after configured nested gcloudDir' "overlaps read-only export $nested" \
      run_guard --mode trusted --target "$pi" --readonly-peers "$nested"
    assert_guard_failure 'gcloudDir started after configured encompassing piDir' "overlaps trusted piDir $pi" \
      run_guard --mode readonly --target "$nested" --readonly-peers "$pi"
    pass 'configured piDir and gcloudDir peers (disjoint accepted; nesting denied in both start orders)'
  }

  test_guard_exclusive_owner() {
    reset_paths
    local parent=${pi%/*} wrong_uid=65534
    [[ $EUID != "$wrong_uid" ]] || wrong_uid=65533
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git init --bare -q --template= -b main "$pi" \
      || fail 'cannot initialize exclusive-owner fixture'
    chmod 0700 -- "$parent" "$pi"
    chmod 0600 -- "$pi/config"
    run_guard --mode trusted --target "$pi" --require-exclusive-owner "$EUID" \
      || fail 'exclusive-owner guard rejected the private bare repository'
    chmod 0660 -- "$pi/config"
    assert_guard_failure 'group-writable Git metadata' "contains $pi/config, not owned by uid $EUID or group/other-writable (mode 660)" \
      run_guard --mode trusted --target "$pi" --require-exclusive-owner "$EUID"
    chmod 0600 -- "$pi/config"
    chmod 0770 -- "$parent"
    assert_guard_failure 'replaceable piDir under a group-writable parent' "ancestor $parent of $pi is group- or other-writable (mode 770)" \
      run_guard --mode trusted --target "$pi" --require-exclusive-owner "$EUID"
    chmod 0700 -- "$parent"
    assert_guard_failure 'wrong exclusive owner UID' "is owned by uid $EUID, expected root or uid $wrong_uid" \
      run_guard --mode trusted --target "$pi" --require-exclusive-owner "$wrong_uid"
    chmod 0666 -- "$pi/config"
    assert_guard_failure 'other-writable Git metadata' "contains $pi/config, not owned by uid $EUID or group/other-writable (mode 666)" \
      run_guard --mode trusted --target "$pi" --require-exclusive-owner "$EUID"
    chmod 0600 -- "$pi/config"
    ln -s -- "$pi/config" "$pi/linked-config"
    assert_guard_failure 'exclusive-owner tree contains a symlink' 'contains on-disk symlink' \
      run_guard --mode trusted --target "$pi" --require-exclusive-owner "$EUID"
    unlink -- "$pi/linked-config"
    ln -- "$pi/config" "$pi/linked-config"
    assert_guard_failure 'exclusive-owner tree contains a hard link' 'hard-linked file' \
      run_guard --mode trusted --target "$pi" --require-exclusive-owner "$EUID"
    unlink -- "$pi/linked-config"
    run_guard --mode trusted --target "$pi" --require-exclusive-owner "$EUID" \
      || fail 'exclusive-owner guard refused the restored private repository'
    if [[ -d /tmp && ! -L /tmp && -k /tmp && $(stat -c %u -- /tmp) == 0 ]]; then
      (
        local sticky_fixture
        sticky_fixture=$(mktemp -d -- /tmp/sandboxvm-sticky-owner.XXXXXX) || fail 'cannot create root-sticky-ancestor fixture'
        trap 'rmdir -- "$sticky_fixture/pi" "$sticky_fixture"' EXIT
        mkdir -- "$sticky_fixture/pi"
        run_guard --mode trusted --target "$sticky_fixture/pi" --require-exclusive-owner "$EUID" \
            || fail 'exclusive-owner guard refused a root-owned sticky /tmp ancestor'
      )
    else
      skip 'root-owned sticky ancestor check (/tmp is not a root-owned sticky directory)'
    fi
    pass 'exclusive owner (private repo and root-owned sticky ancestor accepted; writable metadata, replaceable parent, wrong UID, symlink, and hard link denied)'
  }

  # Inject findmnt JSON, optional stat results, and private procfs in a copy of the built guard.
  # Neither simulator changes the host mount table or starts a virtiofsd.
  local fake_proc=$tmp/proc simulated_guard=$tmp/sim-guard
  local SIM_STAT='' SIM_LIST_OVERRIDE=''
  local -a sim_runner=()
  mkdir -p -- "$tmp/mount-shim" "$fake_proc"
  awk -v proc="$fake_proc" '
    /^proc_root="\/proc"$/ { $0 = "proc_root=\"" proc "\""; proc_edits++ }
    { print }
    /^export PATH=/ { print "export PATH=\"$SIM_STAT$SIM_FINDMNT:$PATH\""; mount_edits++ }
    END { if (proc_edits != 1 || mount_edits != 1) exit 1 }
  ' "$guard" > "$simulated_guard" || fail 'could not inject the findmnt and procfs simulators into the built guard'
  cat > "$tmp/mount-shim/findmnt" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ $# == 4 && $1 == --json && $2 == --list && $3 == -o && $4 == MAJ:MIN,FSROOT,TARGET,FSTYPE ]]; then
  if [[ -n ${PIN_EVENTS:-} ]]; then
    if [[ -f $PIN_EVENTS.bound && ! -f $PIN_EVENTS.resnapshot ]]; then
      : > "$PIN_EVENTS.resnapshot"
      printf 'snapshot-after\n' >> "$PIN_EVENTS"
      exec cat -- "$PIN_POST_MOUNTS"
    fi
    printf 'snapshot-before\n' >> "$PIN_EVENTS"
  fi
  if [[ -e $SIM_FINDMNT/called ]]; then
    printf '%s\n' 'findmnt simulation expected a single snapshot call' >&2
    exit 2
  fi
  : > "$SIM_FINDMNT/called"
  cat -- "${SIM_LIST_OVERRIDE:-$SIM_MOUNTS}"
else
  printf '%s\n' 'findmnt simulation received unexpected arguments' >&2
  exit 2
fi
SH
  chmod u+x -- "$simulated_guard" "$tmp/mount-shim/findmnt"
  write_mounts() {
    (( $# > 0 && $# % 4 == 0 )) || fail 'mount fixtures require device, fsroot, target, fstype'
    jq -n '$ARGS.positional as $fields | { filesystems: [range(0; $fields | length; 4) as $i
      | {"maj:min": $fields[$i], fsroot: $fields[$i+1], target: $fields[$i+2], fstype: $fields[$i+3]}] }' \
      --args "$@" > "$tmp/sim-mounts"
  }
  run_sim_guard() {
    rm -f -- "$tmp/mount-shim/called"
    SIM_STAT=${SIM_STAT:-} SIM_FINDMNT=$tmp/mount-shim SIM_MOUNTS=$tmp/sim-mounts \
      SIM_LIST_OVERRIDE=${SIM_LIST_OVERRIDE:-} \
      "${sim_runner[@]}" "$simulated_guard" --lock-file "$T/isolation.lock" "$@"
  }
  run_sim_pair() {
    local pair_input=${2:-$input}
    case $1 in
      trusted) run_sim_guard --mode trusted --target "$pi" --against "$pair_input" "$runtime/linux-input" "$linux_pi" ;;
      writable) run_sim_guard --mode writable --target "$pair_input" --against "$pi" ;;
    esac
  }

  test_pin_and_exec_sim() (
    local pin=$tmp/pinned-share shim=$tmp/pin-shim events=$tmp/pin-events post=$tmp/post-mounts
    local mode case_name target other expected actual device pinned_guard=$tmp/pin-guard real_find
    real_find=$(command -v find)
    mkdir -- "$shim"
    sed "s|^pinned_share_dir=\"/tmp/sandboxvm-pinned-share\"$|pinned_share_dir=\"$pin\"|" \
      "$simulated_guard" > "$pinned_guard"
    local simulated_guard=$pinned_guard
    cat > "$shim/mount" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ $# == 4 && $1 == --bind && $2 == -- && $3 -ef $PIN_SOURCE && $4 == "$PIN_DIR" ]]; then
  printf 'bind\n' >> "$PIN_EVENTS"
  source_entry=$PIN_SOURCE
  if [[ $PIN_CASE == swap ]]; then
    # Change the source entry at bind time, after the guard sampled its inode.
    mv -- "$PIN_SOURCE" "$PIN_SOURCE.before-swap"
    mkdir -- "$PIN_SOURCE"
    printf 'replacement fixture bytes\n' > "$PIN_SOURCE/file"
    : > "$PIN_EVENTS.swapped"
    # Model either a descriptor that still refers to the original inode or a
    # pathname that now refers to the replacement fixture.
    if [[ $3 -ef $PIN_SOURCE.before-swap ]]; then source_entry=$PIN_SOURCE.before-swap; fi
  fi
  # Move a private fixture inode to mimic the bind identity without CAP_SYS_ADMIN.
  rmdir -- "$PIN_DIR"
  mv -- "$source_entry" "$PIN_DIR"
  if [[ ! -d $PIN_SOURCE ]]; then mkdir -- "$PIN_SOURCE"; fi
  : > "$PIN_EVENTS.bound"
  if [[ $PIN_CASE == symlink ]]; then ln -s -- "$PIN_OTHER" "$PIN_DIR/unsafe"; fi
elif [[ $# == 4 && $1 == -o && $2 == remount,ro,bind && $3 == -- && $4 == "$PIN_DIR" && -f $PIN_EVENTS.bound ]]; then
  printf 'remount-ro\n' >> "$PIN_EVENTS"
else
  printf 'unexpected mount\n' >> "$PIN_EVENTS"
  exit 98
fi
SH
    cat > "$shim/find" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ ${1:-} == "$PIN_DIR" ]]; then
  # Probe a fresh FD before walking the tree, not only after exec.
  [[ ! -e /proc/$$/fd/9 ]]
  flock -xn "$PIN_LOCK" true
  printf 'scan-unlocked\n' >> "$PIN_EVENTS"
fi
exec "$PIN_REAL_FIND" "$@"
SH
    cat > "$shim/umount" <<'SH'
#!/usr/bin/env bash
set -eu
[[ $# == 3 && $1 == -l && $2 == -- && $3 == "$PIN_DIR" ]] || exit 98
printf 'detach\n' >> "$PIN_EVENTS"
SH
    cat > "$shim/daemon" <<'SH'
#!/usr/bin/env bash
set -eu
printf 'daemon\n' >> "$PIN_EVENTS"
[[ $# == 2 && $1 == "--shared-dir=$PIN_DIR" && $2 == 'one argument' ]]
[[ $(< "$PIN_DIR/file") == 'pinned fixture bytes' ]]
# Prove exec retained the process ID but not fd 9, and that a fresh file
# description can take the same exclusive lock before the daemon starts work.
[[ $$ == "$(< "$PIN_EVENTS.pid")" && ! -e /proc/$$/fd/9 ]]
flock -xn 8 8> "$PIN_LOCK"
SH
    chmod u+x -- "$simulated_guard" "$shim/"*
    # The guard publishes a startup lease using the real start time of its PID.
    # Expose only that field in the private procfs; keep daemon detection separate.
    local -a sim_runner=(bash -ec '
      printf "%s\n" "$$" > "$PIN_EVENTS.pid"
      mkdir -- "$PIN_PROC/$$"
      ln -s -- "/proc/$$/stat" "$PIN_PROC/$$/stat"
      exec "$@"
    ' bash)
    run_pin() {
      PIN_EVENTS=$events PIN_POST_MOUNTS=$post PIN_CASE=$case_name PIN_SOURCE=$target PIN_OTHER=$other \
        PIN_DIR=$pin PIN_PROC=$fake_proc PIN_LOCK=$T/isolation.lock PIN_REAL_FIND=$real_find SIM_STAT=$shim: \
        run_sim_guard --mode "$mode" --target "$target" --against "$other" "$@" --pin-and-exec "$pin" -- \
        "$shim/daemon" "--shared-dir=$pin" 'one argument'
    }
    run_pin_case() {
      local case_name=$1 status=0
      local -a before=('0:1' / / ext4) after=('0:1' / / ext4)
      local pin_negative=0
      reset_paths
      if [[ -d $pin ]]; then
        rm -f -- "$pin/file" "$pin/unsafe"
        rmdir -- "$pin"
      fi
      rm -f -- "$events.bound" "$events.resnapshot"
      : > "$events"
      case $case_name in
        trusted|symlink) mode=trusted; target=$pi; other=$input ;;
        writable*) mode=writable; target=$input; other=$pi ;;
        *) mode='readonly'; target=$input; other=$pi ;;
      esac
      printf 'pinned fixture bytes\n' > "$target/file"
      actual=$target
      device=0:1
      case $case_name in
        nested)
          mkdir -- "$target/sub"
          before+=('0:2' /disjoint "$target/sub" ext4) ;;
        target-mount)
          device=0:2
          actual=/fixture/export
          before+=("$device" "$actual" "$target" ext4)
          after+=("$device" "$actual" "$target" ext4) ;;
        # Keep the pin backing correct here; independently check that other
        # exports must still be revalidated against the fresh mount table.
        *-alias) after+=('0:1' "$target" "$other" ext4) ;;
        # The mount shim preserves the inode. Only synthetic mount metadata is
        # inconsistent; no host paths, symlink swaps, or mount races are used.
        fsroot-mismatch) actual=/fixture/unrelated ;;
        device-mismatch) device=0:2 ;;
        missing-pin-mount)
          before+=('0:2' /fixture/export/pinned-share "$target" ext4)
          # A containing mount can yield the right derived identity, but it
          # must not substitute for a direct entry at the pin mountpoint.
          after+=('0:2' /fixture/export "${pin%/*}" ext4) ;;
      esac
      if [[ $case_name != missing-pin-mount ]]; then
        after+=("$device" "$actual" "$pin" ext4)
      fi
      write_mounts "${after[@]}"
      mv -- "$tmp/sim-mounts" "$post"
      write_mounts "${before[@]}"
      expected=$'snapshot-before\nbind\n'
      if [[ $mode != writable ]]; then expected+=$'remount-ro\n'; fi
      expected+=$'snapshot-after\n'
      if [[ $mode == trusted ]]; then expected+=$'scan-unlocked\n'; fi
      case $case_name in
        nested)
          assert_guard_failure 'nested mount before pinning' 'would be bypassed by bind mount' run_pin
          grep -Fq 'nested mount' "$tmp/guard.log" || fail 'pin rejection did not identify a nested mount'
          expected=$'snapshot-before\n' ;;
        symlink)
          assert_guard_failure 'pinned Pi symlink' "piDir $pin contains on-disk symlink $pin/unsafe" run_pin
          expected+=$'detach\n' ;;
        writable-alias|readonly-alias)
          assert_guard_failure "pinned $mode snapshot aliases the opposing tree" 'shares backing storage' run_pin
          expected+=$'detach\n' ;;
        fsroot-mismatch|device-mismatch|missing-pin-mount)
          run_pin > "$tmp/guard.log" 2>&1 || status=$?
          (( status != 0 )) || fail "pin-and-exec accepted $case_name (exit 0; daemon reached)"
          grep -Fxq detach "$events" || fail "pin-and-exec failed to detach after $case_name"
          if grep -Fxq daemon "$events"; then fail "pin-and-exec invoked the daemon for $case_name"; fi
          pin_negative=1
          expected+=$'detach\n' ;;
        *)
          run_pin > "$tmp/guard.log" 2>&1 || fail "pin-and-exec failed for $mode before successful daemon completion"
          expected+=$'daemon\n' ;;
      esac
      local pin_pid
      pin_pid=$(< "$events.pid")
      [[ $pin_pid =~ ^[0-9]+$ ]] || fail 'could not read pin simulation PID'
      if [[ $expected == *$'daemon\n' ]]; then
        [[ -s $T/leases/$pin_pid.lease ]] || fail 'pin-and-exec did not leave a startup lease for the daemon'
      else
        [[ ! -e $T/leases/$pin_pid.lease ]] || fail 'pin-and-exec left a lease after refusal'
      fi
      rm -- "$fake_proc/$pin_pid/stat"
      rmdir -- "$fake_proc/$pin_pid"
      printf '%s' "$expected" > "$tmp/pin-expected"
      cmp -s -- "$tmp/pin-expected" "$events" || fail "wrong snapshot, mount, exec, or detach sequence for $case_name"
      if (( pin_negative )); then pass "pin-and-exec refused $case_name and detached without exec"; fi
    }
    for case_name in trusted writable readonly symlink writable-alias readonly-alias nested target-mount; do
      run_pin_case "$case_name"
    done
    for case_name in fsroot-mismatch device-mismatch missing-pin-mount; do
      check_contract run_pin_case "$case_name"
    done
    pass 'pin-and-exec controls (trusted/readonly remount, writable bind only; lock released before trusted scan; nested mount refused before bind; target mount accepted; symlink and opposing alias refusals detach without exec)'

    # An already-pinned virtiofsd does not name the host target in argv.
    # Its live mount's (MAJ:MIN, FSROOT) identifies the export instead.
    run_shared_target_case() (
      local transport=$1 scenario=$2 status=0 mode=writable case_name=shared-target
      local target=$runtime/linux-input other=$pi root=/data/shared live_root=/data/shared
      local live=$fake_proc/1234 daemon=$tmp/shared-virtiofsd/virtiofsd pin_pid
      local -a opts=(--writable-peers "$linux_pi" --allow-shared-target) readonly_args=()
      local -a mounts=('0:1' / / ext4 '0:2' "$root" "$target" ext4)
      reset_paths
      mkdir -p -- "$live" "${daemon%/*}"
      : > "$daemon"
      ln -s -- "$daemon" "$live/exe"
      trap 'rm -- "$live/exe" "$live/cmdline" "$live/mountinfo"; rmdir -- "$live"' EXIT
      case $scenario in
        parent) live_root=/data ;;
        child) live_root=$root/child ;;
        readonly) readonly_args=(--readonly) ;;
        against) other=$target ;;
        peer-alias) mounts+=('0:2' "$root" "$linux_pi" ext4) ;;
        no-flag) opts=(--writable-peers "$linux_pi") ;;
        disjoint) live_root=/data/unrelated; opts=(--writable-peers "$linux_pi") ;;
      esac
      printf '%s\0' /bin/virtiofsd "${readonly_args[@]}" "--shared-dir=$pin" > "$live/cmdline"
      printf '%s\n' '40 1 0:1 / / rw - ext4 /dev/fixture rw' \
        "41 40 0:2 $live_root $pin rw - ext4 /dev/fixture rw" > "$live/mountinfo"
      rm -f -- "$events" "$events".{pid,bound,resnapshot}
      if [[ -d $pin ]]; then
        rm -f -- "$pin/file"
        rmdir -- "$pin"
      fi
      if [[ $transport == pin-and-exec ]]; then
        printf 'pinned fixture bytes\n' > "$target/file"
        write_mounts "${mounts[@]}" '0:2' "$root" "$pin" ext4
        mv -- "$tmp/sim-mounts" "$post"
        write_mounts "${mounts[@]}"
        run_pin "${opts[@]}" > "$tmp/shared-target.log" 2>&1 || status=$?
        pin_pid=$(< "$events.pid")
        [[ $pin_pid =~ ^[0-9]+$ ]] || fail 'shared-target pin fixture did not start the guard'
        rm -- "$fake_proc/$pin_pid/stat"
        rmdir -- "$fake_proc/$pin_pid"
        rm -f -- "$T/leases/$pin_pid.lease"
      else
        write_mounts "${mounts[@]}"
        local -a sim_runner=()
        run_sim_guard --mode writable --target "$target" --against "$other" "${opts[@]}" \
          > "$tmp/shared-target.log" 2>&1 || status=$?
      fi
      if [[ $scenario == exact || $scenario == disjoint ]]; then
        if [[ $status == 2 ]] && grep -Fq 'usage:' "$tmp/shared-target.log"; then
          fail "shared input ($transport): guard rejected --allow-shared-target with usage exit 2"
        fi
        [[ $status == 0 ]] || fail "shared input ($transport/$scenario): live writable export refused (exit $status)"
        if [[ $transport == pin-and-exec ]]; then
          grep -Fxq daemon "$events" || fail 'shared input (pin-and-exec): successful exit without daemon exec'
        fi
      else
        # A usage error (exit 2) is not an isolation denial.
        [[ $status == 1 ]] || fail "shared input ($transport/$scenario): expected isolation refusal (exit 1), got $status"
        if [[ $scenario == no-flag ]]; then
          grep -Fq 'live opened root' "$tmp/shared-target.log" \
            || fail "shared input ($transport/no-flag): refusal did not identify the live export"
        fi
        if [[ -e $events ]] && grep -Fxq daemon "$events"; then
          fail "shared input ($transport/$scenario): daemon executed despite isolation refusal"
        fi
      fi
      pass "shared input ($transport/$scenario): observed expected guard outcome"
    )
    local transport scenario
    for transport in plain pin-and-exec; do
      for scenario in disjoint no-flag exact parent child readonly against peer-alias; do
        check_contract run_shared_target_case "$transport" "$scenario"
      done
    done

    # Exercise the actual evaluated service command and the built Linux entry
    # point. Only the OS dependencies (mount/unshare/procfs) and daemon are
    # simulated; the wrapper and the guard's decision logic stay in the path.
    cat > "$shim/unshare" <<'SH'
#!/usr/bin/env bash
set -eu
mount=0 private=0
while (( $# )); do
  case $1 in
    --mount) mount=1; shift ;;
    --propagation) [[ ${2:-} == private ]] || exit 98; private=1; shift 2 ;;
    --propagation=private) private=1; shift ;;
    --) shift; break ;;
    *) break ;;
  esac
done
(( mount && private && $# )) || exit 98
: > "$PIN_EVENTS.namespace"
exec "$@"
SH
    cat > "$shim/sandboxvm-check-share-isolation" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\0' "$@" > "$PIN_EVENTS.guard"
args=("$@")
for i in "${!args[@]}"; do
  case ${args[i]} in
    --lock-file) args[i+1]=$PIN_LOCK ;;
    --pin-and-exec) args[i+1]=$PIN_DIR; break ;;
  esac
done
exec "$PIN_REAL_GUARD" "${args[@]}"
SH
    cat > "$shim/virtiofsd" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\0' "$@" > "$PIN_EVENTS.daemon"
for arg; do
  if [[ $arg == --shared-dir=* && $arg != --shared-dir=/nix/store ]]; then
    dir=${arg#--shared-dir=}
    if [[ $dir == "$PIN_CONFIGURED" ]]; then dir=$PIN_DIR; fi
    case $dir in
      "$PIN_DIR"|"$PIN_SOURCE") cat -- "$dir/file" > "$PIN_EVENTS.served" ;;
      *) exit 98 ;;
    esac
  fi
done
SH
    chmod u+x -- "$shim/unshare" "$shim/sandboxvm-check-share-isolation" "$shim/virtiofsd"
    prepare_pin_fixture() {
      reset_paths
      mkdir -p -- "$runtime/linux-gcloud" "$runtime/linux-hostkey" "$runtime/unconfigured"
      if [[ -d $pin ]]; then
        [[ ! -L $pin && -O $pin && ! -e $tmp/pin-before-$case_name ]] || fail 'unexpected packaged pin fixture state'
        mv -T -- "$pin" "$tmp/pin-before-$case_name"
      fi
      rm -f -- "$events" "$events".{pid,bound,resnapshot,namespace,guard,daemon,served,swapped}
      if [[ -n $target ]]; then
        printf 'pinned fixture bytes\n' > "$target/file"
        write_mounts '0:1' / / ext4 '0:1' "$target" "$pin" ext4
        mv -- "$tmp/sim-mounts" "$post"
      fi
      write_mounts '0:1' / / ext4
      rm -f -- "$tmp/mount-shim/called"
    }
    capture_pin_command() {
      local pid
      status=0
      PATH=$shim:$PATH PIN_EVENTS=$events PIN_POST_MOUNTS=$post PIN_CASE=$case_name PIN_SOURCE=$target \
        PIN_DIR=$pin PIN_CONFIGURED=$configured_pin PIN_PROC=$fake_proc PIN_LOCK=$T/isolation.lock \
        PIN_REAL_FIND=$real_find PIN_REAL_GUARD=$pinned_guard \
        SIM_STAT=$shim: SIM_FINDMNT=$tmp/mount-shim SIM_MOUNTS=$tmp/sim-mounts \
        "${sim_runner[@]}" "$@" > "$tmp/packaged-pin.log" 2>&1 || status=$?
      pid=$(< "$events.pid")
      [[ $pid =~ ^[0-9]+$ ]] || fail 'could not read packaged pin simulator PID'
      rm -- "$fake_proc/$pid/stat"
      rmdir -- "$fake_proc/$pid"
      rm -f -- "$T/leases/$pid.lease"
    }
    assert_pin_guard() {
      local dir=$1 expect_mode=$2 expect_shared=${3:-0} i seen_mode=0 seen_target=0 seen_pin=0 seen_shared=0
      local -a args
      [[ -s $events.guard ]] || fail "no guard ran for $case_name"
      mapfile -d '' -t args < "$events.guard"
      for i in "${!args[@]}"; do
        case ${args[i]} in
          --mode) [[ ${args[i+1]:-} == "$expect_mode" ]] || fail "wrong guard mode for $case_name"; seen_mode=1 ;;
          --target) [[ ${args[i+1]:-} == "$dir" ]] || fail "wrong guard target for $case_name"; seen_target=1 ;;
          --allow-shared-target) seen_shared=1 ;;
          --pin-and-exec)
            [[ ${args[i+1]:-} == "$configured_pin" && ${args[i+2]:-} == -- ]] || fail "wrong pin mountpoint or separator for $case_name"
            seen_pin=1; break ;;
        esac
      done
      (( seen_mode && seen_target && seen_pin )) || fail "missing guard mode, target, or pin-and-exec for $case_name"
      (( seen_shared == expect_shared )) || fail "$case_name: expected --allow-shared-target presence $expect_shared, got $seen_shared"
    }
    assert_daemon_args() {
      local dir=$1 readonly=$2 arg count=0 ro_count=0 socket_count=0 cache_count=0
      local -a args
      [[ -s $events.daemon ]] || fail "virtiofsd was not invoked for $case_name (exit $status)"
      mapfile -d '' -t args < "$events.daemon"
      for arg in "${args[@]}"; do
        case $arg in
          --shared-dir=*) [[ $arg == "--shared-dir=$dir" ]] || fail "virtiofsd received the wrong shared directory for $case_name"; count=$((count+1)) ;;
          --readonly) ro_count=$((ro_count+1)) ;;
          --socket-path=/run/test-virtiofs.sock) socket_count=$((socket_count+1)) ;;
          --cache=never) cache_count=$((cache_count+1)) ;;
        esac
      done
      (( count == 1 && ro_count == readonly && socket_count == 1 && cache_count == 1 )) \
        || fail "virtiofsd argv did not preserve the expected options for $case_name"
    }
    test_windows_pi_exec() {
      local case_name target=$pi status
      local -a exec_start
      mapfile -t exec_start < <(jq -er '
        .windowsShares.pi.ExecStart | split(" ")[] | select(length > 0) | gsub("^[\"\u0027]|[\"\u0027]$"; "")
      ' "$eval_json")
      [[ ${exec_start[0]:-} == "$guard" ]] || fail 'Windows Pi ExecStart no longer invokes the evaluated guard directly'
      local i daemon_index=-1
      for i in "${!exec_start[@]}"; do
        if [[ ${exec_start[i]} == -- ]]; then daemon_index=$((i+1)); break; fi
      done
      (( daemon_index > 0 )) && [[ ${exec_start[daemon_index]} == /nix/store/*/bin/virtiofsd ]] \
        || fail 'cannot substitute the Windows Pi virtiofsd recorder'
      exec_start[0]=$shim/sandboxvm-check-share-isolation
      exec_start[daemon_index]=$shim/virtiofsd
      for case_name in windows-clean windows-metadata windows-parent; do
        check_contract run_windows_pi_case
      done
    }
    run_windows_pi_case() {
      prepare_pin_fixture
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git init --bare -q --template= -b main "$pi" \
        || fail 'cannot initialize Windows Pi daemon fixture'
      case $case_name in
        windows-metadata) chmod 0660 -- "$pi/config" ;;
        windows-parent) chmod 0770 -- "${pi%/*}" ;;
      esac
      capture_pin_command "${exec_start[@]}"
      assert_pin_guard "$pi" trusted
      case $case_name in
        windows-clean)
          [[ $status == 0 && $(< "$events.served") == 'pinned fixture bytes' ]] || fail "Windows Pi positive control did not serve pinned bytes (exit $status)" ;;
        *)
          [[ $status == 1 && ! -e $events.daemon ]] || fail "Windows Pi guard did not refuse $case_name before daemon exec (exit $status)"
          case $case_name in
            windows-metadata) grep -Fq 'group/other-writable (mode 660)' "$tmp/packaged-pin.log" || fail 'Windows Pi did not diagnose writable Git metadata' ;;
            windows-parent) grep -Fq 'group- or other-writable (mode 770)' "$tmp/packaged-pin.log" || fail 'Windows Pi did not diagnose its replaceable parent' ;;
          esac ;;
      esac
    }
    run_linux_wrapper_case() {
      local -a args=(--socket-path=/run/test-virtiofs.sock --cache=never)
      local target='' mode='' expected_ro=0 expected_shared=0 status
      case $case_name in
        linux-input) target=$runtime/linux-input; mode=writable ;;
        linux-shared-input) target=$runtime/linux-input; mode=writable; expected_shared=1 ;;
        linux-shared-pi) target=$linux_pi; mode=writable ;;
        linux-pi) target=$linux_pi; mode=writable ;;
        linux-gcloud) target=$runtime/linux-gcloud; mode='readonly' ;;
        linux-hostkey) target=$runtime/linux-hostkey; mode='readonly' ;;
        swap) target=$runtime/linux-input; mode=writable ;;
        store) args+=(--shared-dir=/nix/store --readonly) ;;
        unexpected) target=$runtime/unconfigured ;;
        missing) ;;
        duplicate) target=$runtime/linux-input; args+=("--shared-dir=$target") ;;
        writable-as-readonly) target=$runtime/linux-input; args+=(--readonly) ;;
        readonly-as-writable) target=$runtime/linux-gcloud ;;
      esac
      if [[ -n $target ]]; then args+=("--shared-dir=$target"); fi
      if [[ $mode == readonly ]]; then args+=(--readonly); expected_ro=1; fi
      prepare_pin_fixture
      capture_pin_command "$wrapper" "${args[@]}"
      case $case_name in
        store)
          [[ $status == 0 && ! -e $events.guard && ! -e $events.namespace ]] || fail '/nix/store --readonly did not pass through without pinning'
          assert_daemon_args /nix/store 1 ;;
        swap)
          [[ -e $events.swapped && -e $events.namespace ]] || fail 'Linux swap case did not reach the simulated bind'
          assert_pin_guard "$target" "$mode"
          if [[ -e $events.daemon ]]; then
            assert_daemon_args "$configured_pin" 0
            [[ $(< "$events.served") == 'pinned fixture bytes' ]] || fail 'Linux virtiofsd received the replacement directory after the path swap'
          else
            (( status != 0 )) || fail 'Linux swap case exited success without serving the pinned directory'
          fi ;;
        linux-*)
          assert_pin_guard "$target" "$mode" "$expected_shared"
          [[ $status == 0 && -e $events.namespace ]] || fail "Linux wrapper did not start $case_name in a private mount namespace (exit $status)"
          assert_daemon_args "$configured_pin" "$expected_ro"
          [[ $(< "$events.served") == 'pinned fixture bytes' ]] || fail "Linux virtiofsd did not see pinned bytes for $case_name" ;;
        *)
          [[ $status != 0 && ! -e $events.daemon ]] || fail "Linux wrapper did not fail closed for $case_name (exit $status)" ;;
      esac
    }
    test_linux_wrapper() {
      local field=$1 drv out exe wrapper=$tmp/linux-wrapper case_name
      shift
      drv=$(jq -er "$field.drv | select(test(\"^/nix/store/[^ /]+[.]drv$\"))" "$eval_json") \
        || fail 'cannot identify the evaluated Linux virtiofsd wrapper derivation'
      out=$(nix_test build --no-link --print-out-paths "$drv^out") || fail 'could not build the Linux virtiofsd wrapper'
      exe=$out/bin/virtiofsd
      [[ -x $exe && $exe == "$(jq -er "$field.executable" "$eval_json")" && $(head -c 2 -- "$exe") == '#!' ]] \
        || fail 'evaluated Linux virtiofsd package does not provide an executable wrapper script'
      # Replace absolute dependency paths as well as supporting PATH lookups.
      # Relocate the staged host key into the unprivileged workspace.
      sed -E \
        -e "s#/nix/store/[A-Za-z0-9._+-]+/bin/(unshare|sandboxvm-check-share-isolation|virtiofsd)#$shim/\1#g" \
        -e "s|/run/pi-agent-ssh-host-key|$runtime/linux-hostkey|g" \
        -e "s|^export PATH=(.*)$|&\nexport PATH=\"$shim:\$PATH\"|" \
        "$exe" > "$wrapper"
      chmod u+x -- "$wrapper"
      for case_name; do
        check_contract run_linux_wrapper_case
      done
    }
    local configured_pin
    configured_pin=$(jq -er '.pinnedShareDir' "$eval_json")
    check_contract test_windows_pi_exec
    if jq -e '.linuxVirtiofsd.wrapperConfigured' "$eval_json" > /dev/null; then
      check_contract test_linux_wrapper .linuxVirtiofsd linux-input linux-pi linux-gcloud linux-hostkey \
        store unexpected missing duplicate writable-as-readonly readonly-as-writable swap
      check_contract test_linux_wrapper .sharedInput.linuxVirtiofsd linux-shared-input linux-shared-pi
    else
      skip 'Linux wrapper behavior (the package selection contract above failed; no wrapper exists)'
    fi
  )

  test_guard_findmnt_sim() {
    assert_mount_alias_denied() {
      local mode
      for mode in trusted writable; do
        assert_guard_failure "injected findmnt ($mode): $1" 'shares backing storage' run_sim_pair "$mode" "${2:-$input}"
      done
    }
    assert_mount_disjoint_accepted() {
      local mode
      for mode in trusted writable; do
        run_sim_pair "$mode" || fail "injected findmnt ($mode): $1 were rejected"
      done
    }
    reset_paths
    mkdir -p -- "$pi/sub" "$input/sub"
    # pi is a bind mount of win-input/sub (same device and nested FSROOT).
    write_mounts '0:1' / / ext4 '0:2' /win-data "$input" ext4 '0:2' /win-data/sub "$pi" ext4
    assert_mount_alias_denied 'Pi bind mount'
    # Pi's own backing is disjoint; its nested mount aliases win-input itself.
    write_mounts '0:1' / / ext4 '0:2' /win-data "$input" ext4 '0:3' /pi-data "$pi" ext4 '0:2' /win-data "$pi/sub" ext4
    assert_mount_alias_denied 'Pi submount'

    # Both modes must parse whitespace in mount targets and filesystem roots.
    reset_paths
    local spaced_input="$runtime/mnt/win input"
    mkdir -p -- "$spaced_input/sub"
    write_mounts '0:1' / / ext4 '0:2' '/mnt/win input' "$spaced_input" ext4 '0:2' '/mnt/win input/sub' "$pi" ext4
    assert_mount_alias_denied 'whitespace in backing path' "$spaced_input"

    reset_paths
    write_mounts '0:1' / / ext4 '0:2' /win-data "$input" ext4 '0:2' /win-data2 "$pi" ext4
    assert_mount_disjoint_accepted 'same-device prefix siblings'
    write_mounts '0:1' / / ext4 '0:2' /win-data "$input" ext4 '0:3' /win-data "$pi" btrfs '0:3' /linux-pi "$linux_pi" btrfs
    assert_mount_disjoint_accepted 'distinct backing devices/paths'
    # Pairwise writable paths must be checked without a
    # running daemon, both within one invocation and against configured peers.
    local a=$runtime/writable-a b=$runtime/writable-b peer=$runtime/writable-peer
    mkdir -- "$a" "$b" "$peer"
    write_mounts '0:1' / / ext4 '0:4' /shared "$a" ext4 '0:4' /shared-sibling "$b" ext4 '0:4' /peer "$peer" ext4
    run_sim_guard --mode writable --target "$a" "$b" --writable-peers "$peer" \
      || fail 'disjoint writable targets and peer were rejected'
    write_mounts '0:1' / / ext4 '0:4' /shared "$a" ext4 '0:4' /shared "$b" ext4 '0:4' /peer "$peer" ext4
    assert_guard_failure 'bind alias between writable targets' 'shares backing storage' \
      run_sim_guard --mode writable --target "$a" "$b"
    write_mounts '0:1' / / ext4 '0:4' /shared "$a" ext4 '0:4' /shared-sibling "$b" ext4 '0:4' /shared "$peer" ext4
    assert_guard_failure 'bind alias with a configured writable peer' 'shares backing storage' \
      run_sim_guard --mode writable --target "$a" --writable-peers "$peer"

    local mode invalid_json invalid=$tmp/invalid-mounts.json
    for invalid_json in '{"filesystems":[]}' \
      '{"filesystems":[{"maj:min":"0:1","fsroot":123,"target":"/","fstype":"ext4"}]}' \
      '{"filesystems":[{"maj:min":"0:1","fsroot":"/","target":"","fstype":"ext4"}]}' \
      '{"filesystems":[{"maj:min":"0:1","fsroot":"/","target":"/"}]}' \
      '{"filesystems":[{"maj:min":"0:1","fsroot":"/","target":"/","fstype":""}]}'; do
      printf '%s\n' "$invalid_json" > "$invalid"
      for mode in trusted writable; do
        SIM_LIST_OVERRIDE=$invalid assert_guard_failure "injected mount list ($mode): $invalid_json" \
          'cannot parse the host mount table' run_sim_pair "$mode"
      done
    done
    # A syntactically valid snapshot without a root mount is also unusable.
    write_mounts '0:2' /win-data "$input" ext4
    for mode in trusted writable; do
      assert_guard_failure "injected mount list ($mode): no host root mount" \
        'cannot determine the host root filesystem' run_sim_pair "$mode"
    done
    reset_paths
    local gcloud_alias=$runtime/linux-gcloud
    mkdir -- "$gcloud_alias"
    write_mounts '0:1' / / ext4 '0:2' /pi "$pi" ext4 '0:2' /pi-sibling "$gcloud_alias" ext4
    run_sim_guard --mode trusted --target "$pi" --readonly-peers "$gcloud_alias" \
      || fail 'trusted guard rejected gcloudDir on disjoint backing storage'
    write_mounts '0:1' / / ext4 '0:2' /pi "$pi" ext4 '0:2' /pi/gcloud "$gcloud_alias" ext4
    assert_guard_failure 'injected findmnt: gcloudDir bind alias into piDir' 'shares backing storage' \
      run_sim_guard --mode trusted --target "$pi" --readonly-peers "$gcloud_alias"
    pass 'injected findmnt: gcloudDir bind alias into piDir refused'
    pass 'injected findmnt snapshot (trusted/writable and pairwise writable aliases denied; malformed or rootless table denied; disjoint accepted)'
  }

  test_guard_mount_types_sim() {
    reset_paths
    local fs mode autofs_probe=$runtime/automount-probe real_stat
    mkdir -- "$pi/sub" "$autofs_probe" "$tmp/autofs-stat-shim"
    for mode in trusted writable; do
      # These backing tuples do not alias. Reject based on filesystem type alone.
      write_mounts '0:1' / / ext4 '0:2' /pi-data "$pi" ext4 '0:3' /refs "$pi/sub" ext4
      run_sim_pair "$mode" || fail "injected findmnt ($mode): disjoint non-overlay mounts were rejected"
      for fs in overlay overlayfs; do
        write_mounts '0:1' / / ext4 '0:2' /pi-data "$pi" "$fs"
        assert_guard_failure "injected findmnt ($mode): Pi rooted on $fs" 'overlay' run_sim_pair "$mode"
      done
      write_mounts '0:1' / / ext4 '0:2' /pi-data "$pi" ext4 '0:3' /refs "$pi/sub" overlay
      assert_guard_failure "injected findmnt ($mode): overlay submount under Pi" 'overlay' run_sim_pair "$mode"
    done

    real_stat=$(command -v stat)
    cat > "$tmp/autofs-stat-shim/stat" <<'SH'
#!/usr/bin/env bash
set -eu
for arg; do
  if [[ $arg == "$PROBE" ]]; then : > "$PROBE_MARKER"; fi
done
exec "$REAL_STAT" "$@"
SH
    chmod u+x -- "$tmp/autofs-stat-shim/stat"
    local marker=$tmp/autofs-stat-called
    run_stat_probe() {
      SIM_STAT=$tmp/autofs-stat-shim: REAL_STAT=$real_stat PROBE=$autofs_probe PROBE_MARKER=$marker \
        run_sim_pair trusted
    }
    # Positive control: the same path is probed when listed as a regular mount.
    write_mounts '0:1' / / ext4 '0:2' /pi-data "$pi" ext4 '0:4' / "$autofs_probe" ext4
    run_stat_probe || fail 'injected findmnt: unrelated ext4 mount was rejected'
    [[ -e $marker ]] || fail 'stat shim did not observe the regular mount probe'
    rm -- "$marker"
    write_mounts '0:1' / / ext4 '0:2' /pi-data "$pi" ext4 '0:4' / "$autofs_probe" autofs
    run_stat_probe || fail 'injected findmnt: unrelated autofs mount was rejected'
    [[ ! -e $marker ]] || fail 'guard stat-ed an unrelated autofs mount'
    pass 'injected findmnt types (overlay and overlayfs roots and nested overlay denied; unrelated autofs not stat-ed)'
  }

  test_guard_remote_mount_types_sim() {
    reset_paths
    local target=$pi peer=$input unrelated=$runtime/unrelated-mount mode fs placement status
    local -a accepted=()
    mkdir -- "$target/nested" "$peer/nested" "$unrelated"
    write_remote_mounts() {
      local target_fs=xfs peer_fs=btrfs target_nested_fs=tmpfs peer_nested_fs=ext4 unrelated_fs=ext4
      case $1 in
        target) target_fs=$2 ;;
        peer) peer_fs=$2 ;;
        target-descendant) target_nested_fs=$2 ;;
        peer-descendant) peer_nested_fs=$2 ;;
        unrelated) unrelated_fs=$2 ;;
      esac
      # Distinct device IDs and real directories prevent the existing alias
      # checks from noticing that remote mounts can expose the same server data.
      write_mounts '0:1' / / ext4 '0:2' /data "$target" "$target_fs" '0:3' /data "$peer" "$peer_fs" \
        '0:4' /data "$target/nested" "$target_nested_fs" '0:5' /data "$peer/nested" "$peer_nested_fs" \
        '0:6' /data "$unrelated" "$unrelated_fs"
    }
    for mode in trusted readonly writable; do
      for fs in nfs4 fuse.sshfs; do
        write_remote_mounts unrelated "$fs"
        run_sim_guard --mode "$mode" --target "$target" --against "$peer" > "$tmp/guard.log" 2>&1 \
          || fail "injected findmnt ($mode): disjoint local shares rejected with unrelated $fs mount (exit $?)"
      done
      pass "injected findmnt ($mode): unrelated nfs4 and fuse.sshfs accepted"
      for placement in target peer target-descendant peer-descendant; do
        for fs in nfs nfs4 cifs smb3 fuse.sshfs 9p virtiofs; do
          write_remote_mounts "$placement" "$fs"
          status=0
          run_sim_guard --mode "$mode" --target "$target" --against "$peer" > "$tmp/guard.log" 2>&1 || status=$?
          if (( status == 0 )); then accepted+=("$mode/$placement/$fs"); fi
        done
      done
    done
    if (( ${#accepted[@]} )); then
      printf 'FAIL: injected findmnt accepted unsupported backing (exit 0): %s\n' "${accepted[*]}" >&2
      exit 1
    fi
    pass 'injected findmnt: remote/FUSE backing refused for targets, peers, and their descendant mounts in all modes'
  }

  test_guard_inode_identity_sim() {
    # When realpath and findmnt report distinct spellings,
    # device/inode identity must catch same-directory and ancestor aliases.
    reset_paths
    local dir=$runtime/dir real_stat
    mkdir -p -- "$dir/PI" "$dir/Pi/refs" "$dir/pi/sub" "$dir/a" "$dir/b" "$tmp/stat-shim"
    real_stat=$(command -v stat)
    cat > "$tmp/stat-shim/stat" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ $# -ge 4 && $1 == --printf && ( $2 == '%d:%i\0' || $2 == '%d:%i\0%n\0' ) && $3 == -- ]]; then
  format=$2
  shift 3
  for path; do
    case $path in
      "$INODE_DIR") ino=100 ;;
      "$INODE_DIR/PI"|"$INODE_DIR/Pi"|"$INODE_DIR/pi") ino=500 ;;
      "$INODE_DIR/Pi/refs") ino=504 ;;
      "$INODE_DIR/pi/sub") ino=503 ;;
      "$INODE_DIR/a") ino=501 ;;
      "$INODE_DIR/b") ino=502 ;;
      *) "$REAL_STAT" --printf "$format" -- "$path"; continue ;;
    esac
    printf '700001:%s\0' "$ino"
    if [[ $format == *%n* ]]; then printf '%s\0' "$path"; fi
  done
else
  exec "$REAL_STAT" "$@"
fi
SH
    chmod u+x -- "$tmp/stat-shim/stat"
    write_mounts '0:1' / / ext4 '0:5' /case/Pi "$dir/Pi" ext4 '0:5' /case/pi "$dir/pi" ext4 \
      '0:5' /case/a "$dir/a" ext4 '0:5' /case/b "$dir/b" ext4
    inode_pair() {
      local mode=$1 a=$2 b=$3
      SIM_STAT=$tmp/stat-shim: REAL_STAT=$real_stat INODE_DIR=$dir \
        run_sim_guard --mode "$mode" --target "$a" --against "$b"
    }
    local mode
    for mode in trusted writable; do
      inode_pair "$mode" "$dir/a" "$dir/b" || fail "injected stat ($mode): siblings sharing a parent inode were rejected"
      assert_guard_failure "injected stat ($mode): different spelling, same directory" 'device:inode 700001:500' \
        inode_pair "$mode" "$dir/Pi" "$dir/pi"
      assert_guard_failure "injected stat ($mode): different spelling, nested directory" 'device:inode 700001:500' \
        inode_pair "$mode" "$dir/Pi" "$dir/pi/sub"
      assert_guard_failure "injected stat ($mode): different spelling, nested directory (reversed)" 'device:inode 700001:500' \
        inode_pair "$mode" "$dir/pi/sub" "$dir/Pi"
    done
    # The spelling of the nested mount's parent differs from the Pi target,
    # but stat reports that both names reach the same directory inode.
    write_mounts '0:1' / / ext4 '0:7' /guest "$input" ext4 '0:8' /unrelated "$dir/Pi/refs" ext4
    inode_pair trusted "$dir/PI" "$input" || fail 'case-folded nested mount with disjoint backing was rejected'
    write_mounts '0:1' / / ext4 '0:7' /guest "$input" ext4 '0:7' /guest "$dir/Pi/refs" ext4
    assert_guard_failure 'case-folded Pi parent hides a guest-writable nested mount' 'shares backing storage' \
      inode_pair trusted "$dir/PI" "$input"
    pass 'injected case-folded directory and mount ancestry (same, nested, and guest-backed submount denied; disjoint accepted)'
  }

  test_guard_proc_sim() {
    reset_paths
    local pid_dir=$fake_proc/1234 exe_dir=$tmp/bin disjoint_trusted=$runtime/unrelated-trusted
    local export_dir=$runtime/disjoint-export target
    mkdir -- "$pid_dir" "$exe_dir" "$pi/sub" "$disjoint_trusted" "$export_dir"
    : > "$exe_dir/virtiofsd"
    write_mounts '0:1' / / ext4
    write_daemon() {
      local exe=$1
      shift
      ln -sfn -- "$exe" "$pid_dir/exe"
      printf '%s\0' /bin/virtiofsd "$@" > "$pid_dir/cmdline"
      # Ordinary, host-like root: only argv identifies the export initially.
      printf '%s\n' '40 1 0:1 / / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    }
    probe_writable_pi() {
      run_sim_guard --mode writable --target "${1:-$pi}" --against "$disjoint_trusted"
    }
    assert_writable_daemon_denied() {
      local probe=$1 shared=$2
      assert_guard_failure "injected /proc: $probe (trusted)" \
        "overlaps guest-writable directory $shared" run_sim_pair trusted
      assert_guard_failure "injected /proc: $probe (writable)" \
        "overlaps running writable export $shared" probe_writable_pi
    }
    write_daemon "$exe_dir/virtiofsd" "--shared-dir=$pi"
    assert_writable_daemon_denied 'writable daemon using equals-form shared-dir' "$pi"
    write_daemon "$exe_dir/virtiofsd" --shared-dir "$pi/sub"
    assert_writable_daemon_denied 'writable daemon using split shared-dir' "$pi/sub"

    local bad_form
    for bad_form in missing relative; do
      case $bad_form in
        missing) write_daemon "$exe_dir/virtiofsd" ;;
        relative) write_daemon "$exe_dir/virtiofsd" --shared-dir relative/only ;;
      esac
      assert_guard_failure "injected /proc: $bad_form shared-dir (trusted)" \
        'cannot identify the absolute export path of a virtiofsd' run_sim_pair trusted
      assert_guard_failure "injected /proc: $bad_form shared-dir (writable)" \
        'cannot identify the absolute export path of a virtiofsd' probe_writable_pi
    done
    write_daemon /bin/python3
    run_sim_pair trusted || fail 'injected /proc: trusted mode rejected a non-virtiofsd with a spoofed argv[0]'
    probe_writable_pi || fail 'injected /proc: writable mode rejected a non-virtiofsd with a spoofed argv[0]'

    write_daemon "$exe_dir/virtiofsd (deleted)" "--shared-dir=$pi"
    assert_writable_daemon_denied 'writable daemon whose executable was deleted' "$pi"

    # A disjoint argv export isn't decisive: the running namespace can still
    # be rooted in the original backing directory. Mountinfo escapes spaces.
    write_mounts '0:1' / / ext4 '0:2' '/pi data' "$pi" ext4
    write_daemon "$exe_dir/virtiofsd" "--shared-dir=$export_dir"
    printf '%s\n' '40 1 0:3 /pi\040data / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    run_sim_pair trusted && probe_writable_pi || fail 'injected /proc: disjoint argv and opened root were not accepted'
    printf '%s\n' '40 1 0:2 /pi\040data / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    assert_guard_failure 'injected /proc: pivoted root aliases Pi (trusted)' 'live opened root' run_sim_pair trusted
    assert_guard_failure 'injected /proc: pivoted root aliases Pi (writable)' 'live opened root' probe_writable_pi

    # A pinned path is private to the serving unit; only mountinfo can identify it.
    write_daemon "$exe_dir/virtiofsd" '--shared-dir=/tmp/sandboxvm-pinned-share'
    assert_guard_failure 'injected /proc: non-pivoted pinned daemon without export mount' 'no exported mount' run_sim_pair trusted
    local parent_pid=$fake_proc/1001 child_pid=$fake_proc/1002
    mkdir -- "$parent_pid" "$child_pid"
    mv -- "$pid_dir/exe" "$pid_dir/cmdline" "$pid_dir/mountinfo" "$parent_pid/"
    local host_root='40 1 0:1 / / rw - ext4 /dev/fixture rw'
    printf '%s\n' "$host_root" '41 40 0:3 /elsewhere /tmp/sandboxvm-pinned-share rw - ext4 /dev/fixture rw' > "$parent_pid/mountinfo"
    run_sim_pair trusted || fail 'injected /proc: disjoint non-pivoted pinned export was not accepted'
    (
      pid_dir=$child_pid
      write_daemon "$exe_dir/virtiofsd" '--shared-dir=/tmp/sandboxvm-pinned-share'
      printf '%s\n' '40 1 0:3 /elsewhere / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    )
    run_sim_pair trusted || fail 'injected /proc: disjoint pinned fork-and-wait pair was not accepted'
    rm -- "$child_pid/exe" "$child_pid/cmdline" "$child_pid/mountinfo"
    rmdir -- "$child_pid"
    printf '%s\n' "$host_root" '41 40 0:2 /pi\040data /tmp/sandboxvm-pinned-share rw - ext4 /dev/fixture rw' > "$parent_pid/mountinfo"
    assert_guard_failure 'injected /proc: non-pivoted pinned export aliases Pi' 'live opened root' run_sim_pair trusted
    mv -- "$parent_pid/exe" "$parent_pid/cmdline" "$parent_pid/mountinfo" "$pid_dir/"
    rmdir -- "$parent_pid"
    printf '%s\n' '40 1 0:3 /elsewhere / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    run_sim_pair trusted || fail 'injected /proc: disjoint pivoted pinned export was not accepted'
    printf '%s\n' '40 1 0:2 /pi\040data / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    assert_guard_failure 'injected /proc: pivoted pinned export aliases Pi' 'live opened root' run_sim_pair trusted
    write_daemon "$exe_dir/virtiofsd" "--shared-dir=$export_dir"

    # Pi is mounted on independent storage. Its parent alone aliases what the
    # running daemon exports, so endpoint validation by itself would miss this.
    local resolve_shim=$tmp/realpath-shim real_realpath endpoint_seen=$tmp/pi-resolved
    real_realpath=$(command -v realpath)
    mkdir -- "$resolve_shim"
    cat > "$resolve_shim/realpath" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ ${!#} == "$PI_ENDPOINT" ]]; then : > "$ENDPOINT_SEEN"; fi
exec "$REAL_REALPATH" "$@"
SH
    chmod u+x -- "$resolve_shim/realpath"
    probe_pi_endpoint() {
      SIM_STAT=$resolve_shim: REAL_REALPATH=$real_realpath PI_ENDPOINT=$pi ENDPOINT_SEEN=$endpoint_seen run_sim_pair trusted
    }
    printf '%s\n' '40 1 0:8 /live-write / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    write_mounts '0:1' / / ext4 '0:8' /disjoint "${pi%/*}" ext4 '0:2' '/pi data' "$pi" ext4
    probe_pi_endpoint && [[ -f $endpoint_seen ]] || fail 'disjoint parent control did not reach Pi endpoint resolution'
    rm -- "$endpoint_seen"
    write_mounts '0:1' / / ext4 '0:8' /live-write "${pi%/*}" ext4 '0:2' '/pi data' "$pi" ext4
    assert_guard_failure 'injected findmnt: Pi parent aliases live writable export' "ancestor ${pi%/*} of $pi shares backing storage" probe_pi_endpoint
    [[ ! -e $endpoint_seen ]] || fail 'Pi endpoint was resolved before rejecting its writable parent'
    pass 'live pinned exports (disjoint non-pivoted, pivoted and fork pair accepted; aliases and missing pinned mount refused); writable parent bind alias refused before Pi endpoint resolution'
    write_mounts '0:1' / / ext4 '0:2' '/pi data' "$pi" ext4

    # Neither the daemon's argv nor its pivoted root aliases Pi; only /refs does.
    printf '%s\n' '40 1 0:3 /elsewhere / rw - ext4 /dev/fixture rw' \
      '41 40 0:2 /non-pi /refs rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    run_sim_pair trusted && probe_writable_pi || fail 'injected /proc: disjoint pivoted submount was rejected'
    printf '%s\n' '40 1 0:3 /elsewhere / rw - ext4 /dev/fixture rw' \
      '41 40 0:2 /non-pi /refs rw - overlay overlay rw' > "$pid_dir/mountinfo"
    assert_guard_failure 'injected /proc: pivoted overlay submount (trusted)' 'overlay' run_sim_pair trusted
    assert_guard_failure 'injected /proc: pivoted overlay submount (writable)' 'overlay' probe_writable_pi
    printf '%s\n' '40 1 0:3 /elsewhere / rw - ext4 /dev/fixture rw' \
      '41 40 0:2 /pi\040data /refs rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    assert_guard_failure 'injected /proc: retained /refs submount aliases Pi' 'live opened root' run_sim_pair trusted

    # Hold the mountpoint and backing tuple fixed: only the fstype changes.
    printf '%s\n' '40 1 0:3 /elsewhere / rw - ext4 /dev/fixture rw' \
      '41 40 0:2 /pi\040data /proc rw - proc proc rw' > "$pid_dir/mountinfo"
    run_sim_pair trusted && probe_writable_pi || fail 'injected /proc: pivoted proc filesystem was not ignored'
    printf '%s\n' '40 1 0:3 /elsewhere / rw - ext4 /dev/fixture rw' \
      '41 40 0:2 /pi\040data /proc rw - ext4 /dev/vda1 rw' > "$pid_dir/mountinfo"
    assert_guard_failure 'injected /proc: real /proc submount aliases Pi (trusted)' 'live opened root' run_sim_pair trusted
    assert_guard_failure 'injected /proc: real /proc submount aliases Pi (writable)' 'live opened root' probe_writable_pi

    # A disjoint argv path does not excuse a dedicated
    # namespace root export. Conversely, the host root itself is not an export.
    write_daemon "$exe_dir/virtiofsd" "--shared-dir=$export_dir"
    write_mounts '0:1' / / ext4
    run_sim_pair trusted && probe_writable_pi || fail 'injected /proc: host root was mistaken for a live export'
    write_mounts '0:1' / / ext4 '259:99' / "$pi" ext4
    printf '%s\n' '40 1 259:99 / / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    assert_guard_failure 'injected /proc: dedicated filesystem root aliases Pi (trusted)' 'live opened root' run_sim_pair trusted
    assert_guard_failure 'injected /proc: dedicated filesystem root aliases Pi (writable)' 'live opened root' probe_writable_pi

    # A same-device root with a different FSROOT is not the host root either.
    write_mounts '0:1' /host-root / ext4 '0:1' /private-export "$pi" ext4
    printf '%s\n' '40 1 0:1 /host-root / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    run_sim_pair trusted && probe_writable_pi || fail 'injected /proc: host root with non-root FSROOT was rejected'
    printf '%s\n' '40 1 0:1 /private-export / rw - ext4 /dev/fixture rw' > "$pid_dir/mountinfo"
    assert_guard_failure 'injected /proc: same device but different FSROOT aliases Pi (trusted)' 'live opened root' run_sim_pair trusted
    assert_guard_failure 'injected /proc: same device but different FSROOT aliases Pi (writable)' 'live opened root' probe_writable_pi

    # Bash -O follows symlinks. Reach a genuinely foreign-owned directory
    # without chown/root privileges. A successful guard alone is insufficient:
    # an unrelated/vanished process might pass even if the guard opens cmdline.
    local foreign_pid=$fake_proc/99999 trace=$tmp/proc.trace trace_status=0
    if [[ -d /proc/1 && ! -O /proc/1 ]]; then
      ln -s -- /proc/1 "$foreign_pid"
      [[ -d $foreign_pid && ! -O $foreign_pid && -O $pid_dir ]] || fail 'broken proc ownership fixture'
      write_mounts '0:1' / / ext4
      write_daemon "$exe_dir/virtiofsd" "--shared-dir=$export_dir"
      if command -v strace > /dev/null 2>&1 && strace -qq -e trace=open,openat,openat2 -o "$trace" true; then
        local -a sim_runner=(strace -f -qq -e 'trace=open,openat,openat2' -s 4096 -o "$trace")
        run_sim_pair trusted || fail 'injected /proc: non-owned PID caused guard rejection'
        grep -Fq -- "\"$pid_dir/cmdline\"" "$trace" || fail 'trace did not observe the owned PID positive control'
        grep -Fq -- "\"$foreign_pid/cmdline\"" "$trace" || trace_status=$?
        [[ $trace_status == 1 ]] || fail "could not prove the guard left foreign-owned cmdline unopened (grep exit $trace_status)"
        sim_runner=()
        pass 'injected /proc ownership: owned cmdline opened; foreign-owned cmdline not opened'
      else
        run_sim_pair trusted || fail 'injected /proc: non-owned PID caused guard rejection'
        [[ ${REQUIRE_STRACE:-0} != 1 ]] || fail 'REQUIRE_STRACE=1 but strace is unavailable or unusable'
        skip 'strace unavailable or unusable; foreign-owned cmdline non-access is unverified'
      fi
    else
      [[ ${REQUIRE_STRACE:-0} != 1 ]] || fail 'REQUIRE_STRACE=1 but /proc/1 is not available as a foreign-owned PID'
      skip '/proc/1 is not an available foreign-owned PID; cmdline non-access is unverified'
    fi

    write_mounts '0:1' / / ext4
    local pi_socket=/run/sandboxvm-win-agent/virtiofs-pi.sock
    local gcloud_socket=/run/sandboxvm-win-agent/virtiofs-gcloud.sock
    write_daemon "$exe_dir/virtiofsd" --readonly "--shared-dir=$pi/sub" "--socket-path=$gcloud_socket"
    assert_guard_failure 'active gcloud daemon inside piDir (no exemption)' "overlaps read-only export $pi/sub" \
      run_sim_guard --mode trusted --target "$pi"
    assert_guard_failure 'active gcloud daemon must not get a different socket exemption' "overlaps read-only export $pi/sub" \
      run_sim_guard --mode trusted --target "$pi" --allow-self-socket "$pi_socket"
    run_sim_guard --mode readonly --target "$pi/sub" \
      || fail 'readonly guard rejected another readonly daemon serving the same gcloudDir'
    write_daemon "$exe_dir/virtiofsd" --readonly "--shared-dir=$pi" "--socket-path=$pi_socket"
    assert_guard_failure 'active Pi daemon without its socket exemption' "overlaps read-only export $pi" \
      run_sim_guard --mode trusted --target "$pi"
    run_sim_guard --mode trusted --target "$pi" --allow-self-socket "$pi_socket" \
      || fail 'trusted guard rejected the active daemon on the exact allowed Pi socket'
    assert_guard_failure 'gcloudDir started after active Pi daemon' "overlaps trusted piDir $pi" \
      run_sim_guard --mode readonly --target "$pi/sub"
    pass 'injected /proc: active readonly gcloud and Pi exports (both start orders; exact self-socket exemption; shared gcloud accepted)'
    for target in "$pi" "$pi/sub"; do
      assert_guard_failure "injected /proc: writable target $target overlaps active readonly export" \
        "overlaps trusted/read-only export $pi" probe_writable_pi "$target"
    done
    # For each non-Git read-only export, check configured overlaps before
    # either unit starts, then isolate the active-daemon check in both orders.
    local readonly_export
    for readonly_export in "$runtime/gcloud" "$runtime/hostkey"; do
      mkdir -- "$readonly_export" "$readonly_export/inside"
      rm -- "$pid_dir/exe"
      run_sim_guard --mode writable --target "$input" --against "$readonly_export" \
          || fail 'writable guard rejected a disjoint configured read-only export'
      assert_guard_failure 'writable export against configured gcloud/host-key share' 'overlaps trusted/read-only export' \
        run_sim_guard --mode writable --target "$readonly_export/inside" --against "$readonly_export"
      write_daemon "$exe_dir/virtiofsd" "--shared-dir=$readonly_export/inside"
      run_sim_guard --mode readonly --target "$export_dir" || fail 'readonly guard rejected a disjoint active writable export'
      assert_guard_failure 'gcloud/host-key share started second' 'overlaps guest-writable directory' \
        run_sim_guard --mode readonly --target "$readonly_export"
      write_daemon "$exe_dir/virtiofsd" --readonly "--shared-dir=$readonly_export"
      run_sim_guard --mode writable --target "$input" || fail 'writable guard rejected a disjoint active read-only export'
      assert_guard_failure 'writable export started second after gcloud/host-key share' 'overlaps trusted/read-only export' \
        run_sim_guard --mode writable --target "$readonly_export/inside"
    done
    # A clean earlier daemon must not short-circuit scanning later daemons.
    rm -- "$pid_dir/exe" "$pid_dir/cmdline" "$pid_dir/mountinfo"
    rmdir -- "$pid_dir"
    pid_dir=$fake_proc/1001
    mkdir -- "$pid_dir"
    write_daemon "$exe_dir/virtiofsd" "--shared-dir=$export_dir"
    run_sim_pair trusted && probe_writable_pi || fail 'injected /proc: clean PID 1001 was not accepted alone'
    pid_dir=$fake_proc/1002
    mkdir -- "$pid_dir"
    write_daemon "$exe_dir/virtiofsd"
    local diagnostic="cannot identify the absolute export path of a virtiofsd (from $pid_dir)"
    assert_guard_failure 'injected /proc: malformed PID after clean PID (trusted)' "$diagnostic" run_sim_pair trusted
    assert_guard_failure 'injected /proc: malformed PID after clean PID (writable)' "$diagnostic" probe_writable_pi
    pass 'injected /proc virtiofsd (argv, executable, multi-PID refusal, pivoted overlay refusal, mount backing, and gcloud/host-key start orders)'
  }

  test_guard_live_lease() (
    reset_paths
    local generation_a=$runtime/old-readonly-share old_export=$runtime/old-writable-export
    local holder lease start stale
    mkdir -- "$generation_a" "$old_export"
    mkdir -p -- "$T/leases"
    write_mounts '0:1' / / ext4 '0:2' /shared "$old_export" ext4 '0:2' /shared/pi "$pi" ext4
    run_sim_guard --mode writable --target "$old_export" --against "$generation_a" \
      || fail 'old configuration would not allow the old writable export'
    # The new configuration's --against list omits the old export. Its
    # backing overlap can only be detected via the startup lease, not argv.
    run_sim_guard --mode trusted --target "$pi" --against "$input" \
      || fail 'new configuration rejected the same target without a lease'
    sleep 60 &
    holder=$!
    trap 'kill "$holder" 2>/dev/null || :; wait "$holder" 2>/dev/null || :;
      rm -f -- "$fake_proc/$holder/stat"; rmdir -- "$fake_proc/$holder"' EXIT
    mkdir -- "$fake_proc/$holder"
    ln -s -- "/proc/$holder/stat" "$fake_proc/$holder/stat"
    start=$(awk -F '[)] ' '{split($NF, field, " "); print field[20]}' "/proc/$holder/stat")
    [[ $start =~ ^[0-9]+$ ]] || fail 'could not read live lease holder start time'
    lease=$T/leases/$holder.lease
    printf '%s\0' writable "$holder" "$start" /run/old-virtiofs.sock '0:2' /shared > "$lease"
    assert_guard_failure 'new generation conflicts with a live startup lease' 'shares backing storage' \
      run_sim_guard --mode trusted --target "$pi" --against "$input"
    [[ -f $lease ]] || fail 'guard removed a live lease'
    # Keep the PID alive and change only starttime, modeling PID reuse.
    stale=$((start + 1))
    printf '%s\0' writable "$holder" "$stale" /run/old-virtiofs.sock '0:2' /shared > "$lease"
    kill -0 "$holder" || fail 'lease holder died before PID reuse check'
    run_sim_guard --mode trusted --target "$pi" --against "$input" \
      || fail 'new generation was blocked by a live PID with a stale start time'
    [[ ! -e $lease ]] || fail 'guard did not remove the stale lease'
    pass 'cross-generation startup lease (live PID/starttime denied overlapping backing; stale starttime removed and startup accepted)'
  )

  test_host_guard
  test_guard_cli_and_lock
  test_guard_real_paths
  test_guard_readonly_peers
  test_guard_exclusive_owner
  test_pin_and_exec_sim
  test_guard_findmnt_sim
  test_guard_mount_types_sim
  test_guard_inode_identity_sim
  check_contract test_guard_remote_mount_types_sim
  test_guard_live_lease
  test_guard_proc_sim
)

main() {
  test_tmpdir_validation "$REPO_ROOT/machines/sandboxvm/test-share-isolation.sh"
  test_fixture_inputs
  test_nix_assertions
  test_runtime_guard
  report_skips
  [[ ! -e $T/contract-failed ]] || fail 'one or more share isolation contract checks failed'
}

main "$@"
