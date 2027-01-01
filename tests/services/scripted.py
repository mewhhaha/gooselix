"""Drive an editor in a pseudo-terminal together with a protocol peer owned by the test.

The peer program is a relay. It connects the editor's pipes to a local socket,
so one script can press keys, answer requests in any order and read the screen.
"""
import contextlib
import fcntl
import itertools
import json
import os
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cli import EXE
from interactive_reference import controlling_tty
from peer import read, write
from terminal import Frames
from workspace_sessions import environment

ROWS, COLUMNS = 24, 120
RELAY = r"""
import os, socket, sys, threading
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
def upload():
    while data := os.read(0, 65536): s.sendall(data)
    s.shutdown(socket.SHUT_WR)
threading.Thread(target=upload, daemon=True).start()
while data := s.recv(65536):
    while data: data = data[os.write(1, data):]
"""


class Screen(Frames):
    """Frames, plus the erase sequences that the Rust terminal backend sends."""

    def feed(self, chunk):
        for part in re.split(rb"(\x1b\[[012]?K)", chunk):
            if not re.fullmatch(rb"\x1b\[[012]?K", part):
                super().feed(part)
            elif part in (b"\x1b[K", b"\x1b[0K"):
                del self.rows.setdefault(self.y, [])[self.x:]

    def row(self, y):
        return "".join(self.rows.get(y, [])).rstrip()


class Peer:
    """One connection from the editor. Messages are queued by a reader thread."""

    def __init__(self, sock, auto):
        self.stream = sock.makefile("rwb", buffering=0)
        self.sock = sock
        self.auto = auto
        self.queue = []
        self.closed = False
        self.seq = itertools.count(100)
        self.lock = threading.Lock()
        threading.Thread(target=self.pump, daemon=True).start()

    def pump(self):
        with contextlib.suppress(OSError, ValueError):
            while message := read(self.stream):
                name = message.get("command") if message.get("type") == "request" else message.get("method")
                answer = self.auto.get(name)
                self.queue.append(message)
                if answer is not None:
                    answer(self, message)
        self.closed = True

    def raw(self, message):
        with self.lock, contextlib.suppress(OSError):
            write(message, stream=self.stream)

    # Debug adapter messages.
    def send(self, **fields):
        self.raw({"seq": next(self.seq), **fields})

    def event(self, event, **body):
        self.send(type="event", event=event, body=body)

    def answer(self, request, body=None, **fields):
        fields.setdefault("success", True)
        if body is not None:
            fields["body"] = body
        self.send(type="response", command=request["command"], request_seq=request["seq"], **fields)

    # Language server messages.
    def notify(self, method, params):
        self.raw({"jsonrpc": "2.0", "method": method, "params": params})

    def call(self, method, params, key="call"):
        self.raw({"jsonrpc": "2.0", "id": key, "method": method, "params": params})

    def result(self, request, result):
        self.raw({"jsonrpc": "2.0", "id": request["id"], "result": result})

    def close(self):
        with contextlib.suppress(OSError):
            self.sock.shutdown(socket.SHUT_RDWR)
            self.sock.close()


class Script:
    def __init__(self, exe, base, auto):
        self.exe = exe
        self.base = base
        self.auto = auto
        self.peers = []
        self.screen = Screen()
        self.env = environment(str(base))
        self.listener = socket.socket(socket.AF_UNIX)
        self.path = str(base / "peer.sock")
        self.listener.bind(self.path)
        self.listener.listen()
        self.app = None
        threading.Thread(target=self.accept, args=(self.listener,), daemon=True).start()

    def accept(self, listener):
        with contextlib.suppress(OSError):
            while True:
                sock, _ = listener.accept()
                self.peers.append(Peer(sock, self.auto))

    def tcp(self):
        """Listen on loopback for :debug-remote and child sessions."""
        self.remote = socket.create_server(("127.0.0.1", 0))
        threading.Thread(target=self.accept, args=(self.remote,), daemon=True).start()
        return self.remote.getsockname()[1]

    def configure(self, languages, editor=""):
        config = self.base / "config/helix"
        config.mkdir(parents=True, exist_ok=True)
        relay = self.base / "relay.py"
        relay.write_text(RELAY)
        command = f"command = {json.dumps(sys.executable)}\nargs = {json.dumps(['-I', str(relay), self.path])}\n"
        (config / "languages.toml").write_text(languages.replace("@relay@", command))
        (config / "config.toml").write_text(editor)

    def start(self, *args):
        self.master, slave = os.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLUMNS, 0, 0))
        self.app = subprocess.Popen([self.exe, *map(str, args)], cwd=self.base, env=self.env, stdin=slave, stdout=slave,
                                    stderr=slave, preexec_fn=controlling_tty)
        os.close(slave)
        self.wait(lambda: self.screen.rows.get(ROWS - 2), "first frame")
        self.settle()

    def read(self, timeout):
        if select.select([self.master], [], [], timeout)[0]:
            try:
                data = os.read(self.master, 65536)
            except OSError:
                return False
            self.screen.feed(data)
            return True
        return False

    def wait(self, check, label="condition", timeout=8):
        end = time.monotonic() + timeout
        while not (value := check()):
            if time.monotonic() > end or self.app.poll() is not None:
                raise AssertionError((str(self.exe), label, self.status, self.received(), self.text()))
            self.read(0.02)
        return value

    def received(self):
        return [[m.get("command") or m.get("method") or "reply" for m in peer.queue] for peer in self.peers]

    def settle(self, quiet=0.25, timeout=8):
        """Wait until neither the terminal nor any peer has been active for a while."""
        end = time.monotonic() + timeout
        last = time.monotonic()
        seen = None
        while time.monotonic() - last < quiet and time.monotonic() < end:
            state = [len(peer.queue) for peer in self.peers]
            if self.read(0.02) or state != seen:
                last = time.monotonic()
            seen = state

    def keys(self, text):
        os.write(self.master, text.encode() if isinstance(text, str) else text)

    def take(self, name, peer=-1):
        """Wait for a message. Earlier messages stay queued."""
        def find():
            if not self.peers or peer >= len(self.peers):
                return None
            queue = self.peers[peer].queue
            for i, message in enumerate(queue):
                if name in (message.get("command"), message.get("method")):
                    return queue.pop(i)
            return None

        return self.wait(find, name)

    def expect_status(self, text):
        self.wait(lambda: self.status == text, f"status {text!r}")

    @property
    def status(self):
        return self.screen.row(ROWS - 1)

    def text(self):
        return "\n".join(self.screen.row(y) for y in range(ROWS))

    def drain(self):
        """Return and forget everything the editor has sent so far."""
        out = []
        for i, peer in enumerate(self.peers):
            while peer.queue:
                message = peer.queue.pop(0)
                message = {k: v for k, v in message.items() if k not in ("jsonrpc",)}
                out.append((i, message))
        return out

    def quit(self):
        self.keys("\x1b[27u:qa!\r")
        end = time.monotonic() + 5
        while self.app.poll() is None and time.monotonic() < end:
            self.read(0.02)
        return self.app.poll()

    def wait_closed(self):
        """Wait for the peers' last messages after the editor has gone."""
        end = time.monotonic() + 2
        while not all(peer.closed for peer in self.peers) and time.monotonic() < end:
            time.sleep(0.01)

    def cleanup(self):
        if self.app and self.app.poll() is None:
            self.app.kill()
        if self.app:
            self.app.wait()
            os.close(self.master)
        for peer in self.peers:
            peer.close()
        self.listener.close()
        if hasattr(self, "remote"):
            self.remote.close()


@contextlib.contextmanager
def script(exe, auto=None):
    with tempfile.TemporaryDirectory() as tmp:
        item = Script(exe, Path(tmp).resolve(), auto or {})
        try:
            yield item
        finally:
            item.cleanup()


def editors(reference):
    return [*([reference.resolve()] if reference else []), EXE]
