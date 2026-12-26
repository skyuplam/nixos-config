# SandboxVM share isolation

## Sub-features

- NixOS assertions for `virtiofs` share paths and their overlap.
- The runtime guard in `machines/sandboxvm/check-share-isolation.sh`: owners, locks, leases, and mount backing.
- The Linux and Windows `virtiofsd` wrappers.

## How to get to it (user POV)

You change which host directories a SandboxVM guest can read or write. You want proof that one guest cannot reach another share or a host secret.

## Driving it with the SandboxVM Bash suite

```bash
GIT_OPTIONAL_LOCKS=0 ./machines/sandboxvm/test-share-isolation.sh
```

A pass exits with status 0. Count the `PASS:` lines, and record every entry under `Not verified (skipped):`.

## Gotchas

- The suite refuses to run as root.
- It builds guard packages and does not pass `--offline`, `builders`, or `accept-flake-config` to Nix. It can fetch public inputs, and your Nix configuration applies.
- `CI=1` makes `strace` mandatory. Without it, the suite can skip the foreign-process check.
- `TMPDIR` must be a canonical path outside the repository.
- Simulated `/proc` and `findmnt` data do not prove behavior on a real host with running guests.
