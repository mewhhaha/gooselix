"""Verify the exact Linux path behind file, explorer and search labels."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from cli import EXE
from interactive_reference import terminal_exit
from workspace_sessions import environment

NAMES = (b"marker.txt", b"mark\ner.txt", b"mar\rker.txt", b"ma\trker.txt", b"mark\xffer.txt",
         b"mark\xe2\x82er.txt", b"par\nent/marker.txt", b"par\xffent/marker.txt",
         b"par\nent/de\tep/mark\ner.txt")


def exercise(exe, raw, picker, interactive):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        (root / ".helix").mkdir(parents=True)
        start = root / "start.txt"
        start.write_text("start\n")
        file = root / os.fsdecode(raw)
        file.parent.mkdir(exist_ok=True, parents=True)
        file.write_text("WITNESS\n")
        env = environment(tmp)
        terms = ["WITNESS" if picker == "/" else "marker"]
        if picker == "e" and b"/" in raw:
            terms.insert(0, "parent")
        if interactive:
            steps = [(b" " + picker.encode(), 0.18, None)]
            for term in terms:
                # The search worker waits for the query to settle.
                steps.extend([(term.encode(), 0.75 if picker == "/" else 0.23, None), (b"\r", 0.12, None)])
            steps.extend([(b"iUSED\x1b[27u:w\r", 5, b"written"), (b":qa!\r", 5, None)])
            code = terminal_exit(exe, start, env, steps)
            assert code == 0, (exe, raw, picker, code)
        else:
            keys = "<space>" + picker + "".join(term + "<ret>" for term in terms) + "iUSED<esc>:w<ret>"
            p = subprocess.run([exe, "--json", "--keys", keys, start.name], env=env, cwd=root,
                               input=b"", check=True, capture_output=True, timeout=10)
            state = json.loads(p.stdout)
            assert state["file"] == os.fsencode(file).decode("utf-8", "replace"), (raw, picker, state)
            assert "written" in state["status"] and not state["error"], (raw, picker, state)
        assert file.read_bytes() == b"USEDWITNESS\n", (exe, raw, picker, file.read_bytes())
        assert start.read_bytes() == b"start\n", (exe, raw, picker, start.read_bytes())


def duplicates():
    # Identical display labels must still point to different inodes, also
    # after restoring the last picker or switching to a split.
    for a, b in ((b"dup\nx", b"dup x"), (b"dup\xfex", b"dup\xffx"), (b"dup\tx", b"dup\rx")):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = [root / os.fsdecode(name) for name in (a, b)]
            for path in files:
                path.write_bytes(b"unchanged\n")
            keys = "<space>fdup<ret>iA<esc>:w<ret><space>'<down><C-v>iB<esc>:w<ret>"
            result = subprocess.run([EXE, "--json", "--keys", keys], env=environment(tmp), cwd=root,
                                    input=b"", check=True, capture_output=True, timeout=10)
            assert json.loads(result.stdout)["views"] == 2, result.stdout
            assert [file.read_bytes() for file in files] == [b"Aunchanged\n", b"Bunchanged\n"], (a, b)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="also drive both interactive editors")
    args = parser.parse_args()
    count = 0
    for name in NAMES:
        for picker in "fe/":
            exercise(EXE, name, picker, False)
            if args.reference:
                for exe in (args.reference.absolute(), EXE):
                    exercise(exe, name, picker, True)
            count += 1
    duplicates()
    print(f"{count} file picker and search saves plus 3 pairs with matching display labels passed")


if __name__ == "__main__":
    main()
