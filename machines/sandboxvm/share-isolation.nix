# Share isolation between read-only exports (a Windows `piDir`: a trusted host
# bare Git repository; every `gcloudDir`; the staged host-key directories) and
# guest-writable exports (every `inputDir`, every Linux `piDir`).
#
# Eval-time string checks live here (assertions); symlink, bind-mount,
# hard-link and nested-mount aliases they cannot see are caught at start-up
# by ./check-share-isolation.sh, wired into the virtiofsd units by
# ./windows-guest.nix (mkPinnedVirtiofsdExec: validates the export, pins it by
# bind-mounting it inside the unit's private mount namespace and execs
# virtiofsd on that exact directory) and ./nixos-guest.nix
# (mkLinuxPinnedVirtiofsd: a virtiofsd wrapper that pins each Linux export the
# same way while a Windows VM exists). The host operator
# validates a Windows `piDir` before using it with `sandboxvm-win-check-pi`.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.sandboxvm;

  vmList = lib.attrValues cfg.vms;
  windowsVmList = lib.filter (vm: vm.os == "windows") vmList;
  allUnique = values: lib.length values == lib.length (lib.unique values);
  # "fleet-nixos" and "fleet-windows" VMs have no inputDir/piDir/gcloudDir
  # (null). A "fleet-nixos" VM exports only its host-key directory; a
  # "fleet-windows" VM exports nothing (its key is copied onto a disk).
  nonNull = lib.filter (d: d != null);

  # Paths are absolute and normalized (options.nix absPathType): no trailing
  # "/", ".", or "..", so a prefix test is a sound containment check.
  pathsOverlap = a: b: a == b || lib.hasPrefix "${a}/" b || lib.hasPrefix "${b}/" a;

  # Every guest-writable export, before de-duplication so that a directory
  # shared where that is not allowed is caught instead of collapsing into a
  # single entry. VMs may share the exact same inputDir (never nested, never
  # with a piDir); every Linux piDir is private.
  inputDirs = nonNull (map (vm: vm.inputDir) vmList);
  gcloudDirs = nonNull (map (vm: vm.gcloudDir) vmList);
  linuxPiDirs = map (vm: vm.piDir) (lib.filter (vm: vm.os == "nixos") vmList);
  rawWritableDirs = inputDirs ++ linuxPiDirs;
  writableIndices = lib.range 0 (lib.length rawWritableDirs - 1);

  # inputDirs configured for more than one VM: their virtiofsd units run with
  # --allow-shared-target, so a peer's running daemon on the exact same
  # directory is not refused.
  sharedInputDirs = lib.unique (lib.filter (d: lib.length (lib.filter (x: x == d) inputDirs) > 1) inputDirs);

  trustedPiDirs = lib.unique (nonNull (map (vm: vm.piDir) windowsVmList));

  # Fixed mountpoint inside a pinned virtiofsd unit's private mount namespace
  # (substituted into ./check-share-isolation.sh as @pinnedShareDir@).
  pinnedShareDir = "/tmp/sandboxvm-pinned-share";

  # Single definition of a Windows share's virtiofsd socket naming: used by
  # ./windows-guest.nix, sandboxvm-win-check-pi (its --allow-self-socket) and
  # ./check-share-isolation.sh (which recognizes a Windows piDir's read-only
  # daemon by the file name; substituted as @piShareSocketName@).
  winShareSocketName = share: "virtiofs-${share}.sock";
  winShareSocket = vmId: share: "/run/sandboxvm-${vmId}/${winShareSocketName share}";
  piShareSocketName = winShareSocketName "pi";

  # Every other read-only share a Windows VM's piDir must stay disjoint from,
  # before de-duplication so that a gcloudDir or host-key directory equal to
  # the piDir is caught: every gcloudDir and hostKeyShareDir, and every other
  # Windows VM's piDir.
  otherReadOnlyDirsFor = win:
    gcloudDirs
    ++ map (vm: vm.hostKeyShareDir) vmList
    ++ map (vm: vm.piDir) (lib.filter (vm: vm.id != win.id) windowsVmList);

  # Every read-only export: trusted Windows piDirs, every gcloudDir and every
  # staged host-key directory (./host-keys.nix). Guest-writable exports are
  # checked against all of them, and each of them against all writable
  # exports, so the outcome does not depend on virtiofsd start order.
  readOnlyShareDirs = lib.unique (
    trustedPiDirs
    ++ gcloudDirs
    ++ map (vm: vm.hostKeyShareDir) vmList
  );

  # Share-isolation guard arguments for `mode` and `targets`: writable targets
  # are checked against every read-only share directory, read-only targets
  # against every guest-writable directory; writable targets also against
  # every other configured guest-writable directory (--writable-peers). A
  # single writable target that is a shared inputDir also gets
  # --allow-shared-target (a Linux piDir never equals an inputDir).
  guardArgs = mode: targets: let
    against =
      if mode == "writable"
      then cfg.readOnlyShareDirs
      else cfg.guestWritableDirs;
    peers = lib.filter (w: !(lib.elem w targets)) cfg.guestWritableDirs;
    # Trusted: every other read-only share (a Windows piDir must be disjoint
    # from all of them). Readonly: every Windows piDir (a read-only share may
    # not alias one), but not other read-only shares, so two VMs may still
    # share one gcloudDir. Both start orders are thereby enforced.
    readonlyPeers =
      if mode == "trusted"
      then lib.filter (p: !(lib.elem p targets)) readOnlyShareDirs
      else if mode == "readonly"
      then lib.filter (p: !(lib.elem p targets)) trustedPiDirs
      else [];
  in
    [
      (lib.getExe cfg.shareIsolationScript)
      "--lock-file"
      "${cfg.shareIsolationLockDir}/lock"
      "--mode"
      mode
      "--target"
    ]
    ++ targets
    ++ ["--against"]
    ++ against
    ++ lib.optionals (mode == "writable" && peers != []) (["--writable-peers"] ++ peers)
    ++ lib.optionals (readonlyPeers != []) (["--readonly-peers"] ++ readonlyPeers)
    ++ lib.optional (mode == "writable" && lib.length targets == 1 && lib.elem (lib.head targets) sharedInputDirs) "--allow-shared-target";

  # `virtiofsd` for one Linux VM's microvm.nix virtiofsd units
  # (`microvm.virtiofsd.package`). microvm.nix runs it with the configured
  # share path as --shared-dir, which a host user able to rename an entry under
  # that path's parent could swap between a start-time check and the daemon
  # opening the directory. This wrapper therefore classifies the export from
  # its argv (fail closed on anything unexpected) and execs the guard with
  # --pin-and-exec inside a private mount namespace, so the daemon is started
  # on the very directory the guard validated, with --shared-dir rewritten to
  # the pinned mountpoint. The read-only /nix/store share is passed through.
  #   writable (no --readonly): inputDir, piDir
  #   readonly (--readonly):    gcloudDir, hostKeyShareDir
  mkLinuxPinnedVirtiofsd = vm: let
    realVirtiofsd = lib.getExe pkgs.virtiofsd;
    unshare = lib.getExe' pkgs.util-linux "unshare";
    pinnedExec = mode: dir: ''
      exec ${lib.escapeShellArgs ([unshare "--mount" "--propagation" "private" "--"] ++ guardArgs mode [dir])} \
        --pin-and-exec ${lib.escapeShellArg pinnedShareDir} -- \
        ${lib.escapeShellArg realVirtiofsd} "''${args[@]}"
    '';
    classify = mode: dirs:
      lib.concatMapStringsSep "\n" (dir: ''
        ${lib.escapeShellArg dir})
        require_readonly ${
          if mode == "readonly"
          then "1"
          else "0"
        }
        ${pinnedExec mode dir}
        ;;
      '')
      dirs;
  in
    pkgs.writeShellApplication {
      # lib.getExe (microvm.nix) resolves bin/<name>.
      name = "virtiofsd";
      text = ''
        original_args=("$@")
        shared=""
        shared_index=-1
        readonly_share=0
        args=()
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --shared-dir=*)
              if [ "$shared_index" -ge 0 ]; then
                echo "virtiofsd: duplicate --shared-dir" >&2
                exit 1
              fi
              shared="''${1#--shared-dir=}"
              shared_index="''${#args[@]}"
              args+=("--shared-dir=")
              shift
              ;;
            --shared-dir)
              if [ "$shared_index" -ge 0 ] || [ "$#" -lt 2 ]; then
                echo "virtiofsd: duplicate or incomplete --shared-dir" >&2
                exit 1
              fi
              shared="$2"
              shared_index="''${#args[@]}"
              args+=("--shared-dir=")
              shift 2
              ;;
            --readonly)
              readonly_share=1
              args+=("$1")
              shift
              ;;
            *)
              args+=("$1")
              shift
              ;;
          esac
        done
        if [ "$shared_index" -lt 0 ] || [ -z "$shared" ]; then
          echo "virtiofsd: missing or empty --shared-dir" >&2
          exit 1
        fi
        require_readonly() {
          if [ "$readonly_share" -ne "$1" ]; then
            printf 'virtiofsd: %q has the wrong --readonly setting\n' "$shared" >&2
            exit 1
          fi
        }
        args[shared_index]="--shared-dir=${pinnedShareDir}"
        # Fail closed: only the configured exports are served.
        case "$shared" in
          /nix/store)
            require_readonly 1
            exec ${lib.escapeShellArg realVirtiofsd} "''${original_args[@]}"
            ;;
        ${classify "writable" (nonNull [vm.inputDir vm.piDir])}
        ${classify "readonly" (nonNull [vm.gcloudDir vm.hostKeyShareDir])}
          *)
            printf 'virtiofsd: refusing unexpected --shared-dir %q\n' "$shared" >&2
            exit 1
            ;;
        esac
      '';
    };
in {
  options.sandboxvm = {
    guestWritableDirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      internal = true;
      readOnly = true;
      description = ''
        Host directories any guest can write to (every `inputDir` and every
        Linux `piDir`). They must be pairwise disjoint (no symlink
        components, no overlap), except that VMs may share the exact same
        `inputDir` (never nested); a Windows `piDir` must stay disjoint
        from all of them.
      '';
    };

    trustedPiDirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      internal = true;
      readOnly = true;
      description = ''
        Host directories exported read-only and trusted as Git repositories
        (every Windows `piDir`). No guest-writable export may overlap them,
        and each must contain no on-disk symlinks and no hard-linked files
        (`st_nlink > 1`).
      '';
    };

    readOnlyShareDirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      internal = true;
      readOnly = true;
      description = ''
        Host directories exported read-only to any guest: every Windows
        `piDir`, every `gcloudDir` and every staged host-key directory. No
        guest-writable export may overlap them.
      '';
    };

    shareIsolationLockDir = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      description = ''
        Runtime directory holding the lock that serializes overlapping
        start-up share-isolation checks of the virtiofsd units.
      '';
    };

    shareIsolationScript = lib.mkOption {
      type = lib.types.package;
      internal = true;
      readOnly = true;
      description = ''
        Start-up guard run symmetrically by every Windows `virtiofsd-*` unit
        and every Linux `microvm-virtiofsd@<name>` unit: writable checks of
        the writable exports (every `inputDir`, every Linux `piDir`) and
        read-only checks of the read-only exports (a Windows `piDir`, every
        Linux and Windows `gcloudDir` and every `hostKeyShareDir`); see
        ./check-share-isolation.sh.
      '';
    };

    pinnedShareDir = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      description = ''
        Fixed mountpoint, inside the private mount namespace
        (`PrivateTmp = true`) of a virtiofsd unit, onto which
        `mkPinnedVirtiofsdExec` bind-mounts the validated export. The
        virtiofsd `--shared-dir` is this path. Other units recognize a
        running daemon exporting it by its live mountinfo.
      '';
    };

    mkPinnedVirtiofsdExec = lib.mkOption {
      type = lib.types.functionTo (lib.types.functionTo (lib.types.functionTo (lib.types.functionTo lib.types.str)));
      internal = true;
      readOnly = true;
      description = ''
        `mode: target: extraGuardArgs: virtiofsdArgs:` to an escaped systemd
        `ExecStart` command line: the share-isolation guard checks
        for the single `target` (plus `extraGuardArgs`, e.g.
        `--require-exclusive-owner <uid>` for a trusted Windows `piDir`), then
        (`--pin-and-exec`) the validated directory is bind-mounted onto
        `pinnedShareDir` in the unit's private mount namespace and the guard
        execs `virtiofsdArgs` (the virtiofsd command line, whose `--shared-dir`
        is `pinnedShareDir`) in place, so virtiofsd opens the very directory
        that was validated.
      '';
    };

    mkLinuxPinnedVirtiofsd = lib.mkOption {
      type = lib.types.functionTo lib.types.package;
      internal = true;
      readOnly = true;
      description = ''
        `vm:` (a Linux VM's `inputDir`, `piDir`, `gcloudDir` and
        `hostKeyShareDir`) to a `virtiofsd` package for
        `microvm.virtiofsd.package`. Its `bin/virtiofsd` pins each writable
        (`inputDir`, `piDir`) and `--readonly` (`gcloudDir`,
        `hostKeyShareDir`) export with the guard's `--pin-and-exec` inside a
        private mount namespace, passes the read-only `/nix/store` share
        through, and fails closed on any other `--shared-dir` or a
        `--readonly` mismatch.
      '';
    };

    mkWinShareSocket = lib.mkOption {
      type = lib.types.functionTo (lib.types.functionTo lib.types.str);
      internal = true;
      readOnly = true;
      description = ''
        `vmId: shareName:` to the vhost-user socket path of that Windows VM's
        virtiofsd share (the single definition of the naming).
      '';
    };
  };

  config = {
    sandboxvm = {
      guestWritableDirs = lib.unique rawWritableDirs;

      inherit trustedPiDirs readOnlyShareDirs;

      shareIsolationLockDir = "/run/sandboxvm-share-isolation";

      shareIsolationScript = pkgs.writeShellApplication {
        name = "sandboxvm-check-share-isolation";
        runtimeInputs = [pkgs.coreutils pkgs.findutils pkgs.util-linux pkgs.jq];
        # pinnedShareDir (above) is the single source of truth for the pinned
        # mountpoint; the script carries the @pinnedShareDir@ placeholder.
        text =
          builtins.replaceStrings ["@pinnedShareDir@" "@piShareSocketName@"] [pinnedShareDir piShareSocketName]
          (builtins.readFile ./check-share-isolation.sh);
      };

      inherit pinnedShareDir;

      inherit mkLinuxPinnedVirtiofsd;

      mkWinShareSocket = winShareSocket;

      mkPinnedVirtiofsdExec = mode: target: extraGuardArgs: virtiofsdArgs:
        utils.escapeSystemdExecArgs (
          guardArgs mode [target]
          ++ extraGuardArgs
          ++ ["--pin-and-exec" cfg.pinnedShareDir "--"]
          ++ virtiofsdArgs
        );
    };

    # Host operator's pre-flight for a Windows `piDir` (see ./windows/README.md):
    # runs the trusted-mode isolation guard (no symlink ancestors, no overlap
    # with configured or live guest-writable shares, no overlay, no on-disk
    # symlinks or hard links) and requires the directory to belong to the
    # VM's configured `windows.piOwnerUid` (a sudo caller must be that user), so that nothing reads `<piDir>/config` (git's
    # receive-pack, hooks, ...) from a tree the guest or another user controls:
    # every ancestor is root- or operator-owned and not group/other-writable
    # (a root-owned sticky directory such as /tmp excepted), and so is every
    # entry of the repository (--require-exclusive-owner). The VM's own running
    # read-only `pi` daemon (--allow-self-socket) is the only live export
    # ignored, so `sandboxvm-win-check-pi` also works while the VM is up; any
    # other running or leased read-only export (gcloud, host key, another VM's
    # pi) overlapping the piDir is still refused.
    # The operator passes the very path they then use with git, which must be
    # the VM's configured piDir exactly (fail closed otherwise), so the path
    # that was validated is the path that is used. `gitleaks` is pinned here
    # (flake.lock) for the publication scan in ./windows/README.md.
    environment.systemPackages = lib.optionals (cfg.trustedPiDirs != []) [
      pkgs.gitleaks
      (pkgs.writeShellApplication {
        name = "sandboxvm-win-check-pi";
        runtimeInputs = [pkgs.coreutils];
        text = ''
          if [ "$#" -ne 2 ]; then
            echo "usage: sandboxvm-win-check-pi <vm-id> <dest-dir>" >&2
            exit 2
          fi
          case "$1" in
            ${lib.concatMapStringsSep "\n            " (vm: "${lib.escapeShellArg vm.id}) expected_pi_dir=${lib.escapeShellArg vm.piDir}; self_socket=${lib.escapeShellArg (winShareSocket vm.id "pi")}; owner_uid=${lib.escapeShellArg (toString vm.windows.piOwnerUid)}; guard=(${lib.escapeShellArgs (guardArgs "trusted" [vm.piDir])}) ;;") windowsVmList}
            *)
              echo "sandboxvm-win-check-pi: not a configured Windows VM id" >&2
              exit 2
              ;;
          esac
          if [ "$2" != "$expected_pi_dir" ]; then
            printf 'sandboxvm-win-check-pi: dest-dir %q is not the configured piDir %q\n' "$2" "$expected_pi_dir" >&2
            exit 1
          fi
          if [ "$(id -u)" -ne 0 ]; then
            echo "sandboxvm-win-check-pi: must run as root (use sudo)" >&2
            exit 1
          fi
          # owner_uid is the VM's configured piOwnerUid. A sudo caller must be
          # that user: refuse before trusting the share otherwise.
          if [ "''${SUDO_UID+set}" = set ]; then
            if ! [[ "$SUDO_UID" =~ ^[0-9]+$ ]]; then
              echo "sandboxvm-win-check-pi: invalid SUDO_UID" >&2
              exit 1
            fi
            if [ "$SUDO_UID" != "$owner_uid" ]; then
              echo "sandboxvm-win-check-pi: SUDO_UID $SUDO_UID is not the configured piOwnerUid $owner_uid" >&2
              exit 1
            fi
          fi
          "''${guard[@]}" \
            --allow-self-socket "$self_socket" \
            --require-exclusive-owner "$owner_uid"
          actual_uid="$(stat -c %u -- "$expected_pi_dir")"
          if [ "$actual_uid" != "$owner_uid" ]; then
            echo "sandboxvm-win-check-pi: $expected_pi_dir is owned by uid $actual_uid, expected $owner_uid" >&2
            exit 1
          fi
        '';
      })
    ];

    # Lock directory serializing overlapping start-up share-isolation checks
    # (windows-guest.nix, nixos-guest.nix). Only exists once a Windows VM does.
    systemd.tmpfiles.rules = lib.optionals (cfg.trustedPiDirs != []) [
      "d ${cfg.shareIsolationLockDir} 0700 root root -"
    ];

    assertions =
      # Only with a Windows VM (a trusted piDir): every VM has its own piDir,
      # guest-writable directories are pairwise disjoint (VMs may share the
      # exact same inputDir, never nested), so no guest can write into (or
      # redirect the path of) another guest's export, and no
      # read-only export (a Windows piDir trusted as a Git repository,
      # gcloudDir, host keys) can be written into or have a parent replaced
      # by any guest.
      lib.optionals (cfg.trustedPiDirs != []) (
        [
          {
            assertion = allUnique (nonNull (map (vm: vm.piDir) vmList));
            message = "sandboxvm: each VM needs its own piDir.";
          }
        ]
        ++ lib.concatMap (
          i:
            map (j: let
              a = lib.elemAt rawWritableDirs i;
              b = lib.elemAt rawWritableDirs j;
            in {
              assertion =
                !(pathsOverlap a b)
                || (i < lib.length inputDirs && j < lib.length inputDirs && a == b);
              message = "sandboxvm: guest-writable directories ${a} and ${b} must not overlap.";
            }) (lib.range (i + 1) (lib.length rawWritableDirs - 1))
        )
        writableIndices
        ++ lib.concatMap (win:
          map (w: {
            assertion = !(pathsOverlap win.piDir w);
            message = "sandboxvm: Windows piDir ${win.piDir} overlaps guest-writable directory ${w}.";
          })
          cfg.guestWritableDirs)
        windowsVmList
        ++ lib.concatMap (win:
          map (ro: {
            assertion = !(pathsOverlap win.piDir ro);
            message = "sandboxvm: Windows piDir ${win.piDir} overlaps read-only share ${ro}.";
          }) (otherReadOnlyDirsFor win))
        windowsVmList
        ++ lib.concatMap (ro:
          map (w: {
            assertion = !(pathsOverlap ro w);
            message = "sandboxvm: read-only share ${ro} overlaps guest-writable directory ${w}.";
          })
          cfg.guestWritableDirs)
        (lib.filter (ro: !(lib.elem ro trustedPiDirs)) readOnlyShareDirs)
      );
  };
}
