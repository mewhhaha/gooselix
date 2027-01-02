"""Compare full terminal frames with frames recorded from Helix.

tests/frames.json holds, for each scenario and step, the cursor and the
rows that changed since the previous step. Record it again from a build of
the reference commit with

    python3 -B tests/frames.py --record ../helix/target/debug/hx [NAME...]

Cases with grammars use the small ones of small_grammars.py. Recording them
needs a C compiler.
"""

import argparse
import concurrent.futures
import json
import os
import shutil
import tempfile
import time
from pathlib import Path

import small_grammars
from frame_cases import CASES, ESC
from screen import Session

ROOT = Path(__file__).resolve().parent.parent
RECORD = Path(__file__).with_name("frames.json")
# Equal matches of a completion keep the order of the directory, which only a
# file system in memory has in common on every machine.
MEMORY = "/dev/shm" if os.access("/dev/shm", os.W_OK) else None


def start(command, case, root, grammars):
    work = root / "work"
    for name, data in case.get("files", {"a.txt": b"hello world\n"}).items():
        file = work / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data)
    for name, target in case.get("links", {}).items():
        (work / name).parent.mkdir(parents=True, exist_ok=True)
        (work / name).symlink_to(target)
    config = root / "home/.config/helix"
    config.mkdir(parents=True)
    (config / "config.toml").write_text(case.get("config", ""))
    if case.get("grammars"):
        (config / "runtime").symlink_to(grammars)
    for name, text in case.get("themes", {}).items():
        file = config / "themes" / f"{name}.toml"
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
    for i, script in enumerate(case.get("servers", [])):
        (root / f"server{i}.json").write_text(json.dumps(script).replace("$ROOT", str(root)))
    if "languages" in case:
        (config / "languages.toml").write_text(case["languages"].replace("$ROOT", str(root)))
    # A command prompt completes the names of all programs on PATH.
    programs = root / "bin"
    programs.mkdir()
    for name in ("cat", "dirname", "env", "grep", "printf", "python3", "readlink", "seq", "sh", "sleep", "sort", "tee", "tr"):
        (programs / name).symlink_to(shutil.which(name))
    env = {"PATH": str(programs), "HOME": str(root / "home"), "LANG": "C.UTF-8",
           "TERM": "xterm-256color", "COLORTERM": "truecolor",
           "HELIX_RUNTIME": str(ROOT / "runtime"), **case.get("env", {})}
    rows, columns = case.get("size", (24, 80))
    return Session([command, *case.get("args", ["a.txt"])], work, env, rows, columns)


def act(session, step):
    if isinstance(step, tuple):
        session.resize(*step)
    else:
        session.send(step)


def expand(frames):
    """Rebuild whole screens from the rows recorded for each step."""
    rows = {}
    for cursor, changed in frames:
        rows = {**rows, **{int(y): row for y, row in changed.items()}}
        yield cursor, rows


def record(command, case, grammars):
    frames, rows = [], {}
    with tempfile.TemporaryDirectory(dir=MEMORY) as temporary:
        session = start(command, case, Path(temporary), grammars)
        try:
            for step in [None, *case["steps"]]:
                if step is not None:
                    act(session, step)
                else:
                    session.wait(lambda: any(session.screen.text(0)))
                session.idle()
                lines = dict(enumerate(session.screen.lines()))
                changed = {str(y): row for y, row in lines.items() if rows.get(y) != row}
                frames.append([session.screen.cursor(), changed])
                rows = {**rows, **lines}
        finally:
            session.close()
    return frames


def difference(screen, cursor, rows):
    lines, out = screen.lines(), []
    for y, line in enumerate(lines):
        if line != rows[y]:
            part = 0 if line[0] != rows[y][0] else 1
            out.append(f"  row {y}\n    Helix    {rows[y][part]}\n    Gooselix {line[part]}")
    if screen.cursor() != cursor:
        out.append(f"  cursor: Helix {cursor}, Gooselix {screen.cursor()}")
    return "\n".join(out)


def compare(command, case, frames, grammars):
    with tempfile.TemporaryDirectory(dir=MEMORY) as temporary:
        session = start(command, case, Path(temporary), grammars)
        try:
            previous, before = None, b""
            for step, (cursor, rows) in zip([None, *case["steps"]], expand(frames), strict=True):
                if step is not None:
                    # Escape and the start of a report would be one key.
                    if before[-1:] == ESC and step[0] in b"[]OP_":
                        time.sleep(0.03)
                    act(session, step)
                    before = step
                    # The screen cannot tell when a key without a visible
                    # effect was read. The next key must not join its bytes.
                    if (cursor, rows) == previous:
                        session.idle(0.1)
                previous = cursor, rows

                def matches():
                    lines = session.screen.lines()
                    return session.screen.cursor() == cursor and all(
                        line == rows[y] for y, line in enumerate(lines))

                if not session.wait(matches):
                    name = "start" if step is None else repr(step)
                    return f"after {name}\n{difference(session.screen, cursor, rows)}"
        finally:
            session.close()
    return ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", default=str(ROOT / "build/hx"))
    parser.add_argument("--record", metavar="HELIX")
    parser.add_argument("names", nargs="*")
    args = parser.parse_args()
    names = args.names or list(CASES)
    recorded = json.loads(RECORD.read_text()) if RECORD.exists() else {}
    with concurrent.futures.ThreadPoolExecutor(3) as pool, tempfile.TemporaryDirectory() as grammars:
        small_grammars.build(args.binary, Path(grammars), shared=bool(args.record))
        if args.record:
            helix = Path(args.record).resolve()
            runs = pool.map(lambda name: record(helix, CASES[name], grammars), names)
            recorded.update(zip(names, runs))
            rows = (f"{json.dumps(name)}: [\n" + ",\n".join(
                json.dumps(frame, ensure_ascii=False, separators=(",", ":"))
                for frame in recorded[name]) + "\n]" for name in CASES)
            RECORD.write_text("{\n" + ",\n".join(rows) + "\n}\n")
            return
        results = list(pool.map(
            lambda name: compare(args.binary, CASES[name], recorded[name], grammars), names))
    failed = [(name, text) for name, text in zip(names, results) if text]
    for name, text in failed:
        print(f"{name} {text}")
    steps = sum(len(CASES[name]["steps"]) + 1 for name in names)
    if failed:
        raise SystemExit(f"{len(failed)} of {len(names)} scenarios differ from Helix")
    print(f"{steps} frames in {len(names)} scenarios match Helix")


if __name__ == "__main__":
    main()
