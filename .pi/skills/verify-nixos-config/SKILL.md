---
name: verify-nixos-config
description: "Verify changes to this NixOS and nix-darwin flake with static checks, Fleet invariants, the offline Fleet suite, the SandboxVM share isolation suite, and KVM VM tests, then bundle redacted evidence. Use after editing flake.nix, lib/, machines/, or modules/services/."
---

# Verify nixos-config

Run the lowest tier that covers your change, then each tier above it that the change touches. The [feature map](features/README.md) lists what each tier proves.

Run every command from the repository root. Nothing in this skill activates, switches, or deploys a system.

## Safety and untrusted-repository preflight

Complete this preflight before you run any command from a tier.

- Every tier evaluates Nix code or runs shell scripts from this checkout. On an untrusted checkout, get explicit execution approval from the user first.
- Run an untrusted checkout only inside external OS isolation, such as a disposable VM without your credentials. Nix flags and test stubs are not a sandbox.
- If you have no approval or no isolation, run nothing and report every tier as `unproven`.
- Set `GIT_OPTIONAL_LOCKS=0`, so that Git does not rewrite `.git/index`.
- Git flakes ignore untracked files. To check a new `.nix` file, run `git add -N <path>` first, or use `path:.` as the flake reference. `path:.` also copies ignored files into `/nix/store`, so make sure that the directory holds no secrets.
- Never print, copy, or hardcode a secret. Do not read the files in `../nix-secrets`.
- Nix copies flake inputs, including `../nix-secrets` and `../pexip/pi-config`, into the world-readable `/nix/store` when it evaluates them. Do not evaluate the flake on a machine that you share with untrusted users.
- Pass `--option accept-flake-config false --option builders ""` to the `nix` commands that you type. Add `--offline` when the store already holds the inputs and tools.

## Doctor

The doctor is read-only. It does not build, fetch, or evaluate anything.

```bash
for tool in nix jq git statix deadnix shellcheck flock bun sshd strace; do
  if path=$(command -v "$tool"); then echo "present: $tool ($path)"; else echo "missing: $tool"; fi
done
if [[ -r /dev/kvm && -w /dev/kvm ]]; then echo 'present: /dev/kvm'; else echo 'missing: /dev/kvm'; fi
for dir in ../nix-secrets ../pexip/pi-config; do
  if [[ -d $dir ]]; then echo "present: $dir"; else echo "missing: $dir"; fi
done
if [[ -d ${FLEET_PI_CONFIG:-} ]]; then echo 'FLEET_PI_CONFIG: a directory'; else echo 'FLEET_PI_CONFIG: unset or not a directory'; fi
uname -sm
```

Read the result as follows:

- Tiers 1 and 4 need `nix` and both sibling directories.
- Tier 1 builds its own `statix`, `deadnix`, and `shellcheck`. To run those tools by hand, enter `nix develop`, which evaluates the flake and needs the same approval.
- Tier 4 needs `/dev/kvm`.
- Tier 2 runs its runtime checks against `FLEET_PI_CONFIG`. The tier 2 command defaults it to `../pexip/pi-config`.

## Drive

### One command for all checks

`nix run .#check` runs `nix flake check`, the tier 2 suite, the tier 3 suite, and `machines/sandboxvm/windows/test-pi-bare-repo.sh`. It stops at the first step that fails. Use it without `--fast` only on a KVM host.

```bash
GIT_OPTIONAL_LOCKS=0 FLEET_PI_CONFIG="${FLEET_PI_CONFIG:-$(realpath -e ../pexip/pi-config)}" \
  nix run .#check
```

On a host without KVM, or for a shorter run, add `--fast`:

```bash
GIT_OPTIONAL_LOCKS=0 FLEET_PI_CONFIG="${FLEET_PI_CONFIG:-$(realpath -e ../pexip/pi-config)}" \
  nix run .#check -- --fast
```

`--fast` runs `nix flake check --no-build --no-write-lock-file` and then builds `.#checks.<system>.fast`. The first command evaluates the flake outputs, including every check derivation for the current system, and boots no KVM VM. The `fast` check holds `statix`, `deadnix`, `shellcheck`, and, on `x86_64-linux`, `fleet-invariants` and `fleet-recycler-scripts`. `fleet-invariants` also runs ShellCheck on the rendered Fleet launcher scripts. A `--fast` run leaves tier 4 `unproven`. On `aarch64-darwin`, the run does not evaluate the `x86_64-linux` checks, the app skips the SandboxVM suites, and its Fleet suite run is not verified.

The `nix` commands inside the app do not pass `--option accept-flake-config false` or `--option builders ""`, so they can use your remote builders. Only the `nix flake check` step of `--fast` passes `--no-write-lock-file`. The other commands can update `flake.lock`. For an untrusted checkout or an evidence bundle, run the tiers below instead.

### Tier 1: static checks and evaluation

This tier needs no KVM. Its backend is `static-oracle`.

On `x86_64-linux`, `fleet-recycler-scripts` builds the non-KVM Python VM test helpers, such as `fixture-darwin-keygen`, and runs `py_compile` and `ruff` on all five `testScriptString` drivers of `machines/test-fleet-recycler.nix`. It boots no VM, so it does not replace tier 4.

```bash
GIT_OPTIONAL_LOCKS=0 nix flake check --no-build --no-write-lock-file \
  --option accept-flake-config false --option builders ""
GIT_OPTIONAL_LOCKS=0 nix build --no-link -L --no-write-lock-file \
  --option accept-flake-config false --option builders "" \
  .#checks.x86_64-linux.{statix,deadnix,shellcheck,fleet-invariants,fleet-recycler-scripts}
```

On `aarch64-darwin`, build `.#checks.aarch64-darwin.{statix,deadnix,shellcheck}` instead. See [static checks and invariants](features/static-and-invariants.md).

A plain `nix flake check` also builds the VM tests, so use it only on a KVM host.

### Tier 2: offline Fleet suite

The suite runs on GNU/Linux as a non-root user. Its backend is `mocked`.

```bash
GIT_OPTIONAL_LOCKS=0 CI=1 FLEET_PI_CONFIG="${FLEET_PI_CONFIG:-$(realpath -e ../pexip/pi-config)}" \
  ./machines/test-fleet-worker.sh
```

`CI=1` turns a missing prerequisite into a failure. The suite replays macOS behavior with stubs. See [the offline Fleet suite](features/fleet-offline.md).

### Tier 3: SandboxVM share isolation suite

The suite runs on Linux as a non-root user. Its backend is `mocked` for `/proc` and mount data.

```bash
GIT_OPTIONAL_LOCKS=0 ./machines/sandboxvm/test-share-isolation.sh
```

See [SandboxVM share isolation](features/sandboxvm-isolation.md).

### Tier 4: KVM VM checks

Run this tier on the `amd-ws` host (hostname `tlamws`), which has KVM. Its backend is `real`: the tests boot NixOS VMs with systemd.

```bash
GIT_OPTIONAL_LOCKS=0 nix build --no-link -L --no-write-lock-file \
  --option accept-flake-config false --option builders "" \
  .#checks.x86_64-linux.{fleet-recycler,fleet-recycler-wipe,fleet-guest-limits,fleet-recycler-dual,fleet-recycler-triple,fleet-tool-catalog,fleet-git-service}
```

`fleet-recycler-dual`, `fleet-recycler-triple`, `fleet-tool-catalog`, and `fleet-git-service` exist only when the locked `pi-config` has the matching capability. If Nix reports a missing attribute, remove that name from the command and report the check as `unproven`.

See [Fleet VM checks](features/fleet-vm-checks.md).

## Evidence bundle

Store the evidence in a private temporary directory outside the repository. Check that `TMPDIR` does not point into the checkout.

```bash
umask 077
EVIDENCE=$(mktemp -d "${TMPDIR:-/tmp}/verify-nixos-config.XXXXXX") && mkdir -- "$EVIDENCE/raw" "$EVIDENCE/proof"
printf '%s\n' "$EVIDENCE"
```

For each tier that you run:

1. Redirect the command output to a file in `$EVIDENCE/raw`, for example `>"$EVIDENCE/raw/tier2.log" 2>&1`, and record the exit status.
2. Copy the log to `$EVIDENCE/proof`. Redact keys, tokens, hostnames, IP addresses, and every value that comes from `nix-secrets`.
3. Run the pattern gate below, then read the redacted copy yourself. The gate does not detect every secret.
4. If you cannot redact a log, delete it from `proof` and mark the tier `unproven`.

```bash
for file in "$EVIDENCE"/proof/*; do
  if grep -qE 'PRIVATE KEY|ssh-(ed25519|rsa) AAAA|gh[opsu]_[A-Za-z0-9]|AKIA[0-9A-Z]{16}' "$file"; then
    rm -- "$file"
    echo 'redaction failed: artifact removed'
  fi
done
```

Write `$EVIDENCE/proof/record.txt` with these fields for each tier:

- `backend: mocked | real | static-oracle`
- the command arguments, with private paths and values removed
- the exit status
- the assertion counts: the number of `PASS:` lines, the summary line of the suite, or the number of checks built
- every skip, every missing prerequisite, and every check that a cached store output satisfied
- every check that ran against stubs, including the macOS checks that the Fleet suite lists under `Stubbed (off-macOS, not verified on real launchd)`

A tier with zero assertions is `unproven`. A `mocked` pass says nothing about real launchd, real mounts, or a real hub.

Then record a SHA-256 digest of each final artifact. On macOS, use `shasum -a 256` in place of `sha256sum`.

```bash
(cd "$EVIDENCE/proof" && sha256sum -- * >../SHA256SUMS)
```

## Cleanup

Remove only the raw logs that this run created. Keep `proof` and `SHA256SUMS`.

```bash
if [[ ${EVIDENCE##*/} == verify-nixos-config.* && -d $EVIDENCE/raw && ! -L $EVIDENCE/raw && -O $EVIDENCE/raw ]]; then
  rm -rf -- "$EVIDENCE/raw"
fi
```

The two test suites remove their own temporary workspaces. Do not run `nix-collect-garbage` or remove other directories.
