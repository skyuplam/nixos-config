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

    def stage(self, filename, text, *, keep_state=False):
        # Only relocate external macOS commands and filesystem endpoints. Keep
        # parsing, validation, conditions, and command arguments unchanged.
        text = text.replace("PATH=/usr/bin:/bin:/usr/sbin:/sbin", 'PATH="$FLEET_TEST_PATH"')
        replacements = {
            "/usr/bin/stat": TOOLS / "bin/stat", "/bin/ls": TOOLS / "bin/ls",
            "/usr/bin/dscl": TOOLS / "bin/dscl", "/usr/bin/id": TOOLS / "bin/id",
            "/usr/bin/lockf": TOOLS / "bin/lockf", "/sbin/ifconfig": TOOLS / "bin/ifconfig",
            "/usr/sbin/netstat": TOOLS / "bin/netstat", "/usr/bin/hdiutil": TOOLS / "bin/hdiutil",
            "/usr/bin/perl": PERL, "/usr/bin/openssl": OPENSSL,
            "/usr/bin/install": TOOLS / "bin/install", "/usr/sbin/visudo": TOOLS / "bin/visudo",
            "/usr/sbin/dseditgroup": TOOLS / "bin/dseditgroup",
            "/usr/bin/awk": "awk", "/usr/bin/readlink": "readlink",
        }
        text = re.sub("|".join(map(re.escape, replacements)), lambda m: str(replacements[m[0]]), text)
        for path in ("/Users/", "/Library/LaunchDaemons/", "/Volumes/", "/private/var/", "/etc/ssh/", "/etc/sudoers.d/", "/usr/local/libexec/"):
            text = text.replace(path, f"{self.root}{path}")
        text = re.sub(r"/dev/(?=r?(?:\$|disk))", f"{self.root}/dev/", text)
        if not keep_state:
            # Avoid a real /var/lib directory; the seal fixture supplies this
            # same relocated prefix, preserving the direct-child predicate.
            text = text.replace("/var/lib/", f"{self.root}/var/lib/")
        staged = self.file(filename, text)
        staged.chmod(0o700)
        return staged

    def run(self, script, *args, data="", status=0, message=None):
        result = subprocess.run(["bash", script, *map(str, args)], input=data, capture_output=True,
                                cwd=self.root, env=self.env, text=True, timeout=15)
        assert result.returncode == status, (script.name, result.returncode, result.stdout, result.stderr)
        if message is not None:
            assert message in result.stderr, (script.name, result.stderr)
        return result.stdout

    def events(self):
        path = self.root / "events"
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
        else:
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


def build_runtime(case, manifest):
    case.env["FIXTURE_RT_TREE"] = manifest["runtimeTree"]
    output = case.run(case.stage("build-fleetrt", pathlib.Path(manifest["buildScript"]).read_text()))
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


def test_boot(base):
    for mode, message in [("allow-link-local", None), ("external-ipv4", "routable network address"),
                          ("external-ipv6", "routable network address"), ("default-route", "default route"),
                          ("missing-runtime", "is not mounted read-only"), ("writable-runtime", "is not mounted read-only"),
                          ("unmount-key", "cannot unmount FLEETKEY"), ("node-mode", "is not restricted to root"),
                          ("unwritable-key", "cannot wipe the FLEETKEY disk disk1")]:
        case = Case(base, mode)
        (case.root / "private/var/db").mkdir(parents=True)
        (case.root / "private/var/run").mkdir()
        header = b"APFS\0" + FIXTURE_KEY
        backing = header + b"\xa5" * (65536 - len(header))
        disk = case.file("/dev/disk1")
        disk.write_bytes(backing)
        disk.chmod(0o444 if mode == "unwritable-key" else 0o666)
        nodes = [disk, case.file("/dev/disk1s1"), case.file("/dev/rdisk1s1")]
        if mode == "unwritable-key":
            assert not os.access(disk, os.W_OK), "fixture requires an unprivileged user for a read-only disk"
        case.file("/Volumes/FLEETRT/bin/bun").chmod(0o755)
        case.file("/Volumes/FLEETRT/share/pi-config/fleet/worker-shim/main.ts")
        case.file("/Volumes/FLEETRT/share/pi-config/fleet/cli/bunfig.toml")
        (exec_directory(case) / "vsock-sshd-bridge").symlink_to(TOOLS / "bin/vsock-sshd-bridge")
        script = case.stage("boot", (SOURCE / "fleet-darwin-boot.sh").read_text())
        case.run(script, status=1 if message else 0, message=message)
        bridges = [entry for entry in case.events() if entry[0] == "bridge"]
        assert bridges == ([] if message else [["bridge", "2222"]]), (mode, bridges)
        if not message:
            before = case.events()
            assert before[0][0:4] == ["mount", "mount", "readOnly", "-mountPoint"]
            assert before[0][-1] == str(case.root / "dev/disk1s1")
            assert before[1][0] == "unmount-key" and before[1][-1] == before[0][-2]
            assert disk.read_bytes() == bytes(len(backing))
            key = case.root / "private/var/run/fleet-sshd/ssh_host_ed25519_key"
            assert key.read_bytes() == FIXTURE_KEY and key.stat().st_mode & 0o777 == 0o600
            assert all(node.stat().st_mode & 0o777 == 0o600 for node in nodes)
            case.run(script, status=1, message="refusing to start sshd after a guest reboot")
            assert case.events() == before
        elif mode == "unwritable-key":
            assert disk.read_bytes() == backing


def test_adapt(base):
    for mode, message in [("valid", None), ("admin", "must not be in the admin group"),
                          ("invalid-user", "invalid guest user"), ("malformed-key", "must hold exactly one ssh-ed25519"),
                          ("duplicate-key", "must differ from every forbidden key"),
                          ("no-forbidden-key", "at least one --forbid-key-file is required")]:
        case = Case(base, mode)
        (case.root / "etc/ssh").mkdir(parents=True)
        (case.root / "Library/LaunchDaemons").mkdir(parents=True)
        case.file("kit/fleet-darwin-boot.sh")
        case.file("kit/vsock-sshd-bridge")
        key = case.root / "key"
        subprocess.run([OPENSSH / "bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
        public_key = key.with_suffix(".pub").read_text()
        user_key = case.file("worker.pub", "not an SSH key\n" if mode == "malformed-key" else public_key)
        forbidden = case.root / "other"
        subprocess.run([OPENSSH / "bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", forbidden], check=True)
        if mode == "duplicate-key":
            forbidden.with_suffix(".pub").write_text(public_key)
        args = [] if mode == "no-forbidden-key" else ["--forbid-key-file", forbidden.with_suffix(".pub")]
        script = case.stage("adapt", (SOURCE / "fleet-darwin-adapt.sh").read_text())
        case.run(script, *args, "Bad User" if mode == "invalid-user" else GUEST, user_key, case.root / "kit",
                 data="FLEET-DARWIN-BASE\n", status=1 if message else 0, message=message)
        config = case.root / "etc/ssh/fleet_sshd_config"
        if message:
            assert not config.exists() and not case.events()
        else:
            assert config.is_file()
            assert {"KbdInteractiveAuthentication no", "PermitUserRC no"} <= set(config.read_text().splitlines())
            assert (case.root / "etc/ssh/fleet_authorized_keys").read_text() == "restrict " + " ".join(public_key.split()[:2]) + "\n"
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


def test_seal(base):
    names = ("config.json", "disk.img", "nvram.bin")
    for mode, message in [("valid", None), ("failed-install", None),
                          ("running", "the source VM is running"), ("disk-symlink", "lacks a regular disk.img"),
                          ("disk-hardlink", "must have exactly one link"),
                          ("writable-ancestor", "is group or world writable"),
                          ("source-writable", "is group or world writable"),
                          ("acl-ancestor", "has an ACL"), ("source-allow-acl", "is not deny-only"),
                          ("source-wrong-owner", "is not owned by root"),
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
        script = case.stage("seal", (SOURCE / "fleet-darwin-seal.sh").read_text())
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
            if mode == "source-allow-acl":
                case.env.update(FAKE_ACL_PATH=str(origin.parent), FAKE_ACL_ACTION="allow")
            if mode.endswith("wrong-owner"):
                case.env.update(FAKE_STAT_UID="599", FAKE_STAT_PATH=str(origin.parent if mode.startswith("source") else case.state))
            case.unsafe(mode)
            state = case.state.parent / ("a" * 48) if mode == "long-state" else case.state
            case.run(script, origin, state, status=1, message=message)
        if message:
            assert not sealed.exists() and not case.events()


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
    (test_preactivation, ()), (test_postactivation, ()), (test_boot, ()), (test_adapt, ()), (test_seal, ()),
]
for check, arguments in checks:
    with tempfile.TemporaryDirectory(prefix="fdv-", dir="/tmp") as work:
        try:
            check(pathlib.Path(work), *arguments, **({"custom": True} if arguments and arguments[-1] == CUSTOM_STATE else {}))
        except Exception as error:
            error.add_note("Darwin behavior: " + check.__name__)
            raise
print("Darwin scripts: launch argv, activation, vmctl, runtime digest, guest boot/adapt/seal, guest OpenSSH")
