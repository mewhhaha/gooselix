"""Compare resolved .editorconfig values with the pinned Helix core."""

import argparse
import hashlib
import itertools
import random
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = "68c6a8398e149cf135a9271b76a13087c25814661bafd10d59534efc7b996579"
REFERENCE = r"""
use helix_core::{editor_config::EditorConfig, indent::IndentStyle, LineEnding};
use std::io::{self, Read, Write};

fn main() -> io::Result<()> {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let mut out = io::BufWriter::new(io::stdout());
    for name in input.split_terminator('\0') {
        let c = EditorConfig::find(std::path::Path::new(name));
        let indent = match c.indent_style {
            Some(IndentStyle::Tabs) => 0,
            Some(IndentStyle::Spaces(n)) => n as i32,
            None => -1,
        };
        let ending = match c.line_ending {
            Some(LineEnding::LF) => 0,
            Some(LineEnding::Crlf) => 1,
            None => -1,
        };
        writeln!(out,"{} {} {} {} {} {} {}",
            indent, c.tab_width.map_or(-1, |n| n.get() as i32), ending,
            c.encoding.map_or("-", |e| e.name()).to_ascii_lowercase(),
            c.trim_trailing_whitespace.map_or(-1, i32::from),
            c.insert_final_newline.map_or(-1, i32::from),
            c.max_line_length.map_or(-1, |n| n.get() as i32))?;
    }
    out.flush()
}
"""

OUTER = """root = true
[*]
indent_style = space
indent_size = 3
tab_width = 5
charset = utf-16le
end_of_line = crlf
insert_final_newline = true
trim_trailing_whitespace = false
max_line_length = 97
[inner/docs/**.txt]
indent_size = 4
[inner/Makefile]
indent_style = tab
"""
FILES = [
    "main.rs", "Makefile", "build/Makefile", "docs/α.txt", "docs/readme.md",
    "docs/sub/notes.txt", "dir/flake.nix.foo", "x.h", "hello world", ".env",
]
NUMBERS = [
    "0", "1", "2", "16", "17", "32", "255", "256", "65535", "65536", "tab",
    "unset", "off", "+3", "-4", "001", "0x10", "0b100", "3 4", "1_2", "４",
    "00000000000000000000000009", "18446744073709551618", "2 ;comment", "",
]
OPTIONS = {
    "indent_style": ["space", "tab", "spaces", "TAB", "unset", ""],
    "indent_size": NUMBERS,
    "tab_width": NUMBERS,
    "charset": ["LATIN1", "utf-8", "utf-16le", "UTF-16BE", "utf-8-bom", "utf8", "unset"],
    "end_of_line": ["cr", "lf", "crlf", "LF", "cr-lf", "auto", "unset"],
    "trim_trailing_whitespace": ["true", "FALSE", "1", "yes", "unset"],
    "insert_final_newline": ["true", "FALSE", "1", "yes", "unset"],
    "max_line_length": NUMBERS,
}


def profiles():
    yield ""
    yield b"root=true\n[*]\ncharset=latin1\n#\xff\n"
    yield "root=true\n[*]\nindent_size=8\n[[a]\n"
    yield "root=true\n[not-matching]\nindent_size=8\n"
    yield "[*]\nindent_size=4\n[*.{nix,yml}{,.foo}]\nindent_size=2\n"
    yield "[[/]ain.r[s]]\nindent_size=6\n[[m/]ain.rs]\nindent_size=7\n[[r/]eadme.m[d]]\nindent_size=2\n"
    yield "root=TRUE\nroot=False\n[*]\nroot=true\nindent_size=8\n"
    for (key, values), root in itertools.product(OPTIONS.items(), ("", "ROOT = TRUE\r\n")):
        for value in values:
            yield f"{root}  [*] \r\n\t{key.upper()}　=\u00a0{value}\u2000\r\n"
    for style, size, tabs in itertools.product(("space", "tab", "unset"), NUMBERS, ("2", "unset", "7")):
        yield f"[*]\nindent_style={style}\nindent_size={size}\ntab_width={tabs}\n"
    rng = random.Random(118592)
    sections = ["*", "[r/]eadme.m[d]", "[/M]akefile", "**.txt", "docs/**.txt", "*.rs", "*.md", "*file", "*.{txt,h}",
                "{Makefile,*.rs}", "docs/*", "dir/*", ".*", "*.nix{,.foo}"]
    for _ in range(512):
        lines = [rng.choice(["root = true", ";comment", "Root=FaLse", " # root=true", ""])]
        for _ in range(rng.randrange(1, 6)):
            lines.append("[" + rng.choice(sections) + "]")
            for _ in range(rng.randrange(1, 10)):
                key = rng.choice(list(OPTIONS))
                lines.append(key + " = " + rng.choice(OPTIONS[key]))
        yield "\n".join(lines)


def verify(binary, deps):
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        fixtures = list(profiles())
        paths = []
        for i, contents in enumerate(fixtures):
            parent = root / str(i)
            inner = parent / "inner"
            inner.mkdir(parents=True)
            (parent / ".editorconfig").write_text(OUTER)
            data = contents if isinstance(contents, bytes) else contents.encode()
            (inner / ".editorconfig").write_bytes(data)
            paths.extend(inner / file for file in FILES)
        source = b"".join(str(path).encode() + b"\0" for path in paths)
        actual = subprocess.check_output(
            [binary, "--allow-files", str(root), "--", root, "settings"], input=source, cwd=root
        )
        assert len(actual.splitlines()) == len(paths)
        if deps:
            from core_reference import compile_adapter

            rust = compile_adapter(deps.resolve(), root, "editorconfig", REFERENCE, ["helix_core"])
            expected = subprocess.check_output([rust], input=source, cwd=root)
            for i, (a, b) in enumerate(zip(expected.splitlines(), actual.splitlines(), strict=True)):
                if a != b:
                    raise AssertionError((i, paths[i], fixtures[i // len(FILES)], a, b))
        digest = hashlib.sha256(actual).hexdigest()
        assert digest == EXPECTED, digest
        print(f"{len(paths)} layered EditorConfig settings passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_core_walk")
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps from a Helix checkout")
    args = parser.parse_args()
    verify(args.binary.resolve(), args.reference_dir)
