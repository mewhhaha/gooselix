#!/usr/bin/env python3
"""Compare Markdown popup text and emphasis with a local build of Helix."""

import argparse
import os
import re
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use arc_swap::ArcSwap;
use helix_core::syntax;
use helix_term::ui::Markdown;
use std::io::{BufRead, Write};
use std::sync::Arc;

fn main() {
    let loader = Arc::new(ArcSwap::from_pointee(syntax::Loader::new(
        syntax::config::Configuration {
            language: Vec::new(), language_server: Default::default(),
        }
    ).unwrap()));
    let mut out = std::io::stdout().lock();
    for input in std::io::stdin().lock().split(0) {
        let source = String::from_utf8(input.unwrap()).unwrap();
        let parsed = Markdown::new(source, loader.clone()).parse(None);
        let mut text = Vec::new();
        let mut styles = Vec::new();
        for (i, line) in parsed.lines.iter().enumerate() {
            if i > 0 {
                text.push(b'\n');
                styles.push(b'0');
            }
            for span in &line.0 {
                let bits = span.style.add_modifier.bits();
                let mask = (bits & 5) | ((bits & 256) >> 7);
                // Only line boundaries introduce screen rows. These three
                // control characters consume no cells within a TUI span.
                for byte in span.content.bytes().filter(|b| !matches!(b, b'\n' | b'\r' | b'\t')) {
                    text.push(byte);
                    styles.push(b'0' + mask as u8);
                }
            }
        }
        out.write_all(&text).unwrap();
        out.write_all(&[0]).unwrap();
        out.write_all(&styles).unwrap();
        out.write_all(&[0]).unwrap();
    }
}
"""


def spec_path():
    home = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo"))
    matches = list((home / "registry/src").glob("*/pulldown-cmark-0.13.4/tests/suite/spec.rs"))
    return matches[0] if matches else None


def examples(spec):
    corpus = re.findall(
        r'fn spec_test_(\d+)\(\) \{\n\s*let original = r##"(.*?)"##;',
        spec.read_text(),
        re.S,
    )
    if [int(n) for n, _ in corpus] != list(range(1, 653)):
        raise ValueError(f"{spec} must contain the 652 CommonMark examples")
    corpus.extend([
        ("nested", "***bold*** ~once~ ~~twice~~ ~~and *both*~~"),
        ("multiline", "A *soft\nbreak* and `a\n   b`.\n\n[split\nlabel](source)"),
        ("quoted list", "> - one\n> - **two**\n>   - `arg`\n>\n> End."),
        ("fence", "~~~rust,no_run\nfn f() {\n\treturn;\n}\n~~~\n\nSee [`f`](path::f)."),
        ("html", "<b>hello</b>\n\n<!-- comment -->\n\nNext paragraph."),
        ("loose list", "1. A\n   - B\n2. C\n\n   More info\n\n3. D"),
        ("crossing", "~~old ~~second~~ name~~\n\n**one ~~two *three*~~**"),
    ])
    return corpus


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, required=True,
                        help="Cargo deps containing the fork's built helix_term library")
    parser.add_argument("--spec", type=Path, default=spec_path(),
                        help="pulldown-cmark tests/suite/spec.rs from the local Cargo cache")
    args = parser.parse_args()
    if args.spec is None:
        parser.error("Pass --spec or set CARGO_HOME to the fork's local Cargo cache")
    corpus = examples(args.spec)
    data = b"\0".join(source.encode() for _, source in corpus)
    subprocess.run(["make", "build/test_tui_markdown"], cwd=ROOT, check=True)
    actual = subprocess.check_output(
        [ROOT / "build/test_tui_markdown", "--allow-files", "/", "--allow-env", "*", "--"],
        input=data,
    )
    with TemporaryDirectory() as work:
        ref = compile_adapter(args.reference_dir.resolve(), Path(work), "reference",
                              REFERENCE, ["helix_term", "helix_core", "arc_swap"])
        expected = subprocess.check_output([ref], input=data)
    assert actual.count(b"\0") == len(corpus) * 2
    for i, (got, want) in enumerate(zip(actual.split(b"\0"), expected.split(b"\0"), strict=True)):
        if got == want:
            continue
        name, source = corpus[i // 2]
        field = "modifiers" if i % 2 else "text"
        raise AssertionError(f"{name} {source!r} {field} Helix {want!r}, Goose {got!r}")
    print(f"{len(corpus)} Markdown popup text and emphasis comparisons passed")


if __name__ == "__main__":
    main()
