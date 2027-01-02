"""Exercise the actual Linux terminal backend over a pseudo-terminal."""
import base64
import codecs
import fcntl
import os
from pathlib import Path
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import time
import unittest
import unicodedata

from cli import EXE, Sandbox


CSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
LEAVE = b"\x1b[?1049l"


def grandchild(pid, timeout):
    """Wait for a background job to start a child. Return both process IDs."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        parents = {}
        for path in Path("/proc").glob("[0-9]*/stat"):
            try:
                parents[int(path.parent.name)] = int(path.read_text().rpartition(")")[2].split()[1])
            except (FileNotFoundError, ProcessLookupError):
                pass
        for child, parent in parents.items():
            if parents.get(parent) == pid:
                return child, parent
        time.sleep(0.01)
    raise AssertionError(f"process {pid} has no grandchild")


class Frames:
    """Track cells reused by the diff renderer, using its absolute cursor moves.

    A status such as SAVEDOTHER can arrive as SAV, a move over an unchanged E,
    and DOTHER. Compare changed rows in *each* frame, even when two frames
    arrive in the same tty read. Raw protocol tests still see the original bytes.
    """

    def __init__(self):
        self.x = self.y = 0
        self.rows = {}
        self.dirty = set()
        self.rendered = []
        self.pending = ""
        self.decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")

    def snapshot(self):
        for y in self.dirty:
            self.rendered.append("".join(self.rows[y]).encode())
        self.dirty.clear()

    def feed(self, chunk):
        data = self.pending + self.decoder.decode(chunk)
        self.pending = ""
        i = 0
        while i < len(data):
            if data[i] == "\x1b":
                if i+1 == len(data):
                    break
                kind = data[i+1]
                if kind in "]_P":
                    end = re.search(r"\x07|\x1b\\", data[i+2:])
                    if not end:
                        break
                    i += 2+end.end()
                elif kind == "[":
                    end = i+2
                    while end < len(data) and not "@" <= data[end] <= "~":
                        end += 1
                    if end == len(data):
                        break
                    code = data[i+2:end]
                    if data[end] == "H":
                        row, _, col = code.partition(";")
                        self.y, self.x = int(row or 1)-1, int(col or 1)-1
                    elif data[end] == "J" and code == "2":
                        self.snapshot()
                        self.rows.clear()
                    elif data[end] == "l" and code == "?2026":
                        self.snapshot()
                    i = end+1
                else:
                    i += 2
                continue
            ch = data[i]
            i += 1
            if ch < " ":
                continue
            cells = self.rows.setdefault(self.y, [])
            self.dirty.add(self.y)
            if unicodedata.combining(ch) and self.x and self.x <= len(cells):
                cells[self.x-1] += ch
                continue
            width = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
            cells.extend([" "] * (self.x + width - len(cells)))
            cells[self.x:self.x+width] = [ch] + [""] * (width-1)
            self.x += width
        self.pending = data[i:]


class Terminal(Sandbox):
    synchronized = True

    def resize(self, rows, columns):
        size = struct.pack("HHHH", rows, columns, 0, 0)
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, size)
        if hasattr(self, "app"):
            self.app.send_signal(signal.SIGWINCH)

    def start(self, *args, command=(EXE,), **options):
        self.master, self.slave = os.openpty()
        self.addCleanup(os.close, self.master)
        self.addCleanup(os.close, self.slave)
        self.resize(24, 96)
        self.before = termios.tcgetattr(self.slave)
        # Suspending stops the whole process group, which must not hold the tests.
        self.app = subprocess.Popen([*command, *args], env=self.env, cwd=self.root,
                                    stdin=self.slave, stdout=self.slave, stderr=self.slave,
                                    **(options or {"process_group": 0}))
        self.addCleanup(self.cleanup_process)
        self.data = b""
        self.frames = Frames()
        # Wait for the first complete frame. The enter sequence precedes
        # service startup and the editor may not yet be polling the tty.
        self.wait_for_first_frame()
        self.assertNotEqual(termios.tcgetattr(self.slave), self.before)

    def wait_for_first_frame(self):
        # A terminal without these markers gets the probes before any frame.
        marker = b"\x1b[?2026l" if self.synchronized else b"\x1b[c"
        end = time.monotonic() + 5
        while marker not in self.data:
            self.read(end - time.monotonic())
        # A server can be ready before the test reads from the tty. Consume
        # only the first frame and retain subsequent status updates, even
        # when both arrived in a single read or a CSI sequence was split.
        initial, _, self.data = self.data.partition(marker)
        self.packet = initial + marker
        if self.data:
            self.frames = Frames()
            self.frames.feed(self.packet)
            self.frames.rendered.clear()
            self.frames.feed(self.data)

    def cleanup_process(self):
        if self.app.poll() is None:
            self.app.kill()
        self.app.wait(timeout=5)

    def read(self, timeout=5):
        if not select.select([self.master], [], [], max(timeout, 0))[0]:
            self.fail(f"timeout with rc={self.app.poll()}, last screen output {self.data[-400:]!r}")
        chunk = os.read(self.master, 65536)
        # The markers that end each frame are only for terminals that know them.
        if self.synchronized and b"\x1b[?2026$p" in chunk:
            os.write(self.master, b"\x1b[?2026;2$y")
        if not self.data:
            self.frames.rendered.clear()
        self.frames.feed(chunk)
        self.data += chunk

    def expect(self, token, timeout=5):
        end = time.monotonic() + timeout
        while token not in self.data and token not in CSI.sub(b"", self.data) and not (
                self.data and any(token in line for line in self.frames.rendered)):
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

    def test_manual_signature_without_provider(self):
        # The signature handler posts a job, so check the delivered error
        # on the next terminal frame after each key.
        mapping = "".join(f'[keys.{mode}]\nQ = "signature_help"\n'
                          for mode in ("normal", "select", "insert"))
        self.file("config/helix/config.toml", mapping.encode())
        self.start(self.file("example.txt", b"call()\n").name)
        message = b"No configured language server supports signature-help"
        self.send(b"Q")
        self.expect(message)
        self.send(b"v")
        self.expect(b"SEL")
        self.send(b"Q")
        self.expect(message)
        self.send(b"i")
        self.expect(b"INS")
        self.send(b"Q")
        self.expect(message)
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_mouse_drag_register_and_middle_button(self):
        self.file("config/helix/config.toml",
                  b'[editor]\ngutters = []\nmouse-yank-register = "a"\nclipboard-provider = "none"\n')
        path = self.file("sample.txt", b"abc def\n")
        self.start(path.name)
        # Click and drag over the three initial letters. Only release yanks.
        self.send(b"\x1b[<0;1;1M\x1b[<32;3;1M\x1b[<0;3;1m")
        self.expect(b"yanked primary selection to register a")
        self.send(b"\x1b[<1;5;1M\x1b[<1;5;1m:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"abc abcdef\n")

    def test_mouse_wheel_then_right_click(self):
        self.file("config/helix/config.toml",
                  b'[editor]\nscroll-lines = 3\nscrolloff = 2\n')
        data = b"".join(f"line {i:03d}\n".encode() for i in range(1, 101))
        path = self.file("sample.txt", data)
        self.start(path.name)
        # Gutter and statusline wheel events leave the viewport alone.
        # The next two scrolls move it six lines before the right click.
        self.send(b"\x1b[<65;2;1M\x1b[<65;12;23M\x1b[<65;12;4M\x1b[<65;12;4M"
                  b"\x1b[<2;13;5M\x1b[<2;13;5mrZ:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), data.replace(b"line 011", b"line Z11"))

    def test_inactive_split_tracks_edits_above_viewport(self):
        data = b"".join(f"line-{i:04d}\n".encode() for i in range(1, 121))
        self.file("lines.txt", data)
        self.start("lines.txt:85:1")
        self.send(b"\x17v")
        self.expect(b"\x1b[?2026l")
        self.send(b"gg")
        self.expect(b"1 sel  1:1")

        def left_first_line():
            return re.search(r"line-\d+", "".join(self.frames.rows[0][:48]))[0]

        top = left_first_line()
        self.assertNotEqual(top, "line-0001")
        # A deletion above the left split changes its line numbers, while
        # the same text stays at its top through undo and redo.
        for keys, row in ((b"xd", 84), (b"u", 85), (b"U", 84)):
            self.send(keys)
            self.expect(f"1 sel  {row}:1".encode())
            self.assertEqual(left_first_line(), top)
        self.send(b":qa!\r")
        self.finish()

    def test_mouse_wheel_inactive_split(self):
        self.file("config/helix/config.toml",
                  b'[editor]\nscroll-lines = 3\nscrolloff = 2\n')
        data = b"".join(f"line {i:03d}\n".encode() for i in range(1, 101))
        first = self.file("left.txt", data)
        second = self.file("right.txt", b"abc\n")
        self.start(first.name)
        self.send(b":vsplit right.txt\r")
        self.expect(b"right.txt")
        self.send(b"iQ")
        self.expect(b"INS")
        self.send(b"\x1b[<65;12;5M" * 3)
        # The active Insert mode stays on the right. The left pane
        # stores its scrolloff-adjusted cursor for the next focus.
        self.expect(b"1 sel  12:1")
        self.send(b"R\x1b[27u:w\r\x17wrZ:wa\r:qa!\r")
        self.finish()
        self.assertEqual(first.read_bytes(), data.replace(b"line 012", b"Zine 012"))
        self.assertEqual(second.read_bytes(), b"QRabc\n")

    def diagnostic_peer(self):
        self.env["GOOSE_HELIX_LSP"] = str(Path(__file__).resolve().parent / "services/editor_peer.py")
        self.env["PYTHONDONTWRITEBYTECODE"] = "1"

    def test_diagnostic_jump_and_insert(self):
        self.diagnostic_peer()
        self.file("config/helix/config.toml", b'[editor.lsp]\nauto-signature-help = false\n')
        path = self.file("main.rs", b"first\nsecond\n")
        self.start(path.name)
        self.expect(b"Peer ready")
        self.send(b"j")
        self.expect(b"1 sel  2:1")
        self.send(b"[D")
        self.expect(b"1 sel  1:2")
        # Inspect the frame containing the jump. A later debounce frame
        # could mask a delayed expansion if we waited for the message.
        self.assertIn("└─Rename this call", "".join(self.frames.rows[1]))
        self.assertNotIn("Rename this call", "".join(self.frames.rows.get(23, [])))
        self.send(b"i")
        self.expect(b"INS")
        self.assertIn("first  Rename this call", "".join(self.frames.rows[0]))
        self.send(b"\x1b[27uj")
        self.expect(b"1 sel  2:1")
        self.send(b" d")
        self.expect(b"1/1")
        self.send(b"\r")
        self.expect(b"1 sel  1:1")
        self.assertIn("└─Rename this call", "".join(self.frames.rows[1]))
        self.send(b":qa!\r")
        self.finish()

    def test_mouse_inline_diagnostic(self):
        self.diagnostic_peer()
        self.file("config/helix/config.toml",
                  b'[editor]\ngutters = []\nscroll-lines = 3\nscrolloff = 0\n'
                  b'[editor.inline-diagnostics]\ncursor-line = "hint"\nother-lines = "hint"\n')
        data = b"".join(f"line {i:03d}\n".encode() for i in range(1, 41))
        path = self.file("main.rs", data)
        self.start(path.name)
        self.expect(b"Rename this call")
        # A drag onto the diagnostic and a right-click on it both keep
        # the initial source position. The release shares the same read.
        self.send(b"\x1b[<0;4;1M\x1b[<32;7;2M\x1b[<0;7;2m\x1b[<2;7;2M\x1b[<2;7;2m")
        self.expect(b"1 sel  1:4")
        self.send(b"\x17v")
        self.expect("│".encode())
        # The inactive pane scrolls over a message and two source rows.
        self.send(b"\x1b[<65;12;5M")
        self.expect(b"1 sel  3:1")
        self.send(b"rZ:w\r:qa!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), data.replace(b"line 001", b"linZ 001"))

    def test_mouse_separator_and_sticky_keymap(self):
        self.file("config/helix/config.toml",
                  b'[editor]\ngutters = []\nscrolloff = 0\n')
        data = b"normal\n" + b"x" * 60 + b"\n"
        path = self.file("sample.txt", data)
        self.start(path.name)
        self.send(b"\x17vZ")
        self.expect(b"Align view center")
        # The separator at x=48 belongs to the pane on its left.
        # Mouse input dismisses unfinished bindings but keeps sticky Z.
        self.send(b"\x1b[<0;49;2M\x1b[<0;49;2m")
        self.expect(b"1 sel  2:49")
        self.send(b"t\x1b[27urY:w\r:qa!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), data[:55] + b"Y" + data[56:])

    def test_mouse_multiple_cursors(self):
        self.file("config/helix/config.toml", b'[editor]\ngutters = []\n')
        path = self.file("sample.txt", b"abc\ndef\n")
        self.start(path.name)
        self.send(b"\x1b[<0;2;1M\x1b[<0;2;1m\x1b[<8;2;2M\x1b[<8;2;2m")
        self.send(b"rX:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"aXc\ndXf\n")

    def test_mouse_picker_is_modal(self):
        path = self.file("sample.txt", b"alpha\nbravo\n")
        self.start(path.name)
        self.send(b" b")
        self.expect(b"1/1")
        # Neither the wheel nor a click on the only result submits it.
        self.send(b"\x1b[<65;14;6M\x1b[<0;12;5M\x1b[<0;12;5mnonexistent")
        self.expect(b"0/1")
        self.send(b"\x1b[27urY:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"Ylpha\nbravo\n")

    def no_word_menu(self, duration=1.15):
        # Read through the quiet interval. Ctrl-x before publication
        # neither displays a menu nor retries the old request on expiry.
        end = time.monotonic() + duration
        while time.monotonic() < end:
            if select.select([self.master], [], [], max(0, end - time.monotonic()))[0]:
                self.read()
        self.assertNotIn(b" word ", CSI.sub(b"", self.data))
        self.assertNotIn(b"Nocompletionsavailable", CSI.sub(b"", self.data))
        self.assertFalse(any(b" word " in row for row in self.frames.rendered))

    def test_word_index_before_first_lookup(self):
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\n")
        path = self.file("sample.txt", b"fn name_9() {}\n")
        self.start(path.name)
        self.send(b"iti\x18")
        self.expect(b"tifn")
        self.no_word_menu()
        self.send(b"\x18")
        self.expect(b"tifn word")
        self.send(b"\x03\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"tifn name_9() {}\n")

    def test_word_completion_between_scratch_buffers(self):
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\n")
        path = self.file("large.txt", b"simple test data\n" * 32768)
        self.start(path.name)
        self.send(b":new\riuniqueScratchName\x1b[27u")
        self.expect(b"uniqueScratchName")
        self.send(b":new\riuniqueSc\x18")
        self.expect(b"uniqueSc")
        self.no_word_menu()
        self.send(b"\x18")
        self.expect(b"uniqueScratchName word", timeout=10)
        self.send(b"\x0e\r\x1b[27u:w saved.txt\r")
        self.expect(b"written")
        self.send(b":qa!\r")
        self.finish()
        self.assertEqual((self.root / "saved.txt").read_bytes(), b"uniqueScratchName\n")

    def test_word_worker_refilter_and_live_edits(self):
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\n")
        body = b"abc def ghi jkl\n" * 32768
        path = self.file("large.txt", b"prefix\n\n" + body + b"prefixAardvark prefixZebra\n")
        self.start(path.name)
        # Refilter a pending manual lookup and then the visible menu.
        self.send(b"A\x18Z")
        self.expect(b"prefixZebra", timeout=10)
        self.send(b"e\x0e\r\x1b[27u")
        self.expect(b"NOR")
        # A new identifier must become available without reopening the file.
        self.send(b"jinewIdentifier\x1b[27uonewIde\x18")
        # Publication follows the last edit, including the prefix on line 3.
        # An emulated terminal can still be processing that input here.
        self.expect(b"3:7")
        self.no_word_menu()
        self.send(b"\x18")
        self.expect(b"word", timeout=10)
        self.send(b"\x0e\r\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"prefixZebra\nnewIdentifier\nnewIdentifier\n" +
                         body + b"prefixAardvark prefixZebra\n")

    @unittest.skipUnless(hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"),
                         "worker suspension requires pidfd support")
    def test_stalled_word_worker(self):
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\n")
        path = self.file("large.txt", b"complet\n" + b"simple text\n" * 32768 + b"completable\n")
        self.start(path.name)
        parent = Path(f"/proc/{self.app.pid}")
        def workers_for_editor():
            workers = set()
            # Linux lists direct children per thread. Check all editor
            # threads, including the ones used by qemu-user, and avoid
            # walking unrelated processes on hosts with a busy /proc.
            paths = list((parent / "task").glob("*/children"))
            ids = []
            for children in paths:
                try:
                    ids.extend(children.read_text().split())
                except OSError:
                    continue
            if not paths:  # Linux kernels built without CONFIG_PROC_CHILDREN
                ids = [name for name in os.listdir("/proc") if name.isdecimal()]
            exe = (parent / "exe").stat()
            for child in ids:
                proc = Path("/proc") / child
                try:
                    if not os.path.samestat((proc / "exe").stat(), exe):
                        continue
                    status = (proc / "status").read_text().splitlines()
                    if f"PPid:\t{self.app.pid}" in status:
                        workers.add(int(child))
                except OSError:
                    continue
            return workers

        old = workers_for_editor()
        self.send(b"A\x18")
        self.expect(b"completable", timeout=10)
        workers = list(workers_for_editor() - old)
        self.assertEqual(len(workers), 1)
        handle = os.pidfd_open(workers[0])
        self.addCleanup(os.close, handle)
        # No worker response is possible here. A blocking lookup would
        # prevent Esc and the following command from reaching the editor.
        signal.pidfd_send_signal(handle, signal.SIGSTOP)
        self.send(b"\x03\x18\x1b[27u:echo still-responsive\r")
        self.expect(b"still-responsive")
        signal.pidfd_send_signal(handle, signal.SIGKILL)
        self.assertTrue(select.select([handle], [], [], 5)[0])
        # The next lookup recovers from the closed worker connection.
        self.send(b"A\x18")
        self.expect(b"completable", timeout=10)
        self.send(b"\x0e\r\x1b[27u:wq\r")
        self.finish()
        self.assertTrue(path.read_bytes().startswith(b"completable\n"))

    def test_word_worker_full_page(self):
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\n")
        # A longer match does not make the first page of 512 suggestions.
        # It must still be found when a narrower filter is entered.
        lines = b"".join(f"prefix{i:05d}\n".encode() for i in range(24000))
        path = self.file("large.txt", b"pref\n" + lines + b"prefixZebraUniqueItem\n")
        self.start(path.name)
        self.send(b"A\x18")
        self.expect(b"word", timeout=10)
        self.send(b"ixZebra")
        self.expect(b"prefixZebraUniqueItem", timeout=10)
        self.send(b"\x0e\r\x1b[27u:wq\r")
        self.finish()
        self.assertTrue(path.read_bytes().startswith(b"prefixZebraUniqueItem\n"))

    def test_word_worker_hidden_buffer(self):
        self.file("config/helix/config.toml", b"[editor]\nauto-completion=false\n")
        path = self.file("small.txt", b"uniquely\nuniquely\n")
        self.file("large.txt", b"abc def ghi jkl\n" * 32768 + b"uniquelyNamedItem\n")
        self.start(path.name, "large.txt")
        self.send(b"A\x18")
        self.expect(b"uniquelyNamedItem", timeout=10)
        self.send(b"\x0e\r\x1b[27u")
        self.expect(b"NOR")
        # Remove the accepted identifier from the current buffer, then
        # remove the only other occurrence by closing the hidden buffer.
        self.send(b"xd:bc large.txt\rA\x18")
        self.expect(b"INS")
        self.no_word_menu(.35)
        self.send(b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"uniquely\n")

    def test_mouse_completion_drag_then_cancel(self):
        self.file("config/helix/config.toml",
                  b'[editor]\nauto-completion = false\nmouse-yank-register = "a"\n'
                  b'clipboard-provider = "none"\n')
        path = self.file("sample.txt", b"start\nalphabetical\n")
        self.start(path.name)
        self.send(b"ialph\x18")
        self.expect(b"word")
        self.send(b"\x0e")
        self.expect(b"alphabeticalstart")
        # These positions are inside the provisional completion, beyond
        # the end of the real prefix. The register keeps the preview text.
        self.send(b"\x1b[<0;13;1M\x1b[<32;17;1M\x1b[<0;17;1m")
        self.expect(b"yanked primary selection to register a")
        self.send(b"\x03")
        self.expect(b"1 sel  1:5")
        self.assertNotIn("yanked", "".join(self.frames.rows[23]))
        self.send(b"Z\x1b[27u\"aP:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"alphZbeticstart\nalphabetical\n")

    def test_mouse_breakpoint(self):
        path = self.file("sample.txt", b"line 1\nline 2\n")
        self.start(path.name)
        self.send(b"\x1b[<0;1;2M\x1b[<0;1;2m\x1b[<2;1;2M\x1b[<2;1;2m")
        self.expect(b"condition:")
        self.send(b"x > 1\r")
        self.expect(b"\x1b[?2026l")
        self.send(b"\x1b[<10;1;2M\x1b[<10;1;2m")
        self.expect(b"log-message:")
        self.send(b"hello\r:qa!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"line 1\nline 2\n")

    def isolate_openers(self):
        # Keep the launcher's utilities but exclude real desktop programs.
        for utility in ("dirname", "readlink"):
            (self.root / utility).symlink_to(shutil.which(utility))
        self.env["PATH"] = str(self.root)

    def test_goto_external_url(self):
        self.isolate_openers()
        for command, script in [
            ("xdg-open", b'printf "%s\\n" "$@" > tried\nexit 1\n'),
            ("gio", b'printf "%s\\n" "$@" > handled\n'),
        ]:
            self.file(command, b"#!/bin/sh\n" + script).chmod(0o755)
        url = b"https://example.invalid/path?tab=one&name=a%20b#frag"
        self.start(self.file("links.txt", url + b"\n").name)
        self.send(b"gf")
        deadline = time.monotonic() + 5
        result = self.root / "handled"
        while time.monotonic() < deadline and (not result.exists() or result.stat().st_size == 0):
            time.sleep(0.01)
        self.assertEqual((self.root / "tried").read_bytes(), url + b"\n")
        self.assertEqual(result.read_bytes(), b"open\n" + url + b"\n")
        self.send(b":q\r")
        self.finish()

    def test_goto_external_failure(self):
        self.isolate_openers()
        self.file("xdg-open", b"#!/bin/sh\nexit 4\n").chmod(0o755)
        uri = self.file("a b.pdf", b"%PDF-1.6").as_uri()
        self.start(self.file("links.txt", uri.encode()).name)
        self.send(b"%gf")
        self.expect(b"Opening URL in external program failed")
        self.send(b":q\r")
        self.finish()

    def test_background_shell(self):
        path = self.file("sample.txt", b"alpha\n")
        task = self.file("wait-for-edit", b"""#!/bin/sh
set -eu
if read -r line; then exit 13; fi
echo started > waiting
i=0
while [ ! -f proceed ] && [ "$i" -lt 500 ]; do
    i=$((i+1))
    sleep 0.02
done
# Fill the stdout socket before writing the higher-priority stderr.
head -c 700000 /dev/zero
printf 'delayed output\\n' >&2
exit 9
""")
        task.chmod(0o755)
        self.start(path.name)
        self.send(b":sh ./wait-for-edit\r")
        deadline = time.monotonic() + 5
        while not (self.root / "waiting").exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue((self.root / "waiting").exists())
        self.send(b"Ibefore completion \x1b[27u")
        self.expect(b"before completion")
        # A second job must complete without waiting for the first.
        self.send(b":sh printf 'second %%s' job\r")
        self.expect(b"second job")
        self.send(b"\x1b[27u")
        self.file("proceed")
        self.expect(b"delayed output")
        self.send(b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"before completion alpha\n")

    def test_background_shell_error_and_shutdown(self):
        self.start()
        self.send(b":sh exit 16\r")
        self.expect(b"Shell command failed: status 16")
        self.send(b":sh echo $$ > pid; exec sleep 45\r")
        pid = self.root / "pid"
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if pid.exists() and pid.stat().st_size:
                break
            # Each typed command key can update the prompt and its
            # completions. Drain those frames while waiting for the job.
            if select.select([self.master], [], [], 0.01)[0]:
                self.read()
        self.assertTrue(pid.exists() and pid.stat().st_size)
        child = int(pid.read_text())
        self.send(b":qa!\r")
        self.finish()
        with self.assertRaises(ProcessLookupError):
            os.kill(child, 0)

    def test_command_help(self):
        self.start()
        self.send(b":write ")
        self.expect(b"--no-format")
        self.send(b"\x1b[27u:qa!\r")
        self.finish()

    def test_workspace_trust(self):
        self.file("config/helix/config.toml")
        path = self.file(".helix/config.toml", b'[editor]\nline-number = "relative"\n')
        self.start(self.file("session.txt").name)
        self.send(b"\r:get line-number\r")
        self.expect(b'"relative"')
        self.send(b":q\r")
        self.finish()
        self.assertEqual(self.snapshot(":get line-number<ret>")["status"], '"relative"')
        path.write_bytes(path.read_bytes() + b"# changed\n")
        self.assertEqual(self.snapshot(":get line-number<ret>")["status"], '"absolute"')

    def test_workspace_prompt_once_per_project(self):
        for project in ("one", "two"):
            self.file(f"{project}/.helix/config.toml", b"# settings\n")
            self.file(f"{project}/a.txt", b"alpha\n")
            self.file(f"{project}/b.txt", b"bravo\n")
        self.file("start.txt", b"home\n")
        self.start("start.txt")

        def visible(text):
            return any(text in "".join(row) for row in self.frames.rows.values())

        self.assertFalse(visible("[⚠]"))
        self.send(b":o one/a.txt\r")
        self.expect(b"Never")
        self.assertTrue(visible("[⚠]"))
        self.send(b"\x1b[27u:o one/b.txt\r")
        self.expect(b"bravo")
        self.assertFalse(visible("Never"))
        self.assertTrue(visible("[⚠]"))
        self.send(b":o start.txt\r")
        self.expect(b"home")
        self.assertFalse(visible("[⚠]"))
        self.send(b":o two/a.txt\r")
        self.expect(b"Never")
        self.send(b"\x0e\r:qa!\r")
        self.finish()
        records = list((self.root / "data/helix/workspace_trust").iterdir())
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0].read_text(), f"path = {self.root}/two\nexcluded = true\n")

    def test_workspace_modal_remembers_its_target(self):
        self.file("start.txt")
        self.file("other/.helix/config.toml", b"# settings\n")
        self.file("other/hidden.txt")
        self.start("start.txt", "other/hidden.txt")
        self.assertIn(b"Never", self.packet)
        self.send(b"\x0e\r:qa!\r")
        self.finish()
        records = list((self.root / "data/helix/workspace_trust").iterdir())
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0].read_text(), f"path = {self.root}/other\nexcluded = true\n")

    def test_workspace_exclude(self):
        self.file(".helix/config.toml", b'[editor]\nline-number = "relative"\n')
        self.start(self.file("session.txt").name)
        self.send(b"\x0e\r:get line-number\r")
        self.expect(b'"absolute"')
        self.send(b":q\r")
        self.finish()
        entries = list((self.root / "data/helix/workspace_trust").iterdir())
        self.assertEqual(len(entries), 1)
        self.assertIn(b"excluded = true", entries[0].read_bytes())

    def test_dismiss_workspace(self):
        self.file(".helix/config.toml", b'[editor]\nline-number = "relative"\n')
        path = self.file("session.txt")
        self.start(path.name)
        self.send(b"iForwarded\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"Forwarded\n")
        self.assertFalse((self.root / "data/helix/workspace_trust").exists())

    def test_resize_before_queued_click(self):
        data = b"".join(f"line-{i:04d}\n".encode() for i in range(1, 81))
        path = self.file("lines.txt", data)
        self.start(path.name)
        # Queue both events before the next poll. Row 31 does not exist
        # in the old layout, and ignoring the click would edit line 1.
        self.app.send_signal(signal.SIGSTOP)
        _, status = os.waitpid(self.app.pid, os.WUNTRACED)
        self.assertTrue(os.WIFSTOPPED(status))
        self.resize(40, 100)
        self.send(b"\x1b[<0;8;31M\x1b[<0;8;31mrX:wq\r")
        self.app.send_signal(signal.SIGCONT)
        self.finish()
        self.assertEqual(path.read_bytes(), data.replace(b"line-0031", b"Xine-0031"))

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

    def test_long_language_picker_and_status(self):
        name = b"example-" + b"preview-" * 8 + b"lang"
        self.file("config/helix/config.toml", b'[editor.statusline]\nleft=["file-type"]\nright=[]\n')
        self.file("config/helix/languages.toml", b'[[language]]\nname="' + name +
                  b'"\nscope="source.deep"\nfile-types=["deep"]\ncomment-tokens=["!!"]\n')
        self.file("sub/selected.deep", b"LONGPREVIEW\n")
        self.file("start.txt", b"Start here\n")
        self.start("start.txt")
        self.send(b":open sub\rselected")
        self.expect(b"LONGPREVIEW")
        self.send(b"\r")
        self.expect(name)
        self.send(b":lang text\r")
        self.expect(b"text")
        self.send(b":config-reload\r")
        self.expect(name)
        self.send(b":q\r")
        self.finish()

    def test_directory_picker_split(self):
        source = self.file("start.txt", b"unmodified\n")
        target = self.file("sub/selected.txt", b"new file\n")
        self.start(source.name)
        self.send(b":vsplit sub\rselected")
        self.expect(b"selected.txt")
        self.send(b"\riupdated \x1b[27u:wq\r")
        self.expect(b"unmodified")
        self.send(b":q\r")
        self.finish()
        self.assertEqual(source.read_bytes(), b"unmodified\n")
        self.assertEqual(target.read_bytes(), b"updated new file\n")

    def test_select_prompt_superseded_matches(self):
        # Both the empty alternative and a dot select almost every byte.
        # Subsequent input limits the committed pattern to two endpoints.
        original = (b"x" * 63 + b"\n") * 65536
        path = self.file("large.txt", original)
        self.start(path.name)
        self.send(b"%s.")
        self.expect(b"select:.")
        self.send(b"\x1b[27u" + br"%s\A.|.\n\z" + b"\ri")
        self.expect(b"INS")
        self.send(b"Q\x1b[27u:wq!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"Q" + original[:-2] + b"Qx\n")

    def test_select_preview_finishes_without_input(self):
        # A match at the far end must become visible even if no more
        # input arrives to wake the terminal loop. Cancel restores the top.
        original = b"start\n" + (b"x" * 63 + b"\n") * 16384 + b"ENDPOINT\n"
        path = self.file("preview.txt", original)
        self.start(path.name)
        self.send(b"%\x1b;s")
        self.expect(b"select:")
        self.send(b"\x1b[200~[A-Z]+POINT\x1b[201~")
        self.expect(b"ENDPOINT")
        self.send(b"\x1b[27u")
        self.expect(b"start")
        self.send(b":q\r")
        self.finish()

    def test_search_motion_previews(self):
        original = b"start\n" + (b"x" * 63 + b"\n") * 16384 + b"ENDPOINT\n"
        path = self.file("motions.txt", original)
        self.start(path.name)
        for key in [b"/", b"?"]:
            self.send(key + b"\x1b[200~[A-Z]+POINT\x1b[201~")
            self.expect(b"ENDPOINT")
            self.send(b"\x1b[27u")
            self.expect(b"start")
        # A partial reverse pass must not populate the completed-hit cache.
        self.send(br"?\A.|.\n\z" + b"\riQ\x1b[27u:wq!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), original[:-2] + b"QT\n")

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

    def test_center_startup_line(self):
        path = self.file("lines.txt", b"".join(f"line-{i:04d}\n".encode() for i in range(1, 202)))
        self.start(f"{path.name}:102:5")
        self.assertIn("line-0102", "".join(self.frames.rows[10]))
        self.send(b":q\r")
        self.finish()

    def test_center_focused_split_with_bufferline(self):
        self.file("config/helix/config.toml", b'[editor]\nbufferline="always"\n')
        rows = b"".join(f"line-{i:04d}\n".encode() for i in range(1, 202))
        self.file("first.txt", rows)
        self.file("second.txt", rows)
        self.start("--vsplit", "first.txt:95", "second.txt:127")
        line = "".join(self.frames.rows[11])
        self.assertIn("line-0127", line[48:])
        self.assertNotIn("line-0095", line[:48])
        self.send(b":qa\r")
        self.finish()

    def begin_formatter(self, command):
        self.file("config/helix/languages.toml", b'''
[[language]]
name = "controlled"
scope = "source.controlled"
file-types = ["fmt"]
auto-format = true
formatter = {command="python3", args=["formatter.py"]}
''')
        self.file("src/formatter.py", b"""from pathlib import Path
import os, sys, time
data = sys.stdin.buffer.read()
# The test can read the PID as soon as the readiness file exists.
Path("formatter.pid").write_text(str(os.getpid()))
Path("formatter.pid").replace("started")
for i in range(600):
    if Path("release").exists():
        break
    time.sleep(.01)
else:
    Path("timeout").touch()
sys.stdout.buffer.write(data.upper())
""")
        path = self.file("src/doc.fmt", b"before\n")
        other = self.file("other.txt", b"elsewhere\n")
        self.start("src/doc.fmt", "other.txt")
        self.send(command)
        self.addCleanup((path.parent / "release").touch)
        for _ in range(500):
            if (path.parent / "started").exists():
                break
            time.sleep(.01)
        self.assertTrue((path.parent / "started").exists())
        return path, other

    def test_external_save_as_then_open(self):
        path, _ = self.begin_formatter(b":w destination.txt\r")
        self.send(b":bn\r")
        self.expect(b"elsewhere")
        self.send(b":open destination.txt\riX\x1b[27u")
        # Give the next command time to reach the blocked formatter.
        # Opening this name must not create a second, empty document.
        time.sleep(.08)
        (path.parent / "release").touch()
        self.send(b":wq! --no-format\r")
        self.finish()
        self.assertEqual((self.root / "destination.txt").read_bytes(), b"XBEFORE\n")
        self.assertEqual(path.read_bytes(), b"before\n")

    def test_open_waits_only_for_its_queued_save(self):
        path, _ = self.begin_formatter(b":w destination.txt\r")
        later = self.file("later/other.fmt", b"second\n")
        self.file("later/formatter.py", (path.parent / "formatter.py").read_bytes())
        self.addCleanup((later.parent / "release").touch)
        self.send(b":open later/other.fmt\r:w\r:echo QUEUED\r")
        self.expect(b"QUEUED")
        self.send(b":open destination.txt\r:echo OPENED\r")
        time.sleep(.08)
        (path.parent / "release").touch()
        self.expect(b"OPENED", timeout=3)
        self.assertEqual((self.root / "destination.txt").read_bytes(), b"BEFORE\n")
        self.assertEqual(later.read_bytes(), b"second\n")
        (later.parent / "release").touch()
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(later.read_bytes(), b"SECOND\n")
        self.assertFalse((later.parent / "timeout").exists())

    def test_unrelated_buffer_close_during_save(self):
        path, _ = self.begin_formatter(b":w\r")
        self.send(b":bc other.txt\r:echo CLOSED\r")
        self.expect(b"CLOSED", timeout=2)
        (path.parent / "release").touch()
        self.expect(b"written")
        self.send(b":qa\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"BEFORE\n")
        self.assertFalse((path.parent / "timeout").exists())

    def test_named_buffer_close_cancels_format(self):
        path, _ = self.begin_formatter(b":fmt\r")
        self.send(b":bc src/doc.fmt\r")
        self.expect(b"elsewhere", timeout=2)
        self.send(b":qa!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"before\n")
        self.assertFalse((path.parent / "timeout").exists())

    def test_external_save_while_typing(self):
        path, _ = self.begin_formatter(b":w\r")
        self.send(b"A changed\x1b[27u:echo TYPED\r")
        self.expect(b"TYPED")
        self.assertEqual(path.read_bytes(), b"before\n")
        (path.parent / "release").touch()
        self.expect(b"written")
        self.send(b":q\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"before changed\n")
        self.assertFalse((path.parent / "timeout").exists())

    def test_external_save_while_switching(self):
        path, other = self.begin_formatter(b":w\r")
        self.send(b":bn\r")
        self.expect(b"elsewhere")
        self.assertEqual(path.read_bytes(), b"before\n")
        (path.parent / "release").touch()
        self.expect(b"written")
        self.send(b"iX\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"BEFORE\n")
        self.assertEqual(other.read_bytes(), b"Xelsewhere\n")

    def test_external_format_while_typing(self):
        path, _ = self.begin_formatter(b":fmt\r")
        self.send(b"A changed\x1b[27u:echo TYPED\r")
        self.expect(b"TYPED")
        (path.parent / "release").touch()
        # The unformatted write waits for :fmt to finish, then writes
        # only the current revision. A stale manual result is discarded.
        self.send(b":wq --no-format\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"before changed\n")

    def test_buffer_close_cancels_format(self):
        path, _ = self.begin_formatter(b":fmt\r")
        self.send(b":bc\r")
        self.expect(b"elsewhere")
        self.send(b":qa!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"before\n")
        self.assertFalse((path.parent / "timeout").exists())

    def test_external_manual_format_cancel(self):
        path, _ = self.begin_formatter(b":format\r")
        pid = int((path.parent / "started").read_text())
        self.send(b":qa!\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"before\n")
        self.assertFalse((path.parent / "timeout").exists())
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)

    def test_save_while_editing_and_closing(self):
        path = self.file("original.txt", b"body\n")
        self.start(path.name)
        # One terminal read can contain edits, a save-as, and another edit
        # before the first completion has been collected.
        self.send(b"iA\x1b[27u:w changed.txt\riB\x1b[27u:q\r")
        # The save may finish before or after the first :q, and its message
        # replaces the one about unsaved buffers.
        end = time.monotonic() + 5
        while not (self.root / "changed.txt").exists():
            self.read(end - time.monotonic())
        self.send(b":echo settled\r")
        self.expect(b"settled")
        self.send(b":q\r")
        self.expect(b"unsaved buffer")
        self.assertEqual((self.root / "changed.txt").read_bytes(), b"Abody\n")
        self.assertEqual(path.read_bytes(), b"body\n")
        self.send(b":w\riC\x1b[27u:w\r:qa\r")
        self.finish()
        self.assertEqual((self.root / "changed.txt").read_bytes(), b"ABCbody\n")
        self.assertEqual(path.read_bytes(), b"body\n")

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

    def test_refused_saves_keep_the_server_documents(self):
        self.file("server.py", f"""import sys
sys.path.insert(0, {str(Path(__file__).resolve().parent / "services")!r})
from peer import read, write
while message := read():
    uri = message.get("params", {{}}).get("textDocument", {{}}).get("uri")
    if uri:
        print(message["method"], uri, file=open("log", "a"), flush=True)
    if "id" in message:
        reply = {{"capabilities": {{"textDocumentSync": 1}}}} if message["method"] == "initialize" else None
        write({{"jsonrpc": "2.0", "id": message["id"], "result": reply}})
""".encode())
        self.file("config/helix/languages.toml", f"""[language-server.log]
command = {sys.executable!r}
args = ["-B", "server.py"]
[[language]]
name = "logged"
scope = "source.logged"
file-types = ["logged"]
language-servers = ["log"]
""".encode())
        first, second = self.file("a.logged", b"a\n"), self.file("b.logged", b"b\n")
        self.file("c.logged", b"c\n")
        self.start(first.name)
        self.send(b":o b.logged\riY\x1b[27ugaiX\x1b[27u:w b.logged\r:w! b.logged\r")
        self.expect(b"already open")
        log = self.root / "log"
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and (not log.exists() or log.read_text().count("didOpen") < 2):
            time.sleep(.01)
        for command in (b"open", b"vsplit", b"hsplit"):
            self.send(b":" + command + b' "c.logged%u{0}.logged"\r')
            self.expect(b"unexpected NUL byte")
        self.send(b":w! ./b.logged\r:qa!\r")
        self.finish()
        self.assertEqual((first.read_bytes(), second.read_bytes()), (b"a\n", b"b\n"))
        lines = [line.split() for line in log.read_text().splitlines()]
        self.assertEqual({uri for _, uri in lines}, {first.as_uri(), second.as_uri()})
        for path in (first, second):
            methods = [method for method, uri in lines if uri == path.as_uri()]
            self.assertEqual(methods.count("textDocument/didOpen"), 1)
            self.assertNotIn("textDocument/didSave", methods)

    def test_force_write_creates_directories_in_background(self):
        target = self.root / "missing/nested/out.txt"
        self.start(target)
        self.send(b"igenerated\x1b[27u:w!\r:qa\r")
        self.finish()
        self.assertEqual(target.read_bytes(), b"generated\n")

    def test_removed_working_directory(self):
        (self.root / "sub").mkdir()
        self.start("-w", "sub")
        (self.root / "sub").rmdir()
        self.send(b":pwd\r")
        self.expect(b"sub (deleted)")
        self.send(b":cd ..\r")
        self.expect(b"Current working directory is now")
        self.send(b":qa!\r")
        self.finish()

    def test_signal_restores_terminal(self):
        # Helix leaves its event loop and reports the usual status.
        for number, status in ((signal.SIGTERM, 0), (signal.SIGINT, 0), (signal.SIGHUP, 128 + signal.SIGHUP)):
            self.start()
            self.app.send_signal(number)
            self.finish(status)

    def test_signal_reload_configuration(self):
        config = self.file("editor.toml", b'[editor]\nline-number = "absolute"\n')
        target = self.file("reload.txt", b"unchanged\n")
        self.start("-c", config.name, target.name)
        # "unsaved" can already be visible in an intermediate insert
        # frame. Let the following command confirm the Escape and the
        # original setting before delivering the reload signal.
        self.send(b"iunsaved \x1b[27u:get line-number\r")
        self.expect(b'"absolute"')
        config.write_bytes(b'[editor]\nline-number = "relative"\n')
        self.app.send_signal(signal.SIGUSR1)
        self.expect(b"Config refreshed")
        self.send(b":get line-number\r")
        self.expect(b'"relative"')
        config.write_bytes(b'[editor]\nline-number = "wrong"\n')
        self.app.send_signal(signal.SIGUSR1)
        self.expect(b"unknown variant `wrong`")
        self.send(b":get line-number\r")
        self.expect(b'"relative"')
        self.assertEqual(target.read_bytes(), b"unchanged\n")
        self.send(b":wq\r")
        self.finish()
        self.assertEqual(target.read_bytes(), b"unsaved unchanged\n")

    def test_suspend_stops_the_waiting_parent(self):
        # `git commit` waits for the editor like this shell.
        path = self.file("large", b"abcdefg\n" * 4_000_000)
        self.start(path, command=["/bin/sh", "-c", '"$0" "$1"; exit 0', EXE])
        self.send(b"d:w\r\x1a")
        self.expect(LEAVE)
        self.stopped(self.app)
        # The command finishes the save, whose writer would stop as well.
        self.assertEqual(path.stat().st_size, 31_999_999)
        os.killpg(self.app.pid, signal.SIGCONT)
        self.expect(b"\x1b[?1049h")
        self.send(b":echo resumed\r")
        self.expect(b"resumed")
        self.send(b":q\r")
        self.finish()

    def test_session_leader_ignores_suspend(self):
        self.start(start_new_session=True)
        self.send(b"\x1a:echo running\r")
        self.expect(b"running")
        self.send(b":q\r")
        self.finish()

    def stopped(self, process):
        until = time.monotonic() + 5
        while True:
            pid, status = os.waitpid(process.pid, os.WUNTRACED | os.WNOHANG)
            if pid:
                self.assertTrue(os.WIFSTOPPED(status))
                return
            self.assertLess(time.monotonic(), until)
            time.sleep(.005)

    def check_suspend(self, suspend):
        """Like git, a second program waits in the process group of the editor."""
        self.start()
        waiting = subprocess.Popen(["sleep", "60"], process_group=self.app.pid)
        self.addCleanup(waiting.wait)
        self.addCleanup(waiting.kill)
        suspend()
        self.expect(LEAVE)
        self.stopped(self.app)
        self.stopped(waiting)
        self.assertEqual(termios.tcgetattr(self.slave), self.before)
        os.killpg(self.app.pid, signal.SIGCONT)
        self.expect(b"\x1b[?1049h")
        self.expect(b"\x1b[?2026l")
        self.send(b":echo resumed\r")
        self.expect(b"resumed")
        self.send(b":q\r")
        self.finish()

    def test_external_suspend_resume(self):
        self.check_suspend(lambda: self.app.send_signal(signal.SIGTSTP))

    def test_suspend_command(self):
        self.check_suspend(lambda: self.send(b"\x1a"))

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

    def test_doubled_escape(self):
        path = self.file("out.txt", b"abc\n")
        self.start(path.name)
        # One read of both bytes is one Escape, which must not wait for the next key.
        self.send(b"ix")
        self.expect(b"INS")
        self.send(b"\x1b\x1b")
        self.expect(b"NOR")
        self.send(b":wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"xabc\n")

    def test_escape_before_its_report(self):
        path = self.file("out.txt", b"one\ntwo\n")
        self.start(path.name)
        # The Down key arrives in two parts. Its second half must not be keys.
        self.send(b"ix\x1b")
        self.expect(b"NOR")
        self.send(b"[B")
        self.send(b"rX:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"xone\ntXo\n")

    def test_bracket_soon_after_escape(self):
        path = self.file("out.txt", b"one\n")
        self.start(path.name)
        # A single byte behind Escape is a key. Only a longer rest of a
        # report belongs to it.
        self.send(b"i\x1b")
        self.expect(b"NOR")
        self.send(b"i")
        self.expect(b"INS")
        self.send(b"[")
        self.expect(b"[")
        self.send(b"\x1b")
        self.expect(b"NOR")
        self.send(b":wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"[one\n")

    def test_statusline_absolute_path_literal_tilde(self):
        self.file("config/helix/config.toml",
                  b'[editor.statusline]\nleft=["file-name","file-absolute-path"]\nright=[]\n')
        self.file("~/demo.txt", b"literal\n")
        self.start("./~/demo.txt")
        self.assertIn("~/demo.txt  /", "".join(self.frames.rows[22]))
        self.assertIn("/~/demo.txt", "".join(self.frames.rows[22]))
        self.send(b":q\r")
        self.finish()

    def test_statusline_register_and_inactive_mode_width(self):
        self.file("config/helix/config.toml",
                  b'[editor.statusline]\nleft=["mode","file-name","register"]\nright=[]\n'
                  b'[editor.statusline.mode]\nnormal="N"\ninsert="INSERT"\n')
        self.file("status.txt", b"abc\n")
        self.start("status.txt")
        self.send(b'"a')
        self.expect(b"reg=a")
        self.assertNotIn('"a', "".join(self.frames.rows[23]))
        self.send(b"y\x17vi")
        self.expect(b"INSERT")
        # Both views reserve the current label's width, even when hidden.
        self.assertEqual("".join(self.frames.rows[22]).count(" " * 9 + "status.txt"), 1)
        self.send(b"\x1b[27u:qa!\r")
        self.finish()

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
        # The two auto-saves can complete in either order. Closing waits
        # for both background writers without scheduling another save.
        self.send(b":w scratch.txt\r:qa!\r")
        self.finish()
        self.assertEqual(a.read_bytes(), b"Xa\n")
        self.assertEqual(b.read_bytes(), b"Yb\n")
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
        # An earlier change is still saved after the option has been turned off.
        self.send(b":set auto-save.after-delay.timeout 400\rggd:set auto-save.after-delay.enable false\r")
        self.assertEqual(path.read_bytes(), b"DELAYEDline\n")
        self.expect(b"written")
        self.assertEqual(path.read_bytes(), b"ELAYEDline\n")
        self.send(b":qa!\r")
        self.finish()


class StartupFrames(unittest.TestCase):
    def test_coalesced_status(self):
        initial = b"\x1b[1;1Hfirst frame\x1b[24;1HPeer reads\x1b[?2026l"
        update = b"\x1b[24;10Hy\x1b[?2026l"
        for split in range(len(initial) - 8, len(initial)):
            with self.subTest(split=split):
                terminal = Terminal()
                terminal.frames = Frames()
                terminal.data = b""
                chunks = iter((initial[:split], initial[split:] + update))

                def read(timeout):
                    chunk = next(chunks)
                    terminal.frames.feed(chunk)
                    terminal.data += chunk

                terminal.read = read
                terminal.wait_for_first_frame()
                self.assertEqual(terminal.packet, initial)
                self.assertEqual(terminal.data, update)
                self.assertNotIn(b"first frame", terminal.frames.rendered)
                terminal.expect(b"Peer ready")


if __name__ == "__main__":
    unittest.main()
