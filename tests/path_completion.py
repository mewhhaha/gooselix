"""Verify insert-mode path completion against the fork's real terminal."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from cli import EXE
from interactive_reference import saved_text
from workspace_sessions import environment


def exercise(base, start, env, entries, prefix, expected, *, extra=b"", steps=1, link=False,
             reference=None, change=False):
    source = base / "source"
    source.mkdir()
    for raw in entries:
        (source / os.fsdecode(raw)).touch()
    if link:
        (base / "link").symlink_to("source")
    directory = b"./link/" if link else b"./source/"
    before = directory + prefix + b"\n"
    if expected is None:
        # Filesystem order can vary between otherwise identical directories.
        expected = os.listdir(os.fsencode(source))[steps - 1]
    expected = directory + expected + b"\n"

    def session():
        yield b"A\x18", 0.6 if len(entries) >= 4096 else 0.35, None
        if change:
            (source / "blue").rename(source / "bluish")
        if extra:
            yield extra, 0.23, None
        yield b"\x0e" * steps + b"\r\x1b[27u:w\r", 5, b"written"
        yield b":qa!\r", 5, None

    if not change:
        start.write_bytes(before)
        keys = "A<C-x>" + extra.decode().replace("\x7f", "<backspace>") + "<C-n>" * steps + "<ret><esc>:w<ret>"
        proc = subprocess.run([EXE, "--json", "--keys", keys, start.name], env=env, cwd=base,
                              input=b"", check=True, capture_output=True, timeout=15)
        result = json.loads(proc.stdout)
        assert not result["error"] and "written" in result["status"], (prefix, result)
        assert start.read_bytes() == expected, (prefix, extra, start.read_bytes(), expected)
    if reference or change:
        for exe in ([reference, EXE] if reference else [EXE]):
            start.write_bytes(before)
            actual = saved_text(exe, start, env, session())
            assert actual == expected, (exe, prefix, extra, actual, expected)
            if change:
                (source / "bluish").rename(source / "blue")


def cases():
    yield [b"abc", b"abortwe", b"abr"], b"a", None, {}
    yield [b"zoo", b"one", b"two", b"foo", b"bar", b"map"], b"", None, {"steps": 4}
    yield [b"zzz.png", b"picture"], b"image.p", b"picture", {}
    yield [b"red", b"abcred"], b"blue-r", b"red", {}
    yield [b"abc"], b"a", b"abc", {"link": True}
    yield [b"blu\xff", b"spacblu"], b"blu", b"spacblu", {}
    for entry in (b"b\nlue", b"b\rltue", b"blu\te", "blüé".encode()):
        yield [entry], b"blu", entry, {}
    yield [b"abc-zzz", b"zzzl", b"abczzz"], b"abc-", b"zzzl", {"extra": b"z"}
    yield [b"blue", b"bread"], b"blu", b"bread", {"extra": b"\x7f\x7fr"}
    yield [b"blue", b"bread"], b"b", b"blue", {"extra": b"l", "change": True}
    # After a lone dot, the fork lists the directory above.
    yield [b"startle"], b".", b"start.txt", {"extra": b"tart"}
    # The best match sorts after thousands of weaker alternatives. Exercise
    # paged selection and the transition to a compact menu on refilter.
    names = [f"a-b-x-l-x-u-{i:04d}".encode() for i in range(4200)] + [b"blue"]
    yield names, b"blu", b"blue", {}
    yield names, b"blu", b"blue", {"extra": b"e"}
    yield names, b"", None, {"steps": 14}


def worker(base, reference):
    env = environment(str(base))
    conf = base / "config/helix"
    conf.mkdir(parents=True)
    (conf / "config.toml").write_text("[editor]\nauto-completion=false\nword-completion.enable=false\n")
    source = base / "source"
    source.mkdir()
    for i in range(4352):
        (source / f"blue-{i:04d}-{'a' * 182}").touch()
    (source / "bluebell").touch()
    (source / "blueLink").symlink_to("missing")
    (source / os.fsdecode(b"blue\xff")).touch()
    services = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", EXE.parent / "test_services")).absolute()
    subprocess.run([services, "--allow-files", "/", "--allow-env", "*", "--", "--path-worker", base],
                   cwd=base, env=env, input=b"", check=True, timeout=30)
    path = base / "start.txt"
    # Type the rest of the filter in the same terminal read. The job still
    # targets this directory and must use the current filename when done.
    for exe in ([reference, EXE] if reference else [EXE]):
        path.write_bytes(b"./source/blu\n")
        steps = [(b"A\x18ebel", 5, b"bluebell"), (b"\x0e\r\x1b[27u:w\r", 5, b"written"),
                 (b":qa!\r", 5, None)]
        actual = saved_text(exe, path, env, steps)
        assert actual == b"./source/bluebell\n", (exe, actual)
    print("Path worker paging, cancellation, failure, shutdown and rapid refilter passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="compare saves in both interactive editors")
    args = parser.parse_args()
    reference = args.reference.absolute() if args.reference else None
    with tempfile.TemporaryDirectory() as tmp:
        worker(Path(tmp), reference)
    count = 0
    for names, prefix, expected, options in cases():
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            env = environment(tmp)
            conf = base / "config/helix"
            conf.mkdir(parents=True)
            (conf / "config.toml").write_text("[editor]\nauto-completion=false\nword-completion.enable=false\n")
            exercise(base, base / "start.txt", env, names, prefix, expected, reference=reference, **options)
            count += 1
    print(f"{count} insert-mode path completions matched the expected saved bytes")


if __name__ == "__main__":
    main()
