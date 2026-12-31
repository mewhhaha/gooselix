#!/usr/bin/env python3
"""Check Markdown popup text and emphasis, optionally against a local build of Helix."""

import argparse
import hashlib
import itertools
import os
import re
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
NESTED = "b6d7bef7a046cf49b90bc3c1cbd60785358aed478da6821f7e867344e55815aa"
CODE_BLOCKS = "9e1be9cb48a810742e05c44fce81c6d2ac9e8b931ec064575da4e566e6944f70"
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


def nested():
    """Generate list and quote combinations, preserving continuation indentation."""
    paragraphs = (
        "a\nb", "one **two**\nthree *four*.\nfive", "\nsecond", "a\n\nb", "a\n\nb\nc",
        "a\n---", "a\n\n# b\n\nc", "a\n**x\ny**\n", "x\n---\ntext", "x\ny\n\n---\nz",
        "a\nb\n```\ncode\n```", "a\n```\nhello\n```\nc", "```\n  x\n  y\n```",
        "a\n\n    example\n\nb", "> a\n> b\n> c",
    )
    for depth in (1, 2, 3):
        for prefixes in itertools.product(("- ", "> ", "1. "), repeat=depth):
            for source in paragraphs:
                lines = source.splitlines()
                for prefix in reversed(prefixes):
                    after = prefix if prefix == "> " else " " * len(prefix)
                    lines = [prefix + lines[0], *(after + line for line in lines[1:])]
                for tail in ("", "\n- last", "\n\nnext"):
                    yield "\n".join(lines) + tail

    for marker in ("- ", "1. ", "   - ", "+ "):
        for quote in ("", "> ", "> > "):
            for n in range(5):
                pad = " " * (len(marker) + n)
                for text in ("a\nb", "a\n\nb", "*a\nb*", "a\nb\nc", "a\n___\nfoo",
                             "```\nx\n```", "- a\n- b", "a\nb\n```\nfoo\n```"):
                    body = "\n".join(pad + quote + line for line in text.split("\n"))
                    for tail in ("", "\n" + marker + "second", "\n\nlast"):
                        yield marker + "test\n" + body + tail
    for marker in ("", "\t", " ", "  ", "   ", "- ", "> ", "   - "):
        prefix = marker if "-" not in marker else " " * len(marker)
        for end in ("", "\n", "  ", "\t", "   \n", "    ", "   "):
            yield marker + "```\n" + prefix + "code\n" + prefix + end


def html_code():
    """Helix turns Text events after a block-level <code> opener into inline code."""
    blocks = (
        "<code>", "<code title='test'>", "<code>\ntext\n</code>", "  <code>",
        "<code>sample</code>", "<Code>", "<code\tlang='goose'>", "    <code>",
        "<div>\n<code>example</code>\n</div>", "<div>\n  <code>\n</div>",
        "<section>\n<code class='name'>f</code>.\n</section>", "<div>\n</code>",
        "<pre><code>\n**literal**\n</code></pre>", "<pre>\n<code>\n</code>\n</pre>",
    )
    following = (
        "a *b* c", "***a*** **b** ~c~ ~~d~~", "[**link**](uri)", "# *Foo*",
        "~~~rust\na\nb\n~~~", "~~~css\nred\n\nblue\n~~~\n\n> *abc*", "    a\n    b",
        "1. foo\n2. *bar*\n\n> b **c**", "**a &amp; b** and *\\!*\n\n`code`",
        "~~long\nname~~ and *<https://example.test/>*", "</code>", "</code>\n",
    )
    for block, tail in itertools.product(blocks, following):
        for marker in ("", "> ", "- ", "3. ", "> - ", "- > "):
            prefix = marker.replace("- ", "  ").replace("3. ", "   ")
            yield marker + block.replace("\n", "\n" + prefix) + "\n\n" + tail


def indented_lists():
    for marker in ("- ", "1. ", "* ", "+ "):
        prefix = " " * len(marker)
        for continuation in ("item", "**more**", "    two", "~~~\na\n~~~", "> nested"):
            for start in (prefix, marker):
                for blank in ("", "\n", " \n\n", prefix + "\n"):
                    after = continuation.replace("\n", "\n" + prefix)
                    yield marker + "    code\n" + blank + start + after + "\n"


def documents(helix):
    paths = subprocess.check_output(["git", "-C", helix, "ls-files", "-z", "*.rs", "*.md"])
    seen = set()
    for name in paths.decode().split("\0"):
        if not name or (helix / name).is_symlink():
            continue
        text = (helix / name).read_text()
        if name.endswith(".md"):
            parts = [text] if len(text) < 100000 else []
            parts.extend(chunk for chunk in re.split(r"\n\n+", text) if 15 < len(chunk) < 8000)
        else:
            comments = re.findall(r"(?m)(?:^[ \t]*//[/!](?!/).*\n)+", text)
            parts = [re.sub(r"(?m)^[ \t]*//[/!] ?", "", comment) for comment in comments]
            parts = [part for part in parts if len(part) > 10]
        for index, chunk in enumerate(parts):
            if chunk and "\0" not in chunk and chunk not in seen:
                yield f"{name} part {index}", chunk
                seen.add(chunk)


def compare(corpus, ref=None):
    data = b"\0".join(source.encode() for _, source in corpus)
    actual = subprocess.check_output(
        [ROOT / "build/test_tui_markdown", "--allow-files", "/", "--allow-env", "*", "--"],
        input=data, timeout=60,
    )
    assert actual.count(b"\0") == len(corpus) * 2
    if ref:
        expected = subprocess.check_output([ref], input=data, timeout=60)
        for i, (got, want) in enumerate(zip(actual.split(b"\0"), expected.split(b"\0"), strict=True)):
            if got == want:
                continue
            name, source = corpus[i // 2]
            field = "modifiers" if i % 2 else "text"
            raise AssertionError(f"{name} {source!r} {field} Helix {want!r}, Goose {got!r}")
    return hashlib.sha256(actual).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path,
                        help="Cargo deps containing the fork's built helix_term library")
    parser.add_argument("--spec", type=Path, default=spec_path(),
                        help="pulldown-cmark tests/suite/spec.rs from the local Cargo cache")
    parser.add_argument("--helix", type=Path,
                        help="also compare Markdown files and Rust doc comments in this checkout")
    args = parser.parse_args()
    if args.helix and not args.reference_dir:
        parser.error("--helix needs --reference-dir")
    if args.reference_dir and args.spec is None:
        parser.error("Pass --spec or set CARGO_HOME to the fork's local Cargo cache")
    subprocess.run(["make", "build/test_tui_markdown"], cwd=ROOT, check=True)
    with TemporaryDirectory() as work:
        ref = None
        if args.reference_dir:
            ref = compile_adapter(args.reference_dir.resolve(), Path(work), "reference",
                                  REFERENCE, ["helix_term", "helix_core", "arc_swap"])
        corpus = list(enumerate(dict.fromkeys(nested())))
        digest = compare(corpus, ref)
        assert digest == NESTED, f"Unexpected nested Markdown output {digest}. Compare with --reference-dir."
        print(f"{len(corpus)} nested Markdown popup comparisons passed")
        code = itertools.chain(html_code(), indented_lists())
        corpus = list(enumerate(dict.fromkeys(code)))
        digest = compare(corpus, ref)
        assert digest == CODE_BLOCKS, f"Unexpected code block output {digest}. Compare with --reference-dir."
        print(f"{len(corpus)} HTML and indented code popup comparisons passed")
        if ref:
            extra = examples(args.spec)
            if args.helix:
                extra.extend(documents(args.helix))
            compare(extra, ref)
            print(f"{len(extra)} additional Markdown text and emphasis comparisons passed")


if __name__ == "__main__":
    main()
