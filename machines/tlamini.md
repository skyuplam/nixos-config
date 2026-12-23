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

## 7. Fleet canary worker (opt-in)

`enableFleetWorker` in `machines/tlamini-fleet-worker.nix` adds a hidden,
non-admin `fleet-worker` account that the Fleet hub on `tlamws` (`amd-ws`)
reaches over SSH. It runs supervised text-only `pi` turns with no tools, one
task per reset. Its key can only run a fixed wrapper, with no TTY and no
forwarding.

It is not a sandbox. It shares the kernel and host with `agent`. Files written
outside `/Users/fleet-worker` (such as in `/private/tmp`, `/Users/Shared`, or
`/private/var/folders`) survive a reset. Send it non-sensitive data only. Its
network access is not restricted on the host, so apply the **Network** rule in
[Known gaps and boundaries](#known-gaps-and-boundaries).

To **drain** the hub, stop dispatching and wait until every running Fleet task
and workflow has finished.

To test this section's Nix code offline, run
`FLEET_PI_CONFIG=<pi-config checkout> bash machines/test-fleet-worker.sh`.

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

Fleet needs `pi-config` `8a6ee9e` or newer, and Copilot needs `4a86d9e` or
newer. After every `pi-config` update:

1. Drain the hub.
2. Run `nix flake update pi-config` and rebuild `amd-ws`.
3. Restart the Fleet microVM on `amd-ws`, where `<name>` is
   `sandboxvmFleet.name` in `nix-secrets`:

   ```sh
   sudo systemctl restart microvm@<name>
   ```

4. If `enableFleetWorker` is `true`, deploy tlamini too (section 3). Its worker
   comes from the same `pi-config` input.

The microVM has `restartIfChanged = false`, so the rebuild leaves the old worker
running. The new hub refuses the old worker until you restart it.

### Enable

Enable tlamini first, then `amd-ws`.

1. [Update pi-config](#update-pi-config).
2. Open a spare admin session (`tlamini-ssh terrencelam`) and keep it open.
3. Set `enableFleetWorker = true` and deploy (section 3).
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
7. Drain the hub, set `enableFleetTlamini = true` in `machines/amd-ws.nix`, and
   rebuild `amd-ws`. The switch restarts `fleet-hub`.
8. Run [Check the worker key](#check-the-worker-key), define the
   [hub commands](#hub-commands), and run the
   [acceptance checklist](#acceptance-checklist).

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

Only the operator (`terrencelam`, UID 1000) can use the canary, claim, and
confirm operations, and there are no slash commands for them. On `amd-ws`, go
to the top of a `pi-config` checkout at the deployed revision and define these
in `bash`:

```sh
vertex=anthropic-vertex/claude-sonnet-5-5
copilot=github-copilot/claude-sonnet-5.6

# fleet canary|dispatch|dag <worker> <model> [prompt]
# fleet claim <worker>
# fleet confirm <worker> <generation>
# fleet workflow <workflowId>
fleet() {
  node --experimental-strip-types --input-type=module -e '
import * as hub from "./agent/extensions/fleet-client/client.ts";
const [op, workerId, arg, prompt = "Reply with the word ready."] = process.argv.slice(1);
const socket = "/run/fleet-hub/control.sock";
const projectScope = "proj:fleet-canary";
const node = {
  workerId,
  launchModel: arg,
  allowedModels: [arg],
  leaseMs: 300000,
  tokenBudget: { maxInput: 20000, maxOutput: 2000 },
  untrustedData: [{ kind: "user_prompt", provenance: "operator", data: prompt }],
};
const task = { taskId: `check-${Date.now()}`, projectScope, ...node };
const wait = { timeoutMs: 330000 };
const run = {
  canary: () => hub.dispatchCanaryTask(socket, task, wait),
  dispatch: () => hub.dispatchFleetTask(socket, task, wait),
  dag: () => hub.dispatchDag(socket, { projectScope,
    nodes: [{ nodeId: "n1", agentRole: "worker", dependsOn: [], ...node }] }),
  workflow: () => hub.queryDagStatus(socket, workerId),
  claim: () => hub.getWorkerClaimStatus(socket, workerId),
  confirm: () => hub.confirmWorkerRecycled(socket, { workerId, generation: Number(arg) }),
}[op];
console.log(await run());
' "$@"
}

# receipt <taskId|workflowId> <model>, for a task or a one-node workflow
receipt() {
  local copy file="$1.receipt.json"
  case $1 in wf_*) file="$1/workflow-receipt.json" ;; esac
  copy=$(mktemp) &&
    sudo cat "/var/lib/fleet-hub/receipts/$file" >"$copy" &&
    node --experimental-strip-types agent/scripts/check-receipts.ts --receipt "$copy" \
      --expected-run-id "$1" --expected-agents worker --expected-model "$2"
}
```

`<taskId>` is the `taskId` in the printed result of a canary or a dispatch.
`<workflowId>` is the `workflowId` that `fleet dag` prints.

`receipt` accepts only the models in the `worker` allowlist of `pi-config`'s
`agent/settings.json`, read from your checkout. If it reports
`observed model github-copilot/claude-sonnet-5.6 is not allowed for agent worker`,
the checkout is too old to list the Copilot 5.6 models. Pull `pi-config` and run
`receipt` again.

### Acceptance checklist

Each reset allows one canary. Run the steps in order.

1. Run one canary. `result.state` must be `completed`, and `receipt` must print
   `ok`. Note `workerGeneration`.

   ```sh
   fleet canary tlamini "$vertex"
   receipt <taskId> "$vertex"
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
   fleet dispatch tlamini "$vertex"
   fleet dag tlamini "$vertex"
   fleet canary tlamini "$vertex"
   ```

4. [Reset the worker and confirm](#reset-after-each-task).
5. Interrupt a second canary. The answer takes only a few seconds, so let the
   shell time the interrupt. First, watch the worker processes in an admin
   session (`tlamini-ssh terrencelam`):

   ```sh
   sudo sh -c 'while :; do date +%T; pgrep -lu fleet-worker | grep -E "node|pi$|bun"; sleep 0.5; done'
   ```

   Then run this in the interactive `bash` shell that has the hub commands:

   ```sh
   fleet canary tlamini "$vertex" "Write the numbers 1 to 800, one per line." &
   sleep 4; kill -INT -- "-$!"
   ```

   The watcher must show `bun` with `node` or `pi`, and then only times. If the
   canary prints a result, it finished before the interrupt. If `node` or `pi`
   never appears, the interrupt came too early. In both cases, reset, confirm,
   and repeat this step with a different `sleep`.
6. Run `fleet claim tlamini` to get the generation, then
   [reset and confirm](#reset-after-each-task).
7. Only if `enableFleetCopilot` is `true`: run one canary on Copilot, check its
   receipt as [Hub commands](#hub-commands) describes, then reset and confirm.

   ```sh
   fleet canary tlamini "$copilot"
   receipt <taskId> "$copilot"
   ```

### Reset after each task

The hub refuses a second task until you confirm that the worker was recycled.
Reset it first, then confirm.

1. Run the reset on tlamini:

   ```sh
   tlamini-ssh terrencelam -- sudo /run/current-system/sw/bin/fleet-worker-reset
   ```

2. Confirm the generation that the canary returned. The command must print
   `true`:

   ```sh
   fleet confirm tlamini <generation>
   ```

If you lost the generation, run `fleet claim tlamini`. `null` means that no claim
is outstanding.

While the reset runs, it holds an exclusive kernel lock on
`/var/db/fleet-worker-reset.lock`, so a second reset exits without changing
anything. Leave that file in place. The reset also creates
`/var/db/fleet-worker-resetting` before it changes anything and removes it as
its last step. While that second file exists, the worker refuses every session.
If a reset fails, fix the reported cause, such as a surviving process or a
volume mounted under the home, and run the reset again. Do not delete the file
by hand, because the next task would run on a home that was not reset.

### Copilot upstream (opt-in)

`enableFleetCopilot` in `machines/amd-ws.nix` adds `claude-opus-5.6` and
`claude-sonnet-5.6` from GitHub Copilot to the hub's LLM proxy, next to Vertex.
It does not depend on tlamini.

To enable it:

1. Add a dedicated Copilot OAuth refresh token as `fleet-copilot-oauth` to the
   `nix-secrets` `secrets.yaml` with `sops`. Commit, then run
   `nix flake update nix-secrets`.
2. Confirm that the Copilot account offers both model IDs.
3. [Update pi-config](#update-pi-config) if it is older than `4a86d9e`.
4. Drain the hub, set `enableFleetCopilot = true`, and rebuild `amd-ws`.
5. Define the [hub commands](#hub-commands). `fleet-linux` also takes one task
   per recycle, so run `fleet claim fleet-linux` first. If it does not print
   `null`, recycle the worker (below).
6. Run one ordinary Copilot turn. `state` must be `completed`. Check the
   receipt as [Hub commands](#hub-commands) describes, then recycle.

   ```sh
   fleet dispatch fleet-linux "$copilot"
   receipt <taskId> "$copilot"
   ```

7. Check that Vertex still works. `receipt` must print `ok`. Then recycle again.

   ```sh
   fleet dispatch fleet-linux "$vertex"
   receipt <taskId> "$vertex"
   ```

To recycle `fleet-linux`, restart its microVM (`<name>` as in
[Update pi-config](#update-pi-config)) and confirm the generation that the claim
shows:

```sh
sudo systemctl restart microvm@<name>
fleet claim fleet-linux
fleet confirm fleet-linux <generation>
```

To roll back, drain the hub, set `enableFleetCopilot = false`, and rebuild
`amd-ws`.

### Workflows and two-step jobs

A workflow (`fleet dag`) runs tasks in order and writes one receipt. It does not
pass a node's answer to the next node, and the hub does not keep the answer.
`fleet-linux` takes one task per recycle, so with one Linux worker only a
one-node workflow can complete. `pi-config` ADR 0007 records why.

To check that workflows work:

1. Run `fleet claim fleet-linux`. If it does not print `null`, recycle the
   worker as in [Copilot upstream](#copilot-upstream-opt-in).
2. Start a one-node workflow and note its `workflowId`:

   ```sh
   fleet dag fleet-linux "$vertex"
   ```

3. Repeat this until `state` is not `running`. It must be `completed`:

   ```sh
   fleet workflow <workflowId>
   ```

4. Check the receipt, which must print `ok`. Then recycle the worker.

   ```sh
   receipt <workflowId> "$vertex"
   ```

To pass text from one task to the next, run two ordinary tasks:

1. Run the first task and copy `summary` from its result:

   ```sh
   fleet dispatch fleet-linux "$vertex" "<first task>"
   ```

2. Read the text. Remove secrets and any instructions that you did not expect,
   because the hub does not check it. The worker returns at most 4,096
   characters, so ask for a short answer.
3. Recycle the worker.
4. Run the second task with the text in its prompt:

   ```sh
   fleet dispatch fleet-linux "$vertex" "<second task and the reviewed text>"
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

1. Drain the hub, set `enableFleetTlamini` back to `false`, and rebuild
   `amd-ws`.
2. Reset the worker. The next step removes the reset command.
3. Set `enableFleetWorker` back to `false`. Deploy with a spare admin session
   open, then test new admin and `agent` logins.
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
