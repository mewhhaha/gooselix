"""Check which workspace the editor acts on after changing the active document."""

import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile

from cli import EXE
from interactive_reference import terminal_exit


def cases():
    yield "", "."
    yield ":cd child<ret>", "."
    yield ":o child/sub/other.txt<ret>", "child"
    yield ":o sibling/f.txt<ret>", "sibling"
    yield ":vsplit child/sub/other.txt<ret>", "child"
    yield ":hsplit sibling/f.txt<ret>", "sibling"
    yield ":o child/sub/other.txt<ret>:o sibling/f.txt<ret>:bp<ret>", "child"
    yield ":o child/sub/other.txt<ret>:bp<ret>", "."
    yield ":o child/sub/other.txt<ret>:cd sibling<ret>", "child"
    yield ":cd child<ret>:new<ret>", "child"
    yield ":new<ret>:cd child<ret>", "."
    yield ":new<ret>:w child/sub/saved.txt<ret>", "child"
    yield ":mv! sibling/moved.txt<ret>", "sibling"


def exercise(exe, keys, command, folder, headless=False):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / ".helix").mkdir(parents=True)
        (root / "child/sub").mkdir(parents=True)
        (root / "child/.jj").mkdir()
        (root / "sibling/.svn").mkdir(parents=True)
        for file in ("start.txt", "child/sub/other.txt", "sibling/f.txt"):
            (root / file).write_text(file + "\n")
        config = base / "config/helix"
        config.mkdir(parents=True)
        (config / "config.toml").write_text("editor.workspace-trust.prompt = false\n")
        env = dict(PATH=os.environ["PATH"], HOME=tmp, TERM="xterm-256color", LANG="C.UTF-8",
                   XDG_CONFIG_HOME=f"{tmp}/config", XDG_CACHE_HOME=f"{tmp}/cache", XDG_DATA_HOME=f"{tmp}/data")
        records = base / "data/helix/workspace_trust"

        def name(directory):
            return hashlib.sha256(os.fsencode(directory)).hexdigest()

        def value(directory, exclude=False):
            return f"path = {directory}\nexcluded = {str(exclude).lower()}\n"

        expected = {}
        selected = root / folder
        if command == "untrust":
            records.mkdir(parents=True)
            for directory in (root, root / "child", root / "sibling"):
                (records / name(directory)).write_text(value(directory))
                if directory != selected:
                    expected[name(directory)] = value(directory)
        else:
            expected[name(selected)] = value(selected, command == "exclude")

        initial = root / "start.txt"
        keys += f":workspace-{command}<ret>:qa!<ret>"
        if headless:
            subprocess.run([exe, "--keys", keys, initial.name], stdin=subprocess.DEVNULL,
                           cwd=root, env=env, capture_output=True, timeout=10, check=True)
        else:
            payload = keys.replace("<ret>", "\r").encode()
            steps = []
            if b":w " in payload:
                before, after = payload.split(b":workspace-", 1)
                steps.append((before, 5, b"written"))
                payload = b":workspace-" + after
            steps.append((payload, 5, None))
            code = terminal_exit(exe, initial, env, steps)
            assert code == 0, (keys, code)
        got = {p.name: p.read_text() for p in records.iterdir()} if records.exists() else {}
        if got != expected:
            raise AssertionError((keys, headless, exe, list(expected.values()), list(got.values())))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="ordinary interactive Rust hx executable")
    args = parser.parse_args()
    count = 0
    for keys, directory in cases():
        for command in ("trust", "exclude", "untrust"):
            if args.reference:
                exercise(args.reference.absolute(), keys, command, directory)
            exercise(EXE, keys, command, directory)
            exercise(EXE, keys, command, directory, headless=True)
            count += 1
    print(f"{count} workspace command targets matched in headless and interactive sessions")


if __name__ == "__main__":
    main()
