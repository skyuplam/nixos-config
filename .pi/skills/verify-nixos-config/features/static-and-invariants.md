# Static checks and Fleet invariants

## Sub-features

- `statix` lints the Nix files with `statix.toml`.
- `deadnix` fails on unused Nix bindings.
- `shellcheck` checks every `*.sh` file under `machines/`.
- `fleet-invariants` (`machines/test-fleet-invariants.nix`) asserts these properties while Nix evaluates it:
  - `lib/mkFleetSocket.nix` rejects a missing or out-of-range `backlog`, a world-accessible `socketMode`, a relative `listenStream`, and reserved keys in `extraSocketConfig`.
  - `lib/pi-config-compat.nix` prefers a declared boolean capability and rejects other types.
  - Every Fleet switch defaults to off.
  - Every `Accept=true` Fleet socket has bounded `Backlog` and `MaxConnections`, `RemoveOnStop`, and no world access.
- `devShells.default` provides `statix`, `deadnix`, `shellcheck`, `alejandra`, and `jq` on `x86_64-linux` and `aarch64-darwin`.

## How to get to it (user POV)

You edit a Nix file or a shell script and want to know whether it is safe to commit. You run `nix flake check`, or you build one check by name.

## Driving it with Nix flake checks

Build the four checks:

```bash
GIT_OPTIONAL_LOCKS=0 nix build --no-link -L --no-write-lock-file \
  --option accept-flake-config false --option builders "" \
  .#checks.x86_64-linux.{statix,deadnix,shellcheck,fleet-invariants}
```

On a system that cannot build `x86_64-linux` derivations, evaluate the invariants without a build:

```bash
GIT_OPTIONAL_LOCKS=0 nix eval --raw --no-write-lock-file \
  --option accept-flake-config false --option builders "" \
  .#checks.x86_64-linux.fleet-invariants.drvPath
```

A violation fails evaluation with `Fleet invariants violated:` and the list of failed properties.

## Gotchas

- In a Git checkout, Nix reads only files that Git tracks. An untracked file is missing from evaluation and from the lint checks. Ask the user before you stage it.
- Nix does not rerun a check whose output is already in the store. Record the result as cached, or add `--rebuild` to run it again.
- `nix flake check --no-build` evaluates every NixOS host configuration, so it needs `../nix-secrets` and `../pexip/pi-config`.
- `fleet-invariants` exists only under `checks.x86_64-linux`.
- The invariants read the Fleet modules on their own. They do not prove that a host configuration builds.
