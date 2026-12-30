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


def prompt_save(exe, raw, action, interactive):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        folder = root / "source"
        folder.mkdir(parents=True)
        start = root / "start.txt"
        start.write_bytes(b"untouched\n")
        file = folder / os.fsdecode(raw)
        if action == "cd":
            file.mkdir()
            file = file / "sample.txt"
        file.write_bytes(b"WITNESS\n")
        env = environment(tmp)
        if action == "cd":
            commands = [":cd source/marker<tab>", ":o sample.txt"]
        elif action == "bc":
            commands = [":o source/marker<tab>", ":bc marker<tab>"]
        else:
            commands = [f":{action} source/marker<tab>"]
        if interactive:
            steps = [(cmd.replace("<tab>", "\t").encode() + b"\r", 0.21, None) for cmd in commands]
            steps += [(b"iUSED\x1b[27u:w\r", 5, b"written"), (b":qa!\r", 5, None)]
            assert terminal_exit(exe, start, env, steps) == 0
        else:
            keys = "".join(cmd + "<ret>" for cmd in commands) + "iUSED<esc>:w<ret>"
            p = subprocess.run([exe, "--json", "--keys", keys, start.name], env=env, cwd=root,
                               input=b"", check=True, capture_output=True, timeout=10)
            state = json.loads(p.stdout)
            assert not state["error"] and "written" in state["status"], (action, state)
            if action == "bc":
                assert state["buffers"] == 1, (action, state)
        expected = b"WITNESS\n" if action == "bc" else b"USEDWITNESS\n"
        assert file.read_bytes() == expected, (exe, action, raw, file.read_bytes())
        assert start.read_bytes() == (b"USEDuntouched\n" if action == "bc" else b"untouched\n")


def command_paths(reference):
    names = (b"mark\ner", b"mark\rer", b"mark\ter", b"mark' er", b"mark%er", b"mark\n 'er")
    cases = [(name, "o") for name in names]
    cases += [(name, action) for name in (names[0], names[-1]) for action in ("vsplit", "cd", "bc")]
    for raw, action in cases:
        prompt_save(EXE, raw, action, False)
        if reference:
            for exe in (reference.absolute(), EXE):
                prompt_save(exe, raw, action, True)
    print(f"{len(cases)} command prompt path completions matched the expected files")


def same_document(exe, picker, action, interactive):
    """Opening this file as a split starts at byte zero. A plain split copies the cursor."""
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "work"
        root.mkdir()
        (root / ".helix").mkdir()
        start = root / "start.txt"
        start.write_text("abcdefghijk\n")
        env = environment(tmp)
        if interactive:
            steps = [(b"3l", 0.1, None)]
            if picker:
                steps.extend([(b" " + picker.encode(), 0.2, None),
                              (b"start", 0.23, None),
                              (b"\x16" if action == "v" else b"\x13", 0.2, None)])
            else:
                steps.append((b"\x17" + action.encode(), 0.2, None))
            steps.extend([(b"iX\x1b[27u:w\r", 5, b"written"),
                          (b":q\r", 0.1, None),
                          (b"iY\x1b[27u:wq\r", 5, None)])
            code = terminal_exit(exe, start, env, steps)
            assert code == 0, (exe, picker, action, code)
        else:
            split = f"<space>{picker}start<C-{action}>" if picker else f"<C-w>{action}"
            keys = f"3l{split}iX<esc>:w<ret>:q<ret>iY<esc>:w<ret>"
            row = subprocess.check_output([exe, "--json", "--keys", keys, start.name],
                                          cwd=root, env=env, timeout=10)
            assert json.loads(row)["views"] == 1, (picker, action, row)
        expected = "XabcYdefghijk\n" if picker else "abcXYdefghijk\n"
        assert start.read_text() == expected, (exe, picker, action, start.read_text(), expected)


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
    command_paths(args.reference)
    count = 0
    for name in NAMES:
        for picker in "fe/":
            exercise(EXE, name, picker, False)
            if args.reference:
                for exe in (args.reference.absolute(), EXE):
                    exercise(exe, name, picker, True)
            count += 1
    duplicates()
    for picker in ("", "b", "f"):
        for action in "sv":
            same_document(EXE, picker, action, False)
            if args.reference:
                for exe in (args.reference.absolute(), EXE):
                    same_document(exe, picker, action, True)
    print(f"{count} file picker and search saves, 3 pairs with matching labels and 6 split checks passed")


if __name__ == "__main__":
    main()
