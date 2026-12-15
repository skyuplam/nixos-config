# Windows sandbox VM

**Status: draft, never booted.** This evaluates on the NixOS host but has
not been tested end to end with a real Windows guest. The steps marked
**verify** are the likely failure points.

The host side is `../windows-guest.nix`. It runs Cloud Hypervisor directly
under systemd because microvm.nix only builds NixOS guests. It reuses the
bridge, the egress-only nftables policy (`../network.nix`) and the pinned SSH
host key staging (`../host-keys.nix`) from the Linux agent VM.

| Linux agent (`microvm@<name>`)       | Windows agent (`sandboxvm-<id>`)                        |
|--------------------------------------|---------------------------------------------------------|
| NixOS closure built by Nix           | Hand-prepared golden image (`golden.raw`)               |
| `/var`, `/work`, store overlay reset | Whole disk is a fresh reflink copy on every start       |
| Reset also on guest reboot           | **Not** reset on guest reboot; restart the unit instead |
| virtiofs `/input`, `~/.pi`, `~/.config/gcloud` | virtiofs drives `I:`, `P:` and `G:` (WinFsp + viofs) |
| sshd host key from read-only share   | Same, copied in by a boot task, share then unmounted    |

## 1. nix-secrets

Add a `sandboxvmWindows` attribute next to `sandboxvm`:

```nix
sandboxvmWindows = {
  name = "win-agent";            # hostname for ssh / known_hosts
  id = "win-agent";              # [a-z][a-z0-9-]{0,20}; unit and user names
  tap = "win-tap0";
  mac = "02:00:00:00:83:03";
  guestAddress = "192.168.83.3"; # inside sandboxvm.subnet
  vcpu = 4;
  memoryMiB = 8192;
  inputDir = "/home/<user>/sandbox/win-input";
  piDir = "/home/<user>/sandbox/win-pi"; # bare Git repo; NOT the Linux VM's piDir
  piOwnerUid = 1000;             # required: host UID that owns piDir (`id -u`)
  gcloudDir = "/home/<user>/.config/gcloud";
  sshHostPublicKey = "ssh-ed25519 AAAA... win-agent";
  # optional:
  # goldenImage = "/var/lib/sandboxvm/win-agent/golden.raw";
  # maxPhysBits = 39;
  # workDiskGiB = 64; # persistent NTFS W: disk (set to null to disable)
};
```

Then add the host private key to `secrets.yaml` as `<id>-ssh-host-key`
(e.g. `win-agent-ssh-host-key`). Generate a fresh ed25519 key for it and do
not reuse the Linux VM's key. The module refuses to evaluate with duplicate
taps, MACs, addresses, piDirs or host keys.

## 2. Build the golden image (once, with QEMU)

Cloud Hypervisor has no VGA, so install with QEMU and boot with CH only
afterwards (see [CH docs/windows.md]). Use a UEFI install, a raw image and
virtio disk/net.

`sandboxvm-win-install` (`./install-vm.nix`, installed on amd-ws) runs QEMU
as your user, so you don't need sudo or X11 access for root. It adds what
Windows 11 Setup checks for: swtpm TPM 2.0, and Secure Boot OVMF with the
Microsoft keys enrolled. It needs the `kvm` group, which amd-ws adds.
Log out and back in after switching.

```sh
mkdir -p ~/qemu/windows-11/build
sandboxvm-win-install --image ~/qemu/windows-11/build/golden.raw \
  --iso ~/qemu/windows-11/windows-11.iso \
  --virtio-iso ~/qemu/windows-11/virtio-win.iso \
  --mac 02:00:00:00:83:03 \
  --size 64G --cpus 8 --mem 16G
```

The UEFI vars (`golden.raw.vars.fd`) and TPM state (`golden.raw.tpm/`)
sit next to the image. Keep them until the golden image is done; rerun
without `--iso` to boot from disk. Pass `--clipboard` once
`virtio-win-guest-tools` (which includes `vioserial` and the SPICE vdagent)
is installed in the guest to enable host/guest copy-paste in QEMU's GTK
window. CH uses neither UEFI vars/TPM nor vdagent, so BitLocker/device
encryption must stay **off** in the guest, or the image won't boot
under CH. Press a key at "Press any key to boot from CD".

Load `viostor` from the virtio-win ISO during setup. Once Windows is
installed:

1. Install the virtio-win guest tools (NetKVM, viostor, viofs, VirtIO-FS
   service), [WinFsp] ("Core"), Git for Windows, Node.js LTS, Google Cloud
   CLI (`gcloud`, installed for all users / on machine `PATH`) and pi
   (`npm install -g ...`). Download them from their official publishers and
   check signatures.
2. Copy `provision.ps1` into the guest and run it in an elevated PowerShell:

   ```powershell
   .\provision.ps1 -GuestAddress 192.168.83.3 -PrefixLength 24 `
     -HostAddress 192.168.83.1 -MacAddress 02:00:00:00:83:03 `
     -AgentAuthorizedKey 'ssh-ed25519 AAAA... you@host' `
     -PinnedHostPublicKey 'ssh-ed25519 AAAA... win-agent' `
     -HostOwnerUid 1000 -HostOwnerGid 100
   ```

   `HostOwnerUid/Gid` set the host owner of files the guest creates in
   `inputDir`. Use your host user's uid/gid. The script creates a
   non-administrator `pi-agent` account (override with `-AgentUser`), which
   must be distinct from the initial administrator account you created during
   Windows Setup.
3. Activate/license Windows. Don't put a product key in any Nix file,
   because the store is world-readable.
4. Shut down (not reboot), then install the image and lock it down. The
   copy must land on the `/var/lib/sandboxvm` filesystem:

   ```sh
   sudo cp --sparse=always ~/qemu/windows-11/build/golden.raw \
     /var/lib/sandboxvm/win-agent/golden.raw
   sudo chown root:root /var/lib/sandboxvm/win-agent/golden.raw
   sudo chmod 0400 /var/lib/sandboxvm/win-agent/golden.raw
   ```

The image must stay on the same btrfs/XFS filesystem as
`/var/lib/sandboxvm`. Each start uses `cp --reflink=always` and fails
rather than doing a full copy.

To update the image, boot a copy with QEMU, change it, shut it down and
replace `golden.raw` atomically.

## 3. Use

```sh
sudo systemctl start sandboxvm-win-agent
ssh pi-agent@win-agent       # host key is pinned; any mismatch is fatal
sudo systemctl stop sandboxvm-win-agent   # ACPI shutdown, C: discarded (W: persists)
```

### Persistent workspace disk (`W:`)

By default (`workDiskGiB = 64`), the VM attaches a persistent sparse NTFS disk
at `/var/lib/sandboxvm/<id>/work.raw` (serial `sandboxvm-work`), mounted as
`W:` (`PI_CODING_AGENT_DIR=W:\.pi\agent`, `CARGO_HOME=W:\.cargo`,
`RUSTUP_HOME=W:\.rustup`, `YARN_CACHE_FOLDER=W:\.yarn-cache`). Repos live natively on `W:` with real NTFS
symlinks, while `C:` still resets from `golden.raw` on every start. The boot task
sets a protected ACL on the volume root `W:\` (inheritable `FullControl` for
`SYSTEM` and `Administrators`, only `Modify` for `pi-agent`, so the agent cannot
change the root's permissions or owner; no `BUILTIN\Users`) only when it formats
an empty `RAW` disk. On every
later boot it verifies the `W:\` root read-only and fails closed, leaving
`sshd` stopped (see `C:\ProgramData\sandboxvm\boot.log`), if the root is not
owned by `SYSTEM` or `BUILTIN\Administrators` (a freshly formatted `W:\` is owned
by `Administrators`), if its ACL is not protected, has any `Deny` rule or a rule
that is not inherited by both containers and objects, lacks `FullControl` for
`SYSTEM` or `Administrators` or `Modify` for the current `pi-agent` SID, grants
`pi-agent` `ChangePermissions` or `TakeOwnership` (for example `FullControl`),
or grants anyone else (for example `BUILTIN\Users` or a stale `pi-agent` SID). It
never opens anything under `W:\` as `SYSTEM` on an existing disk.

Rebuilding `golden.raw` gives `pi-agent` a new SID, and a `W:` disk created by an
older version of this setup may still grant `BUILTIN\Users`. In both cases the
existing `W:` no longer matches and boot refuses to start `sshd`. The supported
path is a fresh private `W:`: discard the old one, re-clone from `/p`, reinstall
packages and re-authenticate.

```fish
sudo systemctl stop sandboxvm-win-agent
sudo sandboxvm-win-reset-work --snapshot win-agent
```

There is no in-place repair: re-owning or re-ACL-ing an existing `W:` would mean
an Administrator walking content the guest controlled.

### Pi config via a bare Git repo (`P:` -> `W:\.pi`)

`piDir` is a bare Git repository mounted read-only at `P:` (`/p`). The guest
clones it into the writable `W:\.pi` (`/w/.pi`) and pulls updates with Git, so
no sync script is needed. Operator constraints:

- `piDir` is a real host directory owned by you: no symlink in any path
  component, distinct from every other VM's `piDir`, and disjoint (including
  across symlinks and bind mounts) from every guest-writable directory
  (`inputDir`, Linux `piDir`) and every other export. (VMs may share the exact
  same `inputDir`, never nested; `piDir`, `gcloudDir` and host keys stay
  isolated.)
- It holds no on-disk symlinks and no hard-linked files (`st_nlink > 1`). Pushes
  into a bare repo create neither; never populate it with `git clone --local`
  (use `--no-hardlinks`).
- It is exclusively yours: every ancestor directory is owned by you or root and
  not group- or other-writable (a root-owned sticky directory such as `/tmp` is
  accepted), and so are the repository and every file in it. It is also
  disjoint from every other read-only share (`gcloudDir`, `hostKeyShareDir`,
  other VMs' `piDir`), configured or currently exported by a running
  `virtiofsd` (`sandboxvm-win-check-pi` ignores only this VM's own running `pi`
  daemon, so it also works while the VM is up).
- No export may be, or contain, an OverlayFS mount.
- Before any Git command touches it, run
  `sudo sandboxvm-win-check-pi win-agent $dest` (below, with `$dest` the very
  path Git then uses): it requires `$dest` to be exactly the VM's configured
  `piDir`, applies the host isolation guard to it and requires you to own it
  exclusively (ownership and permissions of the ancestors and of the tree).
  Each `virtiofsd` unit repeats the guard at start-up and then pins the
  validated directory for the daemon (a mount nested below the export is
  refused, as the pinning bind mount would mask it). The `pi` unit also
  passes `--require-exclusive-owner <piOwnerUid>` on every start, so ancestor
  and tree ownership is enforced for the configured `piOwnerUid` even when
  nobody runs `sandboxvm-win-check-pi`. Evaluation fails without `piOwnerUid`.
  `sandboxvm-win-check-pi` enforces the same UID: it refuses a numeric
  `SUDO_UID` that differs from `piOwnerUid` (and an empty or non-numeric one),
  and with `SUDO_UID` unset it still requires `piDir` to belong to `piOwnerUid`.

The checks, locking and pinning are documented in `../share-isolation.nix` and
`../check-share-isolation.sh`.

Host setup (once). The config repo is rooted at `.pi`, so it contains
`agent/...`, matching `PI_CODING_AGENT_DIR=W:\.pi\agent`. Push from a
dedicated, clean config-only repo (here `~/pi-config`), not from your live
`~/.pi` history: `git push` exports every reachable commit, and `.gitignore`
does not strip credentials or sessions that were committed earlier. Scan the
`~/pi-config` history with a secret scanner on **every** publication, not only
the first (see below). If `~/sandbox/win-pi` previously held the old plain
`agent/` directory, move or remove it before running this block.
`sandboxvm-win-check-pi` runs the host isolation guard (no symlink ancestors, no
overlap with configured or live guest-writable or other read-only shares, no
overlay, no on-disk symlinks or hard links, exclusive ownership) on the
directory you just created, so nothing reads
`~/sandbox/win-pi/config` (`git init`, `git config`, `receive-pack`) before it
has passed.

```fish
set -l dest "$HOME/sandbox/win-pi"
mkdir -p -- "$HOME/sandbox"
and mkdir -m 0700 -- $dest
and test -O $dest
and sudo sandboxvm-win-check-pi win-agent $dest
and git init --bare -b main $dest
and git -C $dest config core.hooksPath /dev/null
and git -C $dest config core.sharedRepository false
and git -C $dest config receive.unpackLimit 1
and git -C $dest config gc.autoPackLimit 8
```

`core.sharedRepository false` pins Git's default permissions, so a global
`core.sharedRepository` setting can never make the repository group-writable
(which `sandboxvm-win-check-pi` refuses). `receive.unpackLimit 1` keeps host pushes stored as packs on `P:` from the
first push, which avoids reading many loose objects over the uncached `P:`.
`gc.autoPackLimit 8` makes Git consolidate packs automatically before many
`.pack`/`.idx` pairs accumulate on the uncached `P:`, where every extra pack
costs extra reads on each guest `fetch`. `core.hooksPath /dev/null` disables
server-side receive hooks in the bare repo, so a push can never run a script
stored there.

Keep runtime state and credentials (`agent/auth.json`, `agent/trust.json`,
`agent/models.json`, `agent/sessions/`, `agent/git/`, `agent/npm/`,
`agent/state/`) out of the repo. `agent/models.json` is excluded because Pi
supports literal API keys and authentication headers in it. Guests can read
everything under `P:`, so audit the source repo **before** pushing. The audit below pins the commit to publish (`$tip`), so a
commit that lands concurrently is never pushed unaudited. It passes
`--no-replace-objects` to every Git command, so `refs/replace/*` cannot hide a
forbidden path. It scans the whole history reachable from `$tip` in one
`rev-list | diff-tree --stdin | grep` pipeline (`diff-tree -m --root` lists the
paths changed by every commit, including merges and the root commit). Paths are
NUL-delimited and matched case-insensitively; a bare `agent` entry is rejected
too, since it would collide with the runtime directory. One fail-closed block
binds all four gates to the same pinned `$tip`: (1) `$dest` (`~/sandbox/win-pi`)
is owned by you and passes `sudo sandboxvm-win-check-pi win-agent $dest` before
any Git command runs against it. The same `$dest` is used for `test -O`, the
check and the push, and the check fails unless it is exactly the configured
`piDir`. It is the host isolation guard (no symlink component, no on-disk
symlink or hard link, exclusive ownership, so `receive-pack` never reads
`$dest/config` or follows a symlinked `hooks/` from a tree the guest could
reach); (2) the pathname audit
(`git` stages must exit 0 and `grep` must exit exactly 1); (3) a content secret
scan of all history reachable from `$tip` (`gitleaks` must exit 0: a finding, an
error or a missing `gitleaks` all refuse). `gitleaks` is the version pinned by
this flake (`flake.lock`). The scan ignores everything the repository itself
could use to hide a secret: it uses a trusted temporary config file passed with
`--config` (the default rules only), which takes precedence over
`GITLEAKS_CONFIG` and the source-controlled `.gitleaks.toml`,
ignores `.gitleaksignore` and inline `gitleaks:allow` comments, ignores replace
refs (`GIT_NO_REPLACE_OBJECTS=1`) and scans merge commits too (`-m`, so a secret
that exists only in a merge result is found); (4) the push of exactly `$tip`,
with `--receive-pack` forcing `core.hooksPath=/dev/null` so no hook in `$dest`
can run even if the `core.hooksPath` setting above was forgotten. The push (and
the check before it) runs with a sanitized Git environment (`$clean_git`, used
for **every** `git` command of the block, so the audit and the push read the
same repository and object store: `GIT_CONFIG_NOSYSTEM=1`,
`GIT_CONFIG_GLOBAL=/dev/null`, `GIT_ALLOW_PROTOCOL=file`; `GIT_CONFIG`,
`GIT_CONFIG_SYSTEM`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_COUNT`, `GIT_DIR`,
`GIT_WORK_TREE`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES` and
`GIT_COMMON_DIR` unset; the same environment applies to `gitleaks`), and it
refuses a shallow repository (`rev-parse --is-shallow-repository` must print
`false`) or one with an `info/grafts` file before anything is scanned or
pushed, because either can hide history that the audit below would then never
see. No system, global or environment
`url.*.insteadOf`/`url.*.pushInsteadOf` rule can redirect the push away from the
validated `$dest`, and an inherited `GIT_ALLOW_PROTOCOL` cannot permit another
transport. Rules in the repository's own (or an included) config are visible to
the check, which reads every config scope the push reads (`config --includes
--list` under `$clean_git`: the repository-local config plus, with
`extensions.worktreeConfig=true`, `config.worktree`, plus included files) and
refuses, case-insensitively, any `url.*.insteadOf` or `url.*.pushInsteadOf`
entry before anything is pushed. The push itself adds `--recurse-submodules=no`
(a repository-local `push.recurseSubmodules` setting cannot push submodule
repositories nobody audited) and is limited to local file transport
(`-c protocol.allow=never -c protocol.file.allow=always`, with
`GIT_ALLOW_PROTOCOL=file` above), so no config value (such as a
`protocol.<scheme>.allow=always`) can turn it into a network push.

```fish
begin
  set -l dest "$HOME/sandbox/win-pi"
  test -O $dest
  and sudo sandboxvm-win-check-pi win-agent $dest
  and set -l src ~/pi-config
  and set -l clean_env env -u GIT_DIR -u GIT_WORK_TREE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_COMMON_DIR -u GIT_CONFIG -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
  and set -l clean_git $clean_env git
  and set -l shallow ($clean_git -C $src rev-parse --is-shallow-repository)
  and test "$shallow" = false
  and set -l grafts ($clean_git -C $src rev-parse --path-format=absolute --git-path info/grafts)
  and test -n "$grafts"
  and test ! -e "$grafts"
  and test ! -L "$grafts"
  and set -l tip ($clean_git -C $src --no-replace-objects rev-parse --verify 'HEAD^{commit}')
  and set -l git_dir ($clean_git -C $src --no-replace-objects rev-parse --absolute-git-dir)
  and test ! -e "$git_dir/.gitleaksignore"
  and test ! -L "$git_dir/.gitleaksignore"
  and begin
    $clean_git -C $src --no-replace-objects config --includes --list \
      | grep -q -iE '^url\..*\.(push)?insteadof='
    set -l rc $pipestatus
    test "$rc[1]" = 0 -a "$rc[2]" = 1
  end
  and begin
    $clean_git -C $src --no-replace-objects rev-list $tip \
      | $clean_git -C $src --no-replace-objects diff-tree --stdin --root -r -m --no-renames --name-only -z --no-commit-id \
      | grep -z -q -iE '^(agent|agent/(auth\.json|trust\.json|models\.json|sessions|git|npm|state)(/.*)?)$'
    set -l rc $pipestatus
    test "$rc[1]" = 0 -a "$rc[2]" = 0 -a "$rc[3]" = 1
  end
  and set -l work (mktemp -d)
  and begin
    set -l cfg $work/gitleaks.toml
    set -l lf $work/lf
    set -l objects $work/objects
    set -l sizes $work/sizes
    set -l blob_dir $work/blobs
    mkdir -m 0700 -- $blob_dir
    and touch $sizes
    and printf '\n' > $lf
    and printf '[extend]\nuseDefault = true\n' > $cfg
    and begin
      $clean_git -C $src --no-replace-objects rev-list --objects $tip \
        | awk '{ print $1 }' \
        | $clean_git -C $src --no-replace-objects cat-file --batch-check='%(objecttype) %(objectsize) %(objectname)' \
        | awk -v sizes=$sizes '$1 == "blob" { if ($2 + 0 > 1048576 || ++count > 4096 || (total += $2) > 33554432) big = 1; else { print $3; print $3, $2 > sizes } } END { exit big }' > $objects
      set -l rc $pipestatus
      test "$rc" = "0 0 0 0"
    end
    and begin
      # Validate each header against the audited list, in order, before
      # anything is written under $blob_dir, and enforce the whole
      # `cat-file --batch` framing: exactly one LF after each body, exactly
      # the audited number of records, and nothing after the last one.
      set -l expected (cat $sizes)
      set -l total (count $expected)
      $clean_git -C $src --no-replace-objects cat-file --batch < $objects \
        | begin
          set -l i 0
          set -l bad 0
          while test $i -lt $total
            set i (math $i + 1)
            read -l oid type size
            and set -l want (string split ' ' -- $expected[$i])
            and test "$type" = blob -a "$oid" = "$want[1]" -a "$size" = "$want[2]"
            and string match -qr '^[0-9]+$' -- $size
            and head -c $size > $blob_dir/$oid
            and begin
              head -c 1 | cmp -s - $lf
              set -l sep_rc $pipestatus
              test "$sep_rc" = "0 0"
            end
            or set bad 1
            test $bad = 0
            or break
          end
          test $bad = 0
          and begin
            head -c 1 | cmp -s - /dev/null
            set -l eof_rc $pipestatus
            test "$eof_rc" = "0 0"
          end
        end
      set -l rc $pipestatus
      test "$rc[1]" = 0 -a "$rc[2]" = 0
    end
    and begin
      find $blob_dir -type f -printf '%f %s\n' | sort > $work/stored
      and sort $sizes | cmp -s - $work/stored
    end
    and $clean_env GIT_NO_REPLACE_OBJECTS=1 gitleaks git --no-banner --redact --ignore-gitleaks-allow --config $cfg --gitleaks-ignore-path /dev/null --log-opts "-m $tip" $git_dir
    and $clean_env gitleaks dir --no-banner --redact --ignore-gitleaks-allow --config $cfg --gitleaks-ignore-path /dev/null --max-target-megabytes 2 $blob_dir
    set -l scan_rc $status
    rm -rf -- $work
    test $scan_rc -eq 0
  end
  and $clean_git -C $src --no-replace-objects -c protocol.allow=never -c protocol.file.allow=always \
    push --no-follow-tags --recurse-submodules=no \
    --receive-pack='git -c core.hooksPath=/dev/null receive-pack' $dest "$tip:refs/heads/main"
end
```

Run this whole block before **every** publication (not only the first push,
and including each force-push). The path audit cannot see a credential inside
an allowed file such as `agent/settings.json`, which is why the content scan
sits in the same block, and every published commit stays readable to guests on
`P:`.

`gitleaks` scans `$git_dir` (the repository's `.git` directory) rather than the
working tree, so it never reads a source-controlled `.gitleaksignore` there
(`--gitleaks-ignore-path /dev/null` alone does not stop that); the block also
refuses if a `.gitleaksignore` exists inside `$git_dir`.

`gitleaks git` covers commit metadata and the diffs Git produces, but Git skips
the content of files it classifies as binary (including through
`.gitattributes`). So the block also writes every reachable blob (`rev-list
--objects`, one `cat-file --batch` stream split into per-blob files) into a
private `0700` temporary directory and runs `gitleaks dir` over those raw
bytes, which catches a secret hidden in a binary-classified file. It refuses,
fail-closed, when any reachable blob is larger than 1 MiB (`1048576` bytes), the
reachable blobs total more than 32 MiB (`33554432` bytes) or there are more than
`4096` of them, which bounds the disk written and the number of files, and sets
the scanner's own size limit above the per-blob cap, so no blob is skipped by it
(`--max-target-megabytes 2`). Streaming through one `git cat-file --batch`
process (instead of one `git cat-file blob` per object) keeps the number of Git
processes constant. Each `<oid> <type> <size>` header of that stream is checked
against the audited list (a `blob` with exactly the next audited object name and
size) before any file is written, each body must be followed by exactly one LF,
the stream must end right after the last audited record (no extra byte or
record), and both `git cat-file` and the reader must exit 0, including each
one-byte `head` probe of the separator and of the final end of stream (a
failing `head` refuses even when it prints nothing). The stored file
names and sizes are compared with the audited list again before scanning, so a
truncated, reordered, padded or unexpected stream refuses. The temporary files are removed before deciding.

`--no-follow-tags` is required: the host Git config sets `push.followTags =
true`, which would otherwise also push annotated tags that the audit above
never scanned. For a deliberate non-fast-forward history rewrite, run the same
single block (all four gates, same pinned `$tip`) and only add
`--force-with-lease` to its final `push` command.

If a credential was ever pushed to `~/sandbox/win-pi`, treat it as compromised:
**rotate it first**, then purge the history from `~/pi-config` and recreate the
bare repo (or run `git -C ~/sandbox/win-pi gc --prune=now` after removing the
refs that reach it): guests can read unreachable objects on `P:` too. Existing
guest clones keep their copy of the objects; the host-side GC does not affect
them, so rotation is what protects you.

Fresh guest clone, once, in Git Bash as `pi-agent`. The directory is created
and locked down **before** `git clone` writes anything into it:

```sh
(
  set -u
  mkdir /w/.pi || exit 1
  MSYS_NO_PATHCONV=1 icacls.exe 'W:\.pi' /inheritance:r /grant:r "${USERNAME}:(OI)(CI)F" 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' >/dev/null || exit 1
  git clone --no-local -c core.autocrlf=false /p /w/.pi || exit 1
)
```

`W:\` itself is private to `pi-agent` (`Modify` only), `SYSTEM` and
`Administrators` (`FullControl`); the boot
task gives the volume root no `BUILTIN\Users` access and refuses to start `sshd` if
that changes (see above for the effect of a `golden.raw` rebuild). Plain `mkdir` (no `-p`) fails if the
directory already exists, so a directory pre-created by another account is
never reused. The `icacls` line gives `W:\.pi` a private NTFS DACL (inheritance
removed; only `pi-agent`, `SYSTEM` and `Administrators`) while it is still
empty, so other guest accounts in `BUILTIN\Users` can never read
`agent\auth.json` or tamper with Pi configuration that `pi` executes, even
briefly. `MSYS_NO_PATHCONV=1` keeps Git Bash from rewriting the `W:\.pi`
argument.

`--no-local` avoids the local-clone walk over the `objects/00`..`ff`
directories on the uncached `P:` and writes a single packfile on `W:`
(`receive.unpackLimit 1` on the host keeps `P:` packed). `-c core.autocrlf=false`
keeps LF line endings for scripts. Git Bash translates `/p` to `P:/`, so
`origin` also works from PowerShell.

Updating after each host push (then restart `pi`):

```sh
git -C /w/.pi fetch origin && git -C /w/.pi merge --ff-only --no-overwrite-ignore '@{u}'
```

`--ff-only` refuses divergent history. `--no-overwrite-ignore` refuses to
overwrite ignored local runtime files even if an incoming commit accidentally
tracks them. If the merge fails because a tracked file (such as
`agent/settings.json`) was edited locally, inspect `git -C /w/.pi status` and
`git -C /w/.pi diff`, then `git -C /w/.pi stash` or
`git -C /w/.pi checkout -- agent/settings.json` and re-run the merge.

Upgrading from an older `W:` disk whose root was writable by `BUILTIN\Users` (the
legacy `robocopy` mirror) is **not** a recovery. A standard guest user with that
access could have planted packages, `git/` or `npm/` content, a `trust.json` or
`auth.json`, or explicit child ACLs that survive any later root ACL change, so
copy nothing (not `git/`, `npm/`, `trust.json` or `auth.json`) from such a disk
into a private clone. Stop the VM, reset `W:` to a fresh private disk, boot,
run the fresh guest clone recipe above, reinstall the Pi packages, and
authenticate again. If any untrusted guest account ever had access to the old
`W:`, **rotate** every credential that was stored on it:

```sh
sudo systemctl stop sandboxvm-win-agent
sudo sandboxvm-win-reset-work --snapshot win-agent
sudo systemctl start sandboxvm-win-agent
```

Recovery after a deliberate host force-push (non-fast-forward history rewrite,
where the merge above refuses to proceed) applies only to an **already-private**
`W:\.pi`: one created on a private `W:` disk where `BUILTIN\Users` never had
access (the fresh clone recipe above), and still showing the private ACL checked
under "Verify first". Treat that `W:\.pi` as untrusted for Git metadata and
configuration anyway: never run `git init` or `git checkout -f` in it, and never
`reset --hard` (it can overwrite ignored credentials or state if the new history
tracks them). Instead stage a fresh clone in `/w/.pi.new`, validate it, copy the
runtime state into it, and only then swap it in. **Stop `pi` and every other process
using `/w/.pi` first**, so that live session or credential writes cannot race
with the `cp -a` below. `/w/.pi` is never modified if any step before the swap
fails, so nothing is split or lost midway (a failed run leaves `/w/.pi.new`;
remove it with `rm -rf -- /w/.pi.new` before retrying). The staging directory
is created with plain `mkdir` and given the private DACL **before** `git clone`
and before any credential is copied into it. Because `W:\` is itself private to
`pi-agent` (`Modify`), `SYSTEM` and `Administrators`, no other non-admin account can claim
the swap names or tamper with the staging and clone directories. The old
directory is kept as the backup `/w/.pi.old` (it holds any other local edits you
did not copy); remove it yourself once you have checked the new one. The block refuses to run if a leftover `/w/.pi.new` or
`/w/.pi.old` exists, if `/w/.pi` or `/w/.pi/agent` is a symlink or junction, if
the cloned `agent` is a symlink, if the cloned tree tracks a runtime or
credential path (`--no-replace-objects` so replace refs cannot hide one), or if
any runtime state entry is a symlink or junction:

```sh
(
  set -u
  protected_re='^(agent|agent/(auth\.json|trust\.json|models\.json|sessions|git|npm|state)(/.*)?)$'
  for p in /w/.pi.new /w/.pi.old; do
    if [ -e "$p" ] || [ -L "$p" ]; then
      echo "refusing: remove leftover $p first" >&2
      exit 1
    fi
  done
  if [ ! -d /w/.pi ] || [ -L /w/.pi ] || [ -L /w/.pi/agent ]; then
    echo "refusing: /w/.pi is missing, or it or /w/.pi/agent is a symlink/junction" >&2
    exit 1
  fi
  mkdir /w/.pi.new || exit 1
  MSYS_NO_PATHCONV=1 icacls.exe 'W:\.pi.new' /inheritance:r /grant:r "${USERNAME}:(OI)(CI)F" 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' >/dev/null || exit 1
  git clone --no-local -c core.autocrlf=false /p /w/.pi.new || exit 1
  if [ -L /w/.pi.new/agent ]; then
    echo "refusing: cloned agent path is a symlink" >&2
    exit 1
  fi
  tmp=$(mktemp) || exit 1
  trap 'rm -f -- "$tmp"' EXIT
  git -C /w/.pi.new --no-replace-objects ls-tree -r -z --name-only HEAD > "$tmp" || exit 1
  rc=0
  grep -z -q -iE "$protected_re" "$tmp" || rc=$?
  [ "$rc" -eq 1 ] || { echo "refusing: fresh clone tracks protected runtime paths (/w/.pi untouched)" >&2; exit 1; }
  mkdir -p -- /w/.pi.new/agent || exit 1
  set -- auth.json trust.json models.json sessions git npm state
  for n in "$@"; do
    if [ -L "/w/.pi/agent/$n" ]; then
      echo "refusing: /w/.pi/agent/$n is a symlink/junction (/w/.pi untouched)" >&2
      exit 1
    fi
    if [ -e "/w/.pi.new/agent/$n" ] || [ -L "/w/.pi.new/agent/$n" ]; then
      echo "refusing: /w/.pi.new/agent/$n exists in fresh clone (/w/.pi untouched)" >&2
      exit 1
    fi
  done
  for n in "$@"; do
    if [ -e "/w/.pi/agent/$n" ]; then
      cp -a -- "/w/.pi/agent/$n" "/w/.pi.new/agent/$n" || exit 1
    fi
  done
  mv -- /w/.pi /w/.pi.old || exit 1
  if ! mv -- /w/.pi.new /w/.pi; then mv -- /w/.pi.old /w/.pi; exit 1; fi
)
```

Start `pi` and check that it works (sessions and login are intact), then
discard the backup explicitly:

```sh
rm -rf -- /w/.pi.old
```

If the swap was interrupted between the two renames, run
`mv -- /w/.pi.old /w/.pi` to restore the original, or
`mv -- /w/.pi.new /w/.pi` to complete the swap.

### Git config on W:

`pi-agent` keeps its global Git config on `W:` so it survives `golden.raw`
resets. Copy only the three tracked files from `users/terrencelam/config/git/`.
Do not copy `~/.config/git`: it can hold an untracked `user.gitconfig` and
credentials. GPG signing keys and Git credentials stay on the host.

Create the directory as `pi-agent`. New directories under `W:\` inherit its private ACL.

```fish
ssh pi-agent@win-agent 'mkdir -p /w/.config/git'
```

Copy the files from the host.

```fish
scp users/terrencelam/config/git/{config,ignore,tokyonight_storm.gitconfig} \
  'pi-agent@win-agent:W:/.config/git/'
```

In Git Bash as `pi-agent`, write `W:\.config\git\windows.gitconfig`. It includes
the copied `config` and overrides the settings that do not work in the guest.

```sh
cat > /w/.config/git/windows.gitconfig <<'EOF'
[include]
  path = ./config

[commit]
  gpgSign = false

[tag]
  gpgSign = false

[core]
  excludesFile = W:/.config/git/ignore
  pager = less -FRX

[interactive]
  diffFilter =
EOF
```

`core.excludesFile` uses an absolute path with forward slashes. Git resolves a
relative `core.excludesFile` against the working directory, not the config
file, and backslashes act as escapes in a Git config file.

Interactive Git Bash shells of `pi-agent` export
`GIT_CONFIG_GLOBAL='W:\.config\git\windows.gitconfig'` through
`/etc/profile.d/99-sandboxvm.sh`, and child processes such as `pi` inherit it.
`provision.ps1` installs this hook, so the export works only on a `golden.raw`
built with it. The hook exports nothing when `GIT_CONFIG_GLOBAL` is already set,
when the account is not `pi-agent`, or when `windows.gitconfig` or any parent
directory is missing or a symlink.

Non-interactive SSH commands, and shells on a `golden.raw` built without the
hook, do not run the hook. Export the variable yourself:

```fish
ssh pi-agent@win-agent \
  "GIT_CONFIG_GLOBAL='W:\\.config\\git\\windows.gitconfig' git config --global --list"
```

Security boundaries:

- `provision.ps1` does not set `GIT_CONFIG_GLOBAL` at `Machine` scope. `SYSTEM`
  and `Administrator` must never read files on `W:\` that the guest can write.
- `provision.ps1` still refuses system-level Git `include` and `includeIf`
  directives.
- `pi-agent` can write `W:\.config\git`, so the agent can edit its own global
  Git config during a session.

### Mutagen sync

To sync a host repo two-way into `W:` over the existing pinned SSH channel
(use a Windows drive path like `W:/aquila`, not MSYS `/w/aquila`, because
Mutagen's remote agent is a native Windows binary):

```fish
mutagen sync create \
  --name=win-aquila \
  --sync-mode=two-way-resolved \
  --symlink-mode=portable \
  --ignore-vcs \
  --ignore='node_modules' \
  --ignore='target' \
  --ignore='dist' \
  --ignore='build' \
  --ignore='.turbo' \
  --ignore='.cache' \
  --ignore='.yarn/cache' \
  --ignore='.yarn/unplugged' \
  --ignore='.yarn/install-state.gz' \
  --ignore='.pnp.cjs' \
  --ignore='.pnp.loader.mjs' \
  --ignore='*.log' \
  ~/sandbox/win-input/aquila \
  'pi-agent@win-agent:W:/aquila'
```

To reset `W:` back to an empty disk while the VM is stopped:

```fish
sudo sandboxvm-win-reset-work --snapshot win-agent
```

Serial console (SAC, for when SSH does not come up):

```sh
sudo socat -,raw,echo=0 UNIX-CONNECT:/run/sandboxvm-win-agent/serial.sock
```

The guest boot task logs to `C:\ProgramData\sandboxvm\boot.log`. On any
failure it leaves sshd stopped.

## Verify first

- **Automated host-side checks.** Run
  `bash machines/sandboxvm/windows/test-pi-bare-repo.sh`. It covers the Nix
  assertions, the runtime `sandboxvm-check-share-isolation` guard, `provision.ps1` and
  `99-sandboxvm.sh` invariants, and the bare-Git workflows. Mount and
  bind-mount aliasing is simulated through injected `findmnt` output (real bind
  mounts need root). The `safe.directory` logic and the workspace ACL logic
  (`test-workspace-acl.ps1`) execute only under `pwsh`; without it the test falls
  back to static `provision.ps1` checks, and `REQUIRE_PWSH=1` enforces
  execution instead. Neither runs on Windows, so on-guest verification remains
  required: this does not replace the on-guest checks below.
- **CH and Windows virtiofs.** viofs is documented for QEMU/libvirt. CH
  exposes the same vhost-user-fs device, but this combination is untested.
- **Reading the host key over virtiofs.** The staged key is `0400 root` on
  the host. If the guest cannot read `K:\ssh_host_ed25519_key`, the boot
  task fails closed. Check how viofs maps the owner. Do not loosen the
  host-side mode without re-checking who in the guest can read the share
  before it is unmounted.
- **virtiofsd hardening.** The units add systemd sandboxing on top of
  virtiofsd's own namespace sandbox. If virtiofsd fails to start, check the
  journal before relaxing anything.
- **`max_phys_bits`.** CH's docs say Windows may need `39` on hosts with
  wider physical address spaces.
- **Private `W:\`, a child of it and `W:\.pi`.** After the first boot with a
  workspace disk, after a fresh clone and after the staged recovery,
  `icacls 'W:\'`, `icacls` on a non-protected child directory of `W:\` (for
  example `W:\.cargo` or a workspace repo) and `icacls 'W:\.pi'` must each list
  only `pi-agent`, `SYSTEM` and `BUILTIN\Administrators`, with no
  `BUILTIN\Users` entry (`S-1-5-32-545`); on `W:\` itself `pi-agent` has `(M)`
  (never `(F)`), `SYSTEM` and `Administrators` have `(F)`. The child shows inherited (`(I)`)
  entries; `W:\.pi` (inheritance removed) shows none. After a `golden.raw`
  rebuild, boot must fail closed (no `sshd`) until `W:` is reset with
  `sudo sandboxvm-win-reset-work --snapshot win-agent`; then check that `W:\`
  is owned by `Administrators` and `W:\.pi` lists the current `pi-agent` SID
  and is owned by `pi-agent`. Boot must also refuse an existing `W:\` owned by
  any other account.
- **Fresh and legacy `W:\`.** On a real VM, a fresh boot (new, empty workspace
  disk) must give `W:\` exactly the private DACL (`SYSTEM` and
  `BUILTIN\Administrators` with `FullControl`, `pi-agent` with `Modify` only, no
  `BUILTIN\Users`), and an existing `W:` disk whose root grants `BUILTIN\Users`
  or gives `pi-agent` `FullControl` must be refused with `sshd` stopped and `W:`
  left unmodified.
- **Git over `P:` (`cache = "never"`).** On a real Windows guest, verify that
  `git config --system --get-all safe.directory` lists only `I:/*` and `P:/`
  (idempotent across re-runs, and another Everyone-owned repo on `C:` still
  fails the ownership check), that writes and pushes to `/p` fail read-only,
  that cloned shell scripts keep LF line endings, and that WinFsp supports Git
  `mmap` with `cache = "never"` (compare `../nixos-guest.nix`). If WinFsp
  rejects `mmap`, switch the `pi` share to `cache = "auto"`.

## Known limitations

- A guest-initiated reboot keeps the disk. Only restarting the unit
  restores the golden image. On Server SKUs only Administrators can reboot.
- No TPM and no display under CH (the TPM exists only in the QEMU install
  VM). RDP is not enabled, and SSH forwarding is
  disabled in the provided sshd_config.
- Anything in the golden image (installed tools, cached credentials) is in
  every session. Never sign in to personal accounts while preparing it.

[CH docs/windows.md]: https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/windows.md
[WinFsp]: https://winfsp.dev/
