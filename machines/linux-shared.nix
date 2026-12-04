{
  pkgs,
  lib,
  inputs,
  config,
  ...
}: {
  nix = {
    # use unstable nix so we can access flakes
    package = pkgs.nixVersions.latest;
    extraOptions = ''
      experimental-features = nix-command flakes
      keep-outputs = true
      keep-derivations = true
    '';
    registry.nixpkgs.flake = inputs.nixpkgs;
    # Optimise the Nix store automatically
    # https://nixos.wiki/wiki/Storage_optimization#Optimising_the_store
    optimise = {automatic = true;};
    # Do garbage collection weekly to keep disk usage low
    gc = {
      automatic = lib.mkDefault true;
      dates = lib.mkDefault "weekly";
      options = lib.mkDefault "--delete-older-than 7d";
    };
  };

  nixpkgs.config = {
    allowUnfree = true;
  };

  boot = {
    # Be careful updating this.
    kernelPackages = pkgs.linuxPackages_latest;
    # Disable IPv6 address assignment on all interfaces from early boot
    # (including initrd) while keeping the kernel module loaded so tools
    # expecting AF_INET6/procfs (Docker, WireGuard, nftables) do not fail.
    kernelParams = ["ipv6.disable_ipv6=1"];
    kernel.sysctl = {
      "net.ipv6.conf.all.disable_ipv6" = true;
      "net.ipv6.conf.default.disable_ipv6" = true;
      "net.ipv6.conf.lo.disable_ipv6" = true;
      "net.ipv6.conf.all.accept_ra" = 0;
      "net.ipv6.conf.default.accept_ra" = 0;
      "net.ipv6.conf.all.autoconf" = 0;
      "net.ipv6.conf.default.autoconf" = 0;
    };
  };

  networking = {
    enableIPv6 = false;

    # Defense in depth: NixOS skips ip6tables when enableIPv6 = false and
    # nftables nixos-fw unconditionally permits ICMPv6/DHCPv6. Drop all IPv6
    # traffic explicitly for whichever firewall backend the host uses.
    firewall.extraCommands = lib.mkIf (config.networking.firewall.enable && config.networking.firewall.backend == "iptables") ''
      ip6tables -w -P INPUT DROP
      ip6tables -w -P FORWARD DROP
      ip6tables -w -P OUTPUT DROP
      ip6tables -w -F INPUT
      ip6tables -w -F FORWARD
      ip6tables -w -F OUTPUT
    '';

    nftables.tables."disable-ipv6" = lib.mkIf (config.networking.firewall.enable && config.networking.firewall.backend == "nftables") {
      family = "ip6";
      content = ''
        chain input {
          type filter hook input priority -20; policy drop;
        }
        chain forward {
          type filter hook forward priority -20; policy drop;
        }
        chain output {
          type filter hook output priority -20; policy drop;
        }
      '';
    };
  };

  # Set your timezone.
  time.timeZone = "Europe/Oslo";
  hardware = {
    graphics = {
      enable = true;
      extraPackages = with pkgs; [libva libva-vdpau-driver libvdpau-va-gl mesa];
    };
  };

  programs.nvim-treesitter-parsers = {
    enable = true;
    parsers = [
      "git_config"
      "git_rebase"
      "gitattributes"
      "gitcommit"
      "gitignore"
      "just"
      "kdl"
      "markdown"
      "markdown_inline"
      "python"
      "rust"
      "toml"
      "wgsl"
    ];
  };

  # Enables the systemd NTP client daemon.
  services.timesyncd.enable = true;

  virtualisation.docker = {
    enable = true;
    storageDriver = "btrfs";
    daemon.settings.ipv6 = false;
  };

  # To set up Sway using Home Manager, first you must enable Polkit in your nix configuration
  security = let
    extraConfig = ''

      # Keep terminfo database for root and %wheel.
      Defaults:root,%wheel env_keep+=TERMINFO_DIRS
      Defaults:root,%wheel env_keep+=TERMINFO
    '';
  in {
    sudo = {inherit extraConfig;};
    sudo-rs = {inherit extraConfig;};
    rtkit.enable = true;
    polkit = {
      enable = true;
      extraConfig = ''
        polkit.addRule(function(action, subject) {
          if (
            subject.isInGroup("users")
              && (
                action.id == "org.freedesktop.login1.reboot" ||
                action.id == "org.freedesktop.login1.reboot-multiple-sessions" ||
                action.id == "org.freedesktop.login1.power-off" ||
                action.id == "org.freedesktop.login1.power-off-multiple-sessions"
              )
            )
          {
            return polkit.Result.YES;
          }
        })
      '';
    };
    pam = {
      # Inferior performance
      # https://nixos.wiki/wiki/Sway#Inferior_performance_compared_to_other_distributions
      loginLimits = [
        {
          domain = "@users";
          item = "rtprio";
          type = "-";
          value = 1;
        }
        # Set soft' and a 'hard' limit for number of files a process may have opened at a time
        # To avoid "Too many open file" error
        {
          domain = "*";
          type = "soft";
          item = "nofile";
          value = "65536";
        }
        {
          domain = "*";
          type = "hard";
          item = "nofile";
          value = "1048576";
        }
      ];
      services = {
        swaylock = {};
        greetd.enableGnomeKeyring = true;
      };
    };
  };
  xdg = {
    portal = {
      enable = true;
      # gtk portal needed to make gtk apps happy
      extraPortals = [pkgs.xdg-desktop-portal-gnome pkgs.xdg-desktop-portal-gtk];
      config = {
        common = {
          default = ["gtk"];
          # except for the secret portal, which is handled by gnome-keyring
          "org.freedesktop.impl.portal.Secret" = [
            "gnome-keyring"
          ];
        };
        sway = {
          default = ["wlr" "gtk"];
        };
      };
    };
  };
  # Select internationalisation properties.
  i18n = {
    defaultLocale = "en_US.UTF-8";
    inputMethod = {
      type = "fcitx5";
      fcitx5.addons = with pkgs; [
        fcitx5-mozc
        fcitx5-gtk
      ];
    };
  };

  boot.tmp = {
    useTmpfs = true;
    tmpfsSize = "50%";
  };

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages = with pkgs; [
    sbctl
    neovim
    git
    ghostty.terminfo # Ghostty Terminfo
  ];

  # Reference https://github.com/NixOS/nixpkgs/blob/nixos-unstable/nixos/modules/config/terminfo.nix
  environment.pathsToLink = ["/share/fish" "/share/terminfo"];
  environment.etc.terminfo = {
    source = "${config.system.path}/share/terminfo";
  };
  environment.profileRelativeSessionVariables = {
    TERMINFO_DIRS = ["/share/terminfo"];
  };
  environment.extraInit = ''

    # reset TERM with new TERMINFO available (if any)
    export TERM=$TERM
  '';

  services = {
    openssh = {
      enable = true;
      settings = {
        AddressFamily = "inet";
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        StreamLocalBindUnlink = true;
        PermitRootLogin = "no";
      };
    };

    dbus = {
      enable = true;
      packages = [pkgs.gcr_4];
    };
    gnome.gnome-keyring.enable = true;

    pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
    };

    greetd = {
      enable = true;
      settings = {
        default_session = {
          command = "${pkgs.tuigreet}/bin/tuigreet --time --cmd niri-session";
          user = "terrencelam";
        };
      };
    };
  };

  # Fix Systemd message & tuigreet issue https://github.com/apognu/tuigreet/issues/68
  systemd.services.greetd.serviceConfig = {
    Type = "idle";
    StandardInput = "tty";
    StandardOutput = "tty";
    StandardError = "journal"; # Without this errors will spam on screen
    # Without these bootlogs will spam on screen
    TTYReset = true;
    TTYVHangup = true;
    TTYVTDisallocate = true;
  };
}
