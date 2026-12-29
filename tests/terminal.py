"""Exercise the actual Linux terminal backend over a pseudo-terminal."""
import base64
import fcntl
import os
import re
import select
import signal
import struct
import subprocess
import termios
import time
import unittest

from cli import EXE, Sandbox


CSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
LEAVE = b"\x1b[?1049l"


class Terminal(Sandbox):
    def resize(self, rows, columns):
        size = struct.pack("HHHH", rows, columns, 0, 0)
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, size)
        if hasattr(self, "app"):
            self.app.send_signal(signal.SIGWINCH)

    def start(self, *args):
        self.master, self.slave = os.openpty()
        self.addCleanup(os.close, self.master)
        self.addCleanup(os.close, self.slave)
        self.resize(24, 96)
        self.before = termios.tcgetattr(self.slave)
        self.app = subprocess.Popen([EXE, *args], env=self.env, cwd=self.root,
                                    stdin=self.slave, stdout=self.slave, stderr=self.slave)
        self.addCleanup(self.cleanup_process)
        self.data = b""
        # Wait for the first complete frame. The enter sequence precedes
        # service startup and the editor may not yet be polling the tty.
        self.expect(b"\x1b[?2026l")
        self.assertNotEqual(termios.tcgetattr(self.slave), self.before)

    def cleanup_process(self):
        if self.app.poll() is None:
            self.app.kill()
        self.app.wait(timeout=5)

    def read(self, timeout=5):
        if not select.select([self.master], [], [], max(timeout, 0))[0]:
            self.fail(f"timeout with rc={self.app.poll()}, last screen output {self.data[-400:]!r}")
        self.data += os.read(self.master, 65536)

    def expect(self, token, timeout=5):
        end = time.monotonic() + timeout
        while token not in self.data and token not in CSI.sub(b"", self.data):
            self.read(end - time.monotonic())
        self.data = b""

    def send(self, data):
        data = memoryview(data)
        while data:
            readable, writable, _ = select.select([self.master], [self.master], [], 5)
            if readable:
                self.read()
            if writable:
                data = data[os.write(self.master, data[:4096]):]
            self.assertTrue(readable or writable, "editor stopped reading input")

    def finish(self, rc=0):
        self.expect(LEAVE)
        self.assertEqual(self.app.wait(timeout=5), rc)
        self.assertEqual(termios.tcgetattr(self.slave), self.before)

    def test_paste_resize_and_write(self):
        path = self.file("session.txt")
        self.start(path.name)
        self.resize(12, 72)
        self.send(b"i\x1b[200~")
        # A partial paste must never become commands if the reader pauses.
        self.send(b":q!\r\n")
        time.sleep(0.06)
        body = "å𝔘😀\u0301\n".encode() * 6500
        self.send(body + b"\x1b[201~")
        self.send(b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b":q!\n" + body)

    def test_termcode_clipboard(self):
        body = "red 👩‍💻\n".encode()
        self.file("config/helix/config.toml", b'[editor]\nclipboard-provider = "termcode"\n')
        p = self.file("clip.txt", body)
        self.start(p.name)
        for selection, command in [(b"c", b"clipboard-yank"), (b"p", b"primary-clipboard-yank")]:
            self.send(b"%:" + command + b"\r")
            self.expect(b"\x1b]52;" + selection + b";" + base64.b64encode(body) + b"\x1b\\")
        self.send(b'"+p:wq\r')
        self.finish()
        self.assertEqual(p.read_bytes(), body * 2)

    def test_chunked_paste(self):
        path = self.file("chunks.txt")
        self.start(path.name)
        body = b"abc" * 327680 + b"\n:q!\n"
        self.send(b"i\x1b[200~" + body + b"\x1b[20")
        time.sleep(0.055)
        self.send(b"1~\x1b[200~second\x1b[201~\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), body + b"second\n")

    def test_dynamic_search_accept(self):
        self.file("source.txt", b"original\n")
        target = self.file("found.txt", b"before\nmatch me\nafter\n")
        self.start("source.txt")
        self.send(b" /match me")
        self.expect(b"found.txt")
        self.send(b"\rcchanged\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(target.read_bytes(), b"before\nchanged\nafter\n")
        self.assertEqual((self.root / "source.txt").read_bytes(), b"original\n")

    def test_dynamic_search_replace_and_cancel(self):
        self.file("source.txt", b"original\n")
        self.file("aaa.txt", b"a" * (2 * 1024 * 1024))
        self.file("match.txt", b"other\nhere\n")
        self.start("source.txt")
        self.send(b" /\x1b[200~a+z\x1b[201~")
        self.expect(b"running")
        # Replace a running expression (before the first match), then
        # cancel the second search. No queued result should open a buffer.
        self.send(b"\x01\x0bhere %p match")
        self.expect(b"match.txt")
        self.send(b"\x1b[27uiOK\x1b[27u:wq\r")
        self.finish()
        self.assertEqual((self.root / "source.txt").read_bytes(), b"OKoriginal\n")

    def test_conflict_and_force(self):
        path = self.file("edit.txt", b"before\n")
        self.start(path.name)
        self.send(b"iX\x1b[27u:echo READY\r")
        self.expect(b"READY")
        path.write_bytes(b"from outside\n")
        self.send(b":w\r")
        self.expect(b"external process")
        self.assertEqual(path.read_bytes(), b"from outside\n")
        self.send(b":w!\r:qa!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"Xbefore\n")

    def test_signal_restores_terminal(self):
        self.start()
        self.app.send_signal(signal.SIGTERM)
        self.finish(128 + signal.SIGTERM)

    def test_keyboard_escape_and_splits(self):
        path = self.file("out.txt", b"abc\n")
        self.start(path.name)
        self.send("iαβ".encode())
        self.expect("αβ".encode())
        self.send(b"\x1b")
        self.expect(b"\x1b[?2026l")
        self.send(b"\x17v:echo panes\r")
        self.expect(b"panes")
        self.send(b":wqa\r")
        self.finish()
        self.assertEqual(path.read_bytes(), "αβabc\n".encode())

    def test_focus_save(self):
        path = self.file("focus.txt", b"abc\n")
        self.start(path.name)
        self.send(b":set auto-save.focus-lost true\riX\x1b[27u\x1b[O")
        self.expect(b"written")
        self.assertEqual(path.read_bytes(), b"Xabc\n")
        self.send(b"\x1b[I:qa!\r")
        self.finish()

    def test_save_all_on_focus_loss(self):
        a = self.file("a.txt", b"a\n")
        b = self.file("b.txt", b"b\n")
        self.start(a.name, b.name)
        self.send(b":set auto-save.focus-lost true\riX\x1b[27u:bn\riY\x1b[27u:new\riZ\x1b[27u\x1b[O")
        self.expect(b"written")
        self.assertEqual(a.read_bytes(), b"Xa\n")
        self.assertEqual(b.read_bytes(), b"Yb\n")
        self.send(b":w scratch.txt\r:qa!\r")
        self.finish()
        self.assertEqual((self.root / "scratch.txt").read_bytes(), b"Z\n")

    def test_delayed_save_waits_for_normal_mode(self):
        path = self.file("active.txt", b"line\n")
        self.file("delayed.toml", b"[editor.auto-save.after-delay]\nenable = true\ntimeout = 50\n")
        self.start("-c", "delayed.toml", path.name)
        self.send(b"iDELAYED")
        self.expect(b"DELAYED")
        time.sleep(0.13)
        self.assertEqual(path.read_bytes(), b"line\n")
        self.send(b"\x1b[27u")
        self.expect(b"written")
        self.assertEqual(path.read_bytes(), b"DELAYEDline\n")
        self.send(b":qa!\r")
        self.finish()


if __name__ == "__main__":
    unittest.main()
