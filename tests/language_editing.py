#!/usr/bin/env python3
"""Replay language-dependent edits with and without installed grammars."""

import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from cli import EXE
from interactive_reference import saved_text

ROOT = Path(__file__).resolve().parents[1]
CONFIG = """[editor]
insert-final-newline=false
auto-format=false
auto-completion=false
end-of-line-diagnostics="disable"
lsp.enable=false
"""
DIGESTS = {
    False: "ba793758ae5437d46f52fa39683b3dbf8402e2fb08803bf9c427330b9cd81108",
    True: "9e16f543ef2ff210858e26686a353a33da953a8de60b77166c22061e2393314e",
}


def profile(name):
    fields = "[[language]]\nname=" + json.dumps(name) + "\n"
    if name == "example":
        fields += "scope='source.demo'\nfile-types=['dummy']\n"
    return fields


def pairs():
    for path, lang in (("code.rs", "rust"), ("code.go", "go"), ("code.dummy", "example")):
        fields = profile(lang)
        # When the syntax layer is absent, only the global map is used.
        for value, action, editor in itertools.product(
            ("false", "true", "{}", "{'?'='!'}", ""),
            ("i(<esc>", "i?<esc>"),
            ("", "auto-pairs={'?'='!'}\n"),
        ):
            yield path, "\n", action, editor, fields + ("auto-pairs=" + value if value else "")
        # This custom language uses the Rust parser, but retains its own
        # options. Also test a global ban on all pair processing.
        if lang == "example":
            fields += "grammar='rust'\n"
        for value, (action, text), editor in itertools.product(
            ("false", "true", "{}", "{'?'='!'}", "{'«'='»'}"),
            (
                ("i?<esc>", "\n"),
                ("i«<esc>", "\n"),
                ("li<backspace><esc>", "?!\n"),
                ("li<space><esc>", "?!\n"),
                ("li!<esc>", "?!\n"),
                ("li<backspace><esc>", "()\n"),
            ),
            ("", "auto-pairs=false\n"),
        ):
            yield path, text, action, editor, fields + "auto-pairs=" + value


def cases():
    yield from dict.fromkeys(pairs())


def key_bytes(keys):
    for name, value in (
        ("ret", "\r"),
        ("tab", "\t"),
        ("esc", "\x1b[27u"),
        ("C-c", "\x03"),
        ("backspace", "\x7f"),
        ("space", " "),
    ):
        keys = keys.replace(f"<{name}>", value)
    return keys.encode()


def update(digest, case, result):
    digest.update(json.dumps(case, ensure_ascii=False, separators=(",", ":")).encode() + b"\n")
    digest.update(result + b"\0")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="regular interactive Helix executable")
    parser.add_argument(
        "--runtime", type=Path, help="runtime with Rust and Go grammars and the Goose helper"
    )
    args = parser.parse_args()
    digest = hashlib.sha256()
    with TemporaryDirectory() as work:
        root = Path(work)
        config = root / "config" / "helix"
        config.mkdir(parents=True)
        runtime = root / "runtime"
        runtime.mkdir()
        (runtime / "queries").symlink_to(ROOT / "runtime/queries", target_is_directory=True)
        if args.runtime:
            grammars = args.runtime.resolve() / "grammars"
            for name in ("rust", "go"):
                if not (grammars / f"{name}.so").is_file():
                    parser.error(f"missing grammar for {name}")
            (runtime / "grammars").symlink_to(grammars, target_is_directory=True)
        env = dict(
            PATH=os.environ["PATH"],
            LANG="C.UTF-8",
            TERM="xterm-256color",
            HOME=work,
            XDG_CONFIG_HOME=str(root / "config"),
            XDG_CACHE_HOME=str(root / "cache"),
            XDG_DATA_HOME=str(root / "data"),
            HELIX_RUNTIME=str(runtime),
            GOOSELIX_RUNTIME=str(runtime),
            GOOSELIX_LSP="",
        )
        for i, case in enumerate(cases(), 1):
            filename, text, keys, user, languages = case
            (config / "config.toml").write_text(CONFIG + user)
            (config / "languages.toml").write_text(languages)
            path = root / filename
            path.write_text(text)
            actual = subprocess.check_output(
                [EXE, "--keys", keys, filename], cwd=root, env=env, stdin=subprocess.DEVNULL, timeout=10
            )
            if args.reference:
                steps = [(key_bytes(keys) + b":wq!\r", 5, None)]
                expected = saved_text(args.reference.resolve(), path, env, steps)
                if expected != actual:
                    raise AssertionError((i, case, expected, actual))
            update(digest, case, actual)
    result = digest.hexdigest()
    if args.reference:
        print(f"Reference edits digest {result}")
    assert result == DIGESTS[bool(args.runtime)], f"Unexpected edits ({result}). Check with --reference."
    print(f"{i} language editing sessions passed")


if __name__ == "__main__":
    main()
