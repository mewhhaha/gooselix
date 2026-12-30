#!/usr/bin/env python3
"""Train the native wtime executable using the fork's contrib/pgo.py workloads."""

import argparse
from collections import Counter
import fcntl
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import tempfile
import termios
import time

# mewhhaha/wtime src/aot/pgo.goose. All counters are unsigned little-endian.
HEADER = struct.Struct("<8sIIQIIQ")
COUNT = struct.Struct("<Q")
SITE = struct.Struct("<QQII3II3Q")
EDGE = struct.Struct("<IIIQ")
MAX_COUNT = 2 ** 64 - 1
MAX_BYTES = 16 * 1024 * 1024
TERMINALS = ("xterm-256color", "xterm-kitty", "xterm-ghostty")


def load(path):
    if not path.is_file() or path.stat().st_size > MAX_BYTES:
        raise ValueError(f"{path} is missing or exceeds wtime's 16 MiB profile limit")
    data = path.read_bytes()
    if len(data) < HEADER.size:
        raise ValueError(f"Truncated profile {path}")
    magic, count, sites, _, edges, flags, reserved = HEADER.unpack_from(data)
    if magic != b"WTPGO2\0\0" or flags or reserved or edges > 262144:
        raise ValueError(f"Unsupported wtime profile header in {path}")
    expected = HEADER.size + count * COUNT.size + sites * SITE.size + edges * EDGE.size
    if len(data) != expected:
        raise ValueError(f"Invalid profile size in {path}")
    return data


def aggregate(paths):
    """Combine profiles for one immutable module and edge layout."""
    profiles = [load(path) for path in paths]
    if not profiles:
        raise ValueError("No current profiles found. Run make pgo-train first.")
    merged = bytearray(profiles[0])
    if any(p[:HEADER.size] != merged[:HEADER.size] for p in profiles):
        raise ValueError("Profiles came from different modules or layouts")
    _, count, sites, _, edges, _, _ = HEADER.unpack_from(merged)
    pos = HEADER.size
    for _ in range(count):
        hits = sum(COUNT.unpack_from(p, pos)[0] for p in profiles)
        COUNT.pack_into(merged, pos, min(hits, MAX_COUNT))
        pos += COUNT.size
    for _ in range(sites):
        targets = Counter()
        total = 0
        for data in profiles:
            calls, hits, winner, n, *slots = SITE.unpack_from(data, pos)
            if n > 3 or slots[3] or hits > calls:
                raise ValueError("Invalid indirect call profile")
            total += calls
            if n == 0:
                targets[winner] += hits
            for i in range(n):
                if slots[4 + i] > calls:
                    raise ValueError("Invalid indirect target count")
                targets[slots[i]] += slots[4 + i]
        ranked = sorted(((-hits, key) for key, hits in targets.items() if hits))[:3]
        ids = [key for _, key in ranked] + [0] * (3 - len(ranked))
        weights = [min(-hits, MAX_COUNT) for hits, _ in ranked] + [0] * (3 - len(ranked))
        SITE.pack_into(merged, pos, min(total, MAX_COUNT), weights[0], ids[0],
                       len(ranked), *ids, 0, *weights)
        pos += SITE.size
    for _ in range(edges):
        identity = merged[pos:pos+12]
        if any(data[pos:pos+12] != identity for data in profiles):
            raise ValueError("Incompatible wtime profile edges")
        hits = sum(COUNT.unpack_from(data, pos + 12)[0] for data in profiles)
        COUNT.pack_into(merged, pos + 12, min(hits, MAX_COUNT))
        pos += EDGE.size
    return merged


def fixtures(project):
    config = project / "config.toml"
    config.write_text("""theme = "default"
[editor]
auto-info = false
idle-timeout = 50
completion-timeout = 20
[editor.lsp]
enable = false
[editor.word-completion]
enable = true
trigger-length = 3
[editor.cursor-smear]
enabled = true
duration = 120
max-distance = 40
""")
    for number in range(12):
        lines = 24000 if number < 2 else 100
        source = "use std::collections::HashMap;\nfn main() {\n" + "".join(
            f"    let request_handler_{number}_{i} = response_buffer_{number}_{i} + {i}; // handler request\n"
            for i in range(lines)
        ) + "}\n"
        (project / f"fixture_{number}.rs").write_text(source)
    (project / "README.md").write_text(
        "# Profiling fixture\n\nTyping, scrolling, searching, pickers and word completion.\n" * 200
    )
    return config


def terminal_run(editor, project, config, terminal):
    # Keep user config, grammar installations, caches and trust decisions
    # out of the training project. No external language servers are needed.
    env = dict(PATH=os.environ["PATH"], HOME=str(project), TERM=terminal, LANG="C.UTF-8",
               COLORTERM="truecolor", GOOSELIX_LSP="", GOOSELIX_RUNTIME=str(project / "runtime"))
    for kind in ("CONFIG", "CACHE", "DATA"):
        env[f"XDG_{kind}_HOME"] = str(project / kind.lower())
    if terminal == "xterm-kitty":
        env.update(TERM_PROGRAM="kitty", KITTY_WINDOW_ID="1")
    elif terminal == "xterm-ghostty":
        env.update(TERM_PROGRAM="ghostty", TERM_PROGRAM_VERSION="1.4.0")
    master, slave = pty.openpty()
    proc = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 1200, 800))
        proc = subprocess.Popen([editor, "-c", config, "--log", project / "editor.log",
                                 "fixture_0.rs", "fixture_1.rs", "README.md"],
                                cwd=project, stdin=slave, stdout=slave, stderr=slave, env=env)

        def key(data=b"", *, marker=None, quiet=0.025):
            if data:
                os.write(master, data)
            output = bytearray()
            end = time.monotonic() + 30
            while time.monotonic() < end:
                ready = select.select([master], [], [], quiet if output else 0.12)[0]
                if ready:
                    output.extend(os.read(master, 65536))
                    if marker and marker in output:
                        return
                elif proc.poll() is not None:
                    break
                elif not marker:
                    return
            raise RuntimeError(f"Training stalled on {terminal} at {data!r}, output {output[-180:]!r}")

        key(marker=b"\x1b[?2026l")
        escape = b"\x1b[27u"
        for _ in range(3):
            key(b"ggirequest_handler_\x18", marker=b"word")
            key(b"\x03" + escape + b"u")
            for motion in (b"80j", b"40l", b"gh", b"ge", b"gg", b"\x04", b"\x15"):
                key(motion)
            key(b"/handler\r")
            key(b"nnnNNN")
            key(b" ffixture_1")
            key(escape)
            key(b" bfixture")
            key(escape)
            key(b":buffer-next\r")
            key(b"\x17v")
            key(b"\x17q")
        key(b":qa!\r", marker=b"\x1b[?1049l")
        if proc.wait(timeout=10) != 0:
            raise RuntimeError(f"Training failed on {terminal}")
    finally:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait()
        os.close(slave)
        os.close(master)


def train(directory):
    editor = directory / "instrumented/gooselix"
    session = directory / "session.wtpgo"
    raw = directory / "raw"
    raw.mkdir(exist_ok=True)
    if session.exists():
        # Keep the last manual session if automated training was requested.
        session.replace(raw / "manual.wtpgo")
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        project = Path(tmp)
        config = fixtures(project)
        for terminal in TERMINALS:
            print(f"Training {terminal}", flush=True)
            terminal_run(editor, project, config, terminal)
            load(session)
            session.replace(raw / f"{terminal}.wtpgo")


def merge(directory):
    fresh = (directory / "instrumented/gooselix.elf").stat().st_mtime_ns
    inputs = sorted((directory / "raw").glob("*.wtpgo")) + [directory / "session.wtpgo"]
    paths = [path for path in inputs if path.is_file() and path.stat().st_mtime_ns >= fresh]
    merged = aggregate(paths)
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as temp:
        temp.write(merged)
    Path(temp.name).replace(directory / "merged.wtpgo")
    print(f"Merged {len(paths)} wtime profiles into {directory / 'merged.wtpgo'}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["train", "merge"])
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    directory = args.directory.resolve()
    if args.action == "train":
        train(directory)
    merge(directory)
