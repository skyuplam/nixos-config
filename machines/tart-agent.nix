# nix-darwin configuration for the macOS agent VM ("golden image") that runs
# under Tart on the MacBook. It mirrors the guest side of
# machines/sandboxvm/nixos-guest.nix as closely as macOS allows.
#
# Setup and deployment: machines/tart-agent.md. In short, on the MacBook:
#   tart-agent-deploy <vm> "$(nix build --no-link --print-out-paths \
#     .#darwinConfigurations.tart-agent.system)"
{
  inputs,
  lib,
  pkgs,
  ...
}: let
  settings = inputs.nix-secrets.tartAgent;

  nodejs = pkgs.nodejs_22;
  yarn = pkgs.yarn.override {inherit nodejs;};

  # Reuse the NixOS guest's repo-tracked Git settings, not the live host home.
  sharedGitConfig = builtins.path {
    name = "git-config";
    path = ../users/terrencelam/config/git;
  };

  # Tart mounts every --dir share under this directory in macOS guests.
  shareRoot = "/Volumes/My Shared Files";
in {
  nixpkgs = {
    hostPlatform = "aarch64-darwin";
    overlays = [
      (_final: prev: {pi = inputs.pi-agent.packages.${prev.stdenv.hostPlatform.system}.default;})
    ];
  };

  # Determinate Nix manages the daemon and nix.conf in the guest.
  nix.enable = false;

  system = {
    stateVersion = 6;
    # Admin account created in Setup Assistant; owns nix-darwin activation.
    primaryUser = settings.adminUser;
  };

  networking = {
    hostName = "tart-agent";
    computerName = "tart-agent";
    localHostName = "tart-agent";
  };

  users = {
    knownUsers = ["agent"];

    users = {
      # Standard (non-admin), hidden account used by the coding agent.
      agent = {
        uid = settings.agentUid;
        gid = 20; # staff
        home = "/Users/agent";
        createHome = true;
        isHidden = true;
        shell = pkgs.fish;
        description = "Sandbox coding agent";
        openssh.authorizedKeys.keys = [settings.authorizedKey];
      };

      # Maintenance only (nix copy + activation). Use a key that never
      # enters the VM; the agent cannot read it or become admin.
      ${settings.adminUser}.openssh.authorizedKeys.keys = [settings.adminAuthorizedKey];
    };
  };

  services.openssh = {
    enable = true;
    # Only the ed25519 key; it is pinned on the host (HostKeyAlias tart-agent)
    # and shared by every clone of the golden image.
    hostKeys = [
      {
        type = "ed25519";
        path = "/etc/ssh/ssh_host_ed25519_key";
      }
    ];
  };

  environment.etc = {
    gitconfig.text = ''
      [include]
        # Preserve Nixpkgs Git's macOS Keychain helper.
        path = ${pkgs.git}/etc/gitconfig
        path = ${sharedGitConfig}/config
      # The signing key stays on the host. Override the shared defaults.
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
    "ssh/sshd_config.d/050-sandbox.conf".text = ''
      AddressFamily inet
      AuthenticationMethods publickey
      PubkeyAuthentication yes
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
      AllowUsers agent ${settings.adminUser}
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

    # sysadminctl creates the account without a password. Set a random one
    # that is never stored, so only SSH public-key login remains. (It is
    # briefly visible in the VM's process list to root/admin only.)
    /usr/bin/dscl . -passwd /Users/agent "$(/usr/bin/openssl rand -base64 33)"

    # pmset works over SSH; nix-darwin's power.sleep uses systemsetup, which
    # needs Full Disk Access there.
    /usr/bin/pmset -a sleep 0 displaysleep 0 disksleep 0

    # Disable IPv6 on all active macOS network services.
    /usr/sbin/networksetup -listallnetworkservices | while IFS= read -r svc; do
      case "$svc" in
        ""|"An asterisk "*|\**) continue ;;
      esac
      if ! /usr/sbin/networksetup -setv6off "$svc" 2>/dev/null; then
        echo "warning: could not disable IPv6 on network service: $svc" >&2
      fi
    done

    # PI_CODING_AGENT_DIR points pi straight at ${shareRoot}/pi/agent.
    # Keep ~/.pi as a symlink to the persistent share
    # (`tart run --dir=pi:...`) for tools, scripts, and docs that reference
    # ~/.pi/agent. Without that share both paths are absent and pi state stays
    # out of the VM. Never follow or replace a real directory the agent may
    # have created at ~/.pi.
    pi_link=/Users/agent/.pi
    if [ -L "$pi_link" ] || [ ! -e "$pi_link" ]; then
      /bin/ln -sfn "${shareRoot}/pi" "$pi_link"
      /usr/sbin/chown -h agent:staff "$pi_link"
    else
      echo "warning: $pi_link exists and is not a symlink; not linking it to the pi share" >&2
    fi

    # gcloud uses ~/.config/gcloud by default. Point it at the gcloud share
    # (`tart run --dir=gcloud:"$HOME/.config/gcloud":ro`); without that share
    # the link dangles. Ensure ~/.config is owned by agent:staff (not root)
    # and never follow or replace a real directory or symlink at ~/.config or
    # a real directory at ~/.config/gcloud.
    agent_config=/Users/agent/.config
    if [ -L "$agent_config" ]; then
      echo "warning: $agent_config is a symlink; not creating gcloud share link inside it" >&2
    elif [ ! -e "$agent_config" ]; then
      /usr/bin/install -d -m 0700 -o agent -g staff "$agent_config"
    elif [ ! -d "$agent_config" ]; then
      echo "warning: $agent_config exists and is not a directory; not creating gcloud share link" >&2
    fi

    if [ ! -L "$agent_config" ] && [ -d "$agent_config" ]; then
      gcloud_link="$agent_config/gcloud"
      if [ -L "$gcloud_link" ] || [ ! -e "$gcloud_link" ]; then
        /bin/ln -sfn "${shareRoot}/gcloud" "$gcloud_link"
        /usr/sbin/chown -h agent:staff "$gcloud_link"
      else
        echo "warning: $gcloud_link exists and is not a symlink; not linking it to the gcloud share" >&2
      fi
    fi
  '';

  programs.fish = {
    enable = true;
    interactiveShellInit = ''
      ${lib.getExe pkgs.zoxide} init fish | source
    '';
  };
  environment.shells = [pkgs.fish];

  programs.tmux = {
    enable = true;
    enableMouse = true;
    extraConfig = ''
      set -g default-terminal "tmux-256color"
      set -g extended-keys on
      set -g extended-keys-format csi-u
      setw -g aggressive-resize on
      set -s set-clipboard on

      bind s split-window -h -c "#{pane_current_path}"
      bind v split-window -v -c "#{pane_current_path}"
      bind c new-window -c "#{pane_current_path}"
    '';
  };

  environment = {
    systemPackages = with pkgs; [
      biome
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
      jq
      neovim
      nodejs
      pi
      ripgrep
      yarn
      zoxide
      google-cloud-sdk
    ];

    variables = {
      PI_TELEMETRY = "0";
      PI_SKIP_VERSION_CHECK = "1";
      # Real, symlink-free share path: extensions such as hint-memory refuse
      # an agent dir reached through the ~/.pi symlink.
      PI_CODING_AGENT_DIR = "${shareRoot}/pi/agent";
      # Nixpkgs Git on Darwin defaults to its store-local gitconfig.
      GIT_CONFIG_SYSTEM = "/etc/gitconfig";
      EDITOR = lib.getExe pkgs.neovim;
      VISUAL = lib.getExe pkgs.neovim;
    };
  };

  # Keep the VM predictable: no idle sleep (would drop SSH sessions) and no
  # automatic macOS updates (the golden image is updated deliberately).
  system.defaults.SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;

  assertions = [
    {
      assertion = lib.hasPrefix "ssh-ed25519 " settings.authorizedKey;
      message = "tartAgent.authorizedKey must be an ssh-ed25519 public key.";
    }
    {
      assertion = settings.authorizedKey != settings.adminAuthorizedKey;
      message = "tartAgent: use different keys for the agent and admin accounts.";
    }
  ];
}
