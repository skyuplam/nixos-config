# Fleet VM checks

## Sub-features

- `fleet-recycler`: automatic recycling of a worker VM with real systemd units.
- `fleet-recycler-wipe`: the wipe of the guest disk.
- `fleet-guest-limits`: the resource limits of the guest.
- `fleet-git-service`: the per-job Git bundle service and its isolation.
- `fleet-tool-catalog`: the Fleet tool catalog matches the tools of the pinned Pi package.

## How to get to it (user POV)

You change the behavior of a Fleet systemd unit, or you update the `pi-config` or `pi-agent` input. You want proof on a booted system before you switch `amd-ws`.

## Driving it with NixOS VM tests

Run these checks on `amd-ws`, which has KVM:

```bash
GIT_OPTIONAL_LOCKS=0 nix build --no-link -L --no-write-lock-file \
  --option accept-flake-config false --option builders "" \
  .#checks.x86_64-linux.{fleet-recycler,fleet-recycler-wipe,fleet-guest-limits,fleet-tool-catalog,fleet-git-service}
```

## Gotchas

- `fleet-tool-catalog` and `fleet-git-service` exist only when the locked `pi-config` supports them. If Nix reports a missing attribute, remove that name, rerun, and record the skip.
- The flake checks use the locked `pi-config`. `FLEET_PI_CONFIG` applies only to `nix build --impure -f` on the test files. See the header of `machines/test-fleet-recycler.nix`.
- Nix does not rerun a check whose output is already in the store. Record the result as cached, or add `--rebuild`.
- Without KVM, build and run a test driver as the header of `machines/test-fleet-recycler.nix` describes. The run is slow.
- `fleet-tool-catalog` needs no KVM. It does not boot a VM.
- `fleet-git-service` also runs without KVM, slowly.
