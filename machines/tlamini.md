# tlamini: headless Mac Mini M1 agent runner

A dedicated, bare-metal Mac Mini M1 (16 GB RAM, 512 GB SSD) that runs the pi
coding agent directly, with no Tart VM. It is managed with nix-darwin and
deployed remotely from the MacBook (`macbook-pro-m2`).

| Piece | Where |
|---|---|
| Mac Mini config, nix-darwin | `machines/tlamini.nix`, `darwinConfigurations.tlamini` |
| Client config (MacBook, `tlamws`, `tlamwb`) | `machines/tlamini-host.nix`, imported by `macbook-pro-m2`, `amd-ws` and `amd-wb`: pinned host key, `tlamini-ssh`, `tlamini-deploy`, `tlamini-reset-agent`, `tlamini-agent` and `tlamini-rex` SSH aliases |
| Settings | `nix-secrets` → `tlamini` |

## Architecture

- **`terrencelam`** is the admin account from Setup Assistant. It is used only
  for deployment and maintenance (`nix copy`, `sudo`), with its own SSH key.
- **`agent`** is a hidden, non-admin account that runs `pi`. Key-only SSH, no
  password, no sudo, no forwarding. Its `~/.pi` and `~/.config` live natively
  on the SSD.
- Built with `inputs.darwin.lib.darwinSystem`, not `mkSystem`: no personal
  Home Manager, sops-nix, Homebrew casks or yabai on the runner.
- Determinate Nix owns the daemon (`nix.enable = false`). Tools mirror
  `machines/sandboxvm/nixos-guest.nix` (pi, node 22, git, rg, fd, gh, gcloud,
  fish, neovim, …) plus `rex` and `smartmontools`. Power policy: never
  sleep, auto restart after power loss, wake on network.

## 1. One-time bootstrap on tlamini

1. Setup Assistant: create the admin account `terrencelam`. Skip Apple Account
   sign-in; turn off Location, Analytics and Siri.
2. System Settings → General → Sharing → **Remote Login: on**, *Allow full
   disk access for remote users*: off. *Allow access for* can stay on
   **Administrators** / specific users: activation automatically adds `agent`
   to the `com.apple.access_ssh` group (when that group exists) so PAM allows
   its SSH login. sshd's `AllowUsers` and key-only auth still restrict who can
   log in.
3. Install Determinate Nix from its signed macOS `.pkg`
   (docs.determinate.systems). Do not pipe a script into a shell. Then:

   ```sh
   echo 'extra-trusted-users = terrencelam' | sudo tee -a /etc/nix/nix.custom.conf
   ```

   Use `extra-trusted-users`, not `trusted-users`. After a reboot,
   `nix store info --store daemon` must show `Trusted: 1`.
4. Read the host key on the Mac Mini's own console (no trust-on-first-use):

   ```sh
   cat /etc/ssh/ssh_host_ed25519_key.pub
   ```

   Put that line into `tlamini.sshHostPublicKey` (below).
5. If `tlamini` does not resolve from the MacBook, use its LAN hostname or
   IPv4 address as `tlamini.host`.

## 2. Keys and nix-secrets

On the MacBook, create two separate keys (the helpers look for these names):

```sh
ssh-keygen -t ed25519 -f ~/.ssh/tlamini_agent_ed25519 -C tlamini-agent
ssh-keygen -t ed25519 -f ~/.ssh/tlamini_terrencelam_ed25519 -C tlamini-admin
```

Add to `nix-secrets` (placeholders only):

```nix
tlamini = {
  authorizedKey = "ssh-ed25519 AAAA... tlamini-agent";      # ~/.ssh/tlamini_agent_ed25519.pub
  adminAuthorizedKey = "ssh-ed25519 AAAA... tlamini-admin"; # ~/.ssh/tlamini_terrencelam_ed25519.pub
  # agentUid = 502;                                         # optional, integer >= 501
  # host = "tlamini";                                       # optional hostname or IPv4
  # sshHostPublicKey = "ssh-ed25519 AAAA...";               # from step 1.4
};
```

`authorizedKey` and `adminAuthorizedKey` must be different `ssh-ed25519` keys.
`macbook-pro-m2`, `tlamws` (`amd-ws`) and `tlamwb` (`amd-wb`) build without
the `tlamini` attribute; the helpers then just lack the pinned host key.

Then `darwin-rebuild switch --flake .#macbook-pro-m2` on the MacBook, or
rebuild `amd-ws` / `amd-wb` (`tlamws` / `tlamwb`) as usual.

## 3. Deploy from the MacBook

```sh
tlamini-deploy "$(nix build --no-link --print-out-paths .#darwinConfigurations.tlamini.system)"
```

An optional second argument overrides the host. Before the first deploy the
admin account still accepts its password, so type it when prompted. After
activation only the admin key works. Re-run whenever `machines/tlamini.nix`
changes.

On `tlamws` / `tlamwb` (NixOS) the helpers work the same, but building
`darwinConfigurations.tlamini.system` directly needs an `aarch64-darwin`
host or remote builder; pass `tlamini-deploy` an already built store path.

## 4. Use it

```sh
tlamini-ssh                    # as agent (TLAMINI_HOST overrides the host)
tlamini-ssh terrencelam        # maintenance
tlamini-ssh agent              # then run pi
```

For Git and `rsync`, use the `tlamini-agent` SSH alias (`agent@tlamini`, key
`~/.ssh/tlamini_agent_ed25519`, pinned host key, no agent forwarding):

```sh
git remote add tlamini ssh://tlamini-agent/Users/agent/repos/<repo>.git
git push tlamini HEAD
rsync -a --exclude='.git/' -e ssh ./dir/ tlamini-agent:/Users/agent/dir/
```

The alias lives in `/etc/ssh/ssh_config.d/` on nix-darwin and in
`/etc/ssh/ssh_config` on NixOS; a `Host` block in `~/.ssh/config`
takes precedence over it. Verify with `ssh -G tlamini-agent`: `forwardagent`
must be `no`.

### Rex server

`rex` runs as `agent` and listens only on a local `0600` Unix socket. There is
no LaunchDaemon and no new network port. The `tlamini-rex` alias starts the
server on demand over SSH. From the MacBook, list sessions and register the
host:

```sh
rex -S ssh://tlamini-rex ls
rex hosts add tlamini ssh://tlamini-rex
```

In Rex for Mac, add a Remote Host with the URL `ssh://tlamini-rex`.

Use `tlamini-rex` instead of `tlamini-agent` for Rex. Rex first tries an
`ssh -L` Unix socket forward. `tlamini-agent` sets `ClearAllForwardings yes`,
so SSH drops the `-L` option, the connection stays open, and Rex hangs.
`tlamini-rex` omits that option. `sshd` on `tlamini` refuses the forward
(`AllowStreamLocalForwarding no`) and Rex falls back to `dial-stdio`. Both
aliases use the same key, host-key pin, and `ForwardAgent no`.

Activation installs a root-owned Device Policy at
`/Library/Application Support/rex/device-policy.jsonc`. It disables remote
access and browser origins, and `agent` cannot change it. Rex `1.0.1` does not
read it yet and has no `rex server device-policy` subcommand. The file is in
place for a later Rex release. Until then, check that the server listens only
on the local socket:

```sh
tlamini-ssh agent -- rex server status
```

Do not run `rex forward ssh-agent` against `tlamini`. It forwards your SSH
agent outside sshd and bypasses `AllowAgentForwarding no`.

If FileVault is on, the Mac Mini waits at the login screen after a reboot.
Reboot it remotely with `sudo fdesetup authrestart` as `terrencelam`, which
caches the unlock for one restart. A power failure still needs a local login.

## 5. Check it

As `agent` on tlamini: `id` (no group `admin`), `sudo -n true` (must fail).
From the MacBook, a password login must be refused:

```sh
ssh -o PubkeyAuthentication=no -o HostKeyAlias=tlamini terrencelam@tlamini
```

As `terrencelam`: `sudo sshd -T | grep -Ei 'passwordauth|kbdinteractive|authenticationmethods|allowusers|allowtcp'`
should show the values from `050-tlamini.conf`.

## 6. Resetting `agent`

```sh
tlamini-reset-agent              # asks you to type reset-agent
tlamini-reset-agent --yes        # no prompt
tlamini-reset-agent --yes <host> # override the host
```

It runs `tlamini-wipe-agent` as root on the Mac Mini over the admin key. The
wipe refuses to run if `agent` is an administrator, has an unexpected UID or
home, or if `/Users/agent` is a symlink. It then:

1. Boots out the user's LaunchAgents and kills all `agent` processes. It
   aborts if any survive.
2. Removes the crontab and `agent`-owned top-level entries in `/private/tmp`.
3. Deletes `/Users/agent` and recreates it empty with mode `0700`.
4. Re-runs the activation, which sets a new random password.

Afterwards, revoke any task-scoped tokens from the old session and enter the
`pi` credentials again. Run `tlamini-deploy` first if the helper is missing.

## Credential hygiene

- Give `pi` a dedicated LLM API key with a hard spend cap. Keep it under
  `~agent/.pi/agent/` with mode `0600`.
- Keep GitHub push credentials off `tlamini`. Push and fetch branches through
  `tlamini-agent` from the MacBook, and push upstream from the MacBook. If
  `gh` is unavoidable, use a short-lived fine-grained token limited to the
  named repositories.
- Do not copy your personal `~/.config/gcloud`. When the agent needs Google
  Cloud, use a dedicated sandbox project and a least-privilege service account.
- Deploy Nix changes only from the MacBook with `tlamini-deploy`, after
  reviewing the diff.

## Known gaps and boundaries

- **Not disposable:** unlike the Tart or microVM sandboxes, this is the real
  host. `agent` is non-admin, but everything it writes persists under
  `/Users/agent`, including pi's credentials. Rebuild or wipe the account
  deliberately if it is compromised.
- **Network:** `agent` has outbound Internet access. The macOS Application
  Layer Firewall only filters inbound connections, so it cannot block outbound
  LAN or IPv6 traffic. Enforce that on the router: put `tlamini` on a dedicated
  isolated port or VLAN that blocks RFC 1918 ranges, router management, and
  IPv6. Turn Wi-Fi off on `tlamini` so traffic cannot bypass that port.
- **Containment level:** upstream network isolation, `tlamini-reset-agent`, and
  a non-admin `agent` contain trusted, supervised work. This is not a kernel or
  VM sandbox, so do not run untrusted code here.
- **Shared host:** `agent` can read world-readable files on the Mac Mini and
  talk to local services. Do not use it for anything else.
- **Admin key:** `terrencelam` is reachable over SSH with a separate key that
  must stay on the MacBook only.
- **Managed accounts:** `terrencelam` is not in `users.knownUsers`; nix-darwin
  only manages its SSH keys. Its login shell is whatever Setup Assistant set.
