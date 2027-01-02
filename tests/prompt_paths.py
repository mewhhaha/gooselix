"""Complete quoted, escaped and nested paths in the command prompt.

Helix measures the replaced part of an argument in its unquoted form, so a
backslash or a doubled quote before it eats the end of the directory. The
expected prompts here are the ones that name an existing file.
"""

import os
import tempfile
from pathlib import Path

from screen import Session, width

ROOT = Path(__file__).resolve().parent.parent
TAB, BACKTAB, ENTER, CANCEL = b"\t", b"\x1b[Z", b"\r", b"\x03"
FILES = ("my dir/deep er/x y.txt", "my dir/deep er/z.txt", "my dir/one file.txt", "my dir/two.txt",
         "it's/b.txt", "it's/don't.txt", 'q"d/x.txt', "漢 字/é ü.txt", "漢 字/plain.txt")

# The typed argument, then each key with the argument that it leaves.
CYCLES = {
    "escaped space": (r"my\ dir/", [
        (TAB, "'my dir/deep er/'"), (TAB, "'my dir/one file.txt'"), (BACKTAB, "'my dir/deep er/'"),
        (BACKTAB, r"my\ dir/two.txt"), (BACKTAB, "'my dir/one file.txt'"), (TAB, r"my\ dir/two.txt")]),
    "backwards first": (r"my\ dir/", [(BACKTAB, r"my\ dir/two.txt"), (BACKTAB, "'my dir/one file.txt'")]),
    "double quotes": ('"my dir/', [
        (TAB, '"my dir/deep er/'), (BACKTAB, '"my dir/two.txt'), (BACKTAB, '"my dir/one file.txt')]),
    "nested": ("'my dir/deep er/", [
        (TAB, "'my dir/deep er/x y.txt"), (BACKTAB, "'my dir/deep er/z.txt"), (TAB, "'my dir/deep er/x y.txt")]),
    "doubled single quote": ("'it''s/", [
        (TAB, "'it''s/b.txt"), (TAB, "'it''s/don''t.txt"), (BACKTAB, "'it''s/b.txt")]),
    "doubled double quote": ('"q""d/', [(TAB, '"q""d/x.txt'), (BACKTAB, '"q""d/x.txt')]),
    "unicode": (r"漢\ 字/", [
        (TAB, r"漢\ 字/plain.txt"), (TAB, "'漢 字/é ü.txt'"), (BACKTAB, r"漢\ 字/plain.txt"),
        (BACKTAB, "'漢 字/é ü.txt'")]),
}
# The quote that is still missing before Enter, and the file that opens.
ACCEPTED = {
    "escaped space": ("", "my dir/two.txt"), "backwards first": ("", "my dir/one file.txt"),
    "double quotes": ('"', "my dir/one file.txt"), "nested": ("'", "my dir/deep er/x y.txt"),
    "doubled single quote": ("'", "it's/b.txt"), "doubled double quote": ('"', 'q"d/x.txt'),
    "unicode": ("", "漢 字/é ü.txt"),
}


def columns(text):
    return sum(map(width, text))


def start(root):
    work = root / "work"
    for name in FILES:
        file = work / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(f"text of {name}\n")
    (work / "a.txt").write_text("start\n")
    config = root / "home/.config/helix"
    config.mkdir(parents=True)
    (config / "config.toml").write_text('[editor]\nlsp.enable = false\nclipboard-provider = "none"\n')
    env = {"PATH": os.environ["PATH"], "HOME": str(root / "home"), "LANG": "C.UTF-8",
           "TERM": "xterm-256color", "GOOSE_HELIX_RUNTIME": str(ROOT / "runtime")}
    return Session([str(ROOT / "build/gx"), "a.txt"], work, env)


def expect(session, prompt, step):
    screen = session.screen
    assert session.wait(lambda: screen.text(23) == prompt and
                        (screen.cursor() or [])[:2] == [23, columns(prompt)]), (step, prompt, screen.text(23), screen.cursor())


def complete(name, last):
    typed, steps = CYCLES[name]
    with tempfile.TemporaryDirectory() as temporary:
        session = start(Path(temporary))
        screen = session.screen
        try:
            assert session.wait(lambda: "start" in screen.text(0)), screen.text(0)
            session.send(f":open {typed}".encode())
            expect(session, f":open {typed}", name)
            for key, argument in steps:
                session.send(key)
                expect(session, f":open {argument}", (name, key))
            file, text = "a.txt", "start"
            if last == ENTER:
                closing, file = ACCEPTED[name]
                text = f"text of {file}"
                session.send(closing.encode())
            session.send(last)
            assert session.wait(lambda: screen.text(0).endswith(text) and screen.text(23) == "" and
                                f" {file} " in screen.text(22)), (name, last, screen.text(0), screen.text(22))
        finally:
            session.close()


def main():
    for name in CYCLES:
        complete(name, ENTER)
        complete(name, CANCEL)
    print(f"{2 * len(CYCLES)} prompt path sessions passed")


if __name__ == "__main__":
    main()
