"""Compare rendered text and tabstop ranges against helix_core::snippets."""

import argparse
import hashlib
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()
EXPECTED = "554f0aad130cc8a76d52bd3344237be02e6d0308302cb293fb5282799c6fa9f3"

# Each case specifies tabs or spaces, CRLF or LF, whether insertion starts
# a new line, and the original indentation. Rust uses character positions,
# so the adapter serializes both endpoints as UTF-8 byte offsets.
REFERENCE = r"""
use helix_core::{
    indent::IndentStyle,
    snippets::{Snippet, SnippetRenderCtx},
    RopeSlice,
};
use std::io::{self, Read, Write};
fn main() -> io::Result<()> {
    let mut buffer = String::new();
    io::stdin().read_to_string(&mut buffer)?;
    let mut out = io::BufWriter::new(io::stdout());
    for line in buffer.split_terminator('\0') {
        let (options, snip) = line.split_once('\x01').unwrap();
        let style = if options.as_bytes()[0] == b't' {
            IndentStyle::Tabs
        } else {
            IndentStyle::Spaces(4)
        };
        let line_ending = if options.as_bytes()[1] == b'c' {
            "\r\n"
        } else {
            "\n"
        };
        let at_newline = options.as_bytes()[2] == b'y';
        let indent = RopeSlice::from(&options[3..]);
        let mut ctx = SnippetRenderCtx {
            resolve_var: Box::new(|_| None),
            tab_width: 4,
            indent_style: style,
            line_ending,
        };
        let Ok(parsed) = Snippet::parse(snip) else {
            write!(out, "\x02\0")?;
            continue;
        };
        let mut result = parsed.prepare_render();
        let (text, _) = parsed.render_at(&mut result, indent, at_newline, &mut ctx, 0);
        let text = RopeSlice::from(text.as_str());
        write!(out, "{text}\x01")?;
        for stop in &result.tabstops {
            if stop.ranges.is_empty() {
                continue;
            }
            for range in &stop.ranges {
                write!(
                    out,
                    "{},{};",
                    text.char_to_byte(range.start),
                    text.char_to_byte(range.end)
                )?;
            }
            write!(out, "/")?;
        }
        write!(out, "\0")?;
    }
    out.flush()
}
"""


def cases():
    literal = [
        "", "$", "\\\\$", "{", "\\}", "\\abc", "foo${f:\\}}bar", "\\{", "I need \\\\\\$",
        "\\", "\\{{", "{{", "{{dd", "}}", "ff}}", "farboo", "far{{}}boo", "far{{123}}boo",
        "far\\{{123}}boo", "far{{id:bern}}boo", "far{{id:bern {{basel}}}}boo",
        "far{{id:bern {{id:basel}}}}boo", "far{{id:bern {{id2:basel}}}}boo",
        "${}$\\a\\$\\}\\\\", "far‘123’boo", "far\\\x60123\\\x60boo", "\\$far-boo",
        "${1:broken", "${1", "${1:front ${2:x}", "${TM_FILENAME:app}", "$TM_FILEPATH",
        "${TM_FILENAME/(.*)\\.rs${1:/camelcase}/}", "${1|foo,bar|}", "${2|one\\,two,\\||}",
        "${1:foo}@$1", "$1@${1:foo}", "${1:foo ${2:bar}}$1", "$1 ${1:foo ${2:bar}}$0",
        "${1:a} ${1:b} $1 $0", "${1:} ${1:bar}", "${0:ignored ${1:hidden}}$1",
        "macro_rules! ${1:name} {\n\t($3) => {\n\t\t$2\n\t};\n}", "sizeof(${0:expression-or-type})",
        "\tfoo\tbar", "foo$1\tbar", "$1\tbar", "x\n\tfoo$1\tbar", "x\n$1\tbar", "x\n\t$1\tbar",
        "a$foo\tbar", "x\r\n\tz", "x\r", "\t${1:foo}\t$0", "é$1𐐷${2:💡}$0", "$1$3",
        "x${1/(.*)/${1:/upcase}/}y${1:foo}", "${1:foo}y${1/(.*)/${1:/upcase}/}",
    ]
    for src in literal:
        for style in ["sln", "sly  ", "tcy   ", "tln\t", "scn\t ", "sly \t  "]:
            yield style, src

    rng = random.Random(2_210_674)
    atoms = ["a", "foo", "é", "💡", "é", "🐈", "\\n", "\\\\", "\\}", "\\$", "(", ")",
             "}", "$", "{", "\t", "  ", " \t", "\t  ", "\n", "\r\n", "\n\t", " \t\n\t", "\r",
             "$x", "$TM_FILENAME", "${unknown:ok}", "${DUMMY:}", "${TM_SELECTED_TEXT:fallback}"]
    for _ in range(12000):
        style = (rng.choice(["s", "t"]) + rng.choice(["l", "c"]) + rng.choice(["y", "n"]) +
                 rng.choice(["", "  ", "    ", " \t", "\t", " \t ", "\t  "]))
        pieces = atoms + ["$0", "$1", "$2", "$3", "${1:foo}", "${2:💡}", "${3:}", "${1|foo,bar|}",
                          "${2|esc\\,aped,\\||}", "${1:foo ${4:child}}", "${2:${5:x} y}",
                          "${DUMMY:${3:abc} $4}", "${1/(.*)/${1:/upcase}/}", "${0:bad}"]
        yield style, "".join(rng.choices(pieces, k=rng.randrange(1, 13)))

    # A mix of literal dollars, unclosed markers, nested defaults, and
    # choice and replacement delimiters exercises recovery without cycles.
    fragments = ["$", "}", "\\", "\t", "\n ", "🌲", "${", "foo", "${1:", "${2:", "${x:",
                 "${0:ignored}", "$0", "$3", "${2}", "${v}", "${5:abc}", "${3|yes,no|}",
                 "one,", "|}", "/", ":", "{", "/upper/", r"\$3", r"\}",
                 r"${x/one/two/}", r"${1/one/${1:/camelcase}/}", r"${1|a\\,b,c|}"]
    for _ in range(6000):
        style = rng.choice(["sln", "sly  ", "tcy   ", "tln\t", "scn\t ", "sly \t  "])
        yield style, "".join(rng.choices(fragments, k=rng.randrange(1, 10)))

    # Wide and non-ASCII whitespace before the cursor, numbers that overflow
    # and transforms whose pattern does not compile.
    spaces = ["", "", " ", "  ", "\t", "\u3000", "\u00a0", "\u3000 ", "\t\u3000", "\f", "\u2028", "\x85"]
    parts = ["$", "}", "\\", "\t", "\n ", "\n", "\r\n", "🌲", "é", "e\u0301", "\u0301", "\u3000", "${",
             "foo", "${x:", "${0:ignored}", "$0", "$1", "$2", "${1:foo}", "${2:a}", "${2:b $3}", "${v}",
             "|", ":", r"\|", r"\,", "${1|a\\,b,c|}", "${1/(/x/}", "${2/[/$1/g}", "${1/a/b/q}", "${1:?a:b}",
             "${1:-y}", "${01}", "$01", "$99999999999999999999", "${99999999999999999999:a}", "$_a1",
             "${a-b}", "$é", r"${1/a\/b/${2:/upcase}$3\//gi}", r"${1/a/${1:?x\}:y}/}", "${1/a/${1:/foo}/}",
             "${1/a/$/}", "${1/a/}/}", "${1//x/}", "${1||}", "${1|,|}", "${1|a|b|}", "${x/(a)/$1$/m}"]
    for _ in range(12000):
        style = rng.choice("st") + rng.choice("lc") + rng.choice("yn") + "".join(rng.choices(spaces, k=2))
        yield style, "".join(rng.choices(parts, k=rng.randrange(1, 8)))



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps from a Helix build")
    args = parser.parse_args()
    pairs = list(cases())
    data = "".join(style + "\x01" + src + "\x00" for style, src in pairs).encode()
    command = [SERVICES, "--allow-files", "/", "--allow-env", "*", "--", "--snippets"]
    actual = subprocess.check_output(command, input=data, timeout=30)
    assert actual.count(b"\0") == len(pairs)
    if args.reference_dir:
        sys.path.insert(0, str(ROOT / "tests"))
        from core_reference import compile_adapter

        with tempfile.TemporaryDirectory() as directory:
            rust = compile_adapter(args.reference_dir.resolve(), Path(directory),
                                   "snippet_reference", REFERENCE, ["helix_core"])
            output = subprocess.check_output([rust], input=data, timeout=45)
        if output != actual:
            for i, (a, b) in enumerate(zip(output.split(b"\0"), actual.split(b"\0"), strict=True)):
                assert a == b, f"Snippet {i} {pairs[i]!r}\nHelix {a!r}\nGoose {b!r}"
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == EXPECTED, f"Snippet digest {digest}. Use --reference-dir for details."
    print(f"{len(pairs)} snippet renderings and tabstop ranges passed")


if __name__ == "__main__":
    main()
