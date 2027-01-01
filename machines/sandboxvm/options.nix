{lib, ...}: let
  inherit (lib) mkOption types;

  # Allowlist formats for values that end up in unit names, interface
  # names, nftables rules, shell scripts and hypervisor arguments. These
  # come from nix-secrets, so validate them rather than trusting them.
  # Max 21 chars so derived names such as the `sandboxvm-<id>` system user
  # stay within Linux's 32-character user-name limit.
  idType = types.strMatching "[a-z][a-z0-9-]{0,20}";
  secretNameType = types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]{0,63}";
  ifNameType = types.strMatching "[a-zA-Z][a-zA-Z0-9_-]{0,14}";
  macType = types.strMatching "([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}";
  ipv4Type = types.strMatching "((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  cidrType = types.strMatching "((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])/([0-9]|[12][0-9]|3[0-2])";
  # Absolute path without `..` segments, whitespace or shell/systemd
  # metacharacters.
  absPathType =
    types.addCheck (types.strMatching "(/[A-Za-z0-9._-]+)+")
    (p: !(lib.any (s: s == "." || s == "..") (lib.splitString "/" p)));
  # Classic Ed25519 or the hybrid post-quantum ML-DSA-44 + Ed25519 key type.
  sshPubKeyType = types.strMatching "(ssh-ed25519|ssh-mldsa44-ed25519) [A-Za-z0-9+/=]+( .*)?";

  vmModule = {
    name,
    config,
    ...
  }: {
    options = {
      os = mkOption {
        type = types.enum [
          "nixos"
          "windows"
          "fleet-nixos"
          "fleet-windows"
        ];
        description = ''
          Guest operating system. Selects the backend module. "fleet-nixos"
          (./fleet-nixos-guest.nix) and "fleet-windows"
          (./fleet-windows-guest.nix) are the dedicated shareless Fleet worker
          guests: they receive no host files beyond their SSH host key, so
          `inputDir`, `piDir` and `gcloudDir` must be null for them (and
          non-null for every "nixos" and "windows" VM; enforced in
          ./default.nix).
        '';
      };

      id = mkOption {
        type = idType;
        default = name;
        description = ''
          Short identifier used in host unit, secret, user and runtime
          directory names. Kept separate from the VM name so existing
          unit and secret names stay stable.
        '';
      };

      tap = mkOption {
        type = ifNameType;
        description = "Host tap interface for the guest (enslaved to the sandbox bridge).";
      };

      mac = mkOption {
        type = macType;
        description = "Guest MAC address. Enforced on the bridge port.";
      };

      guestAddress = mkOption {
        type = ipv4Type;
        description = "Static guest IPv4 address. Enforced on the bridge port.";
      };

      vcpu = mkOption {type = types.ints.between 1 64;};

      memoryMiB = mkOption {type = types.ints.between 512 262144;};

      sshHostPublicKey = mkOption {
        type = sshPubKeyType;
        description = "Pinned guest SSH host public key.";
      };

      sshHostKeySecret = mkOption {
        type = secretNameType;
        default = "${config.id}-ssh-host-key";
        description = "sops secret holding the matching guest SSH host private key.";
      };

      sshHostKeyFileName = mkOption {
        type = types.str;
        internal = true;
        readOnly = true;
        default =
          if lib.hasPrefix "ssh-mldsa44-ed25519 " config.sshHostPublicKey
          then "ssh_host_mldsa44_ed25519_key"
          else "ssh_host_ed25519_key";
        description = "Filename of this VM's staged SSH host private key.";
      };

      hostKeyShareDir = mkOption {
        type = absPathType;
        internal = true;
        readOnly = true;
        default = "/run/${config.id}-ssh-host-key";
        description = "Host directory where this VM's staged SSH host key is exported read-only.";
      };

      inputDir = mkOption {
        type = types.nullOr absPathType;
        default = null;
        description = ''
          Host directory shared read-write with the guest as the work input.
          While a Windows VM exists it must be disjoint from every other
          export (`piDir`, `gcloudDir`, host keys), have no symlink
          components, and not sit on an OverlayFS; see ./share-isolation.nix
          for the start-up guard. VMs may share the exact same `inputDir`
          (identical path), but never nested directories.
        '';
      };

      piDir = mkOption {
        type = types.nullOr absPathType;
        default = null;
        description = ''
          Linux guests: host directory holding pi's configuration and
          credentials, mounted read-write at `~/.pi`. Use a separate
          directory per VM: concurrent writers from different guests are
          not supported. Like `inputDir`, while a Windows VM exists it must be
          disjoint from every other export and have no symlink components.

          Windows guests: host bare Git repository holding pi configuration
          only (no credentials or runtime state), mounted read-only at `P:`
          (`/p`) so `/w/.pi` can clone and pull from it. It must be a real
          directory owned by the operator, distinct from every other VM's
          `piDir`, with no on-disk symlinks or hard-linked files (create it
          with `git clone --bare --no-hardlinks` when cloning locally);
          check it with `sudo sandboxvm-win-check-pi <vm-id> <dest-dir>`.
          It must also be disjoint from every other read-only share
          (`gcloudDir`, `hostKeyShareDir`, other VMs' `piDir`) and exclusively
          owned: its ancestors and every entry of the repository owned by the
          operator (or root) without group/other write bits. Details:
          ./share-isolation.nix.
        '';
      };

      gcloudDir = mkOption {
        type = types.nullOr absPathType;
        default = null;
        description = ''
          Host directory holding gcloud's configuration and credentials,
          shared read-only with the guest. Use a separate directory per
          VM: concurrent writers from different guests are not supported.
          While a Windows VM exists it must not overlap any guest-writable
          directory and must have no symlink components; see
          ./share-isolation.nix.
        '';
      };

      nixos = {
        authorizedKey = mkOption {
          type = types.nullOr types.str;
          default = null;
        };
        agentUid = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        agentGid = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        vsockCid = mkOption {
          type = types.nullOr (types.ints.between 3 4294967294);
          default = null;
        };
        varDiskMiB = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        workDiskMiB = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        nixStoreMiB = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        enableLean = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Install Lean 4 and the tools its proof gate needs, from the
            `pi-config` flake input so that they match its proofs. Adds about
            3 GB to the guest's store image. The guest is not a sandbox for
            Lean code you do not trust: it can write to `inputDir` and `piDir`.
          '';
        };
      };

      fleetNixos = {
        profile = mkOption {
          type = types.enum ["standard" "rust-verifier"];
          default = "standard";
          description = "Guest toolchain profile. `standard` installs the base Fleet worker closure; `rust-verifier` adds an offline Rust compilation/audit toolchain for `rust-verifier-vm` verification tasks.";
        };
        forcedCommandAuthorizedKey = mkOption {
          type = types.nullOr sshPubKeyType;
          default = null;
          description = ''
            Public key of the Fleet hub's per-worker SSH identity. It is the
            only key accepted by the guest, and only as a forced command
            (`pi-worker-shim --stdio`) without forwarding or a PTY.
          '';
        };
        agentUid = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        agentGid = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        vsockCid = mkOption {
          type = types.nullOr (types.ints.between 3 4294967294);
          default = null;
        };
        varDiskMiB = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        workDiskMiB = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        nixStoreMiB = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
        };
        fleetRuntimePackage = mkOption {
          type = types.nullOr types.package;
          default = null;
          description = ''
            Immutable pi-config `fleet-runtime` package installed in the guest
            (`bin/pi-worker-shim`, fleet-worker extension). Defaults to the
            `pi-config` flake input's package.
          '';
        };
      };

      fleetWindows = {
        baseImage = mkOption {
          type = absPathType;
          default = "/var/lib/sandboxvm/${config.id}/base.raw";
          description = ''
            Sealed shareless Windows base disk image (raw). It is never
            written to: every start makes a fresh reflink copy, so it must
            live on the same btrfs/XFS filesystem as /var/lib/sandboxvm. It
            must be a root-owned regular file (not a symlink) that nobody else
            can write; keep it mode 0400. Never put it in the Nix store
            (non-redistributable, world-readable).
          '';
        };

        maxPhysBits = mkOption {
          type = types.nullOr (types.ints.between 36 52);
          default = null;
          description = ''
            Limit the guest physical address width, as for
            `windows.maxPhysBits`.
          '';
        };

        runtimeDisk = mkOption {
          type = types.nullOr (types.either (types.addCheck types.package lib.isDerivation) absPathType);
          default = null;
          description = ''
            Read-only Fleet runtime disk: a derivation containing
            `fleet-windows-runtime.raw`, or the absolute path of a raw image
            readable by the VM user. null builds it with the `pi-config` flake
            input's `lib.mkFleetWindowsRuntime`, bundling `pkgs.pi`.
          '';
        };

        readyTimeoutSec = mkOption {
          type = types.ints.between 15 600;
          default = 210;
          description = ''
            Seconds the unit start waits for the guest's SSH server to present
            the pinned host key. The unit's `TimeoutStartSec` is this plus 30
            (240 s by default). A restart is budgeted as 20 s stop, 10 s key
            staging, 20 s helpers, 240 s start and 20 s stop after a failed
            start: 310 s, inside the recycler's 320 s restart helper timeout and
            pi-config's 330 s client limit. This leaves out the helpers' stop
            commands, which normally return at once. Values above 220 can exceed
            the limits.
          '';
        };
      };

      windows = {
        goldenImage = mkOption {
          type = absPathType;
          default = "/var/lib/sandboxvm/${config.id}/golden.raw";
          description = ''
            Prepared raw Windows disk image (see windows/README.md). It is
            never written to: every start makes a fresh reflink copy, so
            it must live on the same btrfs/XFS filesystem as
            /var/lib/sandboxvm. Keep it root-owned and mode 0400. Never
            put it in the Nix store (non-redistributable, world-readable).
          '';
        };

        maxPhysBits = mkOption {
          type = types.nullOr (types.ints.between 36 52);
          default = null;
          description = ''
            Limit the guest physical address width. Cloud Hypervisor's
            Windows docs note this may be needed (e.g. 39) on hosts with a
            wider address space.
          '';
        };

        workDiskGiB = mkOption {
          type = types.nullOr (types.ints.between 1 2048);
          default = 64;
          description = ''
            Size in GiB of the persistent secondary NTFS workspace disk
            (/var/lib/sandboxvm/<id>/work.raw, mounted as W: in the guest).
            Created sparsely once and preserved across VM restarts so native
            NTFS clones, symlinks and build caches persist while C: stays
            disposable. Set to null to disable the persistent disk.
          '';
        };

        piOwnerUid = mkOption {
          type = types.nullOr types.ints.unsigned;
          default = null;
          description = ''
            UID of the host operator who owns the Windows `piDir`, the trusted
            bare Git repository the guest clones and pulls from. Required for
            every Windows VM. The Pi virtiofsd unit passes it as
            `--require-exclusive-owner` at every start (every ancestor of
            `piDir` is root- or this UID-owned and not group/other-writable,
            and so is every entry of the pinned tree), and
            `sandboxvm-win-check-pi` enforces it and refuses a differing
            `SUDO_UID`.
          '';
        };
      };
    };
  };
in {
  options.sandboxvm = {
    network = {
      bridge = mkOption {type = ifNameType;};
      subnet = mkOption {type = cidrType;};
      hostAddress = mkOption {type = ipv4Type;};
      prefixLength = mkOption {type = types.ints.between 8 30;};
      egressInterface = mkOption {type = ifNameType;};
    };

    vms = mkOption {
      type = types.attrsOf (types.submodule vmModule);
      default = {};
      description = "Sandbox VMs. All share one isolated bridge with egress-only Internet access.";
    };
  };
}
