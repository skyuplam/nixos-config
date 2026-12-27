# Helpers shared by the Cloud Hypervisor guests that systemd runs directly
# (./windows-guest.nix and ./fleet-windows-guest.nix). Nothing here knows about
# host shares.
{
  lib,
  pkgs,
}: let
  stateRoot = "/var/lib/sandboxvm";
  ip = lib.getExe' pkgs.iproute2 "ip";

  # Systemd hardening shared by the per-VM units.
  commonHardening = {
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    SystemCallArchitectures = "native";
  };
in {
  inherit stateRoot commonHardening;

  mkVmUser = vm: {
    users."sandboxvm-${vm.id}" = {
      isSystemUser = true;
      group = "sandboxvm-${vm.id}";
      description = "Cloud Hypervisor for sandbox VM ${vm.id}";
    };
    groups."sandboxvm-${vm.id}" = {};
  };

  # The per-VM directories. `stateRoot` itself is declared once, in ./default.nix.
  mkBaseTmpfiles = vm: [
    # Root-owned: only the disk units write here. The VM user may only
    # traverse it to open its own disks.
    "d ${stateRoot}/${vm.id} 0710 root sandboxvm-${vm.id} -"
    # API, serial and (interactive guests) vhost-user sockets.
    "d /run/sandboxvm-${vm.id} 0750 sandboxvm-${vm.id} sandboxvm-${vm.id} -"
  ];

  mkTapUnit = {
    name,
    vm,
    extraServiceConfig ? {},
  }: let
    # One tap queue pair per vCPU, matching the num_queues=2*vcpu of the
    # hypervisor's --net argument; single-queue otherwise.
    tapMultiQueue = vm.vcpu > 1;
  in {
    description = "Tap interface for sandbox VM ${name}";
    partOf = ["sandboxvm-${vm.id}.service"];
    restartIfChanged = false;
    serviceConfig =
      commonHardening
      // {
        Type = "oneshot";
        RemainAfterExit = true;
        CapabilityBoundingSet = "CAP_NET_ADMIN";
        # `ip tuntap` uses /dev/net/tun ioctls; `ip link` uses netlink.
        DeviceAllow = ["/dev/net/tun rw"];
        RestrictAddressFamilies = "AF_NETLINK AF_UNIX AF_INET";
        ProtectSystem = "strict";
        ProtectHome = true;
        ExecStop = "${ip} link delete ${vm.tap}";
      }
      // extraServiceConfig;
    # networkd enslaves it to the bridge as an isolated port (network.nix).
    script = ''
      set -euo pipefail
      if [ -e /sys/class/net/${vm.tap} ]; then
        ${ip} link delete ${vm.tap}
      fi
      ${ip} tuntap add name ${vm.tap} mode tap user sandboxvm-${vm.id} vnet_hdr${lib.optionalString tapMultiQueue " multi_queue"}
      ${ip} link set ${vm.tap} up
    '';
  };

  # The oneshot that provides a VM's disposable system disk; `script` creates it
  # (see `publishDisk`).
  mkDisposableDiskUnit = {
    name,
    vm,
    disk,
    script,
    extraServiceConfig ? {},
  }: {
    description = "Disposable disk for sandbox VM ${name}";
    partOf = ["sandboxvm-${vm.id}.service"];
    restartIfChanged = false;
    serviceConfig =
      commonHardening
      // {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
        # Root owns the state dir and the source image; it only needs to hand
        # the copy to the VM user.
        CapabilityBoundingSet = "CAP_CHOWN";
        PrivateNetwork = true;
        RestrictAddressFamilies = "AF_UNIX";
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = ["${stateRoot}/${vm.id}"];
        # Discard the session's disk on stop so nothing it wrote lingers.
        ExecStop = "${pkgs.coreutils}/bin/rm -f ${disk}";
      }
      // extraServiceConfig;
    inherit script;
  };

  # Shell lines publishing a fresh copy of `source` (a shell word) as `disk`.
  # The caller sets `$tmp` and removes it on exit.
  publishDisk = {
    source,
    disk,
    vm,
  }: ''
    rm -f ${disk} "$tmp"
    # reflink=always: refuse a full copy of a multi-GB image if the
    # filesystem cannot share extents.
    cp --reflink=always ${source} "$tmp"
    chmod 0600 "$tmp"
    chown sandboxvm-${vm.id}:sandboxvm-${vm.id} "$tmp"
    mv -f "$tmp" ${disk}
  '';
}
