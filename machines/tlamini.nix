# nix-darwin configuration for "tlamini", the headless Mac Mini M1 that runs
# the pi coding agent directly on bare metal. The separate, default-off Fleet
# Tart VM is described in machines/sandboxvm/darwin/README.md. The bare-metal
# configuration mirrors the guest side of machines/sandboxvm/nixos-guest.nix and
# machines/tart-agent.nix as closely as macOS allows.
#
# Setup and deployment: machines/tlamini.md. In short, on the MacBook:
#   tlamini-deploy "$(nix build --no-link --print-out-paths \
#     .#darwinConfigurations.tlamini.system)"
{
  inputs,
  lib,
  pkgs,
  ...
}: let
  settings = inputs.nix-secrets.tlamini;
  agentUid = settings.agentUid or 502;

  # Base64 payload of a single-line ssh-ed25519 public key, or null.
  ed25519KeyData = key: let
    m = builtins.match "ssh-ed25519 ([A-Za-z0-9+/]+={0,2})([ \t]+[^\r\n]*)?" key;
  in
    if builtins.isString key && m != null
    then builtins.elemAt m 0
    else null;
  agentKeyData = ed25519KeyData settings.authorizedKey;
  adminKeyData = ed25519KeyData settings.adminAuthorizedKey;

  nodejs = pkgs.nodejs_22;
  yarn = pkgs.yarn.override {inherit nodejs;};

  # Reuse the repo-tracked Git settings, not the live home of the admin user.
  sharedGitConfig = builtins.path {
    name = "git-config";
    path = ../users/terrencelam/config/git;
  };

  # Root-only: full wipe of the agent's home, processes and persistence. Run
  # it from the MacBook with tlamini-reset-agent (machines/tlamini-host.nix).
  # Every check fails closed, and nothing is removed while an agent process is
  # still alive.
  tlaminiWipeAgent = pkgs.writeShellApplication {
    name = "tlamini-wipe-agent";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      if [ $# -ne 0 ]; then
        echo "usage: tlamini-wipe-agent (no arguments; run as root)" >&2
        exit 2
      fi
      euid=$(/usr/bin/id -u) || { echo "error: cannot determine current uid" >&2; exit 1; }
      [ "$euid" = "0" ] || { echo "error: must run as root" >&2; exit 1; }
      if /usr/sbin/dseditgroup -o checkmember -m agent admin >/dev/null 2>&1; then
        echo "error: user 'agent' must not be in the admin group" >&2
        exit 1
      fi

      uid=$(/usr/bin/id -u agent 2>/dev/null) || { echo "error: user 'agent' not found" >&2; exit 1; }
      [[ $uid =~ ^[0-9]+$ ]] && [ "$uid" -ge 501 ] && [ "$uid" -eq ${toString agentUid} ] \
        || { echo "error: unexpected uid for 'agent'" >&2; exit 1; }

      home_record=$(/usr/bin/dscl . -read /Users/agent NFSHomeDirectory 2>/dev/null) \
        || { echo "error: cannot read home directory of 'agent'" >&2; exit 1; }
      [ "$home_record" = "NFSHomeDirectory: /Users/agent" ] \
        || { echo "error: home directory of 'agent' is not /Users/agent" >&2; exit 1; }

      # Validate /Users and /Users/agent. Called before anything destructive and
      # again right before the final rm, to narrow the TOCTOU window.
      check_agent_paths() {
        if [ -L /Users ] || [ ! -d /Users ]; then
          echo "error: /Users is not a plain directory" >&2
          exit 1
        fi
        users_real=$(realpath /Users) \
          || { echo "error: cannot resolve /Users" >&2; exit 1; }
        [ "$users_real" = /Users ] \
          || { echo "error: /Users does not resolve to itself" >&2; exit 1; }
        users_owner=$(/usr/bin/stat -f '%u' /Users) \
          || { echo "error: cannot stat /Users" >&2; exit 1; }
        [ "$users_owner" = "0" ] \
          || { echo "error: /Users is not owned by root" >&2; exit 1; }
        if [ -e /Users/agent ] || [ -L /Users/agent ]; then
          if [ -L /Users/agent ] || [ ! -d /Users/agent ]; then
            echo "error: /Users/agent is not a plain directory" >&2
            exit 1
          fi
          if [ "$(realpath /Users/agent)" != /Users/agent ]; then
            echo "error: /Users/agent does not resolve to itself" >&2
            exit 1
          fi
          owner=$(/usr/bin/stat -f '%u' /Users/agent) \
            || { echo "error: cannot stat /Users/agent" >&2; exit 1; }
          [ "$owner" = "$uid" ] || [ "$owner" = "0" ] \
            || { echo "error: /Users/agent has an unexpected owner" >&2; exit 1; }
        fi
      }

      check_agent_paths

      # Check the activation script before anything destructive happens.
      [ -x /run/current-system/activate ] \
        || { echo "error: /run/current-system/activate missing" >&2; exit 1; }

      # Stop persistence and processes. Fail closed if any survive.
      /bin/launchctl bootout "user/$uid" 2>/dev/null || true
      /usr/bin/pkill -9 -u "$uid" 2>/dev/null || true
      sleep 1
      /usr/bin/pkill -9 -u "$uid" 2>/dev/null || true
      pgrep_rc=0
      /usr/bin/pgrep -u "$uid" >/dev/null 2>&1 || pgrep_rc=$?
      if [ "$pgrep_rc" -eq 0 ]; then
        echo "error: processes of 'agent' are still running; not wiping" >&2
        exit 1
      fi
      if [ "$pgrep_rc" -ne 1 ]; then
        echo "error: cannot determine whether processes of 'agent' are running" >&2
        exit 1
      fi
      /usr/bin/crontab -r -u agent 2>/dev/null || true
      /usr/bin/find /private/tmp -mindepth 1 -maxdepth 1 -user "$uid" -exec /bin/rm -rf -- {} +

      if [ -e /Users/agent ] || [ -L /Users/agent ]; then
        check_agent_paths
        /bin/rm -rf -- /Users/agent
      fi
      install -d -m 0700 -o "$uid" -g 20 /Users/agent

      # Rotate the unused random password and re-check the invariants.
      /run/current-system/activate

      echo "agent reset: /Users/agent wiped, processes, LaunchAgents and crontab removed."
      echo "Revoke any task-scoped tokens issued during the previous session,"
      echo "then re-configure ~agent/.pi if needed."
    '';
  };

  # Rex Device Policy: local access only, no remote or browser clients.
  rexDevicePolicy = pkgs.writeText "rex-device-policy.jsonc" (builtins.toJSON {
    version = 1;
    managed_by = "tlamini";
    allow_remote_access = false;
    websocket_origins = [];
  });
in {
  imports = [./tlamini-fleet-worker.nix ./tlamini-fleet-darwin-vm.nix];

  fleet.tlamini.enable = lib.mkDefault true;
  fleet.tlaminiDarwinVm.enable = lib.mkDefault false;

  nixpkgs = {
    hostPlatform = "aarch64-darwin";
    overlays = [
      (_final: prev: {
        pi = inputs.pi-agent.packages.${prev.stdenv.hostPlatform.system}.default;
        rex = inputs.rex.packages.${prev.stdenv.hostPlatform.system}.rex;
      })
    ];
  };

  # Determinate Nix manages the daemon and nix.conf.
  nix.enable = false;

  system = {
    stateVersion = 6;
    # Admin account created in Setup Assistant; owns nix-darwin activation.
    primaryUser = "terrencelam";
  };

  networking = {
    hostName = "tlamini";
    computerName = "tlamini";
    localHostName = "tlamini";
  };

  users = {
    # Do not list terrencelam: it already exists from Setup Assistant and must
    # not be managed (or deleted) by nix-darwin.
    knownUsers = ["agent"];

    users = {
      # Standard (non-admin), hidden account used by the coding agent.
      agent = {
        uid = agentUid;
        gid = 20; # staff
        home = "/Users/agent";
        createHome = true;
        isHidden = true;
        shell = pkgs.fish;
        description = "Coding agent";
        openssh.authorizedKeys.keys = [settings.authorizedKey];
      };

      # Maintenance only (nix copy + activation). Use a key that never
      # reaches this machine's agent account; the agent cannot read it or
      # become admin.
      terrencelam = {
        home = "/Users/terrencelam";
        shell = pkgs.fish;
        openssh.authorizedKeys.keys = [settings.adminAuthorizedKey];
      };
    };
  };

  services = {
    openssh = {
      enable = true;
      # Only the ed25519 key; it is pinned on the MacBook (HostKeyAlias tlamini).
      hostKeys = [
        {
          type = "ed25519";
          path = "/etc/ssh/ssh_host_ed25519_key";
        }
      ];
    };
  };

  environment.etc = {
    # Determinate Systems config
    "determinate/config.json".text = ''
      {
        "garbageCollector": {
          "strategy": "automatic"
        }
      }
    '';

    gitconfig.text = ''
      [include]
        # Preserve Nixpkgs Git's macOS Keychain helper.
        path = ${pkgs.git}/etc/gitconfig
        path = ${sharedGitConfig}/config
      # The signing key stays on the MacBook. Override the shared defaults.
      [commit]
        gpgSign = false
      [tag]
        gpgSign = false
      # tlamini has no gnupg or keyring; drop %GK/%G? so log aliases don't spawn gpg.
      [alias]
        graph = log --graph --color --pretty=format:"%C(yellow)%H%C(green)%d%C(reset)%n%x20%cd%n%x20%cn%C(blue)%x20(%ce)%C(reset)%n%x20%s%n"
        l = log --pretty='%C(red)%h %C(green)%cr%C(reset) %s%C(green)%d %C(blue)%aN%C(reset)' --graph -m --simplify-merges --color --date=relative --abbrev-commit
      [core]
        excludesFile = ${sharedGitConfig}/ignore
      [filter "lfs"]
        process = git-lfs filter-process
    '';

    # Rex client SSH settings; the server auto-starts over SSH.
    "ssh/ssh_config.d/50-rex.conf".source = "${pkgs.rex}/share/rex/ssh_config.d/50-rex.conf";
    # Read-only (root-owned) Starship config, same settings as the shared
    # Home Manager config in users/terrencelam/home-manager/common.nix.
    "starship.toml".text = ''
      command_timeout = 1000

      [directory]
      fish_style_pwd_dir_length = 1
      truncation_length = 2

      [gcloud]
      disabled = true

      [hostname]
      style = "bold green"

      [memory_usage]
      disabled = true

      [username]
      style_user = "bold blue"
    '';

    # sshd uses the first value it reads and includes sshd_config.d/* in
    # lexical order, so this file must sort before macOS's 100-macos.conf
    # and nix-darwin's 100-/101- files to take precedence.
    "ssh/sshd_config.d/050-tlamini.conf".text = ''
      AddressFamily inet
      AuthenticationMethods publickey
      PubkeyAuthentication yes
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
      AllowUsers agent terrencelam
      # Only the nix-darwin managed keys (AuthorizedKeysCommand); the agent
      # cannot add its own ~/.ssh/authorized_keys.
      AuthorizedKeysFile none

      AllowAgentForwarding no
      AllowTcpForwarding no
      AllowStreamLocalForwarding no
      GatewayPorts no
      PermitTunnel no
      X11Forwarding no
      PermitUserEnvironment no
    '';
  };

  system.activationScripts.postActivation.text = ''
    # Fail closed if the agent account was ever made an administrator.
    if /usr/sbin/dseditgroup -o checkmember -m agent admin >/dev/null 2>&1; then
      echo "error: user 'agent' must not be in the admin group" >&2
      exit 1
    fi

    # When Remote Login restricts SSH via the com.apple.access_ssh SACL group,
    # ensure non-admin `agent` is a member so macOS PAM allows SSH login. Never
    # create the group if Remote Login is set to "All users".
    if /usr/sbin/dseditgroup -o read com.apple.access_ssh >/dev/null 2>&1 \
      && ! /usr/sbin/dseditgroup -o checkmember -m agent com.apple.access_ssh >/dev/null 2>&1; then
      /usr/sbin/dseditgroup -o edit -a agent -t user com.apple.access_ssh
    fi

    # sysadminctl creates the account without a password. Set a random one
    # that is never stored, so only SSH public-key login remains. (It is
    # briefly visible in the process list to root/admin only.)
    /usr/bin/dscl . -passwd /Users/agent "$(/usr/bin/openssl rand -base64 33)"

    # Rex reads a root-owned Device Policy that only the admin can change.
    # Fail closed on a symlinked directory; install a real file, not a link.
    if [ -L "/Library/Application Support/rex" ]; then
      echo "error: /Library/Application Support/rex must not be a symlink" >&2
      exit 1
    fi
    /usr/bin/install -d -m 0755 -o root -g wheel "/Library/Application Support/rex"
    /usr/bin/install -m 0644 -o root -g wheel ${rexDevicePolicy} "/Library/Application Support/rex/device-policy.jsonc"

    # Headless Mac Mini: never sleep (would drop SSH sessions), power back on
    # after a power failure, and wake for network access. pmset works over
    # SSH; nix-darwin's power.sleep uses systemsetup, which needs Full Disk
    # Access there.
    /usr/bin/pmset -a sleep 0 displaysleep 0 disksleep 0 autorestart 1 womp 1

    # Disable IPv6 on all active macOS network services.
    /usr/sbin/networksetup -listallnetworkservices | while IFS= read -r svc; do
      case "$svc" in
        ""|"An asterisk "*|\**) continue ;;
      esac
      if ! /usr/sbin/networksetup -setv6off "$svc" 2>/dev/null; then
        echo "warning: could not disable IPv6 on network service: $svc" >&2
      fi
    done

    # Home directories stay private, so agent and admin cannot read each other.
    for home_dir in /Users/agent /Users/terrencelam; do
      if [ -d "$home_dir" ] && [ ! -L "$home_dir" ]; then
        /bin/chmod 0700 "$home_dir"
      fi
    done
  '';

  programs = {
    fish = {
      enable = true;
      loginShellInit = ''
        # Determinate Nix's profile script, when installed.
        if test -e /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.fish
          source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.fish
        end
      '';
      interactiveShellInit = ''
        ${lib.getExe pkgs.zoxide} init fish | source
        ${lib.getExe pkgs.starship} init fish | source
      '';
    };
  };

  environment = {
    shells = [pkgs.fish];
    pathsToLink = ["/share/fish" "/share/terminfo"];

    systemPackages = with pkgs; [
      cacert
      coreutils
      curl
      delta # core.pager in the shared Git config
      fd
      gh
      ghostty-bin.terminfo # xterm-ghostty for SSH sessions
      git
      git-lfs # required by the shared Git config
      gnumake
      gnutar
      gzip
      google-cloud-sdk
      jq
      neovim
      nodejs
      pi
      rex
      ripgrep
      smartmontools
      tlaminiWipeAgent
      starship
      yarn
      zoxide
    ];

    variables = {
      PI_TELEMETRY = "0";
      PI_SKIP_VERSION_CHECK = "1";
      # Rex sessions have no SSH_CONNECTION; force OSC 52 so pi /copy reaches the client.
      PI_CLIPBOARD_OSC52 = "1";
      # Nixpkgs Git on Darwin defaults to its store-local gitconfig.
      GIT_CONFIG_SYSTEM = "/etc/gitconfig";
      STARSHIP_CONFIG = "/etc/starship.toml";
      EDITOR = lib.getExe pkgs.neovim;
      VISUAL = lib.getExe pkgs.neovim;
    };
  };

  # No automatic macOS updates on an unattended runner; update deliberately.
  system.defaults.SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;

  assertions = [
    {
      assertion = agentKeyData != null;
      message = "tlamini.authorizedKey must be a valid single-line ssh-ed25519 public key.";
    }
    {
      assertion = adminKeyData != null;
      message = "tlamini.adminAuthorizedKey must be a valid single-line ssh-ed25519 public key.";
    }
    {
      assertion = agentKeyData == null || adminKeyData == null || agentKeyData != adminKeyData;
      message = "tlamini: use different keys for the agent and admin accounts.";
    }
    {
      assertion = builtins.isInt agentUid && agentUid >= 501;
      message = "tlamini.agentUid must be an integer >= 501.";
    }
  ];
}
