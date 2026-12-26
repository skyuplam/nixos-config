# NixOS System Configurations

This repository contains a collection of NixOS system configurations.

## Setup macOS with [nix-darwin](https://github.com/LnL7/nix-darwin)

- Build the config

```sh
nix build ./\#darwinConfigurations.macbook-pro-m2.system
```

- Switch to the new setup

```sh
sudo darwin-rebuild switch --flake .#macbook-pro-m2
```

## Setup a VM with NixOS on a macOS with UTM

1. Download the minimal 64-bit ARM ISO image from the official
   [NixOS download page](https://nixos.org/download#nixos-iso).
2. Create a new VM with UTM and setting the OS to Linux as well as applying the ISO image to boot
3. Once the VM is booted, clone this repository, check out a commit that you
   reviewed, and copy the [disko config file](./machines/disko-config-utm.nix).
   Replace `<commit-sha>` with the full 40-character SHA. If the ISO has no
   `git`, run `nix-shell -p git` first.

```sh
git clone https://github.com/skyuplam/nixos-config.git /tmp/nixos-config
git -C /tmp/nixos-config checkout --detach <commit-sha>
cp /tmp/nixos-config/machines/disko-config-utm.nix /tmp/disko-config.nix
```

4. Run disko to partition, format, and mount the disks. This command erases
   `/dev/vda`. The revision is the `disko` entry in this repository's
   `flake.lock`. If your commit locks another revision, use that one.

```sh
sudo nix --experimental-features "nix-command flakes" run \
  github:nix-community/disko/2e99380b326b8007a24c3ab27551a9de8c652e1c -- --mode disko /tmp/disko-config.nix
```

5. Complete the NixOS installation

- Generate initial nixos config

```sh
sudo nixos-generate-config --no-filesystems --root /mnt
```

- Move the disko config to /mnt/etc/nixos

```sh
sudo mv /tmp/disko-config.nix /mnt/etc/nixos
```

- Update the NixOS configuration to include the disko module and the disko
  config. The revision in `url` and the `sha256` are the `rev` and `narHash` of
  the `disko` entry in `flake.lock`. Change both together. Nix rejects the
  download if the hash does not match.

```nix
imports =
 [ # Include the results of the hardware scan.
   ./hardware-configuration.nix
   "${builtins.fetchTarball {
     url = "https://github.com/nix-community/disko/archive/2e99380b326b8007a24c3ab27551a9de8c652e1c.tar.gz";
     sha256 = "sha256-XwF3dhY89Ztg4EbR8qpMmMKSh+DkQxdv7xvbB/QtM/w=";
   }}/module.nix"
   ./disko-config.nix
 ];
```

6. Finish the installation and reboot

```sh
sudo nixos-install
sudo reboot
```

## Verification and dev shell

Run these commands from the repository root. Nix evaluates the flake, so you
need the private inputs in `../nix-secrets` and `../pexip/pi-config`. Evaluation
runs code from the checkout and copies both inputs into the world-readable
`/nix/store`. Run it only on a checkout that you trust, on a machine that you do
not share with untrusted users. `nix run .#check` also runs shell scripts from
the checkout directly on your host.

Enter a shell with `statix`, `deadnix`, `shellcheck`, `alejandra`, `jq`, and
`nixos-config-check` (the program behind `nix run .#check`):

```sh
nix develop
```

Evaluate the flake without building:

```sh
nix flake check --no-build
```

Run every flake check:

```sh
nix flake check
```

`nix flake check` runs `statix`, `deadnix`, and `shellcheck`. On `x86_64-linux`,
it also runs `fleet-invariants`, the VM tests, and the tool catalog check. Older
`pi-config` revisions skip some of these checks. The VM tests need a host with
KVM.

Run the flake checks and then the shell test suites with one command:

```sh
nix run .#check
```

On a host without KVM, or for a shorter run, use `--fast`:

```sh
nix run .#check -- --fast
```

`--fast` replaces `nix flake check` with a build of the `fast` check: `statix`,
`deadnix`, `shellcheck`, and, on `x86_64-linux`, `fleet-invariants`. It does not
evaluate the host configurations.

Both commands then run the offline Fleet suite, and on Linux the two SandboxVM
suites. The command stops at the first step that fails. The suites also use tools
from your `PATH`, and the Fleet suite fails if a prerequisite is missing. The
SandboxVM suites can pass with skipped checks, so read the `SKIP:` lines. If the
locked `pi-config` is too old for the Fleet suite, set `FLEET_PI_CONFIG` to a
newer checkout. The suites target GNU/Linux. The Fleet suite run on
`aarch64-darwin` is not verified.

The
[verify-nixos-config skill](./.pi/skills/verify-nixos-config/SKILL.md) lists
every verification tier, including the offline Fleet suite.
