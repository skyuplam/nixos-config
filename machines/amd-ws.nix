{
  pkgs,
  inputs,
  config,
  ...
}: let
  fleetKnownHosts = pkgs.writeText "fleet-known-hosts" ''
    ${inputs.nix-secrets.sandboxvmFleet.guestAddress} ${inputs.nix-secrets.sandboxvmFleet.sshHostPublicKey}
  '';

  fleetPolicyJson = pkgs.writeText "fleet-llm-policy.json" (builtins.toJSON {
    allowedModels = [
      {
        provider = "anthropic-vertex";
        modelId = "claude-sonnet-5-5";
        vertexModelId = "claude-sonnet-5-5";
        maxTokens = 8192;
      }
      {
        provider = "anthropic-vertex";
        modelId = "claude-opus-5-5";
        vertexModelId = "claude-opus-5-5";
        maxTokens = 8192;
      }
    ];
    maxConcurrentStreams = 4;
    maxRequestsPerTask = 32;
    maxInputTokensPerTask = 200000;
    maxOutputTokensPerTask = 32768;
    maxContextChars = 400000;
    maxTrackedTasks = 10000;
    idleTaskTtlMs = 3600000;
  });

  fleetWorkersJson = pkgs.writeText "fleet-workers.json" (builtins.toJSON [
    {
      workerId = "fleet-linux";
      agentRole = "worker";
      ssh = {
        hostAlias = inputs.nix-secrets.sandboxvmFleet.guestAddress;
        user = "agent";
        knownHostsFile = "${fleetKnownHosts}";
        # Delivered read-only by systemd LoadCredential= from sshKeyFiles below:
        identityFile = "/run/credentials/fleet-hub.service/fleet_linux_ssh";
        connectTimeoutSec = 10;
        # Must match sshd ForceCommand; guest sshd enforces it server-side too:
        remoteCommand = ["pi-worker-shim" "--stdio"];
      };
    }
  ]);
in {
  imports = [
    # Include the results of the hardware scan.
    ./hardware/amd-ws.nix
    ./linux-shared.nix
    ./disko-config-ws.nix
    ../modules/services/fleet-hub.nix
    ./tlamini-host.nix
    ./sandboxvm
  ];

  nixpkgs.config = {
    permittedInsecurePackages = [
      "mdatp"
    ];
  };

  environment = {
    systemPackages = with pkgs; [
      # QEMU + swtpm + Secure Boot OVMF for building the Windows golden
      # image; see machines/sandboxvm/windows/README.md.
      (import ./sandboxvm/windows/install-vm.nix {inherit pkgs;})

      # Core dependencies
      libsecret
      seahorse

      # Web authentication dependencies
      webkitgtk_6_0
      glib-networking
      gsettings-desktop-schemas

      # Credential storage
      libgnome-keyring
      xwayland-satellite
      # TLS/SSL support
      gnutls
      openssl

      # virtiofs (microvm.nix shares for sandboxvm)
      # NOTE: guestfs-tools removed — libguestfs is marked broken in
      # nixos-unstable (stuck on fuse2) and is not needed for virtiofs.
      # If you need virt-customize/guestfish, use pkgs.stable.guestfs-tools.
      virtiofsd
    ];
    # Environment variables for WebKit
    sessionVariables = {
      # GIO_EXTRA_MODULES = "${pkgs.glib-networking}/lib/gio/modules";
      GST_PLUGIN_SYSTEM_PATH_1_0 = "${pkgs.glib-networking}/lib/gio/modules";
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      WEBKIT_DISABLE_COMPOSITING_MODE = "1";
    };
  };

  # Microsoft Defender for Endpoint on NixOS
  services.mdatp = {
    enable = true;
    onboardingFile = "/etc/opt/microsoft/mdatp/_mdatp_onboard.json";
    managedSettings = {
      antivirusEngine = {
        enforcementLevel = "real_time";
      };
      cloudService = {
        enabled = true;
        automaticSampleSubmissionConsent = "none";
        automaticDefinitionUpdateEnabled = true;
      };
      networkProtection = {
        enforcementLevel = "block";
      };
    };
  };

  virtualisation.libvirtd = {
    enable = true;
    qemu.swtpm.enable = true;
  };

  users.users.terrencelam.extraGroups = [
    # To enable local user access to libvirt, for example by using virt-manager or gnome-boxes, add yourself to the libvirtd group
    "libvirtd"
    # /dev/kvm for sandboxvm-win-install (QEMU without sudo)
    "kvm"
    "fleet-hub" # Access fleet-hub
  ];

  sops.secrets.fleet-nixos-worker-key = {
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = ["fleet-hub.service"];
  };

  services.fleetHub = {
    enable = true;

    # String path (NOT Nix path literal!) delivered via LoadCredential=vertex-sa:
    vertexCredentialsFile = "/etc/fleet-secrets/vertex-sa.json";
    vertexProject = inputs.nix-secrets.fleetVertexProject; # e.g. "my-gcp-project-123"
    vertexRegion = "global";

    allowedModelsJson = fleetPolicyJson;
    workersJson = fleetWorkersJson;

    # Exact numeric UID of `terrencelam` (check with `id -u terrencelam`):
    allowedClientUids = [1000];

    # Exact UID of `terrencelam` (same as above): the only principal
    # authorized for `worker_recycled` and `artifact_release` over control.sock.
    operatorUids = [1000];

    # Size-bounded (kernel tmpfs) Git bundle staging / verified snapshots.
    enableArtifacts = true;
    artifactQuotaSize = "512M";
    # inputBundleRoot stays null (deny-by-default). To allow `inputBundleHandle`
    # DAG inputs set an absolute host directory (mounted read-only), e.g.:
    # inputBundleRoot = "/srv/fleet/input-bundles";

    # Key names must match [A-Za-z0-9_-]{1,64}; string paths (NOT Nix path literals):
    sshKeyFiles = {
      fleet_linux_ssh = config.sops.secrets.fleet-nixos-worker-key.path;
    };
  };

  # Keep the systemd user manager (and the Rex user server) running across logouts/SSH disconnects
  users.users.terrencelam.linger = true;

  # Make sure systemd machine-id is available
  systemd.services.systemd-machine-id-setup = {
    enable = true;
  };

  programs.seahorse.enable = true;
  # Microsoft Intune Company Portal (custom package with version control)
  services.intune.enable = true;

  # Enable necessary authentication services
  services.gnome.gnome-keyring.enable = true;
  # Enable D-Bus (required for broker authentication)
  services.dbus.enable = true;
  # Enable secret service for credential storage
  security.pam.services.login.enableGnomeKeyring = true;
  # Ensure system-wide GIO modules
  services.gvfs.enable = true;
  # SSL/TLS certificates
  security.pki.certificateFiles = [
    "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
  ];
  # add licence for microsoft defender
  environment.etc = {
    "opt/microsoft/mdatp/_mdatp_onboard.json" = {
      source = inputs.nix-secrets.mdatpLicence.source;
      mode = "0600";
      user = "root";
      group = "root";
    };
  };

  services.upower = {
    enable = true;
  };

  boot = {
    # This is not a complete NixOS configuration and you need to reference
    # your normal configuration here.
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;
  };

  fonts = {
    # use fonts specified by user rather than default ones
    enableDefaultPackages = false;
    fontDir.enable = true;

    packages = with pkgs; [
      # icon fonts
      dejavu_fonts
      font-awesome
      material-design-icons
      nerd-fonts.jetbrains-mono
      nerd-fonts.symbols-only
      noto-fonts-color-emoji
      source-han-sans
      source-han-serif
      source-sans
      source-serif
    ];
    # user defined fonts
    # the reason there's Noto Color Emoji everywhere is to override DejaVu's
    # B&W emojis that would sometimes show instead of some Color emojis
    fontconfig.defaultFonts = {
      serif = ["Source Han Serif TC" "Noto Color Emoji"];
      sansSerif = ["Source Han Sans TC" "Noto Color Emoji"];
      monospace = ["JetBrainsMono Nerd Font" "Noto Color Emoji"];
      emoji = ["Noto Color Emoji"];
    };
  };

  networking.hostName = "tlamws";
  networking.firewall = {
    allowedUDPPorts = [inputs.nix-secrets.networking.wireguard.wg0.listenPort];
    # NixOS firewall will block wg traffic because of rpfilter
    checkReversePath = "loose";
    trustedInterfaces = ["virbr0"];
  };

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "25.05"; # Did you read the comment?
}
