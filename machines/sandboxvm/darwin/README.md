# Fleet Darwin VM

This how-to enables the `fleet-darwin` worker: a disposable macOS Tart VM on
`tlamini` that the Fleet hub on `amd-ws` drives. It is off by default. The
design is pi-config ADR 0013.

| Piece | Where |
|---|---|
| Host accounts, VM launch, image tools | `machines/tlamini-fleet-darwin-vm.nix` |
| SSH proxy and recovery timer on `amd-ws` | `modules/services/fleet-darwin-proxy.nix` |
| Guest scripts and relays | `machines/sandboxvm/darwin/` |

## Requirements

- A `pi-config` input with `darwinWorker` support, for both hosts.
- `fleet.host.autoRecycle` on `amd-ws`.
- FileVault off on `tlamini`. macOS offers no automatic login while FileVault
  is on, and step 3 of the setup needs automatic login.

## Settings

Add `tlaminiDarwinVm` to `nix-secrets`. Both hosts read it. All keys are
`ssh-ed25519` public keys.

| Field | Default | Read by |
|---|---|---|
| `tlaminiHost` | required | `amd-ws` |
| `tlaminiHostPublicKey` | required | `amd-ws` |
| `vmctlAuthorizedKey` | required | both |
| `relayAuthorizedKey` | required | both |
| `workerPublicKey` | required | both |
| `guestUser` | `fleet-worker` | both |
| `allowWorkspaceTools` | `false` (boolean) | both |
| `readyTimeoutSec` | `210` (10 to 220) | `amd-ws` |
| `vmUser` | `fleet-vm` | `tlamini` |
| `vmctlUid`, `relayUid` | `504`, `505` | `tlamini` |
| `stateDir` | `/var/lib/fleet-darwin` | `tlamini` |

`workerPublicKey` is the public half of `fleet-darwin-worker-key`. It must differ
from the vmctl and relay keys and from the `tlamini` agent, admin and
fleet-worker keys.

`stateDir` must be a directory directly under `/var/lib`, with a name of at most
47 characters. The account names `fleet-darwin-vmctl` and `fleet-darwin-relay`
and the vsock port `2222` are fixed.

Add three private keys to the `amd-ws` sops secrets. Use a different key for
each.

| Secret | Public key goes to | Reaches |
|---|---|---|
| `fleet-darwin-worker-key` | the guest (steps 5 and 6), `workerPublicKey` (required) | `fleet-hub.service` |
| `fleet-darwin-vmctl-key` | `vmctlAuthorizedKey` | `sandboxvm-fleet-darwin.service` |
| `fleet-darwin-relay-key` | `relayAuthorizedKey` | `sandboxvm-fleet-darwin.service` |

## Set up `tlamini`

1. Set `fleet.tlaminiDarwinVm.enable` to `true` in `machines/tlamini.nix` and
   deploy (see [`tlamini.md`](../../tlamini.md)).
2. Create a standard (not administrator) user with the `vmUser` name.
3. Turn on automatic login for that user, and set its screen to lock at once
   with the password required.
4. Create a macOS VM with Tart. In Setup Assistant, create an administrator for
   maintenance and a standard user with the `guestUser` name.
5. Copy `/etc/fleet-darwin/guest-kit` and the worker public key into the guest.
   The kit includes `expected-worker.pub` and `forbidden-keys.pub`, generated
   from `tlaminiDarwinVm` and the `tlamini` agent, admin and fleet-worker keys in
   `nix-secrets`. So `fleet-darwin-adapt.sh` accepts only the exact
   `workerPublicKey`, and rejects the vmctl and relay keys and those `tlamini`
   keys that are `ssh-ed25519` keys.
6. In the guest, run the adaptation script, type `FLEET-DARWIN-BASE` when it
   asks, then shut the guest down:

   ```sh
   sudo bash guest-kit/fleet-darwin-adapt.sh fleet-worker worker.pub guest-kit
   sudo shutdown -h now
   ```

   To forbid more keys, put one or more `--forbid-key-file <path>` flags before
   the user name.

7. On `tlamini`, seal the stopped VM as the base that every run clones. Run it
   with `sudo` as the user who owns the VM, and give an absolute path. The base
   is readable by root only.

   ```sh
   sudo fleet-darwin-seal /Users/<owner>/.tart/vms/<name>
   ```

   Before you reseal, stop `sandboxvm-fleet-darwin.service` on `amd-ws`, and
   start it again afterwards.

8. Build the read-only runtime disk. Run it again after each `pi-config`
   update.

   ```sh
   sudo fleet-darwin-build-fleetrt
   ```

Each run gets a new guest host key on a throwaway `FLEETKEY` disk. The guest
cannot eject it, so `fleet-darwin-boot.sh` zero-wipes the whole disk and reads
it back before it starts SSH. If that fails, SSH does not start.

## Enable `amd-ws`

1. Drain active Fleet workers.
2. Set `fleet.host.darwinWorker` to `true` in `machines/amd-ws.nix` and rebuild.
3. Check the proxy:

   ```sh
   systemctl status sandboxvm-fleet-darwin.service
   ```

A failed proxy is restarted by `sandboxvm-fleet-darwin-recovery.timer` about
every five minutes. A proxy that you stop stays stopped.

## Allow workspace tools

The worker has no tools by default. With workspace tools, its tasks may use Pi's
file and shell tools inside the guest. The bare-metal `tlamini` canary never gets
them.

Both hosts must opt in: `tlamini` through `tlaminiDarwinVm.allowWorkspaceTools`,
and `amd-ws` through `fleet.host.darwinWorkspaceTools`. Both need a `pi-config`
input with `darwinTools` support. Set up and enable the worker first.

1. Drain active Fleet workers.
2. Set `tlaminiDarwinVm.allowWorkspaceTools = true;` in `nix-secrets`, and update
   that input for both hosts.
3. Deploy `tlamini` as in [`tlamini.md`](../../tlamini.md), section 3 (or run
   `darwin-rebuild switch --flake <path-to-this-repo>#tlamini` on it). Then
   rebuild the runtime disk on `tlamini`:

   ```sh
   sudo fleet-darwin-build-fleetrt
   ```

   The build puts the marker `share/darwin-vm-allow-tools` on the disk. The
   guest's `pi-worker-shim-exec` passes `--allow-darwin-vm-tools` only when that
   marker is a regular file.

4. Once only, if the base was sealed before workspace tools existed (Task 4.4b),
   update its `pi-worker-shim-exec`. The old one ignores the marker. Stop
   `sandboxvm-fleet-darwin.service` on `amd-ws`, start the source VM that you
   sealed, and repeat steps 5 to 7 of the setup with the new guest kit (copy,
   adapt, shut down, seal). Then start the service again.
5. On `amd-ws`, set `fleet.host.darwinWorkspaceTools` to `true` in
   `machines/amd-ws.nix` and rebuild.

To roll back, drain, set `fleet.host.darwinWorkspaceTools = false;` on `amd-ws`
and rebuild. That one line is enough. To also remove the guest's permission, set
`allowWorkspaceTools` to `false`, deploy `tlamini` and run
`sudo fleet-darwin-build-fleetrt` again.

## Install or update Xcode in the base

Install Xcode from an offline `.xip` archive so you never sign into an Apple ID
inside the guest. Full Xcode also provides `git` for `repo-workspace` tasks.

1. Drain active tasks and stop `sandboxvm-fleet-darwin.service` on `amd-ws`.
2. Download the `Xcode_*.xip` matching your guest macOS version from the Apple
   Developer portal and copy it to `tlamini`.
3. On `tlamini`, create a staging directory, stage the `.xip` file, and clone
   the sealed base (give `vmUser` ownership of `cache/` and `tmp/` so Tart can
   run):

   ```sh
   stage=/private/var/lib/fleet-darwin-stage
   sudo mkdir -p "$stage/vms" "$stage/xcode" "$stage/cache" "$stage/tmp"
   sudo chown root:wheel "$stage" "$stage/vms" "$stage/xcode"
   sudo chmod 0755 "$stage" "$stage/vms" "$stage/xcode"
   sudo mv ~/Xcode.xip "$stage/xcode/Xcode.xip"
   sudo chown root:wheel "$stage/xcode/Xcode.xip"
   sudo chmod 0644 "$stage/xcode/Xcode.xip"
   sudo /bin/cp -cR /var/lib/fleet-darwin/tart-home/vms/fleet-darwin-base      "$stage/vms/fleet-darwin-xcode"
   sudo chown -R fleet-vm:staff      "$stage/vms/fleet-darwin-xcode" "$stage/cache" "$stage/tmp"
   ```

4. If the base disk is still the default `50 GB`, grow it to `100 GB` and expand
   the APFS container. Apple places an `Apple_APFS_Recovery` partition on
   `disk0s3` after `disk0s2`, which makes `diskutil apfs resizeContainer` fail
   with error `-69519` unless you remove `disk0s3` from Recovery mode first:

   ```sh
   tart=$(ls -d /nix/store/*-tart-2.43.0/tart.app/Contents/MacOS/tart | tail -n 1)
   sudo -u fleet-vm env HOME=/Users/fleet-vm TART_HOME="$stage" TART_NO_AUTO_PRUNE=1      "$tart" set fleet-darwin-xcode --disk-size 100
   sudo -u fleet-vm env HOME=/Users/fleet-vm TART_HOME="$stage" TART_NO_AUTO_PRUNE=1      "$tart" run --recovery --vnc-experimental fleet-darwin-xcode
   ```

   Connect over VNC, choose **Options** then **Continue**, open **Utilities**
   then **Terminal**, confirm `disk0s3` is `Apple_APFS_Recovery`, remove it,
   expand `disk0s2`, and shut down:

   ```sh
   diskutil list physical
   diskutil eraseVolume free none disk0s3
   diskutil apfs resizeContainer disk0s2 0
   shutdown -h now
   ```

5. Boot the staged VM with the read-only `.xip` share:

   ```sh
   sudo -u fleet-vm env HOME=/Users/fleet-vm TART_HOME="$stage" TART_NO_AUTO_PRUNE=1      "$tart" run --vnc-experimental fleet-darwin-xcode      --dir=xcode:"$stage/xcode":ro
   ```

   Connect over VNC, open Terminal as your maintenance administrator, unpack and
   install Xcode, clear the one-shot boot sentinel, and shut down:

   ```sh
   cd /tmp
   xip -x "/Volumes/My Shared Files/xcode/Xcode.xip"
   sudo rm -rf /Applications/Xcode.app
   sudo mv /tmp/Xcode.app /Applications/Xcode.app
   sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
   sudo xcodebuild -license accept
   sudo xcodebuild -runFirstLaunch
   git --version && xcodebuild -version && df -h /
   sudo rm -f /private/var/db/fleet-darwin-booted
   sudo shutdown -h now
   ```

6. On `tlamini`, reseal the stopped VM and remove the staging directory:

   ```sh
   sudo chown -R root:wheel "$stage/vms/fleet-darwin-xcode"
   sudo fleet-darwin-seal "$stage/vms/fleet-darwin-xcode"
   sudo rm -rf "$stage"
   ```

7. On `amd-ws`, start `sandboxvm-fleet-darwin.service` and confirm `git`,
   `xcodebuild`, and free disk space through a workspace dispatch:

   ```sh
   sudo systemctl start sandboxvm-fleet-darwin.service
   fleet dispatch fleet-darwin vertex      'Use bash to run "git --version && xcodebuild -version && df -h /" and reply with that output.'      --tools workspace
   ```

## Roll back

1. Drain active Fleet workers.
2. On `amd-ws`, set `fleet.host.darwinWorker` to `false` and rebuild.
3. On `tlamini`, set `fleet.tlaminiDarwinVm.enable` to `false` and deploy.
4. Remove what activation leaves behind. Stop the VM first:

   ```sh
   sudo launchctl bootout system/com.fleet.darwin.vm
   sudo rm -f /Library/LaunchDaemons/com.fleet.darwin.vm.plist
   sudo rm -f /etc/sudoers.d/fleet-darwin-vm
   for account in fleet-darwin-vmctl fleet-darwin-relay; do
     sudo dseditgroup -o edit -d "$account" -t user com.apple.access_ssh
     sudo dscl . -delete "/Users/$account"
   done
   ```

   `launchctl bootout` reports an error if no VM is loaded.

The base image stays in `stateDir`. Delete it yourself when you no longer need
it.
