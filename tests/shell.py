"""Compare shell commands in a terminal and through --keys."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from cli import EXE
from interactive_reference import terminal_exit


def fixture(root):
    for subdir in ["first", "last", "first/folder"]:
        (root / subdir).mkdir()
    for name, body, mode in [
            ("first/unrunnable", "#!/bin/sh\nexit 42\n", 0o600),
            ("first/no-header", "printf should-not-run\n", 0o755),
            ("first/no-interpreter", "#!/no/such/interpreter\n", 0o755),
            ("first/retry-shell", "#!/no/such/interpreter\n", 0o755),
            ("first/retry-denied", "#!/bin/sh\nexit 12\n", 0o600),
            ("last/retry-shell", "#!/bin/sh\nprintf later\n", 0o755),
            ("last/retry-denied", "#!/bin/sh\nprintf later\n", 0o755)]:
        path = root / name
        path.write_text(body)
        path.chmod(mode)
    (root / "first/loop").symlink_to("loop")


def launches():
    for program, reason in [
            ("./first/unrunnable", "Permission denied (os error 13)"),
            ("unrunnable", "Permission denied (os error 13)"),
            ("./first/folder", "Permission denied (os error 13)"),
            ("first/no-interpreter", "No such file or directory (os error 2)"),
            ("first/no-header", "Exec format error (os error 8)"),
            ("no-header", "Exec format error (os error 8)"),
            ("./first/loop", "Too many levels of symbolic links (os error 40)"),
            ("first/unrunnable/sub", "Not a directory (os error 20)"),
            ("gooselix-nonexistent-program", "No such file or directory (os error 2)")]:
        for command in [":sh ignored", "|ignored"]:
            yield [program], command, reason
        yield [program], ":echo %sh{ignored}", f"'echo': Failed to start shell: {reason}"
    for program in ["retry-shell", "retry-denied"]:
        yield [program], ":echo %sh{ignored}", "later"
    for status in (126, 127):
        yield None, f":sh exit {status}", f"Shell command failed: status {status}"


def cases():
    yield from launches()
    for leader in (":sh ", "|", ":insert-output "):
        for signal, code in (("TERM", 143), ("KILL", 137)):
            yield None, f"{leader}kill -{signal} $$", "Shell command failed"
            yield None, f"{leader}exit {code}", f"Shell command failed: status {code}"
        yield [], leader + "true", "No shell set"
        yield [""], leader + "true", "No such file or directory (os error 2)"
    yield None, ":echo %sh{printf kept; kill -TERM $$}", "kept"


def check(path, env, command, status, reference):
    keys = command.replace(">", "<gt>").replace("\r", "<ret>") + "<ret>"
    result = subprocess.run([EXE, "--json", "--keys", keys, path.name], cwd=path.parent, env=env,
                            stdin=subprocess.DEVNULL, capture_output=True, check=True, timeout=8)
    state = json.loads(result.stdout)
    assert state["status"] == status and state["text"] == "sample\n", (command, status, state)
    steps = [(command.encode() + b"\r", 5, status.encode()), (b":qa!\r", 5, None)]
    for exe in (EXE, reference):
        if exe:
            assert terminal_exit(exe, path, env, steps, status_row=True) == 0, (exe, command)
            assert path.read_text() == "sample\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="ordinary interactive Rust hx executable")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        path = root / "example.txt"
        path.write_text("sample\n")
        config = root / "config/helix/config.toml"
        config.parent.mkdir(parents=True)
        fixture(root)
        env = dict(PATH=f"{root}/first:{root}/last:/bin:/usr/bin", HOME=tmp, TERM="xterm-256color", LANG="C.UTF-8",
                   XDG_CONFIG_HOME=f"{root}/config", XDG_CACHE_HOME=f"{root}/cache", XDG_DATA_HOME=f"{root}/data")
        if "HELIX_RUNTIME" in os.environ:
            env["HELIX_RUNTIME"] = os.environ["HELIX_RUNTIME"]
        for count, (shell, command, status) in enumerate(cases(), 1):
            config.write_text("" if shell is None else f"editor.shell = {json.dumps(shell)}\n")
            check(path, env, command, status, args.reference and args.reference.resolve())
    print(f"{count} shell command results matched in headless and interactive sessions")


if __name__ == "__main__":
    main()
