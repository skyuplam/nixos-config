# Dedicated Fleet worker guests ("fleet-nixos"): microvm.nix + Cloud Hypervisor.
#
# Unlike ./nixos-guest.nix (interactive agent VM) this guest is SHARELESS:
# the only virtiofs export is the read-only, host-staged SSH host key
# directory (and microvm.nix's read-only guest-closure store image, a block
# device, not a share). There is no /input, no ~/.pi and no gcloud share, so
# the guest holds no host files and no credentials. The Fleet hub reaches it
# over SSH with a forced command (`pi-worker-shim --stdio`) and the worker
# gets its model access only through the hub's LLM proxy.
{
  config,
  inputs,
  lib,
  ...
}: let
  cfg = config.sandboxvm;
  fleetVms = lib.filterAttrs (_: vm: vm.os == "fleet-nixos") cfg.vms;

  # Guest-side mount point of the read-only host-key share.
  guestHostKeyDir = "/var/lib/ssh";

  guestPkgs = import inputs.nixpkgs {
    system = "x86_64-linux";

    overlays = [
      inputs.microvm.overlay
      (_final: prev: {pi = inputs.pi-agent.packages.${prev.stdenv.hostPlatform.system}.default;})
    ];
  };

  defaultFleetRuntime = inputs.pi-config.packages.x86_64-linux.fleet-runtime;

  mkVm = name: vm: let
    hostKeyFile = vm.sshHostKeyFileName;
    hostKeyAlg =
      if lib.hasPrefix "ssh-mldsa44-ed25519 " vm.sshHostPublicKey
      then "ssh-mldsa44-ed25519"
      else "ssh-ed25519";
    authKeyAlg =
      if lib.hasPrefix "ssh-mldsa44-ed25519 " vm.fleetNixos.forcedCommandAuthorizedKey
      then "ssh-mldsa44-ed25519"
      else "ssh-ed25519";
    settings = {
      inherit name;
      inherit (vm) tap mac guestAddress vcpu memoryMiB hostKeyShareDir;
      profile = vm.fleetNixos.profile or "standard";
      inherit (vm.fleetNixos) forcedCommandAuthorizedKey agentUid agentGid vsockCid varDiskMiB workDiskMiB nixStoreMiB;
      inherit (cfg.network) hostAddress prefixLength;
      fleetRuntime =
        if vm.fleetNixos.fleetRuntimePackage != null
        then vm.fleetNixos.fleetRuntimePackage
        else defaultFleetRuntime;
    };
    # Key type and base64 body only: the comment is dropped so nothing but the
    # validated key can follow the forced-command options.
    authorizedKeyBody = lib.concatStringsSep " " (lib.take 2 (lib.splitString " " settings.forcedCommandAuthorizedKey));
  in {
    pkgs = guestPkgs;
    autostart = false;

    # Do not automatically restart an active fleet worker merely because the
    # host configuration changed.
    restartIfChanged = false;

    config = {
      config,
      lib,
      pkgs,
      utils,
      ...
    }: let
      disposableVolumes = [
        {
          image = "var.img";
          serial = "${vm.id}-var";
          mountPoint = "/var";
          size = settings.varDiskMiB;
          fsType = "ext4";
        }
        {
          image = "work.img";
          serial = "${vm.id}-work";
          mountPoint = "/work";
          size = settings.workDiskMiB;
          fsType = "ext4";
        }
        {
          image = "nix-store-overlay.img";
          serial = "${vm.id}-nix";
          mountPoint = config.microvm.writableStoreOverlay;
          size = settings.nixStoreMiB;
          fsType = "ext4";
        }
      ];
      volumeDevice = volume: "/dev/disk/by-id/virtio-${volume.serial}";
      volumeDevices = map volumeDevice disposableVolumes;
      volumeDeviceUnits = map (device: "${utils.escapeSystemdPath device}.device") volumeDevices;
      mkfsExt4 = "${pkgs.e2fsprogs}/bin/mkfs.ext4";

      # `pi-worker-shim` strips the guest's environment down to PATH, HOME and
      # locale variables, so the offline and native-library settings of the
      # `rust-verifier` profile travel with the binaries on PATH instead.
      rustPkgConfigPath = lib.makeSearchPathOutput "dev" "lib/pkgconfig" [pkgs.sqlite pkgs.openssl];
      wrapProgramPackage = package: program: wrapperArgs:
        pkgs.symlinkJoin {
          name = "${program}-fleet-rust-verifier";
          paths = [package];
          nativeBuildInputs = [pkgs.makeWrapper];
          postBuild = ''
            wrapProgram "$out/bin/${program}" ${lib.escapeShellArgs wrapperArgs}
          '';
        };
      verifierCargo = wrapProgramPackage pkgs.cargo "cargo" [
        "--set"
        "CARGO_NET_OFFLINE"
        "true"
        "--set-default"
        "CARGO_TERM_COLOR"
        "never"
        "--set-default"
        "CARGO_TARGET_DIR"
        "/work/.cargo-target"
        "--set"
        "PKG_CONFIG_PATH"
        rustPkgConfigPath
      ];
      verifierPkgConfig = wrapProgramPackage pkgs.pkg-config "pkg-config" [
        "--set"
        "PKG_CONFIG_PATH"
        rustPkgConfigPath
      ];
    in {
      boot = {
        kernelParams = ["ipv6.disable_ipv6=1"];
        kernel.sysctl = {
          "net.ipv6.conf.lo.disable_ipv6" = true;
          "net.ipv6.conf.all.accept_ra" = 0;
          "net.ipv6.conf.default.accept_ra" = 0;
          "net.ipv6.conf.all.autoconf" = 0;
          "net.ipv6.conf.default.autoconf" = 0;
        };
      };

      networking = {
        hostName = settings.name;
        useDHCP = false;
        useNetworkd = true;
        enableIPv6 = false;

        nameservers = [
          "1.1.1.1"
          "9.9.9.9"
        ];

        firewall = {
          enable = true;
          allowedTCPPorts = [22];
          allowPing = false;
          extraCommands = ''
            ip6tables -w -P INPUT DROP
            ip6tables -w -P FORWARD DROP
            ip6tables -w -P OUTPUT DROP
            ip6tables -w -F INPUT
            ip6tables -w -F FORWARD
            ip6tables -w -F OUTPUT
          '';
        };
      };

      systemd.network = {
        enable = true;

        networks."10-${vm.id}" = {
          matchConfig.MACAddress = settings.mac;

          address = [
            "${settings.guestAddress}/${toString settings.prefixLength}"
          ];

          # Deliberately no default route: the guest has only the on-link
          # bridge subnet route (to answer host-initiated SSH) and no path to
          # the Internet. The host also drops its forwarded traffic.
          networkConfig = {
            DHCP = "no";
            IPv6AcceptRA = false;
            LinkLocalAddressing = "no";
          };
        };
      };

      users = {
        mutableUsers = false;
        # Intentional: no root or wheel login; access is strictly forced-command SSH as `agent`.
        allowNoPasswordLogin = true;

        users.agent = {
          isNormalUser = true;
          uid = settings.agentUid;
          group = "agent";
          home = "/home/agent";
          createHome = true;
          shell = pkgs.bashInteractive;

          # The hub's key is accepted ONLY as a forced command. There is no
          # root login and no other key, password or shell access.
          openssh.authorizedKeys.keys = [
            ''command="${settings.fleetRuntime}/bin/pi-worker-shim --stdio",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ${authorizedKeyBody}''
          ];
        };
        groups.agent.gid = settings.agentGid;
      };

      # One cap for everything the agent runs, in any session, so a runaway
      # tool cannot take the guest down. A drop-in of its own because systemd's
      # user-.slice.d/10-defaults.conf would override a plain unit's values.
      systemd.slices."user-${toString settings.agentUid}" = {
        overrideStrategy = "asDropin";
        sliceConfig = {
          TasksMax = 1024;
          MemoryMax = "75%";
        };
      };

      security.sudo.enable = false;

      services.openssh = {
        enable = true;

        # The host key is a dedicated, VM-only key provided by the host on a
        # read-only share, so it survives the /var reset and the guest
        # cannot alter it. Never generate a replacement: if the share is
        # missing, sshd must fail rather than present a new identity.
        generateHostKeys = false;
        # Declared via extraConfig (not `hostKeys`) because nixpkgs restricts
        # `hostKeys.*.type` and has no hybrid post-quantum type.
        hostKeys = [];

        # Only the pinned, root-owned key file is honored: no ~/.ssh lookup.
        authorizedKeysFiles = lib.mkForce ["/etc/ssh/authorized_keys.d/%u"];

        # Server-side forced command, independent of the key's options.
        extraConfig = ''
          HostKey ${guestHostKeyDir}/${hostKeyFile}

          Match User agent
            ForceCommand ${settings.fleetRuntime}/bin/pi-worker-shim --stdio
            AllowTcpForwarding no
            AllowAgentForwarding no
            X11Forwarding no
            PermitTunnel no
            PermitTTY no
            PermitUserRC no
        '';

        settings = {
          AddressFamily = "inet";
          PasswordAuthentication = false;
          KbdInteractiveAuthentication = false;
          PermitRootLogin = "no";
          AllowUsers = ["agent"];

          # Hybrid post-quantum key exchange only, and only the pinned
          # host / client key algorithms.
          KexAlgorithms = [
            "mlkem768x25519-sha256"
            "sntrup761x25519-sha512"
          ];
          HostKeyAlgorithms = hostKeyAlg;
          PubkeyAcceptedAlgorithms = authKeyAlg;

          AllowAgentForwarding = false;
          AllowTcpForwarding = "no";
          GatewayPorts = "no";
          X11Forwarding = false;
          PermitTunnel = "no";
          PermitUserEnvironment = "no";
          PermitUserRC = "no";
        };
      };

      # Kill all processes in the agent's systemd session cgroup (including
      # setsid() descendants) as soon as the SSH forced-command session ends.
      services.logind.settings.Login.KillUserProcesses = true;

      environment = {
        # `pi` (headless worker) and the fleet runtime come from the guest's
        # immutable /nix/store closure.
        systemPackages =
          [
            settings.fleetRuntime
            # The Bun the Fleet runtime already brings into the guest.
            inputs.pi-config.packages.x86_64-linux.bun
            pkgs.cacert
            pkgs.coreutils
            pkgs.fd
            pkgs.git
            pkgs.gnumake
            pkgs.gnutar
            pkgs.gzip
            pkgs.jq
            pkgs.nodejs_22
            pkgs.pi
            pkgs.ripgrep
          ]
          ++ lib.optionals (settings.profile == "rust-verifier") [
            pkgs.rustc
            verifierCargo
            pkgs.clippy
            pkgs.rustfmt
            pkgs.gcc
            verifierPkgConfig
            pkgs.sqlite.dev
            pkgs.openssl
            pkgs.openssl.dev
            pkgs.cargo-deny
            pkgs.cargo-vet
          ];

        variables =
          {
            PI_TELEMETRY = "0";
            PI_SKIP_VERSION_CHECK = "1";
          }
          # The guest has no egress: make Cargo fail fast instead of trying
          # the network. NixOS sets no PKG_CONFIG_PATH, so point pkg-config
          # at the native libraries for `*-sys` crates.
          // lib.optionalAttrs (settings.profile == "rust-verifier") {
            CARGO_NET_OFFLINE = "true";
            PKG_CONFIG_PATH = rustPkgConfigPath;
          };
      };

      fileSystems =
        lib.listToAttrs (map (volume:
            lib.nameValuePair volume.mountPoint {
              # Mount by the same serial-based path the reset formats, rather
              # than MicroVM's positional /dev/vdX, so the two cannot diverge.
              device = lib.mkForce (volumeDevice volume);
              # Freshly formatted before mounting; do not race the reset
              # service with filesystem checks in the initrd.
              noCheck = true;
            })
          disposableVolumes)
        // {
          # virtiofsd already enforces read-only on the host side; also
          # mount it read-only and inert in the guest (defense in depth).
          ${guestHostKeyDir}.options = [
            "ro"
            "nosuid"
            "nodev"
            "noexec"
          ];

          # Ephemeral home: nothing from the host and nothing persistent. The
          # size bounds how much of the guest's RAM its files can hold.
          "/home/agent" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = [
              "mode=0700"
              "uid=${toString settings.agentUid}"
              "gid=${toString settings.agentGid}"
              "size=512M"
              "nosuid"
              "nodev"
            ];
          };

          # Keep /tmp (the worker's per-task work directories) off the
          # RAM-backed root tmpfs.
          "/tmp" = {
            device = "/work/tmp";
            fsType = "none";
            options = [
              "bind"
              "nosuid"
              "nodev"
            ];
            depends = ["/work"];
          };
        };

      boot.initrd.systemd = {
        # The initrd builder copies only listed paths (plus ELF libraries),
        # not tools a script merely names, so ship mkfs.ext4 explicitly.
        storePaths = [mkfsExt4];

        # Reset inside the initrd, not just in the host's preStart hook: a
        # guest-initiated reboot must also discard all VM-local filesystem
        # state. Serial-based paths keep the read-only store image out of
        # this list.
        services.reset-agent-volumes = {
          description = "Reset disposable Fleet worker filesystems";
          requiredBy = ["sysroot.mount"];
          before = ["sysroot.mount"];
          requires = volumeDeviceUnits;
          after = volumeDeviceUnits;
          unitConfig.DefaultDependencies = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script =
            lib.concatMapStringsSep "\n" (device: ''
              ${mkfsExt4} -F ${lib.escapeShellArg device}
            '')
            volumeDevices;
        };
      };

      nix.settings = {
        # The daemon's builds run outside the agent's cap.
        allowed-users = ["root"];
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        build-dir = "/work/nix-builds";
      };

      systemd.tmpfiles.rules =
        [
          "d /work/nix-builds 0755 root root -"
        ]
        # The wrapped cargo's default target directory: /work itself is
        # root-owned, so the agent cannot create it.
        ++ lib.optional (settings.profile == "rust-verifier") "d /work/.cargo-target 0700 agent agent -";

      systemd.services = {
        # /work is freshly formatted on every boot, so /work/tmp must exist
        # before tmp.mount bind-mounts it onto /tmp.
        prepare-work-dirs = {
          description = "Create mountpoints on /work";
          requiredBy = ["tmp.mount"];
          before = ["tmp.mount"];
          after = ["work.mount"];
          requires = ["work.mount"];
          conflicts = ["umount.target"];
          unitConfig.DefaultDependencies = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            install -d -m 1777 -o root -g root /work/tmp
          '';
        };

        nix-daemon.unitConfig.RequiresMountsFor = ["/work"];
        sshd.unitConfig.RequiresMountsFor = [guestHostKeyDir];
      };

      systemd.settings.Manager.DefaultTimeoutStopSec = "10s";

      microvm = {
        hypervisor = "cloud-hypervisor";
        inherit (settings) vcpu;
        mem = settings.memoryMiB;
        socket = "control.socket";
        vsock.cid = settings.vsockCid;

        # While a Windows VM exists, pin the host-key export (validate, then
        # bind-mount and serve that exact directory). Otherwise upstream's
        # virtiofsd.
        virtiofsd.package = lib.mkIf (cfg.trustedPiDirs != []) (cfg.mkLinuxPinnedVirtiofsd vm);

        # Ship only the guest's closure, never the physical host's /nix/store.
        # Newly built/downloaded paths live in the disposable overlay.
        storeOnDisk = true;
        writableStoreOverlay = "/nix/.rw-store";

        interfaces = [
          {
            type = "tap";
            id = settings.tap;
            inherit (settings) mac;
          }
        ];

        volumes = disposableVolumes;

        # SHARELESS: the read-only host key is the ONLY virtiofs share. No
        # /input, no ~/.pi, no ~/.config/gcloud.
        shares = [
          {
            proto = "virtiofs";
            tag = "fleet-ssh-host-key";
            source = settings.hostKeyShareDir;
            mountPoint = guestHostKeyDir;
            readOnly = true;
            cache = "never";
          }
        ];
      };

      system.stateVersion = "26.05";
    };
  };
in {
  assertions = lib.concatLists (lib.mapAttrsToList (name: vm:
      [
        {
          assertion = lib.all (v: v != null) (lib.attrValues (removeAttrs vm.fleetNixos ["fleetRuntimePackage"]));
          message = "sandboxvm: Fleet VM ${name} needs every sandboxvm.vms.${name}.fleetNixos.* option set (except fleetRuntimePackage).";
        }
        {
          # virtio-blk serials are limited to 20 bytes; "<id>-work" must fit or
          # the guest's /dev/disk/by-id paths would not match.
          assertion = lib.stringLength vm.id <= 15;
          message = "sandboxvm: Fleet VM id ${vm.id} must be at most 15 characters.";
        }
      ]
      # Rust builds need this much guest RAM and /work space.
      ++ lib.optionals ((vm.fleetNixos.profile or "standard") == "rust-verifier") [
        {
          assertion = vm.memoryMiB >= 4096;
          message = "sandboxvm: Fleet VM ${name} uses the rust-verifier profile and needs memoryMiB of at least 4096 (MiB of RAM).";
        }
        {
          assertion = vm.fleetNixos.workDiskMiB != null && vm.fleetNixos.workDiskMiB >= 4096;
          message = "sandboxvm: Fleet VM ${name} uses the rust-verifier profile and needs fleetNixos.workDiskMiB of at least 4096 (MiB of /work disk).";
        }
      ])
    fleetVms);

  microvm.vms = lib.mapAttrs mkVm fleetVms;
}
