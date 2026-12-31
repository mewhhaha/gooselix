"""A small terminal that keeps cells, styles, the cursor and terminal modes."""

import base64
import codecs
import contextlib
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import subprocess
import termios
import time
import unicodedata
import zlib

MODIFIERS = {1: "b", 2: "d", 3: "i", 5: "k", 6: "K", 7: "r", 8: "h", 9: "s"}
CLEARS = {22: "bd", 23: "i", 25: "kK", 27: "r", 28: "h", 29: "s"}
STRING = re.compile(r"\x07|\x1b\\")
CSI = re.compile(r"\x1b\[([0-?]*)([ -/]*)([@-~])")
CELL = (10, 20)
PLAIN = ("-", "-", "-", 0, "")


def width(ch):
    if unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in "WF" else 1


class Screen:
    """Interpret the control sequences that helix-tui backends write."""

    def __init__(self, rows, columns):
        self.rows, self.columns = rows, columns
        self.cells = [[(" ", PLAIN)] * columns for _ in range(rows)]
        self.x = self.y = 0
        self.reset()
        self.modes, self.shape = {}, 0
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.pending, self.queries = "", []
        self.image, self.chunks = None, []

    def reset(self):
        self.color = {"f": "-", "b": "-", "u": "-"}
        self.underline, self.modifiers = 0, set()

    def style(self):
        c = self.color
        return c["f"], c["b"], c["u"], self.underline, "".join(sorted(self.modifiers))

    def resize(self, rows, columns):
        old = self.cells
        self.cells = [[(" ", PLAIN)] * columns for _ in range(rows)]
        for y in range(min(rows, self.rows)):
            keep = min(columns, self.columns)
            self.cells[y][:keep] = old[y][:keep]
        self.rows, self.columns = rows, columns

    def feed(self, data):
        text, at = self.pending + self.decoder.decode(data), 0
        while at < len(text):
            if text[at] != "\x1b":
                self.put(text[at])
                at += 1
                continue
            kind = text[at + 1 : at + 2]
            if kind and kind in "]_P^":
                end = STRING.search(text, at + 2)
                if not end:
                    break
                self.queries.append(kind + text[at + 2 : end.start()])
                if kind == "_" and text[at + 2] == "G":
                    self.picture(*text[at + 3 : end.start()].partition(";")[::2])
                at = end.end()
            elif kind == "[":
                sequence = CSI.match(text, at)
                if not sequence:
                    break
                self.control(*sequence.groups())
                at = sequence.end()
            elif kind:
                at += 2
            else:
                break
        self.pending = text[at:]

    def put(self, ch):
        if ch == "\r":
            self.x = 0
        elif ch == "\n":
            self.y = min(self.rows - 1, self.y + 1)
        if ch < " " or ch == "\x7f":
            return
        size = width(ch)
        if size == 0:
            x = self.x - 1
            while x > 0 and not self.cells[self.y][x][0]:
                x -= 1
            if x >= 0:
                text, style = self.cells[self.y][x]
                self.cells[self.y][x] = text + ch, style
        elif self.x + size <= self.columns and self.y < self.rows:
            self.cells[self.y][self.x] = ch, self.style()
            if size == 2:
                self.cells[self.y][self.x + 1] = "", self.style()
            self.x += size

    def control(self, params, middle, final):
        if final == "m" and not params.startswith((">", "?")):
            self.graphics(params)
        elif final == "H":
            row, column = (params.split(";") + [""])[:2]
            self.y, self.x = int(row or 1) - 1, int(column or 1) - 1
        elif final in "JK":
            blank = " ", ("-", self.color["b"], "-", 0, "")
            whole = final == "J" and params in ("2", "3")
            first = 0 if whole else self.y
            for y in range(first, self.rows if final == "J" else self.y + 1):
                start = self.x if y == self.y and not whole else 0
                self.cells[y][start:] = [blank] * (self.columns - start)
        elif final in "hl" and params.startswith("?"):
            for mode in params[1:].split(";"):
                self.modes[int(mode)] = final == "h"
        elif final == "q" and middle == " ":
            self.shape = int(params or 0)
        else:
            self.queries.append("[" + params + middle + final)

    def graphics(self, params):
        parts = params.split(";")
        while parts:
            code, *rest = parts.pop(0).split(":")
            code = int(code or 0)
            if code == 0:
                self.reset()
            elif code in (4, 24):
                self.underline = 0 if code == 24 else int(rest[0]) if rest else 1
            elif code == 21:
                self.underline = 2
            elif code in MODIFIERS:
                self.modifiers.add(MODIFIERS[code])
            elif code in CLEARS:
                self.modifiers -= set(CLEARS[code])
            elif code in (38, 48, 58):
                if not rest:
                    count = 2 if parts[0] == "5" else 4
                    rest, parts = parts[:count], parts[count:]
                value = rest[1:] if rest[0] == "5" else [v for v in rest[1:] if v][-3:]
                name = value[0] if len(value) == 1 else "%02x%02x%02x" % tuple(map(int, value))
                self.color[{38: "f", 48: "b", 58: "u"}[code]] = name
            elif code in (39, 49, 59):
                self.color[{39: "f", 49: "b", 59: "u"}[code]] = "-"
            else:
                base = {3: ("f", 0), 4: ("b", 0), 9: ("f", 8), 10: ("b", 8)}[code // 10]
                self.color[base[0]] = str(code % 10 + base[1])

    def picture(self, params, payload):
        """Keep the last image that the Kitty graphics protocol placed."""
        params = dict(pair.split("=", 1) for pair in params.split(","))
        action = params.get("a")
        if action == "d":
            self.image = None
        if action not in (None, "T"):
            return
        self.chunks.append((params, payload))
        if params.get("m", "0") == "0":
            self.image = (self.x, self.y, self.chunks[0][0], "".join(data for _, data in self.chunks))
            self.chunks = []

    def drawn(self):
        """Return the visible rectangle of the image in pixels, and its color."""
        x, y, params, payload = self.image
        data = base64.b64decode(payload)
        if params.get("o") == "z":
            data = zlib.decompress(data)
        columns = int(params["s"])
        visible = [divmod(i // 4, columns) for i in range(0, len(data), 4) if data[i + 3]]
        colors = {data[i : i + 3].hex() for i in range(0, len(data), 4) if data[i + 3]}
        top, left = min(row for row, _ in visible), min(column for _, column in visible)
        bottom, right = max(row for row, _ in visible), max(column for _, column in visible)
        return [x * CELL[0] + int(params.get("X", 0)) + left, y * CELL[1] + int(params.get("Y", 0)) + top,
                right - left + 1, bottom - top + 1, *sorted(colors)]

    def text(self, y):
        return "".join(ch for ch, _ in self.cells[y]).rstrip()

    def cursor(self):
        if self.image:
            return self.drawn()
        return [self.y, self.x, self.shape] if self.modes.get(25, True) else None

    def lines(self):
        """Describe each row as its text and a compact list of style runs."""
        out = []
        for row in self.cells:
            runs, last = [], None
            for x, (_, style) in enumerate(row):
                if style != last:
                    runs.append(f"{x}:" + ",".join(map(str, style)))
                    last = style
            text = "".join(ch for ch, _ in row).rstrip()
            out.append([text, " ".join(r.replace(",-,0,", "") for r in runs)])
        return out


def children(pid):
    with contextlib.suppress(FileNotFoundError, ProcessLookupError):
        return list(map(int, Path(f"/proc/{pid}/task/{pid}/children").read_text().split()))
    return []


def memory(pid):
    """Memory of a process and its descendants in MiB. Each page that several
    of them share counts once."""
    total = 0
    with contextlib.suppress(FileNotFoundError, ProcessLookupError):
        for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
            if line.startswith("Pss:"):
                total = int(line.split()[1]) / 1024
    return total + sum(map(memory, children(pid)))


def primary_attributes(query):
    return b"\x1b[?62;22c" if query == "[c" else b""


class Session:
    """Run one editor on a pseudo-terminal and answer its queries."""

    def __init__(self, command, cwd, env, rows=24, columns=80, reply=primary_attributes):
        self.master, self.slave = pty.openpty()
        self.screen, self.reply, self.answered = Screen(rows, columns), reply, 0
        self.process = None
        self.resize(rows, columns)

        def controlling_tty():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        self.process = subprocess.Popen(
            command, stdin=self.slave, stdout=self.slave, stderr=self.slave,
            cwd=cwd, env=env, preexec_fn=controlling_tty)
        self.last = time.monotonic()

    def resize(self, rows, columns):
        pixels = struct.pack("HHHH", rows, columns, columns * CELL[0], rows * CELL[1])
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, pixels)
        if self.process:
            self.process.send_signal(signal.SIGWINCH)
            self.screen.resize(rows, columns)

    def send(self, data):
        os.write(self.master, data)

    def poll(self, timeout=0.02):
        """Read what is available. Return whether there was any output."""
        if not select.select([self.master], [], [], timeout)[0]:
            return False
        self.screen.feed(os.read(self.master, 65536))
        self.last = time.monotonic()
        for query in self.screen.queries[self.answered :]:
            answer = self.reply(query)
            if answer:
                os.write(self.master, answer)
        self.answered = len(self.screen.queries)
        return True

    def wait(self, ready, timeout=5):
        """Poll until ready() holds for the current screen."""
        end = time.monotonic() + timeout
        while not ready():
            if time.monotonic() > end:
                return False
            self.poll()
        return True

    def idle(self, quiet=0.4, timeout=5):
        """Poll until the editor has written nothing for a while."""
        start = time.monotonic()
        self.last = max(self.last, start)
        self.wait(lambda: time.monotonic() - self.last > quiet, timeout)

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        os.close(self.master)
        os.close(self.slave)
