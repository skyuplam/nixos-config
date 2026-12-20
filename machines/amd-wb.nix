{
  inputs,
  lib,
  pkgs,
  ...
}: let
  ipv4 = import ../lib/ipv4.nix {inherit lib;};
  rawDns = inputs.nix-secrets.networking.dns;
  dns = ipv4.filterIPv4 rawDns;
  #dnsP = inputs.nix-secrets.networking.dnsP;

  # NetworkManager resets /proc/sys/net/ipv6/conf/<iface>/disable_ipv6 to 0
  # whenever a saved profile has ipv6.method=auto. Re-assert disable_ipv6 on
  # every interface activation (paired with the ip6tables DROP policy from
  # linux-shared.nix so no IPv6 packet can traverse even transiently).
  nmDisableIpv6Script = pkgs.writeText "disable-ipv6" ''
    #!${pkgs.runtimeShell}
    set -eu

    iface="''${1:-}"
    action="''${2:-}"

    case "$action" in
      pre-up|up|dhcp4-change|reapply) ;;
      *) exit 0 ;;
    esac

    for scope in all default lo; do
      dir="/proc/sys/net/ipv6/conf/$scope"
      if [ -d "$dir" ]; then
        printf '1\n' > "$dir/disable_ipv6"
        printf '0\n' > "$dir/accept_ra"
        printf '0\n' > "$dir/autoconf"
      fi
    done

    case "$iface" in
      ""|"."|".."|*[!A-Za-z0-9._-]*) exit 0 ;;
    esac

    dir="/proc/sys/net/ipv6/conf/$iface"
    if [ -d "$dir" ]; then
      printf '1\n' > "$dir/disable_ipv6"
      printf '0\n' > "$dir/accept_ra"
      printf '0\n' > "$dir/autoconf"
    fi
  '';
in {
  imports = [
    ./hardware/amd-wb.nix
    ./disko-config-wb.nix
    ./linux-shared.nix
    ./tlamini-host.nix
  ];

  assertions = [
    {
      assertion = rawDns == [] || dns != [];
      message = "amd-wb: nix-secrets.networking.dns contains no IPv4 entries after filtering out IPv6.";
    }
  ];
  boot.kernelPackages = lib.mkForce (
    pkgs.linuxPackages.extend (_final: prev: {
      yt6801 = prev.yt6801.overrideAttrs (_old: {
        # Strip before signing; stripping afterward invalidates the signature.
        dontStrip = true;

        installPhase = ''
          runHook preInstall

          mapfile -d "" moduleFiles < <(
            find . -type f -name 'yt6801.ko' -print0
          )
          if [ "''${#moduleFiles[@]}" -ne 1 ]; then
            echo "Expected exactly one built yt6801.ko" >&2
            exit 1
          fi

          moduleDir="$out/lib/modules/${prev.kernel.modDirVersion}/kernel/drivers/net/ethernet/motorcomm"
          install -Dm644 "''${moduleFiles[0]}" "$moduleDir/yt6801.ko"

          "''${STRIP:-strip}" --strip-debug "$moduleDir/yt6801.ko"
          ${lib.getExe pkgs.buildPackages.kmodigest} "$moduleDir/yt6801.ko"

          test -s "$moduleDir/yt6801.ko.cer"

          runHook postInstall
        '';
        postFixup =
          (_old.postFixup or "")
          + ''
            # Remove kernel-wide metadata after installation and fixup.
            # This does not match yt6801.ko or yt6801.ko.cer.
            find "$out/lib/modules" \
              -mindepth 2 -maxdepth 2 \
              \( -type f -o -type l \) \
              -name 'modules.*' \
              -print -delete

            test -s "$out/lib/modules/${prev.kernel.modDirVersion}/kernel/drivers/net/ethernet/motorcomm/yt6801.ko.cer"
          '';
      });
    })
  );

  # Lanzaboote currently replaces the systemd-boot module.
  # This setting is usually set to true in configuration.nix
  # generated at installation time. So we force it to false
  # for now.
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.lanzaboote = {
    enable = true;
    pkiBundle = "/var/lib/sbctl";
  };
  # Enable autoScrub for btrfs
  services.btrfs.autoScrub = {
    enable = true;
    interval = "weekly";
    fileSystems = ["/"];
  };

  services.chrony = {
    enable = true;
    extraFlags = ["-4"];
  };

  # Printer
  services.printing = {
    enable = true;
    drivers = with pkgs; [
      cups-filters
      cups-browsed
      gutenprint
      gutenprint-bin
      canon-cups-ufr2
    ];
  };
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
    settings.server.use-ipv6 = false;
  };

  # VPN
  services.netbird.enable = true;

  services.libinput.enable = true;
  # Closing the lid
  services.logind.settings.Login = {
    HandleLidSwitch = "suspend";
    HandlePowerKey = "suspend";
    HandlePowerKeyLongPress = "poweroff";
    HandleLidSwitchExternalPower = "lock";
    HandleLidSwitchDocked = "ignore";
  };
  services.power-profiles-daemon.enable = false;
  services.tlp = {
    enable = true;
    settings = {
      CPU_SCALING_GOVERNOR_ON_AC = "performance";
      CPU_SCALING_GOVERNOR_ON_BAT = "powersave";

      CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
      CPU_ENERGY_PERF_POLICY_ON_AC = "performance";

      CPU_MIN_PERF_ON_AC = 0;
      CPU_MAX_PERF_ON_AC = 100;
      CPU_MIN_PERF_ON_BAT = 0;
      CPU_MAX_PERF_ON_BAT = 20;

      CPU_BOOST_ON_BAT = 0;
      CPU_SCALING_GOVERNOR_ON_BATTERY = "powersave";

      #Optional helps save long term battery health
      START_CHARGE_THRESH_BAT0 = 40; # 40 and below it starts to charge
      STOP_CHARGE_THRESH_BAT0 = 80; # 80 and above it stops charging
      RUNTIME_PM_ON_BAT = "auto";
    };
  };

  services.upower = {
    enable = true;
  };

  networking = {
    hostName = "tlamwb";
    networkmanager = {
      enable = true;
      # Do not drop IPv4 on networks advertising RFC 8925 Option 108.
      connectionConfig."ipv4.dhcp-ipv6-only-preferred" = 0;
      dispatcherScripts = [
        {
          type = "pre-up";
          source = nmDisableIpv6Script;
        }
        {
          type = "basic";
          source = nmDisableIpv6Script;
        }
      ];
    };

    firewall = {
      allowedUDPPorts = [inputs.nix-secrets.networking.wireguard.wg1.listenPort];
      # NixOS firewall will block wg traffic because of rpfilter
      checkReversePath = "loose";
    };

    nameservers = dns;
  };

  # Enable in-memory compressed devices and swap space provided by the zram kernel module.
  # See https://www.kernel.org/doc/Documentation/blockdev/zram.txt .
  zramSwap = {
    enable = true;
    # one of "lzo", "lz4", "zstd"
    algorithm = "zstd";
    priority = 5;
    memoryPercent = 50;
  };

  # https://wiki.nixos.org/wiki/Power_Management
  # swapon -s
  # boot.resumeDevice = "/persist/swap/swapfile";

  systemd.sleep.settings.Sleep = {
    # HibernateDelaySec = "30m";
    SuspendState = "freeze";
  };

  systemd.services.NetworkManager-wait-online.enable = false;

  powerManagement.enable = true;

  hardware = {
    tuxedo-drivers = {
      enable = true;
    };
    tuxedo-rs.enable = true;
    # kanata
    uinput.enable = true;
  };

  systemd.user.services.kanata = {
    enable = true;
    unitConfig = {
      Description = "Kanata keyboard remapper";
      Documentation = "https://github.com/jtroo/kanata";
    };
    serviceConfig = {
      Type = "simple";
      ExecStart = "${lib.getExe pkgs.kanata} --cfg %h/.config/kanata/config.kbd --no-wait";
      Restart = "on-failure";
      RestartSec = 3;
    };
    wantedBy = ["default.target"];
  };

  users.users.terrencelam.extraGroups = [
    "wheel"
    "video"
    "docker"
    "networkmanager"

    # kanata
    "input"
    "uinput"
  ];

  i18n.inputMethod = {
    enable = true;
    type = "fcitx5";
    fcitx5 = {
      addons = with pkgs; [
        rime-data
        fcitx5-rime
      ];
      waylandFrontend = false;
    };
  };

  programs = {
    localsend.enable = true;
  };

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "26.05"; # Did you read the comment?
}
