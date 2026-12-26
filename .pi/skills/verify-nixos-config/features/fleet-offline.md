# Offline Fleet suite

## Sub-features

- Fleet module assertions, host opt-ins, and option wiring on evaluated fixtures.
- Generated SSH, `sshd`, wrapper, reset, and activation artifacts.
- `fleet-worker-reset` behavior with stubbed macOS commands.
- Replay of the launchd transcripts in `machines/fixtures/tlamini-launchd-transcripts.json`.
- Runtime parser checks against a `pi-config` source tree.

## How to get to it (user POV)

You change how the Fleet hub or the `tlamini` worker is configured. You want proof before you rebuild `amd-ws` or `tlamini`.

## Driving it with the Fleet Bash suite

```bash
GIT_OPTIONAL_LOCKS=0 CI=1 FLEET_PI_CONFIG="${FLEET_PI_CONFIG:-$(realpath -e ../pexip/pi-config)}" \
  ./machines/test-fleet-worker.sh
```

A pass exits with status 0 and ends with a `Fleet: N check groups, 0 failures, N skips` line. Record that line and every entry under `Not verified (skipped):`.

## Gotchas

- The suite runs on GNU/Linux only and refuses to run as root.
- It works offline. The `nixpkgs` revision in `flake.lock` must already be in the store.
- The commit of `pi-config` in `flake.lock` must exist in `../pexip/pi-config` or in `FLEET_PI_CONFIG`.
- If the locked revision is too old, `FLEET_PI_CONFIG` must point at a newer checkout. The suite then uses that working tree, so record its commit and whether it has local changes.
- `shellcheck`, `flock`, `bun`, and `sshd` are optional without `CI=1`. With `CI=1`, a missing one fails the run.
- The macOS checks use stubs on Linux. They do not prove anything about real launchd.
