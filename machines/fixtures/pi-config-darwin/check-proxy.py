import json
import os
import pathlib
import re
import signal
import subprocess
import sys
import tempfile
import time


def run_checks(manifest, work):
    runtime = work / "runtime"
    runtime.mkdir()
    credentials = work / "credentials"
    credentials.mkdir()
    events_path = work / "events"
    stdout = work / "stdout"
    stderr = work / "stderr"
    vmctl, relay, guest_host, worker = manifest["keys"]
    env = {
        **os.environ,
        "INVOCATION_ID": "1234567890abcdef" * 2,
        "CREDENTIALS_DIRECTORY": str(credentials),
        "FIXTURE_RUNTIME": str(runtime),
        "FIXTURE_EVENTS": str(events_path),
        "FIXTURE_HOST_KEY": guest_host,
        "FIXTURE_SOCAT": manifest["socat"],
        "FIXTURE_GUEST_USER": manifest["guestUser"],
    }

    def entries():
        if not events_path.exists():
            return []
        # A concurrent reader may see the last write in progress; only the
        # complete newline-terminated event records count.
        return [json.loads(line) for line in events_path.read_text().splitlines(keepends=True) if line.endswith("\n")]

    def names():
        return [entry["event"] for entry in entries()]

    proxy_source = pathlib.Path(manifest["proxy"]).read_text()
    pinned, = set(re.findall(r"/nix/store/[a-z0-9]{32}-fleet-darwin-tlamini-known-hosts(?=\s)", proxy_source))
    assert pathlib.Path(pinned).read_text() == manifest["hostAlias"] + " " + " ".join(manifest["hostPublicKey"].split()[:2]) + "\n"
    expected_control = ["-F", "/dev/null", "-T"]
    for opt in ["BatchMode=yes", "StrictHostKeyChecking=yes", "UserKnownHostsFile=" + pinned,
                "GlobalKnownHostsFile=/dev/null", "HostKeyAlgorithms=ssh-ed25519", "UpdateHostKeys=no",
                "ForwardAgent=no", "IdentityAgent=none", "ClearAllForwardings=yes", "PermitLocalCommand=no",
                "IdentitiesOnly=yes"]:
        expected_control += ["-o", opt]
    expected_control += ["-i", str(credentials / "vmctl-key"), "-o", "ServerAliveInterval=15",
                         "-o", "ServerAliveCountMax=3", "-o", "ConnectTimeout=10",
                         "-l", manifest["vmctlUser"], "--", manifest["hostAlias"]]
    for role in ("monitor", "relay"):
        manifest[role], = re.findall(r"/nix/store/[a-z0-9]{32}-fleet-darwin-" + role + r"(?=[,\s])", proxy_source)
    executables = {}
    for name in ("proxy", "monitor", "relay", "wrapper", "recovery", "cleanup"):
        artifact = pathlib.Path(manifest[name])
        subprocess.run(["bash", "-n", artifact], check=True)
        subprocess.run(["shellcheck", artifact], check=True)
        # The configured directory is a literal marker so evaluation is pure;
        # relocate it to the private directory before running. The monitor and
        # relay must be those wired by the actual ExecStart script.
        staged = work / artifact.name
        executables[name] = staged
    for name, staged in executables.items():
        source = pathlib.Path(manifest[name]).read_text().replace(manifest["runtimeDir"], str(runtime))
        for dependency in ("monitor", "relay"):
            source = source.replace(manifest[dependency], str(executables[dependency]))
        staged.write_text(source)
        staged.chmod(0o700)

    # Exercise the generated hub entry point, recording argv rather than
    # re-parsing command text or opening a real SSH connection.
    arguments = ["-T", "-o", "UserKnownHostsFile=/fixture known hosts", "--", "fleet-darwin",
                 "", "remote arg with spaces", "$(not executed);*", "line one\nline two"]
    subprocess.run([executables["wrapper"], *arguments], check=True, timeout=8,
                   env=dict(env, FIXTURE_SCENARIO="wrapper", SHELL="/sbin/nologin"))
    assert entries() == [{"event": "wrapper", "shell": manifest["shell"], "argv": [
        "-F", "/dev/null", "-o", f"ProxyCommand={manifest['socat']} -b 65536 STDIO UNIX-CONNECT:{runtime / 'vsock.sock'}",
        *arguments,
    ]}]

    def clean_files():
        assert not (runtime / "known_hosts").exists(), "stale known_hosts after proxy exit"
        assert not (runtime / "vsock.sock").exists(), "stale vsock.sock after proxy exit"

    def scenario(mode, expected, message=None):
        events_path.unlink(missing_ok=True)
        for marker in ("notify-complete", "probe-attempted"):
            (runtime / marker).unlink(missing_ok=True)
        (credentials / "vmctl-key").write_text(worker if mode == "worker-key-reused-vmctl" else vmctl)
        (credentials / "relay-key").write_text({"duplicate-key": vmctl, "worker-key-reused": worker}.get(mode, relay))
        this_env = dict(env, FIXTURE_SCENARIO=mode)
        with stdout.open("wb") as out, stderr.open("wb") as err:
            process = subprocess.Popen([executables["proxy"]], stdout=out, stderr=err, start_new_session=True, env=this_env)
            try:
                if mode in {"term", "retry", "hung-control"}:
                    deadline = time.monotonic() + 8
                    while "notify" not in names() and process.poll() is None and time.monotonic() < deadline:
                        time.sleep(0.01)
                    assert "notify" in names() and process.poll() is None, (mode, stderr.read_text())
                    assert (runtime / "vsock.sock").is_socket()
                    process.send_signal(signal.SIGTERM)
                status = process.wait(timeout=23 if mode == "hung-control" else 14)
                assert status == expected, (mode, status, stderr.read_text())
                if message:
                    assert message in stderr.read_text(), (mode, stderr.read_text())
                record = names()
                for event in entries():
                    if event["event"] == "ssh" and event["account"] == manifest["vmctlUser"]:
                        assert event["argv"] == expected_control
                if mode in {"term", "retry", "post-ready-exit", "listener-exit", "hung-control"}:
                    assert record.index("probe") < record.index("notify"), (mode, record)
                    if mode != "hung-control":
                        assert record.index("notify") < record.index("control-exit"), record
                    if mode in {"term", "retry", "listener-exit"}:
                        assert record.index("notify") < record.index("control-eof") < record.index("control-exit"), record
                    if mode == "retry":
                        assert record.count("probe") == 2 and record[record.index("notify") - 1] == "probe"
                    if mode == "hung-control":
                        deadline = time.monotonic() + 2
                        while "control-term" not in names() and time.monotonic() < deadline:
                            time.sleep(0.01)
                        assert record.index("notify") < record.index("control-eof"), record
                        assert [event["signal"] for event in entries() if event["event"] == "control-term"] == [signal.SIGTERM]
                    clean_files()  # The monitor must do this itself, before ExecStopPost.
                    deadline = time.monotonic() + 2
                    while "relay-exit" not in names() and time.monotonic() < deadline:
                        time.sleep(0.01)
                    assert "relay-exit" in names(), (mode, names())
                else:
                    assert "notify" not in record and not (runtime / "known_hosts").exists(), (mode, record)
                    if mode in {"duplicate-key", "worker-key-reused", "worker-key-reused-vmctl"}:
                        assert "ssh" not in record, record
                    elif mode in ("bad-signature", "pre-auth-banner", "wrong-order"):
                        assert "probe" in record, (mode, record)
                    else:
                        assert "ssh" in record and "listener" not in record, (mode, record)
            finally:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=5)
                # Failed startup gets ExecStopPost even when the monitor never ran.
                subprocess.run([executables["cleanup"]], check=True, env=this_env)
        clean_files()

    scenario("term", 0)
    scenario("retry", 0)
    scenario("hung-control", 0, "the control session did not end in time")
    scenario("listener-exit", 1, "relay listener exited unexpectedly")
    scenario("ready-timeout", 1, "ended or timed out before READY")
    scenario("bad-signature", 1, "the key exchange signature is wrong")
    scenario("pre-auth-banner", 1, "the server sent a message before authentication")
    scenario("wrong-order", 1, "the key exchange did not complete")
    scenario("duplicate-key", 1, "are the same key")
    scenario("worker-key-reused", 1, "is the guest worker key")
    scenario("worker-key-reused-vmctl", 1, "is the guest worker key")
    scenario("wrong-invocation", 1, "unexpected control response")
    scenario("malformed", 1, "unexpected control response")
    scenario("too-long", 1, "control response too long")
    scenario("nul", 1, "NUL byte in the control response")
    scenario("pre-ready-exit", 1, "ended or timed out before READY")
    scenario("post-ready-exit", 1, "control session exited unexpectedly")

    events_path.unlink()
    subprocess.run([executables["relay"]], check=True, timeout=8, env=dict(env, FIXTURE_SCENARIO="relay"))
    assert names() == ["ssh", "relay-session"] and entries()[0]["account"] == "fleet-darwin-relay"

    proxy = "sandboxvm-fleet-darwin.service"
    recycler = "fleet-recycler-darwin.service"
    for mode, expected in (
        ("inactive", [["is-failed", "--quiet", proxy]]),
        ("recycler-failed", [["is-failed", "--quiet", proxy]]),
        ("proxy-failed", [["is-failed", "--quiet", proxy], ["start", proxy], ["is-failed", "--quiet", recycler]]),
        ("both-failed", [["is-failed", "--quiet", proxy], ["start", proxy], ["is-failed", "--quiet", recycler], ["start", recycler]]),
    ):
        events_path.unlink()
        subprocess.run([executables["recovery"]], check=True, timeout=8, env=dict(env, FIXTURE_SCENARIO=mode))
        assert [event["argv"] for event in entries()] == expected, (mode, entries())


with tempfile.TemporaryDirectory(prefix="fleet-proxy-", dir="/tmp") as work:
    run_checks(json.loads(pathlib.Path(sys.argv[1]).read_text()), pathlib.Path(work))
print("Darwin proxy: verified publication, shutdown, startup failure isolation, and failed-only recovery")
