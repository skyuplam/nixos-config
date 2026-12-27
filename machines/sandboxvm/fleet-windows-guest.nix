# Dedicated Windows Fleet worker guests ("fleet-windows"): Cloud Hypervisor run
# directly by systemd.
#
# Unlike ./windows-guest.nix (interactive agent VM) this guest is SHARELESS:
# there is no virtiofsd and no shared memory. It gets three block devices only:
# a disposable copy of the sealed base image, the read-only Fleet runtime disk
# and a read-only disk holding nothing but its SSH host key.
#
# Per VM <id>, `systemctl start sandboxvm-<id>` pulls in:
#   <id>-ssh-host-key            stage and verify the pinned key (host-keys.nix)
#   sandboxvm-<id>-tap           create the tap device, owned by the VM user
#   sandboxvm-<id>-disk          fresh reflink copy of the base image
#   sandboxvm-<id>-hostkey-disk  FAT32 disk labelled FLEETKEY with the host key
# The start completes only once the guest's sshd presents the pinned key.
{
  config,
  inputs ? {},
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.sandboxvm;
  fleetWindowsVms = lib.filterAttrs (_: vm: vm.os == "fleet-windows") cfg.vms;

  stateRoot = "/var/lib/sandboxvm";

  # null when neither the option nor the flake input provides a runtime disk;
  # the assertions below reject that.
  runtimeDiskFor = vm: let
    inherit (vm.fleetWindows) runtimeDisk;
  in
    if runtimeDisk != null
    then
      if lib.isDerivation runtimeDisk
      then "${runtimeDisk}/fleet-windows-runtime.raw"
      else runtimeDisk
    else if inputs ? pi-config && inputs.pi-config ? lib && inputs.pi-config.lib ? mkFleetWindowsRuntime && pkgs ? pi
    then "${(inputs.pi-config.lib.mkFleetWindowsRuntime {
      inherit pkgs;
      piPackage = pkgs.pi;
    }).disk}/fleet-windows-runtime.raw"
    else null;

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

  mkUnits = name: vm: let
    user = "sandboxvm-${vm.id}";
    stateDir = "${stateRoot}/${vm.id}";
    runDir = "/run/sandboxvm-${vm.id}";
    disk = "${stateDir}/disk.raw";
    hostKeyDisk = "${stateDir}/hostkey.raw";
    apiSocket = "${runDir}/api.sock";
    serialSocket = "${runDir}/serial.sock";
    unit = suffix: "sandboxvm-${vm.id}${suffix}";
    helperUnits = [
      "${unit "-tap"}.service"
      "${unit "-disk"}.service"
      "${unit "-hostkey-disk"}.service"
    ];
    stagingUnit = "${vm.id}-ssh-host-key.service";

    # One virtio-blk queue per vCPU (default is 1) so guest I/O scales.
    diskMq = lib.optionalString (vm.vcpu > 1) ",num_queues=${toString vm.vcpu}";
    # One tap queue pair per vCPU; virtio-net needs 2 virtqueues per pair.
    tapMultiQueue = vm.vcpu > 1;

    ch = pkgs.cloud-hypervisor;
    ip = lib.getExe' pkgs.iproute2 "ip";

    chArgs = [
      "--api-socket"
      "path=${apiSocket}"
      "--firmware"
      pkgs.OVMF-cloud-hypervisor.firmware
      "--cpus"
      ("boot=${toString vm.vcpu},kvm_hyperv=on"
        + lib.optionalString (vm.fleetWindows.maxPhysBits != null) ",max_phys_bits=${toString vm.fleetWindows.maxPhysBits}")
      "--memory"
      "size=${toString vm.memoryMiB}M"
      "--disk"
      "path=${disk},image_type=raw${diskMq}"
      # toString: a missing disk must reach the assertion, not fail to coerce.
      "path=${toString (runtimeDiskFor vm)},image_type=raw,readonly=on"
      "path=${hostKeyDisk},image_type=raw,readonly=on"
      "--net"
      ("tap=${vm.tap},mac=${lib.toLower vm.mac}"
        + lib.optionalString tapMultiQueue ",num_queues=${toString (2 * vm.vcpu)}")
      # Windows Special Administration Console (SAC); see windows/README.md.
      "--serial"
      "socket=${serialSocket}"
      "--console"
      "off"
      "--seccomp"
      "true"
    ];

    pinnedKnownHosts = pkgs.writeText "${unit "-known-hosts"}" "${vm.guestAddress} ${vm.sshHostPublicKey}\n";

    # Ready means: the guest's sshd proved possession of the pinned host key and
    # then refused us. The probe offers no credential at all.
    waitReady = pkgs.writeShellApplication {
      name = "wait-${unit ""}";
      runtimeInputs = [pkgs.coreutils pkgs.gnugrep pkgs.openssh];
      text = ''
        deadline=$((SECONDS + ${toString vm.fleetWindows.readyTimeoutSec}))
        last="no probe completed"
        while [ "$SECONDS" -lt "$deadline" ]; do
          if [ -z "''${MAINPID:-}" ] || ! kill -0 "$MAINPID" 2>/dev/null; then
            echo "cloud-hypervisor exited before the guest was ready" >&2
            exit 1
          fi
          # DEBUG1: the "known and matches" line is not logged below that level.
          # ssh ends its log lines with CRLF.
          output=$(timeout 15 ssh -n -T \
            -o BatchMode=yes \
            -o StrictHostKeyChecking=yes \
            -o UserKnownHostsFile=${pinnedKnownHosts} \
            -o GlobalKnownHostsFile=/dev/null \
            -o IdentitiesOnly=yes \
            -o IdentityFile=/dev/null \
            -o PreferredAuthentications=none \
            -o LogLevel=DEBUG1 \
            -o ConnectTimeout=5 \
            -o ConnectionAttempts=1 \
            -l probe ${vm.guestAddress} 2>&1 | tr -d '\r') || true

          if grep -Fq -e "Host key verification failed" -e "REMOTE HOST IDENTIFICATION HAS CHANGED" <<<"$output"; then
            echo "guest ${vm.guestAddress} did not present the pinned SSH host key" >&2
            exit 1
          fi
          # Whole-line match, so that no server-supplied string can stand in.
          if grep -Fxq "debug1: Host '${vm.guestAddress}' is known and matches the ED25519 host key." <<<"$output" &&
            grep -Fq -e "Permission denied" -e "No more authentication methods to try" <<<"$output"; then
            exit 0
          fi

          last=$(tail -n 1 <<<"$output" | LC_ALL=C tr -cd '[:print:]' | cut -c1-200)
          sleep 1
        done
        echo "guest SSH not ready within ${toString vm.fleetWindows.readyTimeoutSec} s; last ssh output: $last" >&2
        exit 1
      '';
    };
  in {
    "${unit "-tap"}" = {
      description = "Tap interface for sandbox VM ${name}";
      partOf = ["${unit ""}.service"];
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
        };
      # networkd enslaves it to the bridge as an isolated port (network.nix).
      script = ''
        set -euo pipefail
        if [ -e /sys/class/net/${vm.tap} ]; then
          ${ip} link delete ${vm.tap}
        fi
        ${ip} tuntap add name ${vm.tap} mode tap user ${user} vnet_hdr${lib.optionalString tapMultiQueue " multi_queue"}
        ${ip} link set ${vm.tap} up
      '';
    };

    # Every start begins from the sealed base image. A guest-initiated reboot is
    # handled inside Cloud Hypervisor and does NOT reset the disk.
    "${unit "-disk"}" = {
      description = "Disposable disk for sandbox VM ${name}";
      partOf = ["${unit ""}.service"];
      restartIfChanged = false;
      # Also discard the disk when the VM stops by itself (guest shutdown,
      # crash, RuntimeMaxSec), so that the next start cannot reuse it.
      unitConfig.StopWhenUnneeded = true;
      path = [
        pkgs.coreutils
        pkgs.findutils
      ];
      serviceConfig =
        commonHardening
        // {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
          # Root owns the state dir and the base image; it only needs to hand
          # the copy to the VM user.
          CapabilityBoundingSet = "CAP_CHOWN";
          PrivateNetwork = true;
          RestrictAddressFamilies = "AF_UNIX";
          ProtectSystem = "strict";
          ProtectHome = true;
          ReadWritePaths = [stateDir];
          ExecStop = "${pkgs.coreutils}/bin/rm -f ${disk}";
        };
      script = ''
        set -euo pipefail
        base=${lib.escapeShellArg vm.fleetWindows.baseImage}
        tmp=${disk}.tmp
        trap 'rm -f "$tmp"' EXIT

        # Fail closed unless the base image is a regular, root-owned file that
        # nobody else can modify.
        if [ ! -f "$base" ] || [ -L "$base" ]; then
          echo "base image $base missing or not a regular file" >&2
          exit 1
        fi
        if [ "$(stat -c %u "$base")" != 0 ] || [ -n "$(find "$base" -perm /022)" ]; then
          echo "base image $base must be root-owned and not group/world-writable" >&2
          exit 1
        fi

        rm -f ${disk} "$tmp"
        # reflink=always: refuse a full copy of a multi-GB image if the
        # filesystem cannot share extents.
        cp --reflink=always "$base" "$tmp"
        chmod 0600 "$tmp"
        chown ${user}:${user} "$tmp"
        mv -f "$tmp" ${disk}
      '';
    };

    "${unit "-hostkey-disk"}" = {
      description = "SSH host-key disk for sandbox VM ${name}";
      partOf = ["${unit ""}.service"];
      requires = [stagingUnit];
      after = [stagingUnit];
      restartIfChanged = false;
      unitConfig.StopWhenUnneeded = true;
      path = [
        pkgs.coreutils
        pkgs.dosfstools
        pkgs.mtools
        pkgs.util-linux
      ];
      serviceConfig =
        commonHardening
        // {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
          CapabilityBoundingSet = "CAP_CHOWN";
          PrivateNetwork = true;
          RestrictAddressFamilies = "AF_UNIX";
          ProtectSystem = "strict";
          ProtectHome = true;
          ReadOnlyPaths = [vm.hostKeyShareDir];
          ReadWritePaths = [stateDir];
          ExecStop = "${pkgs.coreutils}/bin/rm -f ${hostKeyDisk}";
        };
      # Windows ignores an unpartitioned fixed virtio-blk disk: one FAT32
      # partition at sector 2048 (mtools' @@1M) in an MBR table.
      script = ''
        set -euo pipefail
        tmp=${hostKeyDisk}.tmp
        trap 'rm -f "$tmp"' EXIT

        rm -f ${hostKeyDisk} "$tmp"
        truncate -s 64M "$tmp"
        printf 'start=2048, type=c\n' | sfdisk --quiet "$tmp"
        mkfs.vfat -F 32 -n FLEETKEY --offset 2048 "$tmp" 64512 >/dev/null
        mcopy -i "$tmp@@1M" "${vm.hostKeyShareDir}/${vm.sshHostKeyFileName}" ::/ssh_host_ed25519_key
        chmod 0400 "$tmp"
        chown ${user}:${user} "$tmp"
        mv -f "$tmp" ${hostKeyDisk}
      '';
    };

    "${unit ""}" = {
      description = "Sandbox VM ${name} (Fleet Windows, Cloud Hypervisor)";
      # Not started at boot.
      requires = helperUnits;
      after = helperUnits ++ ["network.target"];
      # Do not restart an active worker merely because the host config changed.
      restartIfChanged = false;
      serviceConfig =
        commonHardening
        // {
          Type = "simple";
          User = user;
          Group = user;
          SupplementaryGroups = ["kvm"];
          UMask = "0077";
          # A killed hypervisor leaves its sockets behind.
          ExecStartPre = "${pkgs.coreutils}/bin/rm -f ${apiSocket} ${serialSocket}";
          ExecStart = utils.escapeSystemdExecArgs ([(lib.getExe ch)] ++ chArgs);
          ExecStartPost = lib.getExe waitReady;
          TimeoutStartSec = "${toString (vm.fleetWindows.readyTimeoutSec + 40)}s";
          # The disk is disposable: no clean guest shutdown to wait for.
          KillSignal = "SIGKILL";
          SuccessExitStatus = "SIGKILL";
          TimeoutStopSec = "20s";
          RuntimeMaxSec = "4h";
          Restart = "no";

          CapabilityBoundingSet = "";
          AmbientCapabilities = "";
          DevicePolicy = "closed";
          DeviceAllow = [
            "/dev/kvm rw"
            "/dev/net/tun rw"
          ];
          ProtectSystem = "strict";
          ProtectHome = true;
          ReadWritePaths = [
            runDir
            stateDir
          ];
          RestrictNamespaces = true;
          # AF_INET/AF_INET6: tap configuration ioctls and the readiness probe.
          RestrictAddressFamilies = "AF_UNIX AF_INET AF_INET6 AF_NETLINK";
        };
    };
  };
in {
  # Defense in depth: also enforced when ./default.nix is not imported.
  assertions = lib.concatLists (lib.mapAttrsToList (name: vm: [
      {
        assertion = vm.inputDir == null && vm.piDir == null && vm.gcloudDir == null;
        message = "sandboxvm: fleet-windows VM ${name} must not have inputDir, piDir or gcloudDir (it is shareless).";
      }
      {
        assertion = !(lib.hasPrefix "/nix/store" vm.fleetWindows.baseImage);
        message = "sandboxvm: base image of ${name} must not be in the Nix store.";
      }
      {
        assertion = runtimeDiskFor vm != null;
        message = "sandboxvm: fleet-windows VM ${name} needs fleetWindows.runtimeDisk, or a pi-config input with lib.mkFleetWindowsRuntime and pkgs.pi.";
      }
      {
        assertion = lib.hasPrefix "ssh-ed25519 " vm.sshHostPublicKey;
        message = "sandboxvm: fleet-windows VM ${name} must use an ssh-ed25519 host key.";
      }
    ])
    fleetWindowsVms);

  users = lib.mkMerge (lib.mapAttrsToList (_: vm: {
      users."sandboxvm-${vm.id}" = {
        isSystemUser = true;
        group = "sandboxvm-${vm.id}";
        description = "Cloud Hypervisor for sandbox VM ${vm.id}";
      };
      groups."sandboxvm-${vm.id}" = {};
    })
    fleetWindowsVms);

  systemd.tmpfiles.rules = lib.optionals (fleetWindowsVms != {}) (
    ["d ${stateRoot} 0755 root root -"]
    ++ lib.concatLists (lib.mapAttrsToList (_: vm: [
        # Root-owned: only the disk units write here. The VM user may only
        # traverse it to open its own disks.
        "d ${stateRoot}/${vm.id} 0710 root sandboxvm-${vm.id} -"
        "d /run/sandboxvm-${vm.id} 0750 sandboxvm-${vm.id} sandboxvm-${vm.id} -"
      ])
      fleetWindowsVms)
  );

  systemd.services = lib.mkMerge (lib.mapAttrsToList mkUnits fleetWindowsVms);
}
