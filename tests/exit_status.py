"""Compare shell-visible :cquit results across headless and interactive runs."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from cli import EXE
from interactive_reference import terminal_exit


def cases():
    # cquit uses i32::from_str with a fallback of one. Linux waitpid
    # exposes only the low eight bits of a normal exit status.
    for cmd in ("cq", "cquit!"):
        for arg, status in [
            ("", 1), ("0", 0), ("17", 17), ("255", 255), ("256", 0), ("00311", 55),
            ("+257", 1), ("+12", 12), ("2147483647", 255), ("2147483648", 1),
            ("-- -1", 255), ("-- '-25'", 231), ("-- -2147483648", 0), ("-- -2147483649", 1),
            ("999999999999999999999999", 1), ("' 42'", 1), ("''", 1), ("%reg{x}", 1),
            ("bad", 1), ("1_3", 1), ("0x2a", 1), ("1.5", 1), ("٠", 1),
        ]:
            yield "", f":{cmd} {arg}<ret>", status
        # A leading dash is parsed as a flag until --, even in quotes.
        for value in ("-7", "'-25'"):
            yield f":{cmd} {value}<ret>", ":qa!<ret>", 0
    # A refused close leaves the exit code set for a later quit. A second
    # :cquit replaces it. No scenario should change the file on disk.
    for tail, status in [(":qa!", 37), (":cq! 22", 22), (":cq!", 1)]:
        yield "ix<esc>:cq 37<ret>", tail + "<ret>", status
    yield "ix<esc>", ":cq! 86<ret>", 86


def interactive(exe, path, env, prefix, command):
    def send(keys):
        return keys.replace("<esc>", "\x1b[27u").replace("<ret>", "\r").encode()
    return terminal_exit(exe, path, env, [(send(prefix + command), 5, None)])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="ordinary interactive Rust hx executable")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        path = root / "example.txt"
        path.write_bytes(b"untouched\n")
        env = dict(PATH=os.environ["PATH"], HOME=tmp, TERM="xterm-256color", LANG="C.UTF-8",
                   XDG_CONFIG_HOME=f"{tmp}/config", XDG_CACHE_HOME=f"{tmp}/cache", XDG_DATA_HOME=f"{tmp}/data")
        if "HELIX_RUNTIME" in os.environ:
            env["HELIX_RUNTIME"] = os.environ["HELIX_RUNTIME"]
        for count, (prefix, command, status) in enumerate(cases(), 1):
            if args.reference:
                reference = interactive(args.reference.absolute(), path, env, prefix, command)
                assert reference == status, (prefix, command, reference, status)
            tty = interactive(EXE, path, env, prefix, command)
            assert tty == status, (prefix, command, tty, status)
            run = subprocess.run([EXE, "--keys", prefix + command, path.name], cwd=tmp, env=env,
                                 capture_output=True, timeout=5)
            assert run.returncode == status, (prefix, command, run.returncode, status, run.stderr)
            assert path.read_bytes() == b"untouched\n"
    print(f"{count} exit statuses matched in headless and interactive sessions")


if __name__ == "__main__":
    main()
