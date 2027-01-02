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
      url = "git+file:./../../nix-secrets?shadow=1&ref=main";
    };
    pi-config = {
      url = "git+file:./../pexip/pi-config?shadow=1&ref=main";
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
      (final: _prev: {customPkgs = import ./pkgs {pkgs = final;};})
      (_final: prev: {stable = import nixpkgs-stable {inherit (prev.stdenv.hostPlatform) system;};})
      (_final: prev: {nil = inputs.nil.packages.${prev.stdenv.hostPlatform.system}.default;})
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

    # Static lint checks and their tools, for both development systems.
    staticChecks = pkgs: {
      statix = pkgs.runCommand "statix" {} ''
        ${pkgs.statix}/bin/statix check -c ${./statix.toml} ${./.}
        touch "$out"
      '';
      deadnix = pkgs.runCommand "deadnix" {} ''
        ${pkgs.deadnix}/bin/deadnix --fail ${./.}
        touch "$out"
      '';
      # From the root, so that `source` paths in the scripts resolve.
      # Production scripts keep the default severity, so that unquoted
      # expansions (SC2086) in isolation guards fail. Tests only fail on warnings.
      shellcheck = pkgs.runCommand "shellcheck" {} ''
        cd ${./.}
        find machines -type f -name '*.sh' ! -name 'test-*.sh' -print0 | xargs -0 -r ${pkgs.shellcheck}/bin/shellcheck -x
        find machines -type f -name 'test-*.sh' -print0 | xargs -0 -r ${pkgs.shellcheck}/bin/shellcheck -x -S warning
        touch "$out"
      '';
    };
    # Add a `fast` check that builds all of the given offline, non-KVM checks.
    withFast = pkgs: checks: checks // {fast = pkgs.linkFarm "fast" checks;};
    # `nix run .#check`: the flake checks, then the shell suites that run on the
    # host instead of in the Nix build sandbox.
    checkApp = pkgs:
      pkgs.writeShellApplication {
        name = "nixos-config-check";
        runtimeInputs = [pkgs.nix pkgs.jq pkgs.shellcheck pkgs.bun pkgs.coreutils];
        text = ''
          fast=false
          for arg in "$@"; do
            case $arg in
              --fast) fast=true ;;
              *)
                echo 'usage: nixos-config-check [--fast]' >&2
                exit 2
                ;;
            esac
          done

          if [[ ! -f ./flake.nix || ! -f ./machines/test-fleet-worker.sh ]]; then
            echo 'nixos-config-check: run from the root of a nixos-config checkout' >&2
            exit 1
          fi
          export GIT_OPTIONAL_LOCKS=0

          os=$(uname -s)
          arch=$(uname -m)
          case $os-$arch in
            Linux-x86_64) system=x86_64-linux ;;
            Darwin-arm64) system=aarch64-darwin ;;
            *)
              echo "nixos-config-check: unsupported host: $os $arch" >&2
              exit 1
              ;;
          esac

          step() {
            echo "nixos-config-check: running: $*"
            "$@" || {
              status=$?
              echo "nixos-config-check: FAILED (exit $status): $*" >&2
              exit "$status"
            }
          }

          if $fast; then
            # Evaluate the checks that `fast` does not build, such as the VM tests.
            step nix flake check --no-build --no-write-lock-file
            step nix build --no-link --keep-going ".#checks.$system.fast"
          else
            step nix flake check --keep-going
          fi
          step env CI=1 ./machines/test-fleet-worker.sh
          if [[ $os == Linux ]]; then
            step ./machines/sandboxvm/test-share-isolation.sh
            step ./machines/sandboxvm/windows/test-pi-bare-repo.sh
          fi
          echo 'nixos-config-check: all steps passed'
        '';
      };
    devShell = pkgs:
      pkgs.mkShell {
        packages = [pkgs.statix pkgs.deadnix pkgs.shellcheck pkgs.alejandra pkgs.jq pkgs.bun (checkApp pkgs)];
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

    devShells.x86_64-linux.default = devShell nixpkgs.legacyPackages.x86_64-linux;
    devShells.aarch64-darwin.default = devShell nixpkgs.legacyPackages.aarch64-darwin;

    apps.x86_64-linux.check = {
      type = "app";
      program = "${checkApp nixpkgs.legacyPackages.x86_64-linux}/bin/nixos-config-check";
      meta.description = "Run nixos-config flake checks and host test suites";
    };
    apps.aarch64-darwin.check = {
      type = "app";
      program = "${checkApp nixpkgs.legacyPackages.aarch64-darwin}/bin/nixos-config-check";
      meta.description = "Run nixos-config flake checks and host test suites";
    };

    checks.aarch64-darwin = let
      pkgs = nixpkgs.legacyPackages.aarch64-darwin;
    in
      withFast pkgs (staticChecks pkgs);

    # Static checks and Fleet invariants need no KVM. The real-systemd tests of
    # automatic recycling, the guest disk wipe and the guest's limits do; run
    # them on tlamws (machines/test-fleet-recycler.nix).
    checks.x86_64-linux = let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      tests = import ./machines/test-fleet-recycler.nix {
        nixpkgsSource = nixpkgs.outPath;
        piConfig = inputs.pi-config;
      };
      piCompat = import ./lib/pi-config-compat.nix {
        inherit (nixpkgs) lib;
        piConfig = inputs.pi-config;
      };
    in
      withFast pkgs (staticChecks pkgs
        // {
          fleet-invariants = import ./machines/test-fleet-invariants.nix {
            inherit pkgs;
            inherit (nixpkgs) lib;
          };
          # Lint the VM test drivers' Python and build their helpers, so that
          # errors surface without booting a VM.
          fleet-recycler-scripts = let
            scripts = nixpkgs.lib.mapAttrsToList (name: test: pkgs.writeText "fleet-recycler-${name}.py" test.config.testScriptString) {
              inherit (tests) recycler wipe limits dual triple;
            };
          in
            pkgs.runCommand "fleet-recycler-scripts" {} ''
              test -x ${tests.darwinKeygen}
              PYTHONPYCACHEPREFIX="$TMPDIR/pycache" ${pkgs.python3}/bin/python3 -m py_compile ${toString scripts}
              # F821: the NixOS test driver injects globals such as the machines.
              ${pkgs.ruff}/bin/ruff check --no-cache --select E9,F --ignore F821 ${toString scripts}
              touch "$out"
            '';
        })
      // {
        fleet-recycler = tests.recycler;
        fleet-recycler-wipe = tests.wipe;
        fleet-guest-limits = tests.limits;
      }
      # Needs no KVM. Older pi-config revisions have no tool catalog.
      // nixpkgs.lib.optionalAttrs piCompat.toolCatalog {
        fleet-tool-catalog = import ./machines/test-fleet-tool-catalog.nix {
          inherit pkgs;
          piConfig = inputs.pi-config;
          piAgent = inputs.pi-agent;
        };
      }
      # A real-systemd test as above; also runs without KVM, slowly. Older
      # pi-config revisions have no Git service.
      // nixpkgs.lib.optionalAttrs piCompat.gitService {
        fleet-git-service = import ./machines/test-fleet-git-service.nix {
          nixpkgsSource = nixpkgs.outPath;
          piConfig = inputs.pi-config;
        };
      }
      # Real-systemd tests of several recyclers. Older pi-config revisions
      # have no Windows or Darwin worker.
      // nixpkgs.lib.optionalAttrs piCompat.windowsWorker {
        fleet-recycler-dual = tests.dual;
      }
      // nixpkgs.lib.optionalAttrs piCompat.darwinWorker {
        fleet-recycler-triple = tests.triple;
      }
      # Older pi-config revisions have no FV verifier. `fleet-fv-controls` runs
      # the guest's honest and cheating proof controls and needs no KVM.
      // nixpkgs.lib.optionalAttrs piCompat.fvVerifier {
        fleet-fv-verifier = import ./machines/test-fleet-fv-verifier.nix {
          inherit pkgs;
          nixpkgsSource = nixpkgs.outPath;
          piConfig = inputs.pi-config;
        };
        fleet-fv-controls =
          (import ./machines/sandboxvm/fleet-lean-verifier-guest.nix {
            inherit pkgs;
            piConfig = inputs.pi-config;
          }).controlsCheck;
      };
  };
}
