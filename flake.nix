{
  description = "Tlam's NixOS configuration";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-stable.url = "github:nixos/nixpkgs/nixos-26.11";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-utils.url = "github:numtide/flake-utils";
    darwin = {
      url = "github:LnL7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    noctalia = {
      url = "github:noctalia-dev/noctalia";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    lanzaboote = {
      url = "github:nix-community/lanzaboote/v1.1.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nil = {
      url = "github:oxalica/nil";
    };
    # FIXME: https://github.com/NixOS/nix/issues/12281
    nix-secrets = {
      url = "git+file:./../nix-secrets?shadow=1&ref=main";
    };
    playwright = {
      url = "github:pietdevries94/playwright-web-flake/1.65.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pi-agent = {
      url = "github:earendil-works/pi/stable";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    rex = {
      url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs @ {
    nixpkgs,
    nixpkgs-stable,
    ...
  }: let
    overlays = [
      (final: prev: {customPkgs = import ./pkgs {pkgs = final;};})
      (_final: prev: {stable = import nixpkgs-stable {inherit (prev.stdenv.hostPlatform) system;};})
      (_final: prev: {nil = inputs.nil.packages.${prev.stdenv.hostPlatform.system}.default;})
      (final: _prev: let
        callPlaywrightPackage = package: args: let
          drv = final.callPackage package args;
        in
          if final.stdenv.hostPlatform.isLinux && builtins.baseNameOf (toString package) == "webkit.nix"
          then
            drv.overrideAttrs (oldAttrs: {
              # Playwright 1.63's WPE MiniBrowser gained this dependency, but
              # playwright-web-flake does not include it yet.
              buildInputs = (oldAttrs.buildInputs or []) ++ [final.libmanette];
            })
          else drv;
        playwrightPackages = final.callPackage (inputs.playwright.outPath + "/playwright-driver/driver.nix") {
          callPackage = callPlaywrightPackage;
        };
      in {
        playwright-test = playwrightPackages.playwright-test;
        playwright-driver = playwrightPackages.playwright-core;
      })
      # Custom package: intune-portal - Microsoft Intune Company Portal with version control
      (final: _prev: {
        intune-portal = final.callPackage ./pkgs/intune-portal/package.nix {};
      })
      (final: _prev: {
        mdatp = final.callPackage ./pkgs/mdatp/default.nix {
          inherit (final) buildFHSEnv;
        };
      })
      (_final: prev: {pi = inputs.pi-agent.packages.${prev.stdenv.hostPlatform.system}.default;})
    ];
    mkSystem = import ./lib/mksystem.nix {
      inherit overlays nixpkgs inputs;
    };
  in {
    # Bainary cache hint in Flakes https://nixos.wiki/wiki/Binary_Cache#Binary_cache_hint_in_Flakes
    nixConfig = {
      extra-substituters = [
        "https://nix-community.cachix.org"
        "https://noctalia.cachix.org"
      ];
      extra-trusted-public-keys = [
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4="
      ];
    };

    nixosConfigurations.amd-linux = mkSystem "amd-linux" {
      system = "x86_64-linux";
      user = "terrencelam";
    };

    nixosConfigurations.amd-ws = mkSystem "amd-ws" {
      system = "x86_64-linux";
      user = "terrencelam";
    };

    nixosConfigurations.amd-wb = mkSystem "amd-wb" {
      system = "x86_64-linux";
      user = "terrencelam";
    };

    darwinConfigurations.macbook-pro-m2 = mkSystem "macbook-pro-m2" {
      system = "aarch64-darwin";
      user = "terrencelam";
      darwin = true;
    };

    # macOS guest for Tart on the MacBook (agent sandbox); see
    # machines/tart-agent.md. Deliberately not built with mkSystem: no
    # home-manager, sops or personal configuration inside the VM.
    darwinConfigurations.tart-agent = inputs.darwin.lib.darwinSystem {
      specialArgs = {inherit inputs;};
      modules = [./machines/tart-agent.nix];
    };

    # Bare-metal headless Mac Mini M1 agent runner; see machines/tlamini.md.
    # Also deliberately not built with mkSystem: no home-manager, sops,
    # Homebrew casks or yabai on the runner.
    darwinConfigurations.tlamini = inputs.darwin.lib.darwinSystem {
      specialArgs = {inherit inputs;};
      modules = [./machines/tlamini.nix];
    };
  };
}
