"""Replay completion, dot and undo against the fork's terminal behavior."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import select
import struct
import subprocess
import tempfile
import termios
import time

from cli import EXE

EXPECTED = "af0a7e9b097bfbc0a3690c08a2a183743e8c4bc6050c3db27caa328daf2a836b"
CONFIG = """[editor]
auto-completion = false
completion-timeout = 5
idle-timeout = 10
word-completion.enable = true
word-completion.trigger-length = 1
"""


def cases():
    # A prefix may already exist, be typed during this insertion, or
    # change after Ctrl-x while the completion menu is filtering results.
    for word, line, enter, typed, other in [
        ("prefix", "", "ipr", "", ""), ("prefix", "", "ip", "r", ""),
        ("prefix", "p", "Ar", "e", "p"), ("prefix", "pr", "A", "e", "pr"),
        ("prefix", "pr", "A", "\x7f", "pr"), ("prefix", "pr", "A", "", "x"),
        ("prefix", "pr", "A", "", "其他"), ("événement", "", "iév", "é", ""),
        ("édition", "éd", "A", "i", "école"), ("βήτα", "βή", "A", "", "αβ"),
        ("prefix", "pr", "A", "ef", "xx"), ("prefix", "", "ipr", "ef", "xx"),
        ("prefix", "", "ipr", "e\x7f", "xy"),
    ]:
        for tail in ["j.", "j.u", "u", "uU", "j.j.", "j2.", "j.uuuU", "j2.u", "j2.uU"]:
            yield f"{word}\n{line}\n{other}\n{other}\n", "j" + enter, typed, True, tail
    for typed in ["", "e", "i", "\x7f"]:
        for tail in ["j.", "u", "uU"]:
            yield "prefix\npr\npr\n", "jA", typed, False, tail
    # Replacing a whole selection with rZ makes both endpoints visible.
    # Rotate the primary and repeat across lines of different lengths.
    for command in ["a", "(a"]:
        for typed in ["", "e", "ef", "\x7f"]:
            for tail in ["rZ", "jrZ", "j.", "jj.", ";jj2."]:
                yield "prefix\npr\npr\nab\nab\n", "%s^pr$<ret>" + command, typed, True, tail
    # Reading back a recording exposes keys handled solely by the
    # completion layer. jla enters insert mode without a terminal-dependent
    # Shift modifier on the entry command.
    for register, record in [("@", "Q"), ("a", '"aQ')]:
        for accept in [True, False]:
            for typed in ["", "e", "\x7f"]:
                yield "prefix\npr\nx\n", record + "jla", typed, accept, f'Q"{register}p'


def controlling_tty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def terminal_result(exe, path, env, start, typed, accept, tail):
    """Drive a regular Helix binary with an actual tty and read its saved text."""
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
        process = subprocess.Popen([exe, path.name], cwd=path.parent, env=env,
                                   stdin=slave, stdout=slave, stderr=slave, preexec_fn=controlling_tty)

        def drain(timeout, marker=None):
            data = bytearray()
            end = time.monotonic() + timeout
            while process.poll() is None and time.monotonic() < end:
                delay = min(.02, max(0, end - time.monotonic()))
                if select.select([master], [], [], delay)[0]:
                    data.extend(os.read(master, 65536))
                    if marker and marker in data:
                        return
            if marker:
                raise RuntimeError(f"Waiting for {marker!r}, last output {data[-200:]!r}")

        try:
            drain(5, path.name.encode())
            os.write(master, start.replace("<ret>", "\r").encode() + b"\x18")
            drain(5, b"word")
            if typed:
                os.write(master, typed.encode())
                drain(.08)
            os.write(master, b"\x0e" + (b"\r" if accept else b"\x03"))
            drain(.06)
            # Send an unambiguous Escape even when the editor reads a burst
            # of queued input in a single frame on a busy machine.
            os.write(master, b"\x1b[27u" + tail.encode() + b":wq!\r")
            drain(5)
            if process.returncode:
                raise RuntimeError(f"Helix returned {process.returncode}")
            if process.poll() is None:
                raise TimeoutError(f"Helix timed out after {start!r}, {typed!r}, {accept}, {tail!r}")
            return path.read_bytes()
        finally:
            if process.poll() is None:
                process.kill()
            process.wait()
    finally:
        os.close(slave)
        os.close(master)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="ordinary interactive Rust hx executable")
    args = parser.parse_args()
    digest = hashlib.sha256()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        config = root / "config/helix/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(CONFIG)
        path = root / "name.txt"
        env = dict(PATH=os.environ["PATH"], HOME=tmp, TERM="xterm-256color", LANG="C.UTF-8",
                   XDG_CONFIG_HOME=f"{tmp}/config", XDG_CACHE_HOME=f"{tmp}/cache", XDG_DATA_HOME=f"{tmp}/data")
        if "HELIX_RUNTIME" in os.environ:
            env["HELIX_RUNTIME"] = os.environ["HELIX_RUNTIME"]
        for count, (text, start, typed, accept, tail) in enumerate(cases(), 1):
            path.write_text(text)
            raw = typed.replace("\x7f", "<backspace>")
            choose = "<ret>" if accept else "<C-c>"
            keys = f"{start}<C-x>{raw}<C-n>{choose}<esc>{tail}"
            actual = subprocess.check_output([EXE, "--keys", keys, path.name], env=env,
                                             cwd=root, stdin=subprocess.DEVNULL, timeout=10)
            if args.reference:
                expected = terminal_result(args.reference.absolute(), path, env, start, typed, accept, tail)
                if expected != actual:
                    raise AssertionError((text, keys, expected, actual))
            digest.update(actual + b"\0")
    if digest.hexdigest() != EXPECTED:
        raise AssertionError(f"Unexpected completion results {digest.hexdigest()}")
    print(f"{count} completion repeat and undo sessions passed")


if __name__ == "__main__":
    main()
