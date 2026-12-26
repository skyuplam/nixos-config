# Feature map

Each file maps one user journey to the commands that verify it. The safety preflight, evidence bundle, and cleanup rules in [the skill](../SKILL.md) apply to all of them.

| Feature | Tier | Backend | Needs KVM |
| --- | --- | --- | --- |
| [Static checks and Fleet invariants](static-and-invariants.md) | 1 | `static-oracle` | No |
| [Offline Fleet suite](fleet-offline.md) | 2 | `mocked` | No |
| [SandboxVM share isolation](sandboxvm-isolation.md) | 3 | `mocked` | No |
| [Fleet VM checks](fleet-vm-checks.md) | 4 | `real` | Yes, see its gotchas |

Choose tiers by the files that you changed:

- For any Nix or shell file, run tier 1.
- For `lib/`, `modules/services/`, `machines/amd-ws.nix`, or `machines/tlamini*.nix`, also run tier 2.
- For `machines/sandboxvm/`, also run tier 3.
- For a change to the behavior of a Fleet systemd unit, also run tier 4.
