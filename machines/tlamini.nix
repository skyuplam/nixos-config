# nix-darwin configuration for "tlamini", the bare-metal, headless Mac Mini M1
# that runs the pi coding agent directly (no Tart VM). It mirrors the guest
# side of machines/sandboxvm/nixos-guest.nix and machines/tart-agent.nix as
# closely as macOS allows.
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
in {
  nixpkgs = {
    hostPlatform = "aarch64-darwin";
    overlays = [
      (_final: prev: {pi = inputs.pi-agent.packages.${prev.stdenv.hostPlatform.system}.default;})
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
      [core]
        excludesFile = ${sharedGitConfig}/ignore
      [filter "lfs"]
        process = git-lfs filter-process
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
      '';
    };
  };

  environment = {
    shells = [pkgs.fish];
    pathsToLink = ["/share/fish"];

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
      ripgrep
      smartmontools
      yarn
      zoxide
    ];

    variables = {
      PI_TELEMETRY = "0";
      PI_SKIP_VERSION_CHECK = "1";
      # Nixpkgs Git on Darwin defaults to its store-local gitconfig.
      GIT_CONFIG_SYSTEM = "/etc/gitconfig";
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
