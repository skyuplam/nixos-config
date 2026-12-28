# tlamini: headless Mac Mini M1 agent runner

A dedicated, bare-metal Mac Mini M1 (16 GB RAM, 512 GB SSD) that runs the pi
coding agent directly. It is managed with nix-darwin and deployed remotely from
the MacBook (`macbook-pro-m2`). The Mac Mini can also host the default-off
[Fleet Darwin Tart VM](sandboxvm/darwin/README.md).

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
access and browser origins, and only an administrator can change it. The file is
there for a later Rex release: Rex `1.0.1` ignores it and has no
`rex server device-policy` subcommand. Until then, check that the server listens
only on the local socket:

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

## 7. Fleet canary worker (opt-in)

`fleet.tlamini.enable` adds a hidden, non-admin `fleet-worker` account that the
Fleet hub on `tlamws` (`amd-ws`) reaches over SSH.
`machines/tlamini-fleet-worker.nix` declares the option, off by default, and
`machines/tlamini.nix` turns it on. The hub features are `fleet.host.*` options
(`modules/services/fleet-host-options.nix`, off by default) that
`machines/amd-ws.nix` sets.

The worker runs supervised, text-only `pi` turns with tools disabled, one task
per reset. `sshd` forces every session of its key into a fixed wrapper, and
refuses a TTY and forwarding.

The worker is a Unix account on the real host, not a sandbox, so send it
non-sensitive data only:

- It shares the kernel and host with `agent`.
- A reset replaces `/Users/fleet-worker`. Files written elsewhere, such as in
  `/private/tmp`, `/Users/Shared`, or `/private/var/folders`, persist.
- It has the host's network access. Restrict it on the router with the
  **Network** rule in [Known gaps and boundaries](#known-gaps-and-boundaries).

To **drain** the hub, stop dispatching and wait until every running Fleet task
and workflow has finished.

To test this section's Nix code offline, run
`FLEET_PI_CONFIG=<pi-config checkout> bash machines/test-fleet-worker.sh`.

The suite tests the reset against `launchctl` transcripts in
`machines/fixtures/tlamini-launchd-transcripts.json`. To record a transcript from
real macOS, drain the hub, then run this script as root on `tlamini`:

```sh
sudo ./machines/capture-tlamini-launchd-fixture.sh --uid <fleet-worker uid> --out <file>
```

The script ends every process of that UID, so use it only on a disposable account
such as `fleet-worker`. It writes one observed case to `<file>`. Use a new file,
and compare it with the checked-in fixture before you change the fixture.

### Provision

1. Create a dedicated key pair without a passphrase in a private directory.
2. Add the private half as `fleet-tlamini-worker-key` to the `nix-secrets`
   `secrets.yaml` with `sops`. Add the public half as
   `tlamini.fleetWorkerAuthorizedKey`. Then delete both key files.
3. Set `tlamini.sshHostPublicKey` (step 1.4) if it is not set yet.
4. Commit the change in `nix-secrets`, then run `nix flake update nix-secrets`
   in this repository. Do the same after every later `nix-secrets` change.
5. The account uses UID 503. On tlamini, check that nothing else does. This
   command must print nothing before the first activation:

   ```sh
   dscl . -list /Users UniqueID | awk '$2 == 503'
   ```

   To use another UID (501 or higher), set `tlamini.fleetWorkerUid`.
6. On tlamini, list the mounted filesystem types. The worker refuses tasks if
   the list has anything other than `apfs`, `devfs`, `autofs`, and `nullfs`:

   ```sh
   /sbin/mount | sed 's/.*(//; s/[,)].*//' | sort -u
   ```

### Update pi-config

Nix evaluation checks that the `pi-config` input has the capabilities that the
enabled Fleet features need (`lib/pi-config-compat.nix`), and fails with a
message if one is missing. After every `pi-config` update:

1. Drain the hub.
2. Run `nix flake update pi-config` and rebuild `amd-ws`.
3. Restart the Fleet microVM on `amd-ws`, where `<name>` is
   `sandboxvmFleet.name` in `nix-secrets`:

   ```sh
   sudo systemctl restart microvm@<name>
   ```

4. If `fleet.tlamini.enable` is `true`, deploy tlamini too (section 3). Its
   worker comes from the same `pi-config` input.

The microVM has `restartIfChanged = false`, so the rebuild leaves the old worker
running. The new hub refuses the old worker until you restart it.

### Enable

Enable tlamini first, then `amd-ws`.

1. [Update pi-config](#update-pi-config).
2. Open a spare admin session (`tlamini-ssh terrencelam`) and keep it open.
3. Set `fleet.tlamini.enable` to `true` in `machines/tlamini.nix`, and deploy
   (section 3).
4. In the spare session, check the `sshd` configuration:

   ```sh
   sudo sshd -t
   for u in terrencelam agent fleet-worker; do
     echo "== $u"
     sudo sshd -T -C user=$u,host=localhost,addr=127.0.0.1 |
       grep -Ei '^(authorizedkeyscommand|forcecommand|allowusers|permittty|disableforwarding|permituserrc|maxsessions) '
   done
   ```

   For all three users, `authorizedkeyscommand` must not be `none`, and the
   `allowusers` lines must be exactly `agent`, `terrencelam`, and
   `fleet-worker`. The other settings must be:

   | Setting | `fleet-worker` | `terrencelam` and `agent` |
   |---|---|---|
   | `forcecommand` | a path ending in `fleet-worker-shim` | `none` |
   | `permittty` | `no` | `yes` |
   | `disableforwarding` | `yes` | `no` |
   | `permituserrc` | `no` | `yes` |
   | `maxsessions` | `1` | `10` |

5. From the MacBook, open a **new** admin login, then a **new** `agent` login
   (`tlamini-ssh agent -- id`). Close the spare session only after both
   succeed.
6. Run the reset once:

   ```sh
   tlamini-ssh terrencelam -- sudo /run/current-system/sw/bin/fleet-worker-reset
   ```

   It shows that the reset works on this macOS version, and it replaces the new
   home, which may carry an access control list that the wrapper refuses. If the
   reset fails, stop here.
7. Drain the hub, set `fleet.host.tlamini` to `true` in `machines/amd-ws.nix`,
   and rebuild `amd-ws`. The switch restarts `fleet-hub`.
8. Run [Check the worker key](#check-the-worker-key), then the
   [acceptance checklist](#acceptance-checklist) with the
   [hub commands](#hub-commands).

If step 3, 4, or 5 fails, activate the previous generation from the spare
session:

```sh
sudo nix-env -p /nix/var/nix/profiles/system --rollback
sudo /nix/var/nix/profiles/system/activate
```

Then test new admin and `agent` logins again.

### Check the worker key

Run these commands in `bash` on `amd-ws`. They use the worker key and the
running hub's own known-hosts file, and ignore the system-wide host keys.
`cat -v` keeps control characters from the worker out of your terminal.

```sh
workers=$(systemctl show -p Environment --value fleet-hub | tr ' ' '\n' |
  sed -n 's/^FLEET_HUB_WORKERS=//p')
read -r host pins < <(node -p 'const w = require(process.argv[1]).find((w) => w.workerId === "tlamini");
  `${w.ssh.hostAlias} ${w.ssh.knownHostsFile}`' "$workers")
w() { # w <known-hosts file> <ssh arguments>
  sudo ssh -i /run/secrets/fleet-tlamini-worker-key -o IdentitiesOnly=yes -o IdentityAgent=none \
    -o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no \
    -o UserKnownHostsFile="$1" -o GlobalKnownHostsFile=/dev/null "${@:2}" 2>&1 | cat -v
}
w "$pins" "fleet-worker@$host" id </dev/null
w "$pins" -tt "fleet-worker@$host" </dev/null
w "$pins" -W 127.0.0.1:22 "fleet-worker@$host" </dev/null
w "$pins" -N -o ExitOnForwardFailure=yes -R 127.0.0.1:18022:127.0.0.1:22 "fleet-worker@$host"
```

Each of these four commands must authenticate (no `Permission denied` or host
key error), and each request must be refused:

- `id`: the output has no `uid=` line, because the wrapper runs instead.
- PTY: `ssh` prints `PTY allocation request failed`.
- Local forward: `ssh` prints `administratively prohibited`.
- Remote forward: `ssh` prints `remote port forwarding failed` and exits. If it
  stays connected, forwarding is allowed: [roll back](#roll-back).

Then check that a wrong pin is rejected. The last command must fail with
`Host key verification failed`:

```sh
bad=$(mktemp -d)
ssh-keygen -q -t ed25519 -N '' -f "$bad/key"
printf '%s %s\n' "$host" "$(<"$bad/key.pub")" >"$bad/known_hosts"
w "$bad/known_hosts" "fleet-worker@$host" id </dev/null
```

### Hub commands

`amd-ws` installs a `fleet` command that works from any directory and any shell.
If the locked `pi-config` has no `fleet-cli` package, the rebuild warns and does
not install it. [Update pi-config](#update-pi-config) first.

```sh
fleet dispatch|dag <worker> <model> [prompt]
fleet workflow <workflowId>
fleet receipt <taskId|workflowId> <model>

sudo -u fleet-operator fleet canary <worker> <model> [prompt]
sudo -u fleet-operator fleet claim <worker>
sudo -u fleet-operator fleet confirm <worker> <generation>
```

`<model>` is `vertex`, `copilot`, or a full `provider/model`. `fleetPolicyJson`
in `machines/amd-ws.nix` lists the models that the hub allows, and
`fleet --help` describes the command. `<taskId>` is
the `taskId` in the printed result of a canary or a dispatch. `<workflowId>` is
the ID that `fleet dag` prints before it waits for the workflow to end. Hub
errors print as `<CODE>: <message>`. Only the `fleet-operator` system user can
use the canary, claim, and confirm operations, and there are no slash commands
for them. Run `dispatch`, `dag`, `workflow`, and `receipt` as your normal user.
`sudo` asks for your password on every `sudo -u fleet-operator` command
(`timestamp_timeout=0`). This split prevents accidents only: your user is still
in the `docker` and `libvirtd` groups.

`fleet receipt` also asks for your `sudo` password. `fleet-linux` takes one
task per recycle. See [Recycle the Linux worker](#recycle-the-linux-worker).
Do not use `fleet recycle`: it needs the operator's hub rights and your `sudo`
rights in one command, so the hub or `sudo` refuses it, even where `fleet`
suggests it. For `tlamini`, [reset and confirm](#reset-after-each-task).

`fleet receipt` accepts only the models in the `worker` allowlist of the
`agent/settings.json` in its own package. If it reports
`observed model <provider/model> is not allowed for agent worker` for a model in
`fleetPolicyJson`, the installed command is too old to list that model.
[Update pi-config](#update-pi-config) and run it again.

### Acceptance checklist

Each reset allows one canary. Run the steps in order.

1. Run one canary. `result.state` must be `completed`, and `fleet receipt` must
   print `ok`. Note `workerGeneration`.

   ```sh
   sudo -u fleet-operator fleet canary tlamini vertex
   fleet receipt <taskId> vertex
   ```

2. Check that no worker process is left. The output must list no `node`, `pi`,
   or `bun` process (`pi` runs as `node`):

   ```sh
   tlamini-ssh terrencelam -- sudo pgrep -lu fleet-worker
   ```

3. Check the refusals. The first two commands must fail with
   `SECURITY_VIOLATION`. The third must fail with
   `worker requires VM recycle before reuse`.

   ```sh
   fleet dispatch tlamini vertex
   fleet dag tlamini vertex
   sudo -u fleet-operator fleet canary tlamini vertex
   ```

4. [Reset the worker and confirm](#reset-after-each-task).
5. Interrupt a second canary. The answer takes only a few seconds, so let
   `timeout` time the interrupt. First, watch the worker processes in an admin
   session (`tlamini-ssh terrencelam`):

   ```sh
   sudo sh -c 'while :; do date +%T; pgrep -lu fleet-worker | grep -E "node|pi$|bun"; sleep 0.5; done'
   ```

   Then run this. The 4 seconds start after you enter your password:

   ```sh
   sudo -u fleet-operator timeout -s INT 4 \
     fleet canary tlamini vertex "Write the numbers 1 to 800, one per line."
   ```

   The watcher must show `bun` with `node` or `pi`, and then only times. If the
   canary prints a result, it finished before the interrupt. If `node` or `pi`
   never appears, the interrupt came too early. In both cases, reset, confirm,
   and repeat this step with a different duration.
6. Run `sudo -u fleet-operator fleet claim tlamini` to get the generation, then
   [reset and confirm](#reset-after-each-task).
7. Only if `fleet.host.copilot` is `true`: run one canary on Copilot, check its
   receipt, then [reset and confirm](#reset-after-each-task).

   ```sh
   sudo -u fleet-operator fleet canary tlamini copilot
   fleet receipt <taskId> copilot
   ```

### Reset after each task

The hub refuses a second task until you confirm that the worker was recycled.
Reset it first, then confirm.

1. Run the reset on tlamini:

   ```sh
   tlamini-ssh terrencelam -- sudo /run/current-system/sw/bin/fleet-worker-reset
   ```

2. Confirm the generation that the canary returned. The command must report
   that the generation is confirmed:

   ```sh
   sudo -u fleet-operator fleet confirm tlamini <generation>
   ```

If you lost the generation, run `sudo -u fleet-operator fleet claim tlamini`.
`tlamini is free` means that no claim is outstanding.

While the reset runs, it holds an exclusive kernel lock on
`/var/db/fleet-worker-reset.lock`, so a second reset exits without changing
anything. Leave that file in place. The reset also creates
`/var/db/fleet-worker-resetting` before it changes anything and removes it as
its last step. While that second file exists, the worker refuses every session.
If a reset fails, fix the reported cause, such as a surviving process or a
volume mounted under the home, and run the reset again. Do not delete the file
by hand, because the next task would run on a home that was not reset.

### Recycle the Linux worker

When `fleet.host.autoRecycle` is `true` in `machines/amd-ws.nix`, the hub's
recycler restarts the microVM and confirms the recycle after each task. Wait
until this prints `fleet-linux is free`:

```sh
sudo -u fleet-operator fleet claim fleet-linux
```

If the recycler gives up, a `Fleet recycler failed` notification appears for
`terrencelam`, and `journalctl -u fleet-recycler` shows why. After you fix the
cause, `sudo systemctl restart fleet-recycler` starts it again; if it hit the
start limit, run `sudo systemctl reset-failed fleet-recycler` first.

When it is `false`, do it by hand after the task has ended. Note the
`generation` from the command above, restart the microVM (`<name>` is
`sandboxvmFleet.name` in `nix-secrets`), and confirm that generation:

```sh
sudo systemctl restart microvm@<name>
sudo -u fleet-operator fleet confirm fleet-linux <generation>
```

`fleet.host.workspaceTools` in `machines/amd-ws.nix` lets tasks on
`fleet-linux`, never on `tlamini`, use Pi's file and shell tools inside the
microVM. A task gets them only with `--tools workspace`:

```sh
fleet dispatch fleet-linux vertex "<task>" --tools workspace
```

It needs `fleet.host.autoRecycle` and a `pi-config` input that has
`agent/lib/fleet-protocol/tool-catalog.ts`. To roll it back, drain the hub, set
`fleet.host.workspaceTools` to `false`, and rebuild `amd-ws`.

### Automatic routing

`fleet.host.autoRoute` in `machines/amd-ws.nix` lets Pi send a task to
`fleet-linux` by platform, with no approval step. The hub accepts such a task
only from UID 1000 (`terrencelam`), for the project `proj:auto-route`, in the
classes `text` and `scratch-workspace`, and runs it on
`anthropic-vertex/claude-sonnet-5-5`. `tlamini` takes no routed task.

The hub accepts at most 500 routed tasks per user in any 24 hours, and keeps the
count across a restart. A task counts even if it fails later. Over the limit,
`fleet_route` reports `BUDGET_EXCEEDED`. `fleet dispatch` and workflows are not
counted or limited. To change the limit, edit `maxTasksPer24h` in
`machines/amd-ws.nix` and rebuild `amd-ws`.

It needs `fleet.host.autoRecycle`, `fleet.host.workspaceTools`, and a
`pi-config` input whose `fleet/hub/route.ts` has `maxTasksPer24h`
([Update pi-config](#update-pi-config)).

To enable it on the hub:

1. Drain the hub.
2. Set `fleet.host.autoRoute` to `true` in `machines/amd-ws.nix`, and rebuild
   `amd-ws`.

Then run Pi on `tlamws` (`amd-ws`) as `terrencelam`, with these variables set
(`fish`). `FLEET_ROUTE_FOLDERS` lists the absolute folders whose Pi sessions may
route, separated by `:`. Replace both placeholders with your checkouts of
`pi-config` and `nixos-config`:

```fish
set -gx FLEET_HUB_ENABLED 1
set -gx FLEET_AUTO_ROUTE 1
set -gx FLEET_HUB_SOCKET /run/fleet-hub/control.sock
set -gx FLEET_ROUTE_FOLDERS '<pi-config folder>:<nixos-config folder>'
pi
```

Pi resolves the folder list when it starts and on `/reload`. After you change the
list, restart Pi. After you create a listed folder or retarget a listed link,
`/reload` is enough.

Pi then has `fleet_route` instead of `fleet_dispatch` and `fleet_dag_dispatch`,
and `/fleet <task>` uses it. `fleet_route` refuses a session outside the listed
folders. The worker sees only the prompt that Pi writes, not your files.

To roll it back for one shell, run `set -e FLEET_AUTO_ROUTE` and restart Pi. To
roll it back on the hub, drain the hub, set `fleet.host.autoRoute` to `false`,
and rebuild `amd-ws`.

Roll back the hub and the route policy together. A hub without the daily limit
rejects a policy that has `maxTasksPer24h`, and stops at startup. To go back to
such a `pi-config`, drain the hub. Then set `fleet.host.autoRoute` to `false`,
restore the older `pi-config` input, and rebuild `amd-ws`.

### Copilot upstream (opt-in)

`fleet.host.copilot` in `machines/amd-ws.nix` adds `claude-opus-5.6` and
`claude-sonnet-5.6` from GitHub Copilot to the hub's LLM proxy, next to Vertex.
It does not depend on tlamini.

To enable it:

1. Add a dedicated Copilot OAuth refresh token as `fleet-copilot-oauth` to the
   `nix-secrets` `secrets.yaml` with `sops`. Commit, then run
   `nix flake update nix-secrets`.
2. Confirm that the Copilot account offers both model IDs.
3. Drain the hub, set `fleet.host.copilot` to `true`, and rebuild `amd-ws`. If
   evaluation reports a missing `pi-config` capability,
   [update pi-config](#update-pi-config) first.
4. Run `sudo -u fleet-operator fleet claim fleet-linux`. If it does not print
   `fleet-linux is free`, [recycle the worker](#recycle-the-linux-worker).
5. Run one ordinary Copilot turn. `state` must be `completed`, and
   `fleet receipt` must print `ok`. Then
   [recycle the worker](#recycle-the-linux-worker).

   ```sh
   fleet dispatch fleet-linux copilot
   fleet receipt <taskId> copilot
   ```

6. Check that Vertex still works. `fleet receipt` must print `ok`. Then
   [recycle the worker](#recycle-the-linux-worker) again.

   ```sh
   fleet dispatch fleet-linux vertex
   fleet receipt <taskId> vertex
   ```

To roll back, drain the hub, set `fleet.host.copilot` to `false`, and rebuild
`amd-ws`.

### Workflows and two-step jobs

A workflow (`fleet dag`) runs tasks in order and writes one receipt. It does not
pass a node's answer to the next node, and the hub does not keep the answer.
`fleet-linux` takes one task per recycle, so with one Linux worker only a
one-node workflow can complete. `pi-config` ADR 0007 records why.

To check that workflows work:

1. Run `sudo -u fleet-operator fleet claim fleet-linux`. If it does not print
   `fleet-linux is free`, [recycle the worker](#recycle-the-linux-worker).
2. Start a one-node workflow and note its `workflowId`. The command waits for the
   workflow to end, and `state` must be `completed`:

   ```sh
   fleet dag fleet-linux vertex
   ```

3. If the command reports that the workflow is still running, repeat this until
   `state` is not `running`:

   ```sh
   fleet workflow <workflowId>
   ```

4. Check the receipt, which must print `ok`. Then
   [recycle the worker](#recycle-the-linux-worker).

   ```sh
   fleet receipt <workflowId> vertex
   ```

To pass text from one task to the next, run two ordinary tasks:

1. Run the first task and copy `summary` from its result:

   ```sh
   fleet dispatch fleet-linux vertex "<first task>"
   ```

2. Read the text. Remove secrets and any instructions that you did not expect,
   because the hub does not check it. The worker returns at most 4,096
   characters, so ask for a short answer.
3. [Recycle the worker](#recycle-the-linux-worker).
4. Save the second task and the reviewed text to `task.txt` in an editor. Do not
   type the text into the command, because the shell would run any `$(...)` or
   backticks in it. Then run the second task:

   ```sh
   fleet dispatch fleet-linux vertex "$(cat task.txt)"
   ```

### Rotate keys

For the worker key:

1. Create a new pair and replace both halves in `nix-secrets` (see
   [Provision](#provision), including the commit and flake update).
2. Drain the hub.
3. Deploy tlamini, then rebuild `amd-ws`.
4. Run `sudo systemctl restart fleet-hub` on `amd-ws`. The secret has no
   `restartUnits`, so the hub keeps the old key until you restart it.

After a tlamini host key change:

1. Read the new key on the Mac Mini's console (step 1.4), update
   `tlamini.sshHostPublicKey`, commit, and update the flake input.
2. Drain the hub.
3. Rebuild `amd-ws` and the other client machines.

### Roll back

1. Drain the hub, set `fleet.host.tlamini` to `false`, and rebuild `amd-ws`.
2. Reset the worker. The next step removes the reset command.
3. Set `fleet.tlamini.enable` to `false` in `machines/tlamini.nix`. Deploy with
   a spare admin session open, then test new admin and `agent` logins.
4. nix-darwin no longer manages `fleet-worker`, so expect the account to stay.
   Remove it on tlamini. Skip the first command if the `com.apple.access_ssh`
   group does not exist. If macOS refuses a command over SSH, run it on the Mac
   Mini's console:

   ```sh
   sudo dseditgroup -o edit -d fleet-worker -t user com.apple.access_ssh
   sudo dscl . -delete /Users/fleet-worker
   sudo rm -rf /Users/fleet-worker
   sudo rm -f /var/db/fleet-worker-resetting /var/db/fleet-worker-reset.lock
   ```

5. Check the result. No output of these commands may mention `fleet-worker`:

   ```sh
   dscl . -list /Users UniqueID | grep fleet-worker
   ls /etc/ssh/sshd_config.d /etc/ssh/nix_authorized_keys.d
   sudo sshd -T | grep -i '^allowusers'
   ```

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
