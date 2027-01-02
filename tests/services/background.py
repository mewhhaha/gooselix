"""Live TCP tests for the dap_background.rs stop, startup and request races."""
from concurrent.futures import ThreadPoolExecutor
import errno
import os
from pathlib import Path
import socket
import subprocess
import tempfile

from child_adapter import connection
from peer import read


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()


def expect_cancelled(peer):
    # Closing a TCP socket with the initialize response still unread can
    # produce a reset instead of EOF. Neither path should send a launch.
    try:
        assert read(peer.stream) is None
    except ConnectionResetError:
        pass


def run(listener):
    # Cancel both while initialize is pending and with a completed response
    # waiting for the editor to publish the prepared client.
    with connection(listener) as waiting:
        waiting.expect("initialize")
        expect_cancelled(waiting)
    with connection(listener) as prepared:
        prepared.initialize()
        expect_cancelled(prepared)

    with connection(listener) as peer:
        peer.initialize()
        launch = peer.expect("launch")
        assert launch["arguments"] == {"program": "test program"}
        peer.event("initialized")
        a = peer.expect("setBreakpoints")
        b = peer.expect("setBreakpoints")
        assert a["arguments"]["source"]["path"] == "/tmp/one.rs"
        assert a["arguments"]["breakpoints"] == [{"line": 1}]
        assert b["arguments"]["source"]["path"] == "/tmp/two.rs"
        assert b["arguments"]["breakpoints"] == [{"line": 2}]

        # A barrier sent after editing the first list twice. Neither edit
        # can send a new request until the previous revision is settled.
        peer.reply(peer.expect("setExceptionBreakpoints"))
        peer.send(type="response", command="setBreakpoints", request_seq=a["seq"],
                  success=False, message="discarded revision")
        latest = peer.expect("setBreakpoints")
        assert latest["arguments"]["breakpoints"] == [{"line": 3}]
        peer.reply(latest, breakpoints=[dict(id=20, verified=True, line=5, message="Relocated")])
        # Wait until the editor has applied this ack before releasing b.
        # A premature configurationDone would arrive before this barrier.
        peer.reply(peer.expect("setExceptionBreakpoints"))
        peer.reply(b, breakpoints=[dict(id=21, verified=True, line=2)])
        peer.reply(peer.expect("configurationDone"))
        peer.reply(launch)

        peer.event("stopped", reason="breakpoint", threadId=7, allThreadsStopped=True)
        old = peer.expect("stackTrace")
        assert old["arguments"]["threadId"] == 7
        threads = peer.expect("threads")
        step = peer.expect("next")  # no duplicate stackTrace on re-selection
        assert step["arguments"]["threadId"] == 7
        peer.reply(old, stackFrames=[dict(id=1, name="old", line=1, column=1)])
        peer.reply(threads, threads=[dict(id=7, name="old thread")])
        peer.event("stopped", reason="step", threadId=9)
        peer.reply(step)
        current = peer.expect("stackTrace")
        assert current["arguments"]["threadId"] == 9
        peer.reply(current, stackFrames=[dict(id=2, name="current", line=1, column=1)])

        # Cancelling another startup must leave the paused target usable.
        with connection(listener) as replacement:
            replacement.expect("initialize")
            expect_cancelled(replacement)
        evaluation = peer.expect("evaluate")
        assert evaluation["arguments"]["frameId"] == 2
        peer.reply(evaluation, result="in frame nine", variablesReference=0)
        peer.reply(peer.expect("disconnect"))


def address(sock):
    host, port = sock.getsockname()[:2]
    return f"[{host}]:{port}" if sock.family == socket.AF_INET6 else f"{host}:{port}"


def check(family, host):
    with socket.socket(family) as listener, socket.socket(family) as refused, socket.socket(family) as busy:
        for sock in (listener, refused, busy):
            sock.bind((host, 0))
        listener.listen()
        listener.settimeout(4)
        # Fill the Linux loopback accept queue, without reaching any external
        # address. The next nonblocking connect must remain pending.
        busy.listen(0)
        with socket.create_connection(busy.getsockname()[:2], timeout=1), \
                ThreadPoolExecutor(1) as pool, tempfile.TemporaryDirectory() as directory:
            task = pool.submit(run, listener)
            result = subprocess.run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--",
                                     "--dap-background", address(listener), address(refused),
                                     address(busy)], cwd=directory, timeout=12)
            result.check_returncode()
            task.result(timeout=3)
        print(f"Debugger loopback passed on {host}")


def main():
    check(socket.AF_INET, "127.0.0.1")
    if socket.has_ipv6:
        try:
            check(socket.AF_INET6, "::1")
        except OSError as error:
            if error.errno not in (errno.EADDRNOTAVAIL, errno.EAFNOSUPPORT, errno.EPROTONOSUPPORT):
                raise
            print(f"IPv6 loopback unavailable: {error}")


if __name__ == "__main__":
    main()
