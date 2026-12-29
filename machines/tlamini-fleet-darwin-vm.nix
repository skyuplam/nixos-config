# Default-off disposable macOS Tart VM worker on tlamini, imported by
# tlamini.nix. amd-ws drives it through two forced-command accounts: one holds a
# session that owns the VM's lifetime, the other relays to the guest's sshd
# (modules/services/fleet-darwin-proxy.nix). Design: pi-config ADR 0013.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.fleet.tlaminiDarwinVm;

  settings = inputs.nix-secrets.tlaminiDarwinVm or {};
  tlaminiSettings = inputs.nix-secrets.tlamini or {};
  ed25519KeyData = import ../lib/ed25519.nix;
  piCompat = import ../lib/pi-config-compat.nix {
    inherit lib;
    piConfig = inputs.pi-config;
  };

  vmctlUid = settings.vmctlUid or 504;
  relayUid = settings.relayUid or 505;
  vmUser = settings.vmUser or "fleet-vm";
  guestUser = settings.guestUser or "fleet-worker";
  stateDir = settings.stateDir or "/var/lib/fleet-darwin";
  workerPublicKey = settings.workerPublicKey or null;
  # Off unless the record says `true`; a non-boolean fails an assertion below.
  allowWorkspaceTools = settings.allowWorkspaceTools or false;
  workspaceTools = builtins.isBool allowWorkspaceTools && allowWorkspaceTools;
  # Fixed: the guest's boot script listens on this vsock port.
  vsockPort = 2222;

  vmctlAccount = "fleet-darwin-vmctl";
  relayAccount = "fleet-darwin-relay";
  vmctlKeyData = ed25519KeyData (settings.vmctlAuthorizedKey or null);
  relayKeyData = ed25519KeyData (settings.relayAuthorizedKey or null);
  workerKeyData = ed25519KeyData workerPublicKey;
  otherKeyData = map ed25519KeyData [
    (tlaminiSettings.authorizedKey or null)
    (tlaminiSettings.adminAuthorizedKey or null)
    (tlaminiSettings.fleetWorkerAuthorizedKey or null)
  ];
  unusedElsewhere = keyData: keyData == null || !(builtins.elem keyData otherKeyData);
  # The host-side keys that must never open the guest.
  forbiddenGuestKeyData =
    lib.unique (builtins.filter (keyData: keyData != null) ([vmctlKeyData relayKeyData] ++ otherKeyData));
  publicKeyLine = keyData: "ssh-ed25519 ${keyData}\n";

  validUid = uid:
    builtins.isInt uid
    && uid >= 501
    && uid != (tlaminiSettings.agentUid or 502)
    && uid != (tlaminiSettings.fleetWorkerUid or 503);
  validUser = user:
    builtins.isString user
    && builtins.match "[a-z_][a-z0-9_.-]{0,31}" user != null
    && user != "root";
  # Accounts that must not also run the VM.
  reservedVmUsers = ["root" "agent" "terrencelam" "fleet-worker" vmctlAccount relayAccount];
  # Directly under /var/lib, so that only root controls every parent. At most 47
  # characters in the name keep `vsockSocket` within macOS's 104-byte `sun_path`.
  validStateDir =
    builtins.isString stateDir
    && builtins.match "/var/lib/[a-z0-9][a-z0-9._-]{0,46}" stateDir != null;

  # Refuses any path component, from / down, that someone other than root could
  # change. Missing components are left for root to create. The copy in
  # ./sandboxvm/darwin/fleet-darwin-seal.sh must match.
  safeDirChain = ''
    assert_safe_dir_chain() {
      local target=$1 current="" part info mode listing
      local -a parts
      if [[ $target == *$'\n'* ]]; then
        echo "error: paths must not contain newlines" >&2
        return 1
      fi
      # Apple's own /var -> private/var is the only symlink that is followed.
      if [[ $target == /var/* && -L /var && $(/usr/bin/readlink /var) == private/var ]]; then
        target=/private$target
      fi
      IFS=/ read -r -a parts <<<"''${target#/}"
      for part in "" "''${parts[@]}"; do
        current=''${current%/}/$part
        if [[ -L $current ]]; then
          echo "error: $current is a symlink" >&2
          return 1
        fi
        [[ -e $current ]] || return 0
        if [[ ! -d $current ]]; then
          echo "error: $current is not a directory" >&2
          return 1
        fi
        info=$(/usr/bin/stat -f '%u %Lp' "$current") || {
          echo "error: cannot stat $current" >&2
          return 1
        }
        mode=''${info##* }
        if [[ ''${info%% *} != 0 || ! $mode =~ ^[0-7]+$ ]] || (((8#$mode & 8#022) != 0)); then
          echo "error: $current must be owned by root and not group or world writable" >&2
          return 1
        fi
        listing=$(/bin/ls -lde "$current") || {
          echo "error: cannot list $current" >&2
          return 1
        }
        # An ACL shows as `+`, or only as extra lines when the entry also has `@`.
        if [[ ''${listing%% *} == *+ || $listing == *$'\n'* ]]; then
          echo "error: $current has an ACL" >&2
          return 1
        fi
      done
    }
  '';

  # macOS binaries. Other systems only evaluate this module, so they get paths
  # that are never fetched or built.
  inherit (pkgs.stdenv.hostPlatform) isDarwin;
  placeholderDir = "/usr/local/libexec/fleet-darwin";
  # The upstream release, not `pkgs.tart`: the locked nixpkgs has 2.42.0, which
  # lacks `--vsock-socket` (openai/tart PR #1364).
  tart =
    pkgs.runCommand "tart-2.43.0" {
      src = pkgs.fetchurl {
        url = "https://github.com/openai/tart/releases/download/2.43.0/tart.tar.gz";
        sha256 = "5816bc7d7c292bea1255a0f6a394d3765b07fe776ed899cf8e8de4459a2c1411";
      };
    } ''
      mkdir -p "$out"
      tar -xzf "$src" -C "$out"
      test -x "$out/tart.app/Contents/MacOS/tart"
    '';
  tartBin =
    if isDarwin
    then "${tart}/tart.app/Contents/MacOS/tart"
    else "${placeholderDir}/tart.app/Contents/MacOS/tart";
  compile = name:
    pkgs.runCommandCC name {} ''
      mkdir -p "$out/bin"
      $CC -O2 -Wall -Wextra -Werror -o "$out/bin/${name}" ${./sandboxvm/darwin + "/${name}.c"}
    '';
  helper = name:
    if isDarwin
    then "${compile name}/bin/${name}"
    else "${placeholderDir}/${name}";
  netSinkExec = helper "net-sink-exec";
  vsockConnect = helper "vsock-connect";

  # What the operator copies into a fresh guest to run fleet-darwin-adapt.sh.
  guestKit = pkgs.runCommand "fleet-darwin-guest-kit" {} ''
    mkdir -p "$out"
    cp ${helper "vsock-sshd-bridge"} "$out/vsock-sshd-bridge"
    cp ${./sandboxvm/darwin/fleet-darwin-adapt.sh} "$out/fleet-darwin-adapt.sh"
    cp ${./sandboxvm/darwin/fleet-darwin-boot.sh} "$out/fleet-darwin-boot.sh"
    # fleet-darwin-adapt.sh accepts only this worker key, and no forbidden key.
    # An empty file, from a missing or invalid key, makes it fail closed.
    cp ${pkgs.writeText "expected-worker.pub" (lib.optionalString (workerKeyData != null) (publicKeyLine workerKeyData))} "$out/expected-worker.pub"
    cp ${pkgs.writeText "forbidden-keys.pub" (lib.concatMapStrings publicKeyLine forbiddenGuestKeyData)} "$out/forbidden-keys.pub"
  '';

  runtimeTree =
    if isDarwin && (inputs.pi-config.lib or {}) ? mkFleetDarwinRuntime
    then "${(inputs.pi-config.lib.mkFleetDarwinRuntime {
      inherit pkgs;
      piPackage = pkgs.pi or null;
    }).tree}"
    else "";

  vmLabel = "com.fleet.darwin.vm";
  runVm = "fleet-darwin-run";
  vsockSocket = "${stateDir}/tart-home/vms/${runVm}/vsock-${toString vsockPort}.sock";
  keyImage = "${stateDir}/run/fleetkey.raw";
  runtimeImage = "${stateDir}/images/fleetrt.raw";

  # FLEETKEY is attached writable on purpose: `keyImage` is a throwaway file of
  # one boot, destroyed on teardown. macOS cannot eject a virtio block device, so
  # the guest's boot script zero-wipes the whole disk before it serves SSH, which
  # needs write access. FLEETRT stays read-only.
  launchVm = pkgs.writeShellScript "fleet-darwin-launch-vm" ''
    set -euo pipefail
    export HOME=${lib.escapeShellArg "/Users/${toString vmUser}"}
    export TART_HOME=${lib.escapeShellArg "${stateDir}/tart-home"}
    export TART_NO_AUTO_PRUNE=1
    exec ${lib.escapeShellArgs [
      netSinkExec
      tartBin
      "run"
      runVm
      "--no-graphics"
      "--no-audio"
      "--no-clipboard"
      "--no-usb-accessories"
      "--net-fd"
      "@NET_FD@"
      "--vsock-socket"
      (toString vsockPort)
      "--disk=${keyImage}"
      "--disk=${runtimeImage}:ro"
    ]}
  '';

  # Only validated values reach this XML; none of them needs escaping.
  vmPlist = pkgs.writeText "${vmLabel}.plist" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key>
      <string>${vmLabel}</string>
      <key>UserName</key>
      <string>${toString vmUser}</string>
      <key>ProgramArguments</key>
      <array>
        <string>${stateDir}/run/launch-vm.sh</string>
      </array>
      <key>RunAtLoad</key>
      <false/>
      <key>KeepAlive</key>
      <false/>
      <key>ExitTimeOut</key>
      <integer>10</integer>
      <key>StandardOutPath</key>
      <string>${stateDir}/logs/vm.stdout.log</string>
      <key>StandardErrorPath</key>
      <string>${stateDir}/logs/vm.stderr.log</string>
    </dict>
    </plist>
  '';

  # The session of vmctlRoot, run while it holds the VM lock.
  # Protocol: `start <32 hex>` in, `READY <32 hex> <host key>` out, then the VM
  # lives until stdin ends.
  vmctlSession = pkgs.writeShellScript "vmctl-session" ''
    set -euo pipefail
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    umask 077
    # Only the READY line may reach the control channel; the rest is stderr.
    exec 3>&1 1>&2

    fail() {
      echo "fleet-darwin-vmctl: $1" >&2
      exit 1
    }
    [ $# -eq 0 ] || fail "no arguments are accepted"
    [ "$(id -u)" = 0 ] || fail "must run as root"

    state=${lib.escapeShellArg stateDir}
    vm_user=${lib.escapeShellArg vmUser}
    label=${vmLabel}
    plist=/Library/LaunchDaemons/$label.plist
    run=$state/run
    vms=$state/tart-home/vms
    base=$vms/fleet-darwin-base
    clone=$vms/${runVm}
    socket=${lib.escapeShellArg vsockSocket}
    key_image=${lib.escapeShellArg keyImage}
    runtime_image=${lib.escapeShellArg runtimeImage}

    ${safeDirChain}

    # Owned by root, not a symlink, and writable by nobody else.
    require_root_only() {
      local type=$1 path=$2 info mode
      if [ -L "$path" ] || ! test "$type" "$path"; then
        fail "$path is missing or has the wrong type"
      fi
      info=$(stat -f '%u %Lp' "$path") || fail "cannot stat $path"
      [ "''${info%% *}" = 0 ] || fail "$path is not owned by root"
      mode=''${info##* }
      (((8#$mode & 8#022) == 0)) || fail "$path is group or world writable"
    }

    for dir in "$state" "$run" "$state/logs" "$state/images" "$state/tart-home" "$vms"; do
      assert_safe_dir_chain "$dir" || fail "unsafe directory $dir"
      require_root_only -d "$dir"
    done

    invocation=
    stage=

    teardown_vm() {
      # At most 15 s, so that teardown ends within the proxy's 20 s stop.
      local deadline=$((SECONDS + 15))
      launchctl bootout "system/$label" 2>/dev/null || true
      while ((SECONDS < deadline)); do
        launchctl print "system/$label" >/dev/null 2>&1 || break
        sleep 0.2
      done
      if launchctl print "system/$label" >/dev/null 2>&1; then
        return 1
      fi
      rm -f -- "$plist" "$run/launch-vm.sh" "$key_image" && rm -rf -- "$clone"
    }

    cleanup() {
      local status=$?
      set +e
      trap "" HUP INT TERM PIPE
      if [ -n "$stage" ]; then
        rm -rf -- "$stage"
      fi
      # Fenced by invocation: remove only the VM that this session made.
      if [ -n "$invocation" ] && [ "$(cat "$run/invocation" 2>/dev/null)" = "$invocation" ]; then
        if teardown_vm; then
          rm -f -- "$run/invocation"
        else
          echo "fleet-darwin-vmctl: could not stop the VM" >&2
        fi
      fi
      exit "$status"
    }
    trap cleanup EXIT
    trap "exit 1" HUP INT TERM PIPE

    # One line, read byte by byte: bounded and without NUL or CR.
    line=
    deadline=$((SECONDS + 10))
    while :; do
      remaining=$((deadline - SECONDS))
      ((remaining > 0)) || fail "timed out waiting for the start request"
      IFS= read -r -d "" -n 1 -t "$remaining" char || fail "no complete start request"
      [[ $char == $'\n' ]] && break
      [[ -n $char && $char != $'\r' ]] || fail "NUL or CR in the start request"
      line+=$char
      ((''${#line} <= 64)) || fail "start request too long"
    done
    start_re='^start ([0-9a-f]{32})$'
    [[ $line =~ $start_re ]] || fail "unexpected start request"
    requested=''${BASH_REMATCH[1]}

    vm_uid=$(id -u "$vm_user") || fail "user $vm_user does not exist"
    [ "$vm_uid" != 0 ] || fail "$vm_user must not be root"
    case $vm_uid in
      ${toString vmctlUid} | ${toString relayUid}) fail "$vm_user has a reserved uid" ;;
    esac
    # No other account may share the uid that gets the clone and runs the VM.
    vm_accounts=$(/usr/bin/dscl . -list /Users UniqueID </dev/null) || fail "cannot list accounts"
    vm_uid_owners=$(printf '%s\n' "$vm_accounts" | awk -v uid="$vm_uid" '$NF == uid { print $1 }')
    [ "$vm_uid_owners" = "$vm_user" ] || fail "$vm_user must be the only account with uid $vm_uid"
    groups=$(id -Gn "$vm_user") || fail "cannot determine the groups of $vm_user"
    [ -n "$groups" ] || fail "cannot determine the groups of $vm_user"
    case " $groups " in
      *" admin "*) fail "$vm_user must not be in the admin group" ;;
    esac

    assert_safe_dir_chain "$base" || fail "unsafe base directory"
    require_root_only -d "$base"
    for name in config.json disk.img nvram.bin; do
      require_root_only -f "$base/$name"
    done
    require_root_only -f "$runtime_image"
    require_root_only -f "$state/images/fleetrt.sha256"
    expected=$(awk 'NR == 1 { print $1 }' "$state/images/fleetrt.sha256")
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || fail "malformed fleetrt.sha256"
    actual=$(/usr/bin/openssl dgst -sha256 "$runtime_image" | awk '{ print $NF }')
    [[ $actual =~ ^[0-9a-f]{64}$ ]] || fail "cannot hash fleetrt.raw"
    [ "$actual" = "$expected" ] || fail "fleetrt.raw does not match its digest"

    teardown_vm || fail "cannot stop the previous VM"
    invocation=$requested
    printf '%s\n' "$invocation" >"$run/invocation"

    cp -cR "$base" "$clone"
    chown -R "$vm_user:staff" "$clone"
    chmod -R u+rwX,go-rwx "$clone"
    install -d -m 0700 -o "$vm_user" -g staff "$state/tart-home/tmp" "$state/tart-home/cache"

    # This boot's guest host key, delivered on a throwaway disk that the guest
    # wipes. The plaintext stays in a root-only directory and is removed once the
    # image exists.
    stage=$(mktemp -d "$run/keystage.XXXXXX")
    mkdir "$stage/src"
    ssh-keygen -q -t ed25519 -N "" -C "fleet-darwin-$invocation" -f "$stage/src/ssh_host_ed25519_key"
    printf '%s\n' "$invocation" >"$stage/src/boot_id"
    host_key=$(awk '{ print $1 " " $2 }' "$stage/src/ssh_host_ed25519_key.pub")
    host_key_re='^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42}$'
    [[ $host_key =~ $host_key_re ]] || fail "unexpected host key"
    /usr/bin/hdiutil create -srcfolder "$stage/src" -fs APFS -volname FLEETKEY \
      -layout GPTSPUD -format UDTO -ov -o "$stage/key" >/dev/null
    chown "$vm_user:staff" "$stage/key.cdr"
    chmod 0600 "$stage/key.cdr"
    mv -f -- "$stage/key.cdr" "$key_image"
    rm -rf -- "$stage"
    stage=

    install -m 0640 -o "$vm_user" -g staff /dev/null "$state/logs/vm.stdout.log"
    install -m 0640 -o "$vm_user" -g staff /dev/null "$state/logs/vm.stderr.log"
    install -m 0755 -o root -g wheel ${launchVm} "$run/launch-vm.sh"
    install -m 0644 -o root -g wheel ${vmPlist} "$plist"
    launchctl bootstrap system "$plist"
    launchctl kickstart "system/$label"

    vm_running() {
      local info
      info=$(launchctl print "system/$label" 2>/dev/null) || return 1
      [[ $info == *"state = running"* ]]
    }

    # Tart creates the socket before the guest listens, and the proxy probes
    # only briefly, so wait for the guest's sshd banner too.
    deadline=$((SECONDS + 150))
    probe_error=
    while :; do
      if ((SECONDS >= deadline)); then
        fail "the guest did not answer in time: $(printf '%s' "$probe_error" | tr -cd '[:print:]' | cut -c1-200)"
      fi
      sleep 1
      vm_running || fail "the VM exited during boot; see $state/logs"
      if [ -S "$socket" ] && [ ! -L "$socket" ]; then
        if probe=$(exec 3>&-; sudo -n -u "$vm_user" ${vsockConnect} --banner 1500 "$socket" </dev/null 2>&1) \
          && [[ $'\n'$probe == *$'\n'SSH-2.0-* ]]; then
          break
        fi
        probe_error=$probe
      fi
    done

    printf 'READY %s %s\n' "$invocation" "$host_key" >&3

    # A timeout (status above 128) checks the VM; end of input ends the session.
    while :; do
      read_status=0
      IFS= read -r -n 1 -t 5 _ || read_status=$?
      ((read_status != 0)) || fail "unexpected data on the control channel"
      ((read_status > 128)) || break
      vm_running || fail "the VM exited"
    done
  '';

  # Root, over sudo from the control account: owns the VM for one SSH session.
  # The kernel drops the lock when the session ends, however it ends.
  # Timeout budget: up to 40 s for the previous session's teardown, then up to
  # 150 s of boot, both inside the proxy's readyTimeoutSec.
  vmctlRoot = pkgs.writeShellScript "vmctl-root" ''
    set -euo pipefail
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    umask 077

    fail() {
      echo "fleet-darwin-vmctl: $1" >&2
      exit 1
    }
    [ $# -eq 0 ] || fail "no arguments are accepted"
    [ "$(id -u)" = 0 ] || fail "must run as root"

    ${safeDirChain}

    run=${lib.escapeShellArg "${stateDir}/run"}
    assert_safe_dir_chain "$run" || fail "unsafe directory $run"
    [ -d "$run" ] || fail "$run is missing"
    # stdin and stdout pass through: the session reads the start request.
    exec /usr/bin/lockf -k -t 40 "$run/vmctl.lock" ${vmctlSession}
  '';

  # As vmUser, over sudo from the relay account.
  vsockRelay = pkgs.writeShellScript "vsock-relay" ''
    set -euo pipefail
    refuse() {
      echo "fleet-darwin-relay: $1" >&2
      exit 1
    }
    [ $# -eq 0 ] || refuse "no arguments are accepted"
    socket=${lib.escapeShellArg vsockSocket}
    if [ -L "$socket" ] || [ ! -S "$socket" ]; then
      refuse "the VM is not running"
    fi
    exec ${vsockConnect} "$socket"
  '';

  # The only commands of the two SSH keys. SSH_ORIGINAL_COMMAND is never read.
  forcedCommand = name: command:
    pkgs.writeShellScript name ''
      if [ $# -ne 0 ]; then
        echo "${name}: no arguments are accepted" >&2
        exit 1
      fi
      exec ${command}
    '';
  vmctlWrapper = forcedCommand "fleet-darwin-vmctl-force" "/usr/bin/sudo -n ${vmctlRoot}";
  relayWrapper =
    forcedCommand "fleet-darwin-relay-force"
    "/usr/bin/sudo -u ${lib.escapeShellArg vmUser} -n ${vsockRelay}";

  buildFleetRt = pkgs.writeShellApplication {
    name = "fleet-darwin-build-fleetrt";
    text = ''
      export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
      umask 022
      fail() {
        echo "fleet-darwin-build-fleetrt: $1" >&2
        exit 1
      }
      [ $# -eq 0 ] || fail "no arguments are accepted"
      [ "$(id -u)" = 0 ] || fail "must run as root"

      tree=${lib.escapeShellArg runtimeTree}
      [ -n "$tree" ] || fail "this system has no pinned macOS runtime"
      for file in \
        bin/bun \
        share/pi-config/fleet/worker-shim/main.ts \
        share/pi-config/fleet/cli/bunfig.toml \
        share/pi/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js; do
        [ -f "$tree/$file" ] || fail "the runtime lacks $file"
      done

      ${safeDirChain}

      images=${lib.escapeShellArg "${stateDir}/images"}
      assert_safe_dir_chain "$images" || fail "unsafe directory $images"
      install -d -m 0755 -o root -g wheel "$images"
      work=$(mktemp -d "$images/.build.XXXXXX")
      cleanup() {
        rm -rf -- "$work"
      }
      trap cleanup EXIT

      mkdir "$work/src"
      cp -R "$tree/." "$work/src/"
      chown -R root:wheel "$work/src"
      chmod 0755 "$work/src"
      # The guest allows workspace tools only when FLEETRT carries this marker,
      # so one that came with the runtime tree never survives.
      marker=$work/src/share/darwin-vm-allow-tools
      rm -f -- "$marker"
      ${lib.optionalString workspaceTools ''
        printf 'allow-workspace-tools=1\n' >"$marker"
        chown root:wheel "$marker"
        chmod 0444 "$marker"
      ''}
      /usr/bin/hdiutil create -srcfolder "$work/src" -fs APFS -volname FLEETRT \
        -layout GPTSPUD -format UDTO -ov -o "$work/rt" >/dev/null

      chown root:wheel "$work/rt.cdr"
      chmod 0444 "$work/rt.cdr"
      digest=$(/usr/bin/openssl dgst -sha256 "$work/rt.cdr" | awk '{ print $NF }')
      [[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "cannot hash the image"
      printf '%s  fleetrt.raw\n' "$digest" >"$work/rt.sha256"
      chmod 0444 "$work/rt.sha256"
      # Between the two renames the digest does not match, so no VM starts.
      mv -f -- "$work/rt.cdr" "$images/fleetrt.raw"
      mv -f -- "$work/rt.sha256" "$images/fleetrt.sha256"
      printf 'fleetrt.raw sha256: %s\n' "$digest"
    '';
  };

  seal = pkgs.writeShellApplication {
    name = "fleet-darwin-seal";
    text = ''
      if [ $# -eq 1 ]; then
        set -- "$1" ${lib.escapeShellArg stateDir}
      fi
      exec /bin/bash ${./sandboxvm/darwin/fleet-darwin-seal.sh} "$@"
    '';
  };

  sudoersRules = pkgs.writeText "fleet-darwin-vm-sudoers" ''
    ${vmctlAccount} ALL=(root) NOPASSWD: ${vmctlRoot} ""
    ${relayAccount} ALL=(${toString vmUser}) NOPASSWD: ${vsockRelay} ""
  '';

  matchBlock = account: command: maxSessions: extra: ''
    Match User ${account}
      ForceCommand ${command}
      PermitTTY no
      PermitUserRC no
      DisableForwarding yes
      MaxSessions ${toString maxSessions}
    ${extra}'';

  account = name: uid: keyData: wrapper: {
    inherit uid;
    gid = 20; # staff
    home = "/Users/${name}";
    createHome = false;
    isHidden = true;
    shell = "/bin/sh";
    description = "Fleet Darwin VM ${name} account";
    # An invalid key yields no entry; the assertion below reports it.
    openssh.authorizedKeys.keys =
      lib.optional (keyData != null)
      ''restrict,command="${wrapper}" ssh-ed25519 ${keyData}'';
  };
in {
  options.fleet.tlaminiDarwinVm.enable =
    lib.mkEnableOption "Disposable shareless macOS Tart VM worker on tlamini";

  config = lib.mkIf cfg.enable {
    users = {
      knownUsers = [vmctlAccount relayAccount];
      users = {
        ${vmctlAccount} = account vmctlAccount vmctlUid vmctlKeyData vmctlWrapper;
        ${relayAccount} = account relayAccount relayUid relayKeyData relayWrapper;
      };
    };

    environment = {
      systemPackages = [buildFleetRt seal];

      etc = {
        # Adds to the AllowUsers list in 050-tlamini.conf, outside any Match.
        "ssh/sshd_config.d/052-fleet-darwin-vm.conf".text = ''
          AllowUsers ${vmctlAccount} ${relayAccount}
        '';

        # A late file, so that its Match blocks capture no later settings.
        # The keepalives end a dead control session, which frees the VM lock.
        "ssh/sshd_config.d/901-fleet-darwin-vm.conf".text =
          matchBlock vmctlAccount vmctlWrapper 1 "  ClientAliveInterval 15\n  ClientAliveCountMax 3\n"
          + matchBlock relayAccount relayWrapper 4 ""
          + ''
            Match all
          '';

        "fleet-darwin/guest-kit".source = guestKit;
      };
    };

    system.activationScripts = {
      # Runs before users, sshd or /etc change, so a bad account aborts the
      # activation with SSH untouched.
      preActivation.text = ''
        ${safeDirChain}
        # Before any root write below the state directory.
        assert_safe_dir_chain ${lib.escapeShellArg stateDir} || exit 1

        fleet_darwin_accounts=$(/usr/bin/dscl . -list /Users UniqueID </dev/null) || {
          echo "error: cannot list accounts" >&2
          exit 1
        }
        fleet_darwin_uid_of() {
          printf '%s\n' "$fleet_darwin_accounts" | /usr/bin/awk -v name="$1" '$1 == name { print $NF }'
        }
        fleet_darwin_require_non_admin() {
          fleet_darwin_groups=$(/usr/bin/id -Gn "$1") || fleet_darwin_groups=
          if [ -z "$fleet_darwin_groups" ]; then
            echo "error: cannot determine the groups of '$1'" >&2
            exit 1
          fi
          case " $fleet_darwin_groups " in
            *" admin "*)
              echo "error: user '$1' must not be in the admin group" >&2
              exit 1
              ;;
          esac
        }
        # Arguments: account, uid, the setting that holds the uid.
        fleet_darwin_check_account() {
          fleet_darwin_others=$(printf '%s\n' "$fleet_darwin_accounts" \
            | /usr/bin/awk -v name="$1" -v uid="$2" '$1 != name && $NF == uid { print $1 }')
          if [ -n "$fleet_darwin_others" ]; then
            echo "error: tlaminiDarwinVm.$3: another account already has uid $2, wanted for '$1'" >&2
            exit 1
          fi
          fleet_darwin_uid=$(fleet_darwin_uid_of "$1")
          if [ -n "$fleet_darwin_uid" ]; then
            if [ "$fleet_darwin_uid" != "$2" ]; then
              echo "error: tlaminiDarwinVm.$3: user '$1' does not have uid $2" >&2
              exit 1
            fi
            fleet_darwin_require_non_admin "$1"
          fi
          if [ -L "/Users/$1" ]; then
            echo "error: /Users/$1 must not be a symlink" >&2
            exit 1
          fi
        }
        fleet_darwin_check_account ${vmctlAccount} ${toString vmctlUid} vmctlUid
        fleet_darwin_check_account ${relayAccount} ${toString relayUid} relayUid
        # The VM user is created by hand; it must not be root, admin, or share a
        # uid with the accounts above.
        fleet_darwin_vm_user=${lib.escapeShellArg vmUser}
        fleet_darwin_vm_uid=$(fleet_darwin_uid_of "$fleet_darwin_vm_user")
        if [ -n "$fleet_darwin_vm_uid" ]; then
          case "$fleet_darwin_vm_uid" in
            0 | ${toString vmctlUid} | ${toString relayUid})
              echo "error: user '$fleet_darwin_vm_user' has a reserved uid" >&2
              exit 1
              ;;
          esac
          fleet_darwin_others=$(printf '%s\n' "$fleet_darwin_accounts" \
            | /usr/bin/awk -v name="$fleet_darwin_vm_user" -v uid="$fleet_darwin_vm_uid" '$1 != name && $NF == uid { print $1 }')
          if [ -n "$fleet_darwin_others" ]; then
            echo "error: another account shares uid $fleet_darwin_vm_uid with '$fleet_darwin_vm_user'" >&2
            exit 1
          fi
          fleet_darwin_require_non_admin "$fleet_darwin_vm_user"
        fi
      '';

      postActivation.text = lib.mkAfter ''

        # Fleet Darwin VM. Check the accounts before granting anything.
        ${safeDirChain}
        for account in ${vmctlAccount} ${relayAccount}; do
          groups=$(/usr/bin/id -Gn "$account") || groups=
          if [ -z "$groups" ]; then
            echo "error: cannot determine the groups of '$account'" >&2
            exit 1
          fi
          case " $groups " in
            *" admin "*)
              echo "error: user '$account' must not be in the admin group" >&2
              exit 1
              ;;
          esac
          if /usr/sbin/dseditgroup -o read com.apple.access_ssh >/dev/null 2>&1 \
            && ! /usr/sbin/dseditgroup -o checkmember -m "$account" com.apple.access_ssh >/dev/null 2>&1; then
            /usr/sbin/dseditgroup -o edit -a "$account" -t user com.apple.access_ssh
          fi
          # A random password that is never stored, so no local user can su to
          # an account that may use sudo.
          /usr/bin/dscl . -passwd "/Users/$account" "$(/usr/bin/openssl rand -base64 33)" </dev/null
        done

        for dir in ${lib.escapeShellArgs (map (sub: "${stateDir}${sub}") ["" "/run" "/logs" "/images" "/tart-home" "/tart-home/vms"])}; do
          assert_safe_dir_chain "$dir" || exit 1
          /usr/bin/install -d -m 0755 -o root -g wheel "$dir"
        done

        sudoers_staged=${sudoersRules}
        if ! /usr/sbin/visudo -cf "$sudoers_staged"; then
          echo "error: invalid Fleet Darwin sudoers rules" >&2
          exit 1
        fi
        /usr/bin/install -m 0440 -o root -g wheel "$sudoers_staged" /etc/sudoers.d/fleet-darwin-vm
      '';
    };

    assertions = [
      {
        assertion = piCompat.darwinWorker;
        message = "tlamini: the Darwin VM needs a pi-config input with darwinWorker support.";
      }
      {
        assertion = builtins.isBool allowWorkspaceTools;
        message = "tlaminiDarwinVm.allowWorkspaceTools must be a boolean.";
      }
      {
        assertion = !workspaceTools || piCompat.darwinTools;
        message = "tlamini: tlaminiDarwinVm.allowWorkspaceTools needs a pi-config input with darwinTools support.";
      }
      {
        assertion = vmctlKeyData != null;
        message = "tlaminiDarwinVm.vmctlAuthorizedKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = relayKeyData != null;
        message = "tlaminiDarwinVm.relayAuthorizedKey must be a valid single-line ssh-ed25519 public key.";
      }
      {
        assertion = vmctlKeyData == null || vmctlKeyData != relayKeyData;
        message = "tlaminiDarwinVm: use different vmctl and relay keys.";
      }
      {
        assertion = unusedElsewhere vmctlKeyData;
        message = "tlaminiDarwinVm.vmctlAuthorizedKey must differ from the agent, admin and fleet-worker keys.";
      }
      {
        assertion = unusedElsewhere relayKeyData;
        message = "tlaminiDarwinVm.relayAuthorizedKey must differ from the agent, admin and fleet-worker keys.";
      }
      {
        assertion = validUid vmctlUid;
        message = "tlaminiDarwinVm.vmctlUid must be an integer >= 501 that differs from agentUid and fleetWorkerUid.";
      }
      {
        assertion = validUid relayUid;
        message = "tlaminiDarwinVm.relayUid must be an integer >= 501 that differs from agentUid and fleetWorkerUid.";
      }
      {
        assertion = vmctlUid != relayUid;
        message = "tlaminiDarwinVm: vmctlUid and relayUid must differ.";
      }
      {
        assertion = validUser vmUser && !(builtins.elem vmUser reservedVmUsers);
        message = "tlaminiDarwinVm.vmUser must be a valid user name other than ${lib.concatStringsSep ", " reservedVmUsers}.";
      }
      {
        assertion = validUser guestUser;
        message = "tlaminiDarwinVm.guestUser must be a valid non-root user name.";
      }
      {
        assertion =
          (settings.vmctlUser or vmctlAccount)
          == vmctlAccount
          && (settings.relayUser or relayAccount) == relayAccount;
        message = "tlaminiDarwinVm.vmctlUser and relayUser are fixed to ${vmctlAccount} and ${relayAccount}.";
      }
      {
        assertion =
          workerKeyData
          != null
          && workerKeyData != vmctlKeyData
          && workerKeyData != relayKeyData
          && unusedElsewhere workerKeyData;
        message = "tlaminiDarwinVm.workerPublicKey is required: an ssh-ed25519 public key that differs from the vmctl, relay, agent, admin and fleet-worker keys.";
      }
      {
        assertion = validStateDir;
        message = "tlaminiDarwinVm.stateDir must be a directory directly under /var/lib.";
      }
    ];
  };
}
