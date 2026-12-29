import concurrent.futures
import contextlib
import errno
import os
import pathlib
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

TIMEOUT = 8
CLIENT = os.path.abspath("./vsock-connect")
FAST_CLIENT = os.path.abspath("./vsock-connect-fast")
BRIDGE = os.path.abspath("./bridge-unit")
NET_SINK = os.path.abspath("./net-sink-exec")


def require_status(result, expected):
    assert result.returncode == expected, (result.args, result.returncode, result.stderr)


def datagram_child(marker, status, descriptor, *_):
    marker = pathlib.Path(marker)
    if status == "await-signal":
        def received(signum, _frame):
            marker.with_suffix(".signal").write_text(str(signum))
            signal.signal(signum, signal.SIG_DFL)
            os.kill(os.getpid(), signum)

        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, received)
        marker.touch(exist_ok=False)
        while True:
            signal.pause()
    marker.touch(exist_ok=False)
    with socket.socket(fileno=int(descriptor)) as guest:
        assert guest.getsockopt(socket.SOL_SOCKET, socket.SO_TYPE) == socket.SOCK_DGRAM
        for _ in range(2000):
            assert guest.send(bytes(1024)) == 1024
    if status == "term":
        os.kill(os.getpid(), signal.SIGTERM)
    sys.exit(int(status))


def test_sink(directory):
    marker = pathlib.Path(directory, "started")
    base = [NET_SINK, sys.executable, __file__, "child", str(marker)]
    for args in (["0", "3"], ["0", "@NET_FD@", "@NET_FD@"]):
        require_status(subprocess.run(base + args, capture_output=True, timeout=TIMEOUT), 2)
        assert not marker.exists(), "invalid net-fd must not start a child"
    for status, expected in [("0", 0), ("42", 42), ("term", 128 + signal.SIGTERM)]:
        require_status(subprocess.run(base + [status, "@NET_FD@"], capture_output=True, timeout=TIMEOUT), expected)
        assert marker.is_file(), "valid net-fd did not start a child"
        marker.unlink()
    for sig in (signal.SIGTERM, signal.SIGINT):
        with child(*base, "await-signal", "@NET_FD@", start_new_session=True) as process:
            deadline = time.monotonic() + TIMEOUT
            while not marker.exists() and process.poll() is None and time.monotonic() < deadline:
                time.sleep(0.01)
            assert marker.is_file() and process.poll() is None
            process.send_signal(sig)  # Target the wrapper PID, not the process group.
            assert process.wait(timeout=TIMEOUT) == 128 + sig
            seen = marker.with_suffix(".signal")
            assert seen.read_text() == str(sig)
            seen.unlink()
            marker.unlink()


@contextlib.contextmanager
def child(*argv, **kwargs):
    with subprocess.Popen(argv, stderr=subprocess.PIPE, **kwargs) as process:
        try:
            yield process
        finally:
            if kwargs.get("start_new_session"):
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
            elif process.poll() is None:
                process.kill()
            process.wait(timeout=TIMEOUT)


def configured(sock):
    sock.settimeout(TIMEOUT)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    return sock


def read_exact(recv, length):
    data = bytearray()
    while len(data) < length:
        chunk = recv(min(65536, length - len(data)))
        assert chunk, ("premature EOF", len(data), length)
        data.extend(chunk)
    return data


def full_duplex(left_write, left_read, left_close, right):
    # Constrain the kernel buffers, then overlap both >256KiB writes while neither
    # side has drained the entire opposite stream. Compare all bytes in both directions.
    left_data = bytes(range(256)) * 1589
    right_data = bytes(range(255, -1, -1)) * 1637
    begin = threading.Barrier(3, timeout=TIMEOUT)

    def send(write, data):
        begin.wait()
        write(data)

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as threads:
        writes = [threads.submit(send, left_write, left_data), threads.submit(send, right.sendall, right_data)]
        begin.wait()
        toward_right = threads.submit(read_exact, right.recv, len(left_data))
        toward_left = threads.submit(read_exact, left_read, len(right_data))
        for write in writes:
            write.result(timeout=TIMEOUT)
        assert toward_right.result(timeout=TIMEOUT) == left_data, "left-to-right data differs"
        assert toward_left.result(timeout=TIMEOUT) == right_data, "right-to-left data differs"
    left_close()
    assert right.recv(1) == b"", "relay did not propagate first half-close"
    right.sendall(b"after-left-FIN\x00\xff")
    right.shutdown(socket.SHUT_WR)
    assert read_exact(left_read, 16) == b"after-left-FIN\x00\xff"
    assert left_read(1) == b"", "relay did not propagate reverse half-close"


def test_connect(directory):
    address = str(pathlib.Path(directory, "socket"))
    with configured(socket.socket(socket.AF_UNIX)) as listener:
        listener.bind(address)
        listener.listen()
        with child(CLIENT, address, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
            with configured(listener.accept()[0]) as remote:
                process.stdin.write(b"ping\x00\xff")
                process.stdin.close()
                assert read_exact(remote.recv, 6) == b"ping\x00\xff" and remote.recv(1) == b""
                remote.sendall(b"pong\x00\x80")
                remote.shutdown(socket.SHUT_WR)
                assert process.wait(timeout=TIMEOUT) == 0
                assert process.stdout.read() == b"pong\x00\x80"

        # stdin and stdout share one socket, just as when launched by socat.
        local, peer = map(configured, socket.socketpair())
        with local, peer, child(CLIENT, address, stdin=peer, stdout=peer) as process:
            peer.close()
            with configured(listener.accept()[0]) as remote:
                full_duplex(local.sendall, local.recv, lambda: local.shutdown(socket.SHUT_WR), remote)
            assert process.wait(timeout=TIMEOUT) == 0, process.stderr.read()

        with child(CLIENT, "--banner", "1500", address, stdout=subprocess.PIPE) as process:
            with configured(listener.accept()[0]) as remote:
                remote.sendall(b"SSH-2.0-Test\r\n")
                # Leave the peer open: a complete line, not EOF, ends the probe.
                assert process.wait(timeout=1) == 0
                assert process.stdout.read() == b"SSH-2.0-Test\n"
        banner_cases = [
            (b"SSH-2.0-a\x1b[2Jz\r\n", b"SSH-2.0-a[2Jz\n"),
            (b"SSH-2.0-a\x1b]8;;https://example.invalid\x07z\n", b"SSH-2.0-a]8;;https://example.invalidz\n"),
            (b"SSH-2.0-a\x1b]52;c;Zml4dHVyZQ==\x1b\\z\n", b"SSH-2.0-a]52;c;Zml4dHVyZQ==\\z\n"),
            (b"SSH-2.0-a\xf3\xa0\x81\x81z\n", b"SSH-2.0-az\n"),
        ]
        for wire, expected in banner_cases:
            with child(CLIENT, "--banner", "1500", address, stdout=subprocess.PIPE) as process:
                with configured(listener.accept()[0]) as remote:
                    remote.sendall(wire)
                    assert process.wait(timeout=1) == 0
                    assert process.stdout.read() == expected

        # Capacity includes only the bytes read from the wire; the output
        # always has a newline for a complete or capacity-limited banner.
        prefix = b"SSH-2.0-"
        line_255 = prefix + b"a" * 247
        line_256 = line_255 + b"Z"
        for wire, eof, status, stdout, stderr in [
            (line_255 + b"\n", False, 0, line_255 + b"\n", b""),
            (line_256 + b"\n", False, 0, line_256 + b"\n", b""),
            (line_256 + b"b" * 44 + b"\n", False, 0, line_256 + b"\n", b""),
            (prefix + b"partial", True, 1, b"", b"vsock-connect: no banner\n"),
        ]:
            with child(CLIENT, "--banner", "1500", address, stdout=subprocess.PIPE) as process:
                with configured(listener.accept()[0]) as remote:
                    remote.sendall(wire)
                    if eof:
                        remote.shutdown(socket.SHUT_WR)
                    out, err = process.communicate(timeout=1)
                    assert (process.returncode, out, err) == (status, stdout, stderr), (len(wire), out, err)

        with child(CLIENT, "--banner", "1500", address, stdout=subprocess.PIPE) as process:
            with configured(listener.accept()[0]):
                before = time.monotonic()
                assert process.wait(timeout=TIMEOUT) == 1
                assert time.monotonic() - before >= 1.0, "silent socket failed before the timeout"
                assert process.stdout.read() == b""

        link = pathlib.Path(directory, "link")
        link.symlink_to(address)
        plain = pathlib.Path(directory, "plain")
        plain.touch()
        for path, status in [(link, 1), (plain, 1), ("/" + "x" * 256, 2)]:
            result = subprocess.run([CLIENT, path], stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)
            require_status(result, status)
            assert result.stdout == b""


def test_deadlines(directory):
    address = str(pathlib.Path(directory, "deadlines.sock"))
    with configured(socket.socket(socket.AF_UNIX)) as listener:
        listener.bind(address)
        listener.listen(0)
        with child(FAST_CLIENT, address, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
            with configured(listener.accept()[0]) as remote:
                started = time.monotonic()
                assert process.wait(timeout=2) == 1
                assert time.monotonic() - started >= 0.1
                assert b"idle timeout" in process.stderr.read()
                assert process.stdout.read() == b"" and remote.recv(1) == b""

        # On Linux listen(0) accepts one queued connect, then nonblocking
        # connect reports EAGAIN. Keep the queue full until the tested deadline.
        with socket.socket(socket.AF_UNIX) as queued:
            queued.connect(address)
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM | socket.SOCK_NONBLOCK) as probe:
                assert probe.connect_ex(address) == errno.EAGAIN, "fixture did not fill AF_UNIX backlog"
            started = time.monotonic()
            result = subprocess.run([FAST_CLIENT, address], stdin=subprocess.DEVNULL, capture_output=True,
                                    timeout=2, env=dict(os.environ, LC_ALL="C"))
            assert time.monotonic() - started >= 0.15
            require_status(result, 1)
            assert b"Connection timed out" in result.stderr and result.stdout == b""
            listener.accept()[0].close()

        with child(FAST_CLIENT, address, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
            with configured(listener.accept()[0]) as remote:
                process.stdin.write(b"next")
                process.stdin.close()
                assert read_exact(remote.recv, 4) == b"next" and remote.recv(1) == b""
                remote.sendall(b"ok")
                remote.shutdown(socket.SHUT_WR)
                assert process.wait(timeout=2) == 0 and process.stdout.read() == b"ok"


def test_bridge():
    first, left = map(configured, socket.socketpair())
    second, right = map(configured, socket.socketpair())
    with first, second, left, right:
        args = [str(left.fileno()), str(right.fileno())]
        with child(BRIDGE, *args, pass_fds=(left.fileno(), right.fileno())) as process:
            left.close()
            right.close()
            full_duplex(first.sendall, first.recv, lambda: first.shutdown(socket.SHUT_WR), second)
            assert process.wait(timeout=TIMEOUT) == 0, process.stderr.read()


if __name__ == "__main__":
    if len(sys.argv) > 1:
        datagram_child(*sys.argv[2:])
    with tempfile.TemporaryDirectory(prefix="fleet-c-", dir="/tmp") as work:
        test_sink(work)
        test_connect(work)
        test_deadlines(work)
    test_bridge()
    print("Darwin C helpers: datagram fd/status and signals, stream transfer/deadlines, banner/path guards, bridge outcomes/port/CID/NODELAY")
