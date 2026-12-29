import contextlib
import hashlib
import json
import os
import pathlib
import re
import selectors
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

SOURCE = pathlib.Path(sys.argv[1])
MANIFESTS = json.loads(pathlib.Path(sys.argv[2]).read_text())
HELPERS = json.loads(pathlib.Path(sys.argv[3]).read_text())
TOOLS = pathlib.Path(sys.argv[4])
OPENSSH = pathlib.Path(sys.argv[5])
PERL = sys.argv[6]
OPENSSL = sys.argv[7]
WORKSPACE_BUILDS = json.loads(pathlib.Path(sys.argv[8]).read_text())
STATE = "/var/lib/fleet-darwin"
CUSTOM_STATE = "/var/lib/fleet-darwin-alt"
GUEST = MANIFESTS[0]["guestUser"]
FIXTURE_KEY = b"DISPOSABLE FIXTURE: OPENSSH PRIVATE KEY (not a key)\n"


def artifact_reference(text, name):
    path, = set(re.findall(r"/nix/store/[a-z0-9]{32}-" + name + r"(?=[\s\"']|$)", text))
    return pathlib.Path(path)


class Case:
    def __init__(self, base, label, *, state=STATE, vm_user="fleet-vm"):
        self.root = base / label
        self.root.mkdir()
        self.state = self.root / state.lstrip("/")
        self.logical_state = state
        self.env = dict(os.environ, DARWIN_TEST_CASE=label, DARWIN_TEST_ROOT=str(self.root),
                        FLEET_TEST_PATH=f"{TOOLS}/bin:{OPENSSH}/bin:{os.environ['PATH']}",
                        FIXTURE_STATE=state, FIXTURE_VM_USER=vm_user,
                        REAL_MV=shutil.which("mv"), REAL_CHMOD=shutil.which("chmod"))
        self.env["PATH"] = self.env["FLEET_TEST_PATH"]

    def file(self, path, text=""):
        dest = self.root / path.lstrip("/")
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(text)
        return dest

    def stage(self, filename, text, *, keep_state=False, hdiutil=None):
        # Only relocate external macOS commands and filesystem endpoints. Keep
        # parsing, validation, conditions, and command arguments unchanged.
        text = text.replace("PATH=/usr/bin:/bin:/usr/sbin:/sbin", 'PATH="$FLEET_TEST_PATH"')
        replacements = {
            "/usr/bin/stat": TOOLS / "bin/stat", "/bin/ls": TOOLS / "bin/ls",
            "/usr/bin/dscl": TOOLS / "bin/dscl", "/usr/bin/id": TOOLS / "bin/id",
            "/usr/bin/sudo": TOOLS / "bin/sudo", "/usr/bin/lockf": TOOLS / "bin/lockf", "/sbin/ifconfig": TOOLS / "bin/ifconfig",
            "/usr/sbin/netstat": TOOLS / "bin/netstat", "/usr/bin/hdiutil": hdiutil or TOOLS / "bin/hdiutil",
            "/usr/bin/perl": PERL, "/usr/bin/openssl": OPENSSL,
            "/usr/bin/install": TOOLS / "bin/install", "/usr/sbin/visudo": TOOLS / "bin/visudo",
            "/usr/sbin/dseditgroup": TOOLS / "bin/dseditgroup",
            "/usr/bin/awk": "awk", "/usr/bin/readlink": "readlink",
        }
        text = re.sub("|".join(map(re.escape, replacements)), lambda m: str(replacements[m[0]]), text)
        for path in ("/Users/", "/Library/LaunchDaemons/", "/Volumes/", "/private/var/", "/etc/ssh/", "/etc/sudoers.d/", "/usr/local/libexec/"):
            text = text.replace(path, f"{self.root}{path}")
        text = text.replace("/var/empty", f"{self.root}/var/empty")
        text = re.sub(r"/dev/(?=r?(?:\$|disk))", f"{self.root}/dev/", text)
        if not keep_state:
            # Avoid a real /var/lib directory; the seal fixture supplies this
            # same relocated prefix, preserving the direct-child predicate.
            text = text.replace("/var/lib/", f"{self.root}/var/lib/")
        staged = self.file(filename, text)
        staged.chmod(0o700)
        return staged

    def run(self, script, *args, data="", status=0, message=None, timeout=15):
        result = subprocess.run(["bash", script, *map(str, args)], input=data, capture_output=True,
                                cwd=self.root, env=self.env, text=True, timeout=timeout)
        assert result.returncode == status, (script.name, result.returncode, result.stdout, result.stderr)
        if message is not None:
            assert message in result.stderr, (script.name, result.stderr)
        return result.stdout

    def events(self, stream="events"):
        path = self.root / stream
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def unsafe(self, label):
        parent = self.root / "var/lib"
        if label == "symlink-ancestor":
            relocated = self.root / "elsewhere"
            parent.rename(relocated)
            parent.symlink_to(relocated, target_is_directory=True)
        elif label == "writable-ancestor":
            parent.chmod(0o775)


def exec_directory(case):
    libexec = case.root / "usr/local/libexec/fleet-darwin"
    libexec.mkdir(parents=True)
    return libexec


def test_launcher(base, launch, relay):
    case = Case(base, "launcher")
    for program in ("bash", "shellcheck"):
        subprocess.run(([program, "-n"] if program == "bash" else [program]) + [launch], check=True)
    libexec = exec_directory(case)
    net = libexec / "net-sink-exec"
    tart = libexec / "tart.app/Contents/MacOS/tart"
    tart.parent.mkdir(parents=True)
    for executable in (net, tart):
        shutil.copy2(TOOLS / "bin" / executable.name, executable)
    case.run(case.stage("launch-vm", launch.read_text(), keep_state=True))
    expected = ["run", "fleet-darwin-run", "--no-graphics", "--no-audio", "--no-clipboard", "--no-usb-accessories",
                "--net-fd", "@NET_FD@", "--vsock-socket", "2222",
                f"--disk={STATE}/run/fleetkey.raw", f"--disk={STATE}/images/fleetrt.raw:ro"]
    actual = case.events()
    assert [entry[0] for entry in actual] == ["net-sink-exec", "tart", "tart-env"]
    assert actual[0][1] == str(tart) and actual[0][2:] == expected and actual[1][1:] == expected
    assert actual[2][1:] == [str(case.root / "Users/fleet-vm"), f"{STATE}/tart-home", "1"]
    # The relay consumes the corresponding Tart socket, not an external network endpoint.
    expected_socket = case.state / "tart-home/vms/fleet-darwin-run/vsock-2222.sock"
    expected_socket.parent.mkdir(parents=True)
    shutil.copy2(TOOLS / "bin/vsock-connect", libexec / "vsock-connect")
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(expected_socket))
        server.listen()
        case.run(case.stage("relay", relay.read_text()))
    assert case.events()[-1] == ["vsock-connect", str(expected_socket)]


def test_vmctl(base, root, session, launch, manifest, state, *, custom=False):
    for mode, message in [
        ("complete", None), ("malformed-start", "unexpected start request"),
        ("cr-start", "NUL or CR in the start request"), ("long-start", "start request too long"),
        ("admin", "must not be in the admin group"), ("wrong-owner", "must be owned by root"),
        ("vm-uid-collision", "must be the only account with uid 550"),
        ("vmctl-uid", "has a reserved uid"), ("relay-uid", "has a reserved uid"),
        ("exit-during-boot", "the VM exited during boot"),
        ("digest-mismatch", "fleetrt.raw does not match its digest"),
        ("symlink-ancestor", "is a symlink"), ("writable-ancestor", "not group or world writable"),
        ("acl-ancestor", "has an ACL"),
    ]:
        if custom and mode != "complete":
            continue
        case = Case(base, mode, state=state, vm_user=manifest["vmUser"])
        run = case.state / "run"
        run.mkdir(parents=True)
        (case.state / "logs").mkdir()
        for name in ("config.json", "disk.img", "nvram.bin"):
            case.file(f"{state}/tart-home/vms/fleet-darwin-base/{name}", "fixture VM")
        if mode in {"complete", "digest-mismatch"}:
            build_runtime(case, manifest)
            if mode == "digest-mismatch":
                image = case.state / "images/fleetrt.raw"
                image.chmod(0o644)
                with image.open("ab") as out:
                    out.write(b"corrupt")
        else:
            case.file(f"{state}/images/fleetrt.raw", "fixture runtime")
            digest = hashlib.sha256(b"fixture runtime").hexdigest()
            case.file(f"{state}/images/fleetrt.sha256", f"{digest}  fleetrt.raw\n")
        if mode == "wrong-owner":
            case.env.update(FAKE_STAT_UID="599", FAKE_STAT_PATH=str(run))
        (case.root / "Library/LaunchDaemons").mkdir(parents=True)
        case.unsafe(mode)
        session_text = session.read_text().replace(str(launch), str(case.stage("launch-vm", launch.read_text())))
        staged_session = case.stage("vmctl-session", session_text)
        root_script = case.stage("vmctl-root", root.read_text().replace(str(session), str(staged_session)))
        invocation = "0123456789abcdef" * 2
        request = {
            "malformed-start": "not a start request\n",
            "cr-start": f"start {invocation}\r\n",
            "long-start": "start " + "0" * 59 + "\n",
        }.get(mode, f"start {invocation}\n")
        output = case.run(root_script, data=request, status=1 if message else 0, message=message)
        events = case.events()
        if message:
            assert output == "", mode
            if mode == "exit-during-boot":
                assert ["launchctl", "kickstart", "system/com.fleet.darwin.vm"] in events
                assert events[-1] == ["launchctl", "print", "system/com.fleet.darwin.vm"]
                assert not (run / "invocation").exists()
                assert not (case.state / "tart-home/vms/fleet-darwin-run").exists()
            else:
                assert events == [], (mode, events)
                if mode in {"vm-uid-collision", "vmctl-uid", "relay-uid"}:
                    assert not case.events("ownership-events"), mode
                    assert not (case.state / "tart-home/vms/fleet-darwin-run").exists(), mode
        else:
            assert any(event[:3] == ["chown", "-R", manifest["vmUser"] + ":staff"] and
                       event[3] == str(case.state / "tart-home/vms/fleet-darwin-run")
                       for event in case.events("ownership-events")), "clone ownership was not set"
            assert re.fullmatch(rf"READY {invocation} ssh-ed25519 [A-Za-z0-9+/]+\n", output), "incorrect READY response"
            named = [entry[:2] for entry in events]
            assert named.index(["launchctl", "kickstart"]) < named.index(["sudo", "-n"]) < len(events) - 1
            kick = named.index(["launchctl", "kickstart"])
            assert ["launchctl", "bootout"] in named[kick + 1:], named
            assert not (case.root / "launchctl-running").exists()
            for path in (run / "invocation", run / "fleetkey.raw", run / "launch-vm.sh",
                         case.state / "tart-home/vms/fleet-darwin-run",
                         case.root / "Library/LaunchDaemons/com.fleet.darwin.vm.plist"):
                assert not path.exists(), (mode, path)
            assert (case.state / "tart-home/vms/fleet-darwin-base/disk.img").read_text() == "fixture VM"
            if not custom:
                test_live_vmctl(case, root_script, run, invocation)


def build_runtime(case, manifest, *, hdiutil=None):
    case.env["FIXTURE_RT_TREE"] = manifest["runtimeTree"]
    output = case.run(case.stage("build-fleetrt", pathlib.Path(manifest["buildScript"]).read_text(), hdiutil=hdiutil))
    image = case.state / "images/fleetrt.raw"
    digest_file = case.state / "images/fleetrt.sha256"
    assert image.read_bytes() == b"fixture-runtime-image\0runtime fixture\n"
    digest = hashlib.sha256(image.read_bytes()).hexdigest()
    assert digest_file.read_bytes() == f"{digest}  fleetrt.raw\n".encode()
    assert output == f"fleetrt.raw sha256: {digest}\n"
    assert image.stat().st_mode & 0o777 == digest_file.stat().st_mode & 0o777 == 0o444


def test_live_vmctl(case, script, run, invocation):
    successor = "abcdef01" * 4
    for mode, message in [("contended", None), ("extra-data", "unexpected data on the control channel"),
                          ("vm-exit", "the VM exited"), ("fence", None)]:
        env = dict(case.env, FIXTURE_LOCK_WAIT="0.4")
        with subprocess.Popen(["bash", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, cwd=case.root, env=env, start_new_session=True) as process:
            try:
                process.stdin.write(f"start {invocation}\n".encode())
                process.stdin.flush()
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    assert selector.select(10), (mode, "no READY")
                assert re.fullmatch(rf"READY {invocation} ssh-ed25519 [A-Za-z0-9+/]+\n".encode(), process.stdout.readline())
                if mode == "contended":
                    marker = run / "invocation"
                    events_before = case.events()
                    before = time.monotonic()
                    result = subprocess.run(["bash", script], input=f"start {successor}\n", capture_output=True,
                                            cwd=case.root, env=env, text=True, timeout=5)
                    assert (result.returncode, result.stdout) == (75, ""), (result.returncode, result.stdout, result.stderr)
                    assert "lock is held" in result.stderr and time.monotonic() - before >= 0.35
                    assert process.poll() is None and marker.read_text() == invocation + "\n"
                    assert case.events() == events_before
                if mode == "extra-data":
                    process.stdin.write(b"!\n")
                    process.stdin.flush()
                elif mode == "vm-exit":
                    (case.root / "launchctl-running").unlink()
                elif mode == "fence":
                    (run / "invocation").write_text(successor + "\n")
                    (case.state / "tart-home/vms/fleet-darwin-run/disk.img").write_text("successor clone")
                    (run / "fleetkey.raw").write_bytes(b"successor key image")
                if not message:
                    process.stdin.close()
                assert process.wait(timeout=9 if mode == "vm-exit" else 4) == (1 if message else 0), mode
                assert process.stdout.read() == b""
                if message:
                    assert message in process.stderr.read().decode()
                if mode == "fence":
                    assert (run / "invocation").read_text() == successor + "\n"
                    assert (run / "fleetkey.raw").read_bytes() == b"successor key image"
                    assert (case.state / "tart-home/vms/fleet-darwin-run/disk.img").read_text() == "successor clone"
                    assert (run / "launch-vm.sh").is_file() and (case.root / "launchctl-running").exists()
                else:
                    assert not (run / "invocation").exists() and not (run / "fleetkey.raw").exists()
                    assert not (case.root / "launchctl-running").exists()
            finally:
                if process.poll() is None:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=5)


def test_preactivation(base):
    for mode, message in [("valid", None), ("uid-collision", "another account already has uid"),
                          ("wrong-uid", "does not have uid"), ("admin", "must not be in the admin group"),
                          ("vm-uid-collision", "another account shares uid 550"),
                          ("symlink-home", "must not be a symlink"), ("writable-ancestor", "not group or world writable"),
                          ("wrong-owner", "must be owned by root")]:
        case = Case(base, mode)
        case.state.mkdir(parents=True)
        if mode == "symlink-home":
            users = case.root / "Users"
            users.mkdir()
            (users / "fleet-darwin-vmctl").symlink_to(users / "elsewhere", target_is_directory=True)
        case.unsafe(mode)
        if mode == "wrong-owner":
            case.env.update(FAKE_STAT_UID="599", FAKE_STAT_PATH=str(case.state))
        case.run(case.stage("preactivation", MANIFESTS[0]["pre"]), status=1 if message else 0, message=message)


def test_postactivation(base):
    vmctl, relay = "fleet-darwin-vmctl", "fleet-darwin-relay"
    for mode, admin in [("normal", None), ("admin-vmctl", vmctl), ("admin-relay", relay), ("reject-sudoers", None)]:
        case = Case(base, mode)
        (case.root / "etc/sudoers.d").mkdir(parents=True)
        if admin:
            case.env["FAKE_ADMIN_USER"] = admin
        case.run(case.stage("postactivation", MANIFESTS[0]["post"]), status=0 if mode == "normal" else 1,
                 message=f"user '{admin}' must not be in the admin group" if admin else
                 "invalid Fleet Darwin sudoers rules" if mode == "reject-sudoers" else None)
        events = case.events()
        passwords = [["dscl", ".", "-passwd", str(case.root / "Users" / name)] for name in (vmctl, relay)]
        installed = case.root / "etc/sudoers.d/fleet-darwin-vm"
        if admin:
            assert events in ([[], passwords[:1]] if admin == relay else [[]])
            assert not installed.exists()
        else:
            *actual, (tool, flag, staged) = events
            assert actual == passwords
            assert (tool, flag) == ("visudo", "-cf")
            if mode == "normal":
                assert installed.read_bytes() == pathlib.Path(staged).read_bytes()
                assert installed.stat().st_mode & 0o777 == 0o440
            else:
                assert not installed.exists()


def test_wrappers(base):
    for i, manifest in enumerate(MANIFESTS):
        vm_user = manifest["vmUser"]
        (base / str(i)).mkdir()
        case = Case(base / str(i), "wrappers", vm_user=vm_user)
        (case.root / "etc/sudoers.d").mkdir(parents=True)
        case.run(case.stage("postactivation", manifest["post"]))
        sudoers = case.root / "etc/sudoers.d/fleet-darwin-vm"
        root, relay = HELPERS[i]
        grants = {}
        for rule in sudoers.read_text().splitlines():
            if not rule.strip() or rule.lstrip().startswith("#"):
                continue
            account, run_as, helper = re.fullmatch(
                r'\s*(\S+)\s+ALL\s*=\s*\(\s*(\S+?)\s*\)\s*NOPASSWD:\s*(\S+)\s+""\s*', rule,
            ).groups()
            assert account not in grants
            grants[account] = (run_as, helper)
        assert grants == {"fleet-darwin-vmctl": ("root", root), "fleet-darwin-relay": (vm_user, relay)}
        for name, argv in [("vmctl", ["-n", root]), ("relay", ["-u", vm_user, "-n", relay])]:
            wrapper = artifact_reference(manifest["matches"], f"fleet-darwin-{name}-force")
            script = case.stage(wrapper.name, wrapper.read_text())
            before = case.events()
            case.run(script)
            after = before + [["sudo", *argv]]
            assert case.events() == after
            for unwanted in ("", "--"):
                case.run(script, unwanted, status=1, message="no arguments are accepted")
                assert case.events() == after, f"{name} invoked sudo with a nonempty argument vector"


def test_boot(base):
    ipv4_routes = (
        "Routing tables\n\nInternet:\nDestination  Gateway  Flags  Netif\n"
        "127.0.0.1  127.0.0.1  UH  lo0\n"
        "169.254  link#4  UCS  en0\n"
    )
    ipv6_routes = "\nInternet6:\nDestination  Gateway  Flags  Netif\n::1  ::1  UHL  lo0\n"
    scoped_defaults = (
        "default  fe80::%utun0  UGcIg  utun0\n"
        "default  fe80::%utun1  UGcIg  utun1\n"
        "default  fe80::%utun2  UGcIg  utun2\n"
        "default  fe80::%utun3  UGcIg  utun3\n"
    )
    unsafe_ipv4 = {
        "default-route": "default  192.168.1.1",
        "default-route-ipv4-zero": "0.0.0.0  192.168.1.1  UG  en0",
        "default-route-ipv4-prefix": "0.0.0.0/0  192.168.1.1  UG  en0",
    }
    unsafe_ipv6 = {
        "default-route-en0": "default  fe80::%en0  UGcIg  en0",
        "default-route-unscoped": "default  fe80::%utun0  UGcg  utun0",
        "default-route-global-gateway": "default  2001:db8::1  UGcIg  utun0",
        "default-route-scope-mismatch": "default  fe80::%utun1  UGcIg  utun0",
        "default-route-ipv6-zero": "::  fe80::%utun0  UGcIg  utun0",
        "default-route-ipv6-prefix": "::/0  fe80::%utun0  UGcIg  utun0",
    }
    cases = [
        ("allow-link-local", None), ("utun-link-local", None),
        ("apfs-single-store", None), ("apfs-raw-backing", None),
        ("apfs-no-store", "FLEETKEY volume not found"), ("apfs-two-stores", "FLEETKEY volume not found"),
        ("apfs-two-volumes", "FLEETKEY volume not found"), ("external-ipv4", "routable network address"),
        ("external-ipv6", "routable network address"), ("missing-runtime", "is not mounted read-only"),
        ("writable-runtime", "is not mounted read-only"), ("unmount-key", "cannot unmount FLEETKEY"),
        ("key-stays-mounted", "FLEETKEY is still mounted"), ("node-mode", "is not restricted to root"),
        ("unwritable-key", "cannot wipe the FLEETKEY disk disk1"),
    ]
    for mode, message in cases + [(label, "default route") for label in (*unsafe_ipv4, *unsafe_ipv6)]:
        case = Case(base, mode)
        routes = ipv4_routes
        if mode in unsafe_ipv4:
            routes += unsafe_ipv4[mode] + "\n"
        routes += ipv6_routes
        if mode == "utun-link-local" or mode in unsafe_ipv6:
            routes += scoped_defaults
        if mode in unsafe_ipv6:
            # Allowed stubs must not hide a later unsafe row.
            routes += unsafe_ipv6[mode] + "\n"
        case.file("/routes", routes)
        (case.root / "private/var/db").mkdir(parents=True)
        (case.root / "private/var/run").mkdir()
        header = b"APFS\0" + FIXTURE_KEY
        backing = header + b"\xa5" * (65536 - len(header))
        disk = case.file("/dev/disk1")
        disk.write_bytes(backing)
        disk.chmod(0o444 if mode == "unwritable-key" else 0o666)
        apfs = mode.startswith("apfs-")
        key_slice = "disk3s1" if apfs else "disk1s1"
        nodes = [disk, case.file(f"/dev/{key_slice}"), case.file(f"/dev/r{key_slice}")]
        if apfs:
            container = case.file("/dev/disk3", "synthesized container, not the physical disk")
            nodes += [container, case.file("/dev/disk1s2")]
        backing_node = disk
        if mode == "apfs-raw-backing":
            backing_node = case.file("/dev/rdisk1")
            backing_node.write_bytes(backing)
            nodes.append(backing_node)
        for node in nodes[1:]:
            node.chmod(0o666)
        if mode == "unwritable-key":
            assert not os.access(disk, os.W_OK), "fixture requires an unprivileged user for a read-only disk"
        case.file("/Volumes/FLEETRT/bin/bun").chmod(0o755)
        case.file("/Volumes/FLEETRT/share/pi-config/fleet/worker-shim/main.ts")
        case.file("/Volumes/FLEETRT/share/pi-config/fleet/cli/bunfig.toml")
        (exec_directory(case) / "vsock-sshd-bridge").symlink_to(TOOLS / "bin/vsock-sshd-bridge")
        script = case.stage("boot", (SOURCE / "fleet-darwin-boot.sh").read_text())
        # Invalid layouts exercise the full device-discovery retry deadline.
        case.run(script, status=1 if message else 0, message=message, timeout=40 if apfs else 15)
        before = case.events()
        bridges = [entry for entry in before if entry[0] == "bridge"]
        assert bridges == ([] if message else [["bridge", "2222"]]), (mode, bridges)
        assert not any(entry[0] == "diskutil" for entry in before), mode
        assert not case.events("install-events"), mode
        if not message:
            key_mount, runtime_mount = [entry for entry in before if entry[0] == "mount"]
            mount_args = ["mount", "-t", "apfs", "-o", "rdonly,nobrowse"]
            key_dev = str(case.root / "dev" / key_slice)
            runtime_dev = str(case.root / "dev/disk2s1")
            assert key_mount[:-1] == [*mount_args, key_dev]
            assert runtime_mount == [*mount_args, runtime_dev, str(case.root / "Volumes/FLEETRT")]
            assert before.index(["umount", "-f", key_dev]) < before.index(key_mount)
            assert before.index(key_mount) < before.index(["umount", "-f", key_mount[-1]]) < before.index(runtime_mount)
            assert before.index(["umount", "-f", runtime_dev]) < before.index(runtime_mount) < before.index(bridges[0])
            assert backing_node.read_bytes() == bytes(len(backing))
            run_dir = case.root / "private/var/run/fleet-sshd"
            owners = case.events("ownership-events")
            assert ["chown", "root:wheel", str(run_dir)] in owners
            for name, contents, permissions in (
                ("ssh_host_ed25519_key", FIXTURE_KEY, 0o600),
                ("ssh_host_ed25519_key.pub", b"fixture public key\n", 0o644),
                ("boot_id", b"fixture boot ID\n", 0o644),
            ):
                installed = run_dir / name
                assert installed.read_bytes() == contents and installed.stat().st_mode & 0o7777 == permissions, name
                assert ["chown", "root:wheel", str(installed)] in owners
            assert all(node.stat().st_mode & 0o777 == 0o600 for node in nodes)
            case.run(script, status=1, message="refusing to start sshd after a guest reboot")
            assert case.events() == before
        elif apfs or mode in {"unwritable-key", "key-stays-mounted"}:
            assert disk.read_bytes() == backing
            if apfs:
                assert case.events() == [], (mode, case.events())


def canonical_key(configured):
    return " ".join(configured.split()[:2])


def test_adapt(base):
    manifest = MANIFESTS[0]
    guest_kit = pathlib.Path(manifest["guestKit"])
    worker = canonical_key(manifest["workerPublicKey"])
    assert (guest_kit / "expected-worker.pub").read_bytes() == (worker + "\n").encode()
    for kit, public_keys in [(guest_kit, manifest["forbiddenPublicKeys"]),
                             (pathlib.Path(manifest["duplicateKeyKit"]), manifest["duplicateForbiddenPublicKeys"])]:
        expected = {canonical_key(key) for key in public_keys}
        actual = (kit / "forbidden-keys.pub").read_text().splitlines(keepends=True)
        assert sorted(actual) == sorted(key + "\n" for key in expected), "incorrect guest kit denylist"
    denied = (guest_kit / "forbidden-keys.pub").read_text().splitlines(keepends=True)

    # A disposable host key for sshd -T, also a valid but unrelated worker key.
    key = base / "test-host-key"
    subprocess.run([OPENSSH / "bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
    unrelated = key.with_suffix(".pub").read_text()
    collisions = [(f"denied-line-{i}", "must differ from every forbidden key", i) for i in range(len(denied))]
    for mode, message, collision in [
        ("valid", None, None), ("valid-extra", None, None),
        ("admin", "must not be in the admin group", None),
        ("invalid-user", "invalid guest user", None),
        ("malformed-key", "must hold exactly one ssh-ed25519", None),
        ("mismatched-key", "is not the one in the kit's expected-worker.pub", None),
        ("missing-expected", "the kit lacks expected-worker.pub", None),
        ("empty-expected", "expected-worker.pub must hold exactly one ssh-ed25519", None),
        ("missing-forbidden", "the kit lacks forbidden-keys.pub", None),
        ("empty-forbidden", "a forbidden key file holds no public key", None),
        ("extra-comment", "a forbidden key file holds no public key", None),
        ("extra-empty", "a forbidden key file holds no public key", None),
        ("extra-collision", "must differ from every forbidden key", None),
        *collisions,
    ]:
        case = Case(base, mode)
        (case.root / "etc/ssh").mkdir(parents=True)
        (case.root / "Library/LaunchDaemons").mkdir(parents=True)
        kit = guest_kit
        if mode.startswith(("missing-", "empty-")) or collision is not None:
            kit = case.root / "kit"
            kit.mkdir()
            # Keep all unaffected files byte-identical to the generated kit.
            for source in guest_kit.iterdir():
                (kit / source.name).symlink_to(source)
            # The key manifests must be regular files, never symlinks.
            for name in ("expected-worker.pub", "forbidden-keys.pub"):
                (kit / name).unlink()
                if mode != "missing-" + name.split("-")[0]:
                    content = (guest_kit / name).read_bytes()
                    if mode == "empty-" + name.split("-")[0]:
                        content = b""
                    elif name == "forbidden-keys.pub" and collision is not None:
                        lines = denied.copy()
                        lines[collision] = worker + " retagged\n"
                        content = "".join(lines).encode()
                    (kit / name).write_bytes(content)
        user_key = case.file("worker.pub", {"malformed-key": "not an SSH key\n", "mismatched-key": unrelated}.get(
            mode, worker + " worker-comment\n"))
        extras = {"valid-extra": unrelated, "extra-comment": "# no key\n", "extra-empty": "", "extra-collision": worker + "\n"}
        args = ["--forbid-key-file", case.file("extra.pub", extras[mode])] if mode in extras else []
        script = case.stage("adapt", (guest_kit / "fleet-darwin-adapt.sh").read_text())
        case.run(script, *args, "Bad User" if mode == "invalid-user" else GUEST, user_key, kit,
                 data="FLEET-DARWIN-BASE\n", status=1 if message else 0, message=message)
        config = case.root / "etc/ssh/fleet_sshd_config"
        if message:
            assert not config.exists() and not case.events()
            assert not (case.root / "etc/ssh/fleet_authorized_keys").exists()
            assert not (case.root / "usr/local/libexec/fleet-darwin").exists()
        else:
            assert config.is_file()
            assert {"KbdInteractiveAuthentication no", "PermitUserRC no"} <= set(config.read_text().splitlines())
            assert (case.root / "etc/ssh/fleet_authorized_keys").read_text() == f"restrict {worker}\n"
            assert ["launchctl", "disable", "system/com.openssh.sshd"] in case.events()
            assert ["launchctl", "bootout", "system/com.openssh.sshd"] in case.events()
            shim = (case.root / "usr/local/libexec/fleet-darwin/pi-worker-shim-exec").read_text()
            assert "--darwin-vm" in shim and "/Volumes/FLEETRT/share/pi-config/fleet/cli/bunfig.toml" in shim
            daemon = OPENSSH / "bin/sshd"
            raw = subprocess.run([daemon, "-T", "-f", config, "-h", key,
                                  "-C", f"user={GUEST},host=fixture,addr=127.0.0.1"],
                                 check=True, capture_output=True, text=True, timeout=10).stdout.splitlines()
            raw = [name.lower() + " " + value for line in raw if " " in line
                   for name, value in [line.split(maxsplit=1)]]
            for directive in [f"allowusers {GUEST}", "permittty no", "disableforwarding yes", "maxsessions 1",
                              "passwordauthentication no", "permitrootlogin no",
                              f"forcecommand {case.root}/usr/local/libexec/fleet-darwin/pi-worker-shim-exec"]:
                assert directive in raw, ("guest sshd -T missing", directive, [line for line in raw if line.startswith("allowusers")])
            assert [line for line in raw if line.startswith("allowusers ")] == [f"allowusers {GUEST}"]


def test_workspace_tools(base):
    problems = []
    for variant, expected in [("default", "absent"), ("enabled", "regular"), ("disabled", "absent")]:
        case = Case(base, variant)
        # Observe the actual staging tree at the disk-image boundary, before
        # the builder's cleanup. Delegate image creation to the usual stub.
        recorder = case.file("recorder-bin/hdiutil", f"#!{sys.executable}\n" + """
import os
import pathlib
import sys
args = sys.argv[1:]
assert args[args.index("-volname") + 1] == "FLEETRT"
source = pathlib.Path(args[args.index("-srcfolder") + 1]).resolve(strict=True)
root = pathlib.Path(os.environ["DARWIN_TEST_ROOT"])
assert root in source.parents
marker = source / "share/darwin-vm-allow-tools"
kind = "symlink" if marker.is_symlink() else "regular" if marker.is_file() else "other" if marker.exists() else "absent"
(root / "runtime-marker-kind").write_text(kind)
exe = os.environ["FIXTURE_HDIUTIL"]
os.execv(exe, [exe, *args])
""")
        recorder.chmod(0o700)
        case.env["FIXTURE_HDIUTIL"] = str(TOOLS / "bin/hdiutil")
        for name in ("PATH", "FLEET_TEST_PATH"):
            case.env[name] = f"{recorder.parent}:{case.env[name]}"
        build_runtime(case, WORKSPACE_BUILDS[variant], hdiutil=recorder)
        actual = (case.root / "runtime-marker-kind").read_text()
        if actual != expected:
            problems.append(f"FLEETRT marker ({variant}): expected {expected}, got {actual}")

    case = Case(base, "guest-shim")
    (case.root / "etc/ssh").mkdir(parents=True)
    (case.root / "Library/LaunchDaemons").mkdir(parents=True)
    (case.root / "var/empty").mkdir(parents=True)
    manifest = MANIFESTS[0]
    kit = pathlib.Path(manifest["guestKit"])
    worker = case.file("worker.pub", canonical_key(manifest["workerPublicKey"]) + "\n")
    case.run(case.stage("adapt", (kit / "fleet-darwin-adapt.sh").read_text()), GUEST, worker, kit,
             data="FLEET-DARWIN-BASE\n")
    installed = case.root / "usr/local/libexec/fleet-darwin/pi-worker-shim-exec"
    assert os.access(installed, os.X_OK), "adapt must install an executable pi-worker-shim-exec"
    # Adapt copied the already relocated heredoc into the guest filesystem.
    argv = case.root / "bun-argv"
    case.env["FIXTURE_BUN_ARGV"] = str(argv)
    bun = case.file("/Volumes/FLEETRT/bin/bun", f"#!{shutil.which('bash')}\n" +
                    "printf '%s\\0' \"$@\" > \"$FIXTURE_BUN_ARGV\"\n")
    bun.chmod(0o700)
    entrypoint = case.file("/Volumes/FLEETRT/share/pi-config/fleet/worker-shim/main.ts")
    case.file("/Volumes/FLEETRT/share/pi-config/fleet/cli/bunfig.toml")
    marker = case.root / "Volumes/FLEETRT/share/darwin-vm-allow-tools"
    external_regular = case.file("not-a-runtime-marker")
    for kind in ("absent", "regular", "symlink", "dangling", "directory"):
        if kind == "regular":
            marker.touch()
        elif kind == "symlink":
            marker.symlink_to(external_regular)
        elif kind == "dangling":
            marker.symlink_to(case.root / "missing")
        elif kind == "directory":
            marker.mkdir()
        case.run(installed)
        args = argv.read_bytes().split(b"\0")
        argv.unlink()
        entry = os.fsencode(entrypoint)
        assert args.count(entry) == 1 and args[-1] == b"", "installed shim must invoke the worker entrypoint"
        actual = args[args.index(entry) + 1:-1]
        expected = [b"--stdio", b"--darwin-vm"]
        if kind == "regular":
            expected.append(b"--allow-darwin-vm-tools")
        if actual != expected:
            problems.append(f"pi-worker-shim-exec ({kind} marker): expected {expected!r}, got {actual!r}")
        if kind == "directory":
            marker.rmdir()
        elif kind != "absent":
            marker.unlink()
    assert not problems, "\n".join(problems)


def test_seal(base):
    names = ("config.json", "disk.img", "nvram.bin")
    seal = (SOURCE / "fleet-darwin-seal.sh").read_text()
    root_uid = pathlib.Path("/").stat().st_uid
    if sys.platform == "linux" and root_uid == 65534:
        # Nix's unmapped sandbox root is neither root nor the invoker. Map
        # that external anchor to the fixture root, like the Darwin commands
        # and endpoints in Case.stage. Every relative step from that root
        # still uses the real production O_NOFOLLOW/fstat and checks.
        prefix = 'my @parts = grep { length } split m{/}, $source;'
        anchor = 'sysopen(my $dir, "/", $flags)'
        assert seal.count(prefix) == seal.count(anchor) == 1, "seal fixture root seam changed"
        seal = seal.replace(prefix, r'''my $walk_root = $ENV{FLEET_TEST_SEAL_ROOT};
  $source =~ s/^\Q$walk_root\E(?=\/)// or die "source outside the test root\n";
  ''' + prefix).replace(anchor, 'sysopen(my $dir, $walk_root, $flags)')
    else:
        assert root_uid in {0, os.getuid()}, ("unexpected source fixture root owner", root_uid)
    for mode, message in [("valid", None), ("failed-install", None),
                          ("running", "the source VM is running"), ("disk-symlink", "lacks a regular disk.img"),
                          ("disk-hardlink", "must have exactly one link"),
                          ("writable-ancestor", "is group or world writable"),
                          ("source-writable", "is group or world writable"),
                          ("source-newline", "paths must not contain newlines"),
                          ("source-symlink-ancestor", "cannot open the directory"),
                          ("disk-group-writable", "disk.img is group or world writable"),
                          ("disk-world-writable", "disk.img is group or world writable"),
                          ("disk-allow-acl", "disk.img has an ACL that is not deny-only"),
                          ("acl-ancestor", "has an ACL"), ("source-allow-acl", "is not deny-only"),
                          ("source-wrong-owner", "is not owned by root or the invoking user"),
                          ("destination-wrong-owner", "is not owned by root"),
                          ("long-state", "must be a directory directly under /var/lib")]:
        case = Case(base, mode)
        case.state.mkdir(parents=True)
        origin = case.root / "home/source"
        payloads = {name: name.encode() + b"\0\xff" for name in names}
        payloads["disk.img"] += bytes(2**20)
        for name, payload in payloads.items():
            case.file(f"home/source/{name}").write_bytes(payload)
        case.env["SUDO_UID"] = str(os.getuid())
        case.env["FLEET_TEST_SEAL_ROOT"] = str(base)
        script = case.stage("seal", seal)
        sealed = case.state / "tart-home/vms/fleet-darwin-base"

        def check_base(expected):
            assert sealed.stat().st_mode & 0o777 == 0o700
            assert {file.name for file in sealed.iterdir()} == set(names)
            for name in names:
                assert (sealed / name).read_bytes() == expected[name]
                assert (sealed / name).stat().st_mode & 0o777 == 0o600

        if mode in {"valid", "failed-install"}:
            if mode == "failed-install":
                case.env["DARWIN_TEST_CASE"] = "valid"
            case.env.update(FAKE_ACL_PATH=str(origin.parent), FAKE_ACL_ACTION="deny")
            with socket.socket(socket.AF_UNIX) as stale:
                stale.bind(str(origin / "control.sock"))
            case.run(script, origin, case.state)
            check_base(payloads)
            replacement = {name: b"replacement\0" + data for name, data in payloads.items()}
            for name, payload in replacement.items():
                (origin / name).write_bytes(payload)
            if mode == "failed-install":
                case.env["DARWIN_TEST_CASE"] = mode
                case.run(script, origin, case.state, status=1, message="cannot install the new base")
                check_base(payloads)
            else:
                case.run(script, origin, case.state)
                check_base(replacement)
            assert [event[0] for event in case.events()] == ["strip-acl", "strip-acl"]
        elif mode == "running":
            with socket.socket(socket.AF_UNIX) as running:
                running.bind(str(origin / "control.sock"))
                running.listen()
                case.run(script, origin, case.state, status=1, message=message)
        else:
            if mode == "disk-symlink":
                (origin / "disk.img").unlink()
                (origin / "disk.img").symlink_to(origin / "nvram.bin")
            if mode == "disk-hardlink":
                os.link(origin / "disk.img", origin / "extra-link")
            if mode == "source-writable":
                origin.parent.chmod(0o777)
            if mode == "source-newline":
                origin = origin.rename(origin.with_name("source\nnewline"))
            if mode == "source-symlink-ancestor":
                ancestor = origin.parent
                relocated = ancestor.rename(case.root / "relocated-home")
                ancestor.symlink_to(relocated, target_is_directory=True)
            if mode in {"disk-group-writable", "disk-world-writable"}:
                (origin / "disk.img").chmod(0o660 if mode == "disk-group-writable" else 0o602)
            if mode == "disk-allow-acl":
                case.env.update(FAKE_ACL_PATH=str(origin / "disk.img"), FAKE_ACL_ACTION="allow")
            if mode == "source-allow-acl":
                case.env.update(FAKE_ACL_PATH=str(origin.parent), FAKE_ACL_ACTION="allow")
            if mode == "source-wrong-owner":
                assert os.getuid() != 0, "fixture requires an unprivileged user for a non-root source"
                case.env["SUDO_UID"] = str(os.getuid() + 1)
            if mode == "destination-wrong-owner":
                case.env.update(FAKE_STAT_UID="599", FAKE_STAT_PATH=str(case.state))
            case.unsafe(mode)
            state = case.state.parent / ("a" * 48) if mode == "long-state" else case.state
            case.run(script, origin, state, status=1, message=message)
        if message:
            assert not sealed.exists() and not case.events()
            assert not case.events("ownership-events")
            if mode == "source-newline":
                assert not (case.state / "tart-home").exists()


def artifacts(helpers):
    root, relay = map(pathlib.Path, helpers)
    session = artifact_reference(root.read_text(), "vmctl-session")
    launch = artifact_reference(session.read_text(), "fleet-darwin-launch-vm")
    return root, relay, session, launch


root, relay, session, launch = artifacts(HELPERS[0])
custom_root, _, custom_session, custom_launch = artifacts(HELPERS[1])
checks = [
    (test_launcher, (launch, relay)),
    (test_vmctl, (root, session, launch, MANIFESTS[0], STATE)),
    (test_vmctl, (custom_root, custom_session, custom_launch, MANIFESTS[1], CUSTOM_STATE)),
    (test_preactivation, ()), (test_postactivation, ()), (test_wrappers, ()),
    (test_adapt, ()), (test_seal, ()), (test_boot, ()), (test_workspace_tools, ()),
]
for check, arguments in checks:
    # The real sealing walk rejects /tmp (01777); Nix's /build and the
    # private directory created here form a non-group/world-writable chain.
    fixture_parent = pathlib.Path.cwd() if check is test_seal else "/tmp"
    with tempfile.TemporaryDirectory(prefix="fdv-", dir=fixture_parent) as work:
        if check is test_seal:
            pathlib.Path(work).chmod(0o755)
        try:
            check(pathlib.Path(work), *arguments, **({"custom": True} if arguments and arguments[-1] == CUSTOM_STATE else {}))
        except Exception as error:
            error.add_note("Darwin behavior: " + check.__name__)
            raise
print("Darwin scripts: launch argv, activation, vmctl, runtime digest, guest boot/adapt/seal, guest OpenSSH")
