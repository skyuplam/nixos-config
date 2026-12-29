"""Synthetic Linux-only doubles: no SSH session, network service, or systemd manager."""
import json
import os
import pathlib
import signal
import socket
import stat
import sys
import time

runtime = pathlib.Path(os.environ["FIXTURE_RUNTIME"])
events = pathlib.Path(os.environ["FIXTURE_EVENTS"])
scenario = os.environ["FIXTURE_SCENARIO"]
program = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]


def append(event, **details):
    with events.open("a") as log:
        log.write(json.dumps({"event": event, **details}) + "\n")


if program == "ssh-keygen":
    assert args[:4] == ["-y", "-P", "", "-f"] and len(args) == 5
    # Fixture credential files contain public keys only; they are not usable by SSH.
    print(pathlib.Path(args[4]).read_text().strip())
elif program == "ssh":
    if scenario == "wrapper":
        append("wrapper", argv=args, shell=os.environ["SHELL"])
        sys.exit(0)
    account = args[args.index("-l") + 1]
    append("ssh", account=account, argv=args)
    if account == "fleet-darwin-vmctl":
        invocation = os.environ["INVOCATION_ID"]
        assert sys.stdin.readline() == f"start {invocation}\n"
        host_key = os.environ["FIXTURE_HOST_KEY"]
        if scenario == "ready-timeout":
            assert sys.stdin.read() == ""
            sys.exit(0)
        if scenario == "pre-ready-exit":
            sys.exit(7)
        if scenario == "wrong-invocation":
            invocation = "0" * 32
        if scenario == "malformed":
            print("READY missing-fields", flush=True)
        elif scenario == "too-long":
            print(f"READY {invocation} " + "x" * 300, flush=True)
        elif scenario == "nul":
            print(f"READY {invocation} {host_key}\0", flush=True)
        else:
            print(f"READY {invocation} {host_key}", flush=True)
        if scenario == "post-ready-exit":
            while not (runtime / "notify-complete").exists():
                time.sleep(0.01)
            append("control-exit")
            sys.exit(7)
        if scenario == "hung-control":
            def on_control_term(signum, _frame):
                append("control-term", signal=signum)
                sys.exit(0)

            signal.signal(signal.SIGTERM, on_control_term)
        assert sys.stdin.read() == "", "expected control teardown via EOF"
        append("control-eof")
        if scenario == "hung-control":
            while True:
                time.sleep(0.1)
        # Distinguish closing fd 7 from waiting for the host to finish teardown.
        time.sleep(0.2)
        append("control-exit")
    elif account == "fleet-darwin-relay":
        assert args[args.index("-i") + 1] == str(pathlib.Path(os.environ["CREDENTIALS_DIRECTORY"]) / "relay-key")
        assert args[-2:] == ["--", "darwin-host.fixture"] and "StrictHostKeyChecking=yes" in args
        append("relay-session")
    else:
        assert not (runtime / "known_hosts").exists(), "known_hosts was published before probing"
        staged_path, = runtime.glob("known_hosts.tmp.*")
        options = [
            "BatchMode=yes", "PreferredAuthentications=none", "PubkeyAuthentication=no",
            "PasswordAuthentication=no", "KbdInteractiveAuthentication=no", "GSSAPIAuthentication=no",
            "IdentityAgent=none", "StrictHostKeyChecking=yes", f"UserKnownHostsFile={staged_path}",
            "GlobalKnownHostsFile=/dev/null", "HostKeyAlias=fleet-darwin", "HostKeyAlgorithms=ssh-ed25519",
            "UpdateHostKeys=no", "ForwardAgent=no", "ClearAllForwardings=yes", "PermitLocalCommand=no",
            f"ProxyCommand={os.environ['FIXTURE_SOCAT']} STDIO UNIX-CONNECT:{runtime / 'vsock.sock'}",
            "ConnectTimeout=10", "LogLevel=DEBUG1",
        ]
        expected = ["-F", "/dev/null", "-T"] + [part for option in options for part in ("-o", option)]
        expected += ["-l", os.environ["FIXTURE_GUEST_USER"], "--", "fleet-darwin"]
        assert args == expected, (args, expected)
        assert staged_path.read_text() == "fleet-darwin " + os.environ["FIXTURE_HOST_KEY"] + "\n"
        append("probe")
        if scenario == "retry" and not (runtime / "probe-attempted").exists():
            (runtime / "probe-attempted").touch()
            sys.exit(255)
        known = "debug1: Host 'fleet-darwin' is known and matches the ED25519 host key."
        auth = "debug1: Authentications that can continue: publickey"
        denied = "fleet-darwin: Permission denied (publickey)."
        newkeys = "debug1: SSH2_MSG_NEWKEYS received"
        service = "debug1: SSH2_MSG_SERVICE_ACCEPT received"
        lines = [known, newkeys, service, auth, denied]
        if scenario == "bad-signature":
            lines = [known, "ssh_dispatch_run_fatal: incorrect signature"]
        elif scenario == "pre-auth-banner":
            lines.insert(0, "debug1: Remote: untrusted pre-authentication banner")
        elif scenario == "wrong-order":
            lines = [known, service, newkeys, auth, denied]
        print(*lines, sep="\n", file=sys.stderr)
        sys.exit(255)
elif program == "socat":
    assert args[:6] == ["-b", "65536", "-T", "330", "-t", "30"]
    listener, handler = args[6:]
    path, *options = listener.removeprefix("UNIX-LISTEN:").split(",")
    assert path == str(runtime / "vsock.sock")
    assert {"mode=0660", "group=fleet-hub-darwin", "fork", "max-children=4"} <= set(options)
    assert handler.startswith("EXEC:") and "," not in handler
    def on_term(_signum, _frame):
        append("relay-exit")
        sys.exit(0)

    signal.signal(signal.SIGTERM, on_term)
    append("listener", argv=args)
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(path)
        server.listen()
        while True:
            if scenario == "listener-exit" and (runtime / "notify-complete").exists():
                append("relay-exit")
                sys.exit(7)
            time.sleep(0.1)
elif program == "systemd-notify":
    assert "--ready" in args and "--exec" in args
    known_hosts = runtime / "known_hosts"
    assert stat.S_IMODE(known_hosts.stat().st_mode) == 0o440
    assert known_hosts.read_text() == "fleet-darwin " + os.environ["FIXTURE_HOST_KEY"] + "\n"
    append("notify")
    (runtime / "notify-complete").touch()
    command = args[args.index("--") + 1:]
    os.execv(command[0], command)
elif program == "systemctl":
    append("systemctl", argv=args)
    if args[0] == "is-failed":
        assert args[1] == "--quiet" and len(args) == 3
        failed = {
            "inactive": set(),
            "proxy-failed": {"sandboxvm-fleet-darwin.service"},
            "both-failed": {"sandboxvm-fleet-darwin.service", "fleet-recycler-darwin.service"},
            "recycler-failed": {"fleet-recycler-darwin.service"},
        }[scenario]
        sys.exit(0 if args[2] in failed else 3)
else:
    raise SystemExit("unexpected proxy tool: " + program)
