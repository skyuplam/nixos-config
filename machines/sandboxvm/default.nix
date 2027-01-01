{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.sandboxvm;
  inherit (import ./ch-common.nix {inherit lib pkgs;}) stateRoot;

  # Existing Linux (NixOS) agent VM. Its id stays "pi-agent" so the sops
  # secret, staging unit and guest disk serials keep their current names.
  linux = inputs.nix-secrets.sandboxvm;

  # Optional Windows agent VM. Absent from nix-secrets until a golden image
  # exists; see ./windows/README.md for the expected attributes.
  windows = inputs.nix-secrets.sandboxvmWindows or null;

  # Optional dedicated Fleet worker VM (shareless; ./fleet-nixos-guest.nix).
  # Absent from nix-secrets until the operator provisions it. Deliberately has
  # no inputDir, piDir or gcloudDir.
  fleetLinux = inputs.nix-secrets.sandboxvmFleet or null;

  # Optional second Linux Fleet worker VM, with the same attributes as
  # `fleetLinux`.
  fleetLinux2 = inputs.nix-secrets.sandboxvmFleet2 or null;

  # Optional Rust verifier Fleet worker VM, with the same attributes as
  # `fleetLinux`.
  fleetRustVerifier = inputs.nix-secrets.sandboxvmFleetRustVerifier or null;

  mkFleetLinuxVm = profile: vm:
    {
      os = "fleet-nixos";
      inherit (vm) id tap mac guestAddress vcpu memoryMiB sshHostPublicKey;
      fleetNixos = {
        inherit profile;
        inherit (vm) forcedCommandAuthorizedKey agentUid agentGid vsockCid varDiskMiB workDiskMiB nixStoreMiB;
      };
    }
    // lib.optionalAttrs (vm ? sshHostKeySecret) {inherit (vm) sshHostKeySecret;};

  # Optional dedicated Windows Fleet worker VM (shareless;
  # ./fleet-windows-guest.nix). Like fleetLinux, it has no inputDir, piDir or
  # gcloudDir.
  fleetWindows = inputs.nix-secrets.sandboxvmFleetWindows or null;

  isFleet = vm: vm.os == "fleet-nixos" || vm.os == "fleet-windows";

  vmList = lib.attrValues cfg.vms;
  allUnique = values: lib.length values == lib.length (lib.unique values);
  # A missing CID means no vsock device, so it cannot collide.
  vsockCids = lib.filter (cid: cid != null) (
    map (vm: vm.nixos.vsockCid) (lib.filter (vm: vm.os == "nixos") vmList)
    ++ map (vm: vm.fleetNixos.vsockCid) (lib.filter (vm: vm.os == "fleet-nixos") vmList)
  );
in {
  imports = [
    inputs.microvm.nixosModules.host
    ./fleet-nixos-guest.nix
    ./fleet-windows-guest.nix
    ./host-keys.nix
    ./network.nix
    ./nixos-guest.nix
    ./options.nix
    ./share-isolation.nix
    ./windows-guest.nix
  ];

  sandboxvm = {
    network = {
      inherit (linux) bridge subnet hostAddress prefixLength egressInterface;
    };

    vms =
      {
        ${linux.name} = {
          os = "nixos";
          id = "pi-agent";
          sshHostKeySecret = "pi-agent-ssh-host-key";
          inherit (linux) tap mac guestAddress vcpu memoryMiB sshHostPublicKey inputDir piDir gcloudDir;
          nixos = {
            inherit (linux) authorizedKey agentUid agentGid vsockCid varDiskMiB workDiskMiB nixStoreMiB;
          };
        };
      }
      // lib.optionalAttrs (windows != null) {
        ${windows.name} = {
          os = "windows";
          inherit (windows) id tap mac guestAddress vcpu memoryMiB sshHostPublicKey inputDir piDir gcloudDir;
          windows =
            lib.optionalAttrs (windows ? goldenImage) {inherit (windows) goldenImage;}
            // lib.optionalAttrs (windows ? maxPhysBits) {inherit (windows) maxPhysBits;}
            // lib.optionalAttrs (windows ? workDiskGiB) {inherit (windows) workDiskGiB;}
            // lib.optionalAttrs (windows ? piOwnerUid) {inherit (windows) piOwnerUid;};
        };
      }
      // lib.optionalAttrs (fleetLinux != null) {
        ${fleetLinux.name} = mkFleetLinuxVm "standard" fleetLinux;
      }
      // lib.optionalAttrs (fleetLinux2 != null) {
        ${fleetLinux2.name} = mkFleetLinuxVm "standard" fleetLinux2;
      }
      // lib.optionalAttrs (fleetRustVerifier != null) {
        ${fleetRustVerifier.name} = mkFleetLinuxVm "rust-verifier" fleetRustVerifier;
      }
      // lib.optionalAttrs (fleetWindows != null) {
        ${fleetWindows.name} =
          {
            os = "fleet-windows";
            inherit (fleetWindows) id tap mac guestAddress vcpu memoryMiB sshHostPublicKey;
            fleetWindows =
              lib.optionalAttrs (fleetWindows ? baseImage) {inherit (fleetWindows) baseImage;}
              // lib.optionalAttrs (fleetWindows ? maxPhysBits) {inherit (fleetWindows) maxPhysBits;}
              // lib.optionalAttrs (fleetWindows ? runtimeDisk) {inherit (fleetWindows) runtimeDisk;}
              // lib.optionalAttrs (fleetWindows ? readyTimeoutSec) {inherit (fleetWindows) readyTimeoutSec;};
          }
          // lib.optionalAttrs (fleetWindows ? sshHostKeySecret) {inherit (fleetWindows) sshHostKeySecret;};
      };
  };

  systemd.tmpfiles.rules =
    lib.optionals (cfg.vms != {}) [
      # Allow Cloud Hypervisor's MADV_HUGEPAGE (thp=on) to back shared=on guest
      # RAM (required by virtiofs) with 2 MiB transparent huge pages.
      "w- /sys/kernel/mm/transparent_hugepage/shmem_enabled - - - - advise"
    ]
    # Shared by both Cloud Hypervisor backends, so declared here, once.
    ++ lib.optional (lib.any (vm: vm.os == "windows" || vm.os == "fleet-windows") vmList)
    "d ${stateRoot} 0755 root root -";

  assertions =
    [
      {
        assertion = lib.all (name: builtins.match "[a-z][a-z0-9-]{0,62}" name != null) (lib.attrNames cfg.vms);
        message = "sandboxvm: VM names must be lowercase hostnames.";
      }
      {
        assertion = allUnique (map (vm: vm.id) vmList);
        message = "sandboxvm: VM ids must be unique.";
      }
      {
        assertion = allUnique (map (vm: vm.tap) vmList);
        message = "sandboxvm: tap interfaces must be unique.";
      }
      {
        assertion = allUnique (map (vm: lib.toLower vm.mac) vmList);
        message = "sandboxvm: MAC addresses must be unique.";
      }
      {
        assertion = allUnique (map (vm: vm.guestAddress) vmList);
        message = "sandboxvm: guest addresses must be unique.";
      }
      {
        assertion = allUnique vsockCids;
        message = "sandboxvm: microVM vsock CIDs must be unique.";
      }
      {
        assertion = lib.all (vm: vm.guestAddress != cfg.network.hostAddress) vmList;
        message = "sandboxvm: a guest address equals the host bridge address.";
      }
      {
        assertion = allUnique (map (vm: vm.sshHostPublicKey) vmList);
        message = "sandboxvm: each VM needs its own SSH host key.";
      }
    ]
    ++ map (vm: {
      assertion = isFleet vm || (vm.inputDir != null && vm.piDir != null && vm.gcloudDir != null);
      message = "sandboxvm: ${vm.os} VM ${vm.id} needs inputDir, piDir and gcloudDir.";
    })
    vmList
    ++ map (vm: {
      # Fail closed: a Fleet VM never receives a host share.
      assertion = !isFleet vm || (vm.inputDir == null && vm.piDir == null && vm.gcloudDir == null);
      message = "sandboxvm: ${vm.os} VM ${vm.id} must not have inputDir, piDir or gcloudDir (it is shareless).";
    })
    vmList
    ++ map (vm: {
      # ./nixos-guest.nix and the Windows guests only handle the classic
      # Ed25519 host key (`ssh_host_ed25519_key`); fail closed otherwise.
      assertion = vm.os == "fleet-nixos" || lib.hasPrefix "ssh-ed25519 " vm.sshHostPublicKey;
      message = "sandboxvm: ${vm.os} VM ${vm.id} must use an ssh-ed25519 host key (only fleet-nixos supports ssh-mldsa44-ed25519).";
    })
    vmList
    ++ map (vm: {
      assertion = vm.tap != cfg.network.bridge && vm.tap != cfg.network.egressInterface;
      message = "sandboxvm: tap ${vm.tap} collides with the bridge or egress interface.";
    })
    vmList;
}
