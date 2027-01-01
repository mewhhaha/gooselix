"""Replay file argument order, split selection placement and parser errors."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import struct
import subprocess
import tempfile
import termios
import time

from cli import EXE
from interactive_reference import controlling_tty, terminal_exit
from screen import Screen

EXPECTED = "1ed0a344010154dae5e58467496ba28e8caad5e77d8897f443650d28a39495e9"
FILES = {
    "a.txt": "abcde\nABCDEF\none two three\n",
    "b.txt": "hello\nworld\n",
    "c.txt": "hello\n😅你好語言\n",
    "ñ.txt": "a\r\néßϜ\r\n木\r\n",
    "a.txt:4:2": "literal position\n",
    "-": "dash\n",
    "+2": "plus\n",
    "--health": "health\n",
}


def cases():
    for tail in [
        "", ":0", ":1:1", ":2", ":3:4", ":1:99999", ":50", ":2:++3", ":+2:+3", ":-0", ":2:-0",
        ": 2", ":2:", ":2:3::", ":-1", ":18446744073709551615", ":18446744073709551616",
        ":9223372036854775808", ":0:18446744073709551615", ":4:2", ":3:2:1", ":0002:00004",
        ":1:+", ":2:0", ":0:2", ":1_0", "::", ":2:01:::", ":+0:+1",
    ]:
        yield ["a.txt" + tail], ""
    for row in ["+", "+0", "+1", "+2", "+-0", "++2", "+18446744073709551615", "+18446744073709551616"]:
        yield [row, "a.txt:1:2"], ""
    for prefix in [[], ["--vsplit"], ["--hsplit"]]:
        for files in [
            ["a.txt:2", "a.txt:3"], ["a.txt:3", "a.txt:1", "a.txt:2:4"],
            ["a.txt:1:2", "b.txt:1:3", "a.txt:3:3"], ["b.txt:1:2", "a.txt:2:4", "b.txt:2:3"],
            ["a.txt:2", "b.txt:1:2", "c.txt:2:4", "a.txt:3", "b.txt:2"],
            ["c.txt:2:3", "ñ.txt:2:1", "./c.txt:2:1", "ñ.txt:2:3"],
            ["+2", "a.txt:1:2", "b.txt:1:3", "dir/../a.txt:3:3"],
            ["ñ.txt:2:2", "c.txt:2:1", "ñ.txt:2:2", "./ñ.txt:3:1"],
        ]:
            for keys in ["", ":bn\r", ":bp\r", "\x17h" if prefix == ["--vsplit"] else "\x17k"]:
                yield prefix + files, keys
    for args in [
        ["a.txt", "-"], ["-", "b.txt"], ["--", "-"], ["--", "+2"], ["--", "--health"],
        ["a.txt:4", "a.txt:2", "b.txt", "+2"], ["+2", "+1", "a.txt:3:2"],
        ["-w", "dir", "-w", ".", "a.txt:3:2"], ["a.txt", "--", "-"],
    ]:
        yield args, ""


def errors():
    for flag in ["-g", "--grammar", "-w", "--working-dir", "-c", "--config", "--log",
                 "-vx", "-vé", "--unknown", "--help=1"]:
        yield [flag]
    for args in [["--vsplit", "--hsplit"], ["--hsplit", "--hsplit"], ["-g", "missing"], ["-w", "a.txt"],
                 ["-c", "dir"]]:
        yield args


def reference(exe, argv, root, env, keys):
    """Replace each selected character with X and save from a real terminal."""
    path = root / "rust.txt"
    path.unlink(missing_ok=True)
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
        process = subprocess.Popen([exe, *argv], cwd=root, env=env, stdin=slave, stdout=slave,
                                   stderr=slave, preexec_fn=controlling_tty)
        try:
            sent = False
            data = bytearray()
            end = time.monotonic() + 10
            while process.poll() is None and time.monotonic() < end:
                if select.select([master], [], [], .01)[0]:
                    data.extend(os.read(master, 65536))
                    if not sent and (b"Loaded" in data or b"\x1b[?2026l" in data):
                        os.write(master, keys.encode() + b"rX:w! " + os.fsencode(path) + b"\r:qa!\r")
                        sent = True
            if process.returncode != 0 or not path.exists():
                raise RuntimeError((argv, keys, process.returncode, data[-300:]))
            return path.read_bytes()
        finally:
            if process.poll() is None:
                process.kill()
            process.wait()
    finally:
        os.close(slave)
        os.close(master)


def error(exe, argv, root, env):
    proc = subprocess.run([exe, *argv], cwd=root, env=env, stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=10)
    if proc.returncode != 1:
        raise AssertionError((argv, proc.returncode, proc.stderr))
    return proc.stderr.splitlines()[-1].strip().removeprefix(b"gooselix: ").removeprefix(b"Error: ")


def first_screen(exe, root, env, stdin=None, keys=b""):
    """Start without a file, answer the configuration questions and return the first lines of the screen."""
    master, slave = os.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))

    def lead():
        os.setsid()
        fcntl.ioctl(1, termios.TIOCSCTTY, 0)

    process = subprocess.Popen([exe], cwd=root, env=env, stdin=slave if stdin is None else stdin,
                               stdout=slave, stderr=slave, preexec_fn=lead)
    os.close(slave)
    screen, data, end = Screen(24, 100), bytearray(), time.monotonic() + 10
    try:
        while b" NOR " not in data:
            assert time.monotonic() < end and process.poll() is None, bytes(data)
            if select.select([master], [], [], .05)[0]:
                chunk = os.read(master, 65536)
                data.extend(chunk)
                if b"\x1b[c" in chunk:
                    os.write(master, b"\x1b[?62c")
            if keys and b"<ENTER>" in data:
                os.write(master, keys)
                keys = b""
        screen.feed(bytes(data).split(b"\x1b[?1049h")[-1])
        return ["".join(cell for cell, _ in row).rstrip() for row in screen.cells]
    finally:
        process.kill()
        process.wait()
        os.close(master)


def unusual_starts(root, env, rust):
    """A directory as standard input opens a scratch, and one Return accepts both default configurations."""
    folder = root / "broken/helix"
    folder.mkdir(parents=True)
    (folder / "config.toml").write_text("theme = \n")
    (folder / "languages.toml").write_text("language = \n")
    for exe in filter(None, (rust, EXE)):
        source = os.open(root, os.O_RDONLY)
        try:
            lines = first_screen(exe, root, env, source)
        finally:
            os.close(source)
        assert lines[22].startswith(" NOR   [scratch]"), (exe, lines)
        lines = first_screen(exe, root, dict(env, XDG_CONFIG_HOME=str(root / "broken")), keys=b"\r")
        assert lines[22].startswith(" NOR   [scratch]"), (exe, lines)
    # Local files and language files that hold no text count as absent, the global configuration stops the start.
    project = root / "project"
    (project / ".git").mkdir(parents=True)
    (folder / "config.toml").write_text('[editor.workspace-trust]\nlevel = "insecure"\n')
    (folder / "languages.toml").write_bytes(b"# \xff")
    env = dict(env, XDG_CONFIG_HOME=str(root / "broken"))
    for make in (lambda path: path.write_bytes(b"theme = '\xff'\n"), Path.mkdir):
        shutil.rmtree(project / ".helix", ignore_errors=True)
        (project / ".helix").mkdir()
        make(project / ".helix/config.toml")
        make(project / ".helix/languages.toml")
        for exe in filter(None, (rust, EXE)):
            lines = first_screen(exe, project, env)
            assert lines[22].startswith(" NOR   [scratch]") and not lines[23], (exe, lines)
    (folder / "config.toml").write_bytes(b"# \xff")
    for exe in filter(None, (rust, EXE)):
        assert error(exe, [], project, env) == b"stream did not contain valid UTF-8", exe
        # Every start leaves the directories of the configuration and the log behind.
        home = root / f"home-{exe == EXE}"
        for option in ("--version", "--help"):
            subprocess.run([exe, option, "-c", home / "a/b/config.toml", "--log", home / "c/log"], cwd=root, env=env,
                           capture_output=True, timeout=10, check=True)
            assert sorted(path.relative_to(home).as_posix() for path in home.rglob("*")) == ["a", "a/b", "c"], exe
            shutil.rmtree(home)
    print("Unreadable input and broken, missing and unreadable configurations passed")


def tutor_paths(root, env, rust):
    # Explicit runtimes and config overlays are checked before the
    # embedded tutor. Preserve both the source bytes and an open edit.
    initial = root / "start.txt"
    initial.write_text("begin\n")
    runtime = root / "custom"
    runtime.mkdir()
    env = dict(env, HELIX_RUNTIME=str(runtime))
    tutor = runtime / "tutor"
    tutor.write_bytes(b"Welcome\n")
    user = root / "config/helix/runtime"
    user.mkdir(parents=True)
    (user / "tutor").symlink_to(root / "lesson")
    overlay = root / "lesson"
    overlay.write_bytes(b"\xff\xfe" + "User copy\r\n".encode("utf-16-le"))
    count = 0

    def exercise(args, command, expected):
        nonlocal count
        count += 1
        output = root / "result.txt"
        before = tutor.read_bytes(), overlay.read_bytes() if overlay.exists() else None
        for exe in ([None, rust, EXE] if rust else [None]):
            output.unlink(missing_ok=True)
            if exe is None:
                keys = command + "rX:w result.txt<ret>"
                p = subprocess.run([EXE, "--keys", keys, *args, initial.name], check=True, capture_output=True,
                                   cwd=root, env=env, input=b"", timeout=10)
                decoded = expected.decode("utf-16").encode() if expected.startswith(b"\xff\xfe") else expected
                assert p.stdout == decoded, (p.stdout, decoded)
            else:
                steps = []
                if command:
                    keys = command.replace("<ret>", "\r").replace("<esc>", "\x1b[27u")
                    steps.append((keys.encode(), 0.18, None))
                steps.extend([(b"rX:w result.txt\r", 5, b"written"), (b":qa!\r", 5, None)])
                code = terminal_exit(exe, initial, env, steps, arguments=args,
                                     ready=b"[scratch]" if args else None)
                assert code == 0, (exe, args, command, code)
            assert output.read_bytes() == expected, (exe, command, output.read_bytes(), expected)
            assert (tutor.read_bytes(), overlay.read_bytes() if overlay.exists() else None) == before

    for args, command in ((["--tutor"], ""), ([], ":tutor<ret>")):
        exercise(args, command, b"\xff\xfe" + "Xser copy\r\n".encode("utf-16-le"))
    overlay.unlink()
    for args, command, expected in (
        (["--tutor"], "", b"Xelcome\n"),
        ([], ":tutor<ret>", b"Xelcome\n"),
        ([], ":tutor<ret>iA<esc>:tutor<ret>:bp<ret>", b"AXelcome\n"),
        ([], ":o custom/tutor<ret>iA<esc>:tutor<ret>", b"AXelcome\n"),
        ([], ":tutor<ret>:tutor<ret>:bp<ret>", b"Xegin\n"),
    ):
        exercise(args, command, expected)
    for args, command in ((["--tutor"], ""), ([], ":tutor<ret>")):
        keys = command + "iA<esc>:w<ret>"
        proc = subprocess.run([EXE, "--keys", keys, "--json", *args, initial.name], cwd=root,
                              env=env, input=b"", capture_output=True, timeout=10, check=True)
        state = json.loads(proc.stdout)
        assert state["error"] and state["file"] == "" and state["text"] == "AWelcome\n", state
        assert tutor.read_bytes() == b"Welcome\n"
    print(f"{count} tutor sessions and two scratch save protections passed")


def configuration_paths(root, env, rust):
    # The logger starts before -w. Configuration loading follows -w.
    # A later :config-open or :log-open uses the then-current directory.
    start = root / "start.txt"
    start.write_text("start\n")
    child = root / "child"
    nested = root / "nested"
    for folder, code in ((root, 31), (child, 32), (nested, 33), (root / "~", 34)):
        folder.mkdir(exist_ok=True)
        (folder / "cfg").write_text(f'keys.normal.h = ":cq! {code}"\n')
    (child / "editor.log").write_text("child log\n")
    (nested / "sub").mkdir()
    (root / "link").symlink_to(nested / "sub")
    (root / "sym").symlink_to(nested / "cfg")
    config = root / "config/helix"
    config.mkdir(parents=True, exist_ok=True)
    (config / "config.toml").write_text('keys.normal.h = ":cq! 35"\n')
    for count, (argv, command, expected) in enumerate((
        (["-c", "cfg"], "", 31),
        (["--config", "cfg", "-w", "child"], "", 32),
        (["-w", "child", "-c", "../cfg"], "", 31),
        (["-c", "cfg", "child"], "<esc>", 32),
        (["-c", "cfg"], ":cd child<ret>", 31),
        (["-c", "cfg"], ":cd child<ret>:config-reload<ret>", 32),
        (["-c", "cfg"], ":pushd child<ret>:config-reload<ret>:popd<ret>", 32),
        (["-c", "link/../cfg"], "", 33),
        (["-c", "sym"], "", 33),
        (["-c", "~/cfg"], "", 34),
        (["-c", "cfg", "-c", ""], "", 19),
        ([], "", 35),
    ), 1):
        p = subprocess.run([EXE, "--keys", command + "h:cq! 19<ret>", *argv, start.name],
                           cwd=root, env=env, input=b"", capture_output=True, timeout=10)
        assert p.returncode == expected, (argv, command, p.returncode, p.stderr)
        if rust:
            steps = []
            for item in command.split("<ret>"):
                if not item:
                    continue
                if item == "<esc>":
                    steps.append((b"\x1b[27u", 0.1, None))
                elif item == ":config-reload":
                    # The next key must run after the async refresh event.
                    steps.append((b":config-reload\r", 5, b"reshed"))
                else:
                    steps.append((item.encode() + b"\r", 0.12, None))
            steps += [(b"h", 0.1, None), (b":cq! 19\r", 5, None)]
            for exe in (rust, EXE):
                code = terminal_exit(exe, start, env, steps, arguments=argv)
                assert code == expected, (exe, argv, command, code)

    for argv, keys, file in (
        (["-c", "cfg", "-w", "child"], ":config-open\r", child / "cfg"),
        (["-c", "cfg"], ":cd child\r:config-open\r", child / "cfg"),
        (["-c", "link/../cfg"], ":config-open\r", root / "cfg"),
        (["--log", "editor.log", "-w", "child"], ":log-open\r", child / "editor.log"),
        (["--log", "editor.log"], ":cd child\r:log-open\r", child / "editor.log"),
    ):
        count += 1
        argv = [*argv, start.name]
        wanted = b"X" + file.read_bytes()[1:]
        actual = subprocess.check_output([EXE, "--keys", keys.replace("\r", "<ret>") + "rX", *argv],
                                         env=env, cwd=root, input=b"", timeout=10)
        assert actual == wanted, (argv, keys, wanted, actual)
        if rust:
            assert reference(rust, argv, root, env, keys) == wanted, (argv, keys)
    assert (root / "editor.log").exists()
    assert (child / "editor.log").read_bytes() == b"child log\n"
    print(f"{count} relative configuration and log path sessions passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="ordinary interactive Rust hx executable")
    args = parser.parse_args()
    rust = args.reference.absolute() if args.reference else None
    digest = hashlib.sha256()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        env = dict(PATH=os.environ["PATH"], HOME=tmp, TERM="xterm-256color", LANG="C.UTF-8",
                   XDG_CONFIG_HOME=f"{tmp}/config", XDG_CACHE_HOME=f"{tmp}/cache", XDG_DATA_HOME=f"{tmp}/data")
        if "HELIX_RUNTIME" in os.environ:
            env["HELIX_RUNTIME"] = os.environ["HELIX_RUNTIME"]
        (root / "dir").mkdir()
        for name, text in FILES.items():
            (root / name).write_text(text)
        for count, (argv, keys) in enumerate(cases(), 1):
            macro = keys.replace("\x17", "<C-w>").replace("\r", "<ret>") + "rX:w! goose.txt<ret>"
            actual = subprocess.check_output([EXE, "--keys", macro, *argv], cwd=root, env=env,
                                             stdin=subprocess.DEVNULL, timeout=10)
            assert actual == (root / "goose.txt").read_bytes()
            if rust:
                expected = reference(rust, argv, root, env, keys)
                assert actual == expected, (argv, keys, expected, actual)
            digest.update(actual + b"\0")
        for failures, argv in enumerate(errors(), 1):
            actual = error(EXE, argv, root, env)
            if rust:
                expected = error(rust, argv, root, env)
                assert actual == expected, (argv, expected, actual)
            digest.update(actual + b"\0")
        unusual_starts(root, env, rust)
        tutor_paths(root, env, rust)
        configuration_paths(root, env, rust)
    if EXPECTED != digest.hexdigest():
        raise AssertionError(f"Unexpected startup results {digest.hexdigest()}")
    print(f"{count} file placement and {failures} argument error cases passed")


if __name__ == "__main__":
    main()
