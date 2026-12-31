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
BLOCK_SPACES = "39aa733e6b43778be00efe2dac051a901867ef98b18096d8f486eed5d3886fe9"
REFERENCE_BLOCKS = "ae2b7a55ce2759e0c1dd9ffddb709f6d789f069b0d4f0112d3eb2236b5f04e6e"
LABELS = "516f6a32e8d422ba31ee1210af156335888425954749653540a34601a53d0200"
FOLDS = "3419fd220bb21a0b1099a43d2a914e230a2dba1cf61186e0a8039ea9af718985"
CARRIAGE_RETURNS = "7b5488e0cf35059e3285f93a79dcb2246d63bc92a9b1b0184ebd9d5c0367f083"
INLINE_LINKS = "6d5fa3e93c110805758e9e89991cf1e1e2827d9834018be30afcf835b55078b4"
REFERENCE = r"""
use arc_swap::ArcSwap;
use helix_core::syntax;
use helix_term::ui::Markdown;
use std::io::{BufRead, Write};
use std::sync::Arc;

// unicase 2.7.0 writes the UTF-8 bytes it compares into the caller's
// Hasher. Collect these to check every scalar, including expansions.
use std::hash::{Hash, Hasher};
struct Fold(Vec<u8>);
impl Hasher for Fold {
    fn finish(&self) -> u64 { 0 }
    fn write(&mut self, data: &[u8]) { self.0.extend_from_slice(data); }
}

fn folds() {
    let mut output = Vec::new();
    let mut fold = Fold(Vec::new());
    for c in (0..=0x10ffff).filter_map(char::from_u32) {
        let mut buf = [0; 4];
        let s: &str = c.encode_utf8(&mut buf);
        fold.0.clear();
        unicase::UniCase::unicode(s).hash(&mut fold);
        assert!(unicase::eq(s, std::str::from_utf8(&fold.0).unwrap()));
        output.push(fold.0.len() as u8);
        output.extend_from_slice(&fold.0);
    }
    std::io::stdout().write_all(&output).unwrap();
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("--fold") {
        folds();
        return;
    }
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
    # Feed the other parser fixtures through Helix's own options too.
    # A standalone --spec file still suffices for the numbered examples.
    if (spec.parent / "regression.rs").is_file():
        seen = {source for _, source in corpus}
        for path in sorted(spec.parent.glob("*.rs")):
            if path == spec:
                continue
            sources = re.findall(r'let original = r##"(.*?)"##;', path.read_text(), re.S)
            for i, source in enumerate(sources, 1):
                if source and source not in seen:
                    corpus.append((f"{path.stem} {i}", source))
                    seen.add(source)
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


def block_spaces():
    for gap in (" ", "  ", "\t", "\t ", " \t", "\f", "\v", " \f", "\f ", "\u00a0"):
        for level in ("#", "##", "######", "#######"):
            for tail in ("", "word", "##", "*x*", "##  ", "word ###", " *a* ###", "\\#", "x\t##"):
                for body in (level + gap + tail, level + " word" + gap + tail,
                             level + " " + tail + gap, level + " " + tail + "##" + gap):
                    yield body
                    yield "> " + body + "\n"
        for start in ("-", "+", "1.", "12)", "> ", "**", "_ _", "***", "~~", "p", "a\\", "a *b*"):
            for tail in ("", "*", "_", "x", "# a", "    body", "~~~"):
                yield start + gap + tail
                yield start + gap + "\n" + tail
                yield "abc\n" + start + gap + tail
        for line in ("a", "## b", "1. item", "---", "    code", "=== ", "a  ", "*word*", ""):
            yield gap + line
            yield "a\n" + gap + line + "\nb"
            yield "a" + gap + "\n" + line + "\nb"


def heading_tails():
    for text in ("word", "a*", "a_", "a~", "a**", "*a*", "**a**", "**a**x", "~~a~~",
                 "a `a`", "[a](u)", "[foo]", "a#", "#", "a.", "a\\*", "\\!", "<b>",
                 "<https://foo>", "a&", "&amp;", "&#65;", "a]", "a)", "a\\", "a😀",
                 "**x***", "***x*", "a\\#", "é", "x *y*", "東京`abc`"):
        for gap in ("\f", " \f", "\t", " \t", "\v ", "\t ", "   ", "\u00a0"):
            for tail in ("", " ##", "###", "###\n", "   \n", "more", " *x*"):
                yield "# " + text + gap + tail


def reference_blocks():
    """Interruptions of definitions and plain continuations with fewer container markers."""
    for marker, indent, lazy in (
        ("", "", ""), ("> ", "> ", ""), ("> > ", "> > ", "> "),
        ("- ", "  ", ""), ("1. ", "   ", ""), ("> - ", ">   ", "> "),
        ("- > ", "  > ", "  "), ("- - ", "    ", "  "),
    ):
        for prefix in dict.fromkeys((indent, lazy)):
            for split in ("", "b", "b *c*", "a\\", "   text", "    body", "-", "   ---", "    -",
                          "===", "   =", "    =", "* * *", "- new", "0. start", "2. start",
                          "1. start", "+", "# head", "> quote", "~~~", "<p>", "<b>", "\\"):
                for start, tail in (
                    ("[a", "z]: /u"), ("[a\\", "z]: /u"), ("[a]:", ""),
                    ("[a]: /u", "[a]"), ("[a]: /u", "[z]: /v"), ('[a]: /u "', '"'),
                    ('[a]: /u\n"', '"'), ("[a]: /u", "'title'"), ("[a]: /u (", ")"),
                ):
                    head = marker + start.replace("\n", "\n" + indent)
                    rest = "\n" + prefix + tail if tail else ""
                    yield head + "\n" + prefix + split + rest + "\n\n[a] [z] [a b z]\n"


def nested_inline():
    for marker in ("- - ", "- - - ", "1. 2. ", "> - - ", "- > - "):
        indent = marker.replace("- ", "  ").replace("1. ", "   ").replace("2. ", "   ")
        for head in ("# heading", "~~~\nexample\n~~~", "# a\n# b", "## *heading*", "> # heading"):
            for start in ("word", "[here](url)", "*here*", "`code`", "**strong**", "~strike~",
                          "<https://ex.net>", "<b>hi</b>", "![x](url)", "[here][]", "*unpaired",
                          "## here", "a *word*", "<b>*here*</b>", "[*hi*](x)", "*x*\n*y*",
                          "&amp;", "\\*a\\*", "   `Hi`", "- nested", "***a*", "***hi***"):
                content = head + "\n" + start
                yield marker + content.replace("\n", "\n" + indent) + "\n\n[here]: /u\n"


def reference_labels():
    groups = (
        ("a b", "a\tb", "a \t b", "a\fb", "a\vb", "a\nb", "a\n  B", "a\u00a0b", "a\u2002b",
         "a\u2003b", "a\u2028b", "ab", "a  b"),
        (" "," \t", " ", "\v", "\u00a0", "\u2007", "\u2028", "\ufeff", "x", " x ", "\tx\t",
         "x\u00a0", "\u2007x", "\u2028x", "\ufeffx", "\fX", "x\v"),
        ("i", "I", "ı", "İ", "i\u0307", "I\u0307", "j", "J", "IJ", "Ĳ"),
        ("ß", "ẞ", "ss", "sS", "ſs", "sſ", "SS", "ſſ", "ꞅꞅ", "ffi", "ﬃ"),
        ("Σ", "σ", "ς", "µ", "μ", "Μ", "ǅ", "ǆ", "Ǆ", "ŉ", "ʼN", "ʼn"),
        ("K", "k", "K", "ǰ", "ǰ", "J̌", "ω", "Ω", "Ω", "Ά", "ά", "Ά", "ά"),
        ("a\\*", "a*", "A*", "a\\\\*", "a\\!", "a!", "a&amp;", "a&", "a\\&",
         "x\\[y", "x[y", "x\\]y", "x]y", "x\\\ny", "x\\ y", "x\ny"),
    )
    for group in groups:
        for label, alias in itertools.product(group, repeat=2):
            for reference in ("[visible][" + alias + "]", "[" + alias + "]", "[" + alias + "][]"):
                yield reference + "\n\n[" + label + "]: /uri\n"
    for char in ("z", "\u00e9", "é ", "é\u0301", "字", "😐", "\\*", "a ", "`", " \t"):
        for n in (249, 250, 333, 334, 499, 500, 999, 1000, 1001, 1500, 2048, 3996, 3997, 4128):
            label = char * n
            yield "[show][" + label + "]\n\n[" + label + "]: /target"
            yield "[" + label + "]\n\n[" + label + "]: /target"


def inline_links():
    labels = (
        "a", "b", "c", "a[b]", "x ![b](y)", "x [b](y)", "x ![b [a](x)](y)",
        "![b ![a](x)](y)", "[[b]]", "a [b] c", "a _[b]_ c", "a [b] *c*",
        "`]`", "`[`", "[b][a]", "\\[", "\\]", "<https://ex.net>", "<b a=']'>x</b>",
        "_a_", "~b~", "a\nb", "*a\nb*", "[]", "", "[[]]", "a \\![b](x)", "a ![b]",
    )
    tails = ("", "(u)", "()", "(<u>)", '(<u>"title")', "(a b)", "[b]", "[a]", "[missing]",
             "[missing][b]", "[b][]", "[missing](x)", "[]", "[", "[ ", "[ ]", "[ [b] ]", "[a\nb]")
    for label, tail in itertools.product(labels, tails):
        for marker in ("[", "![", "\\!["):
            for extra in ("", "\n\n[a]: /alpha\n[b]: /beta\n[a b]: /gamma"):
                yield marker + label + "]" + tail + extra
    for run in (1, 2, 4, 8, 15, 16, 17, 32, 63, 64, 65, 128, 512):
        for prefix, suffix in (("[", "]"), ("![", "]"), ("![", "](img)"), ("[", "](u)")):
            for body in ("a", "*b*", "x `abc`", "![x](img)", "[a](link)", "`]`"):
                yield "[" + prefix * run + body + suffix * run + "](target)"


def link_emphasis():
    for outer in ("*", "_", "~~", "**", "***", "~"):
        for inner in ("*", "_", "~~", "**", "***", "~"):
            for name in ("left", "é", "a b", "a *b*", "a_b", "`c`", "<https://a.com>"):
                for start, close in (("[", "](x)"), ("![", "](img)"), ("[", "][key]")):
                    for side in (
                        outer + start + inner + name + inner + close + outer,
                        outer + start + name + inner + close + outer,
                        outer + "x " + start + inner + name + close + " end" + inner + outer,
                        outer + start + name + inner + close + " end" + outer,
                        outer + start + name + close + inner + " end" + outer,
                        outer + start + name + inner + close + " end" + inner,
                        "X" + outer + start + inner + name + close + inner + outer + "Y",
                    ):
                        yield side + ("\n\n[key]: /target" if "key" in close else "")


def carriage_returns():
    """Some of the documents above with CRLF, whose line feed is an event of its own in code"""
    sources = itertools.chain(html_code(), indented_lists(), nested(), nested_inline())
    yield from (source.replace("\n", "\r\n") for source in sources if "\n" in source)
    lines = ("", " ", "a", "  b", "\tc", "`d", "e`")
    for rows in itertools.product(lines, repeat=3):
        body = "\r\n".join(rows)
        yield f"~~~css\r\n{body}\r\n~~~\r\nx"
        yield f"``{body}``"
    for ends in itertools.product(("\n", "\r\n"), repeat=4):
        yield "~~~\n%s~~~" % "".join(map("".join, zip("wxyz", ends)))
        yield "`%s`" % "".join(map("".join, zip("wxyz", ends)))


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


def check_folds(ref):
    actual = subprocess.check_output(
        [ROOT / "build/test_tui_markdown", "--allow-files", "/", "--allow-env", "*", "--", "--fold"],
        timeout=30,
    )
    if ref:
        expected = subprocess.check_output([ref, "--fold"], timeout=30)
        if expected != actual:
            raise AssertionError("Markdown label case folding differs from unicase")
    digest = hashlib.sha256(actual).hexdigest()
    if digest != FOLDS:
        raise AssertionError(f"Unexpected Markdown label folds {digest}. Compare with --reference-dir.")
    print("1112064 Markdown label character mappings passed")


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
                                  REFERENCE, ["helix_term", "helix_core", "arc_swap", "unicase"])
        check_folds(ref)
        groups = (
            ("nested Markdown", nested(), NESTED),
            ("HTML and indented code", itertools.chain(html_code(), indented_lists()), CODE_BLOCKS),
            ("heading and block whitespace", itertools.chain(block_spaces(), heading_tails()), BLOCK_SPACES),
            ("reference and nested inline", itertools.chain(reference_blocks(), nested_inline()), REFERENCE_BLOCKS),
            ("reference label", reference_labels(), LABELS),
            ("CRLF", carriage_returns(), CARRIAGE_RETURNS),
            ("inline links", itertools.chain(inline_links(), link_emphasis()), INLINE_LINKS),
        )
        for name, sources, expected in groups:
            corpus = list(enumerate(dict.fromkeys(sources)))
            digest = compare(corpus, ref)
            if digest != expected:
                raise AssertionError(f"Unexpected {name} output {digest}. Compare with --reference-dir.")
            print(f"{len(corpus)} {name} popup comparisons passed")
        if ref:
            extra = examples(args.spec)
            if args.helix:
                extra.extend(documents(args.helix))
            extra.extend([(f"{name} CRLF", source.replace("\n", "\r\n")) for name, source in extra])
            compare(extra, ref)
            print(f"{len(extra)} additional Markdown text and emphasis comparisons passed")


if __name__ == "__main__":
    main()
