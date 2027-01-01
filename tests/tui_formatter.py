#!/usr/bin/env python3
"""Compare screen coordinates with the Helix document formatter."""

import argparse
import hashlib
import random
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = "5d0082e6dc73bb8b67f7a1b2ab70b2c13bee708f1d45e3a9adf8fb4537857a58"
MOTIONS = "4dd3262aa1831ffc24e9a354ed2aadefaf541cb06e5197d06620b352637c16d1"
REFERENCE = r"""
use helix_core::{
    doc_formatter::{DocumentFormatter, TextFormat},
    text_annotations::{InlineAnnotation, TextAnnotations},
    RopeSlice,
};
use helix_core::{movement::*, Range};
use std::io::{self, Read, Write};

fn motions(fields: &[&str], out: &mut impl Write) {
    let width: u16 = fields[0].parse().unwrap();
    let fmt = TextFormat {
        soft_wrap: fields[6] == "1",
        viewport_width: width,
        tab_width: fields[1].parse().unwrap(),
        max_wrap: fields[2].parse::<u16>().unwrap().min(width / 4),
        max_indent_retain: fields[3].parse::<u16>().unwrap().min(width * 2 / 5),
        soft_wrap_at_text_width: fields[4] == "1",
        wrap_indicator: fields[5].into(),
        ..Default::default()
    };
    let text = RopeSlice::from(fields[9]);
    let hints: Vec<_> = fields[7].split('\x1e').filter(|s| !s.is_empty()).map(|hint| {
        let (pos, body) = hint.split_once('=').unwrap();
        InlineAnnotation::new(text.byte_to_char(pos.parse().unwrap()), body)
    }).collect();
    let mut steps = fields[8].split(';');
    let (anchor, head) = steps.next().unwrap().split_once(',').unwrap();
    let mut r = Range::new(text.byte_to_char(anchor.parse().unwrap()), text.byte_to_char(head.parse().unwrap()));
    for step in steps {
        let mut annotations = TextAnnotations::default();
        annotations.add_inline_annotations(&hints, None);
        let n: isize = step[2..].parse().unwrap();
        let dir = if n < 0 { Direction::Backward } else { Direction::Forward };
        let how = if &step[1..2] == "x" { Movement::Extend } else { Movement::Move };
        let go = if &step[..1] == "v" { move_vertically_visual } else { move_vertically };
        r = go(text, r, dir, n.unsigned_abs(), how, &fmt, &mut annotations)
            .min_width_1(text).grapheme_aligned(text);
        let (row, col) = r.old_visual_position.map_or((0, -1), |(row, col)| (row, col as i64));
        write!(out, "{},{},{row},{col};", text.char_to_byte(r.anchor), text.char_to_byte(r.head)).unwrap();
    }
    writeln!(out).unwrap();
}

fn main() {
    let mut buf = String::new();
    io::stdin().read_to_string(&mut buf).unwrap();
    let mut out = io::BufWriter::new(io::stdout().lock());
    for row in buf.split('\0').filter(|s| !s.is_empty()) {
        let fields: Vec<_> = row.split('\x1f').collect();
        if fields.len() == 10 {
            motions(&fields, &mut out);
            continue;
        }
        let width: u16 = fields[0].parse().unwrap();
        let fmt = TextFormat {
            soft_wrap: true,
            viewport_width: width,
            tab_width: fields[1].parse().unwrap(),
            max_wrap: fields[2].parse::<u16>().unwrap().min(width / 4),
            max_indent_retain: fields[3].parse::<u16>().unwrap().min(width * 2 / 5),
            soft_wrap_at_text_width: fields[4] == "1",
            wrap_indicator: fields[5].into(),
            ..Default::default()
        };
        let line = RopeSlice::from(fields[8]);
        let pos = line.byte_to_char(fields[6].parse().unwrap());
        let hints = [InlineAnnotation::new(pos, fields[7])];
        let mut annotations = TextAnnotations::default();
        if !fields[7].is_empty() {
            annotations.add_inline_annotations(&hints, None);
        }
        let formatter = DocumentFormatter::new_at_prev_checkpoint(line, &fmt, &annotations, 0);
        for g in formatter {
            if !g.is_virtual() {
                write!(out, "{}:{}:{},", line.char_to_byte(g.char_idx),
                       g.visual_pos.row, g.visual_pos.col).unwrap();
            }
        }
        writeln!(out).unwrap();
    }
}
"""


def cases():
    rng = random.Random(38491)
    sample = rng.choice
    for suite in ("word", "indent", "tab", "symbol", "inlay", "hard",
                  "unicode", "hintindent", "wide", "marker", "all"):
        for _ in range(600):
            width = sample([11, 12, 13, 16, 19, 21, 24, 32, 40])
            tab = sample([2, 4, 8])
            max_wrap = sample([0, 1, 3, 7, 20])
            retain = sample([0, 4, 40])
            text_width = rng.randrange(2)
            marker = sample(["↪ ", "", ">", "⟶ "])
            term = sample(["abc ", " a ", "a.b ", "a_b", "abcde ", "  foo&&", "x"])
            phrase = sample(["hello-world,", "foo(bar)  :", "x!abcd,def(s)", "people_position_123 ",
                             ">>> fizz-buzz", " foo bar baz ", " hello  world", " abcdefghijklmnopqrst."])
            prefix = sample(["", "  ", "\t ", "   ", "       "]) if suite != "word" else ""
            hint = ""
            if suite in ("tab", "all"):
                term = sample(["\t", "\tfoo ", "\t \t", "foo\t   ", " \t bars "])
                phrase += sample(["\t\t", " \t", "a\tb\tc"])
            if suite in ("unicode", "all", "wide"):
                term = sample(["猫a 猫", "👍🏽👍🏽. ", "漢字_foo", "á áaéé!", "ｋ〜① "])
                phrase += sample(["語り", "×↪🇺🇸", "x🙂.", "× ➔ +  "])
            if suite == "unicode":
                prefix = sample(["\u00a0", "　 ", "\u2000", "\u202f", ""])
            if suite in ("symbol", "all"):
                term = sample(["x×x⁉", "🙂abc", "a>b", "0x20+x", "⚠️ ⚠️", "(😀)色", "-.-"])
            if suite in ("inlay", "hard", "hintindent", "all"):
                hint = sample(["👣 text ", "foo", "bar\tbaz ", "  okay  ", " x²",
                               "fn()", "test_12345/", "世界abc", "  "])
            if suite in ("hard", "all"):
                hint += "\n" + sample(["", "第二", "  second", "\t"])
            if suite == "marker":
                marker = sample(["→>", "中", "  🔎 ", "\t", "++  "])
            text = prefix + term * rng.randrange(5) + phrase * rng.randrange(1, 5) + term * rng.randrange(4)
            if suite == "hintindent":
                at = sample([0, len(prefix), min(1, len(prefix))])
            else:
                at = rng.randrange(len(text) + 1) if hint else 0
            # Keep annotations outside multi-scalar grapheme clusters.
            if 0 < at < len(text) and text[at] in ("\u0301", "\ufe0f", "🏽", "🇸"):
                at -= 1
            byte = len(text[:at].encode())
            yield (width, tab, max_wrap, retain, text_width, marker, byte, hint, text)

    # Cover both sides of full eight-byte runs and the exact limit for
    # moving a partial word. Exercise the boundary after a row, too, where
    # a following combining mark, annotation or selectable EOF can matter.
    for width in (11, 15, 16, 17, 24, 31, 32, 33, 72, 79, 80, 81, 127, 128, 132, 255):
        for text_width in (0, 1):
            for maximum in (2, 5, width // 4):
                for tail in (0, 1, maximum, maximum + 1):
                    prefix = "A" * (width - tail - 1) + "+" + "b" * tail
                    for rest in ("", "b.c" * 7, "\u0301 one", "\tmore", "界 after"):
                        yield (width, 4, maximum, 4, text_width, "↪ ", 0, "", prefix + rest)
                for pos in (width - 1, width, width + 1):
                    yield (width, 4, maximum, 4, text_width, "↪ ", pos, "x", "z" * (width * 2))

    # Byte lengths and terminal widths differ. The first tab's width
    # depends on the retained indent and later tabs start at a tab stop.
    for marker in ("→" * 22, "◌\u0301" * 20 + " ", "·" * 27 + "\t⟶\tend",
                   " │ " * 22, "↪ " + "x" * 64, "\t" + "界" * 23 + "\t> "):
        for tab in (2, 4, 8):
            for leading in ("", " ", "   ", "    ", "   \t", "　 "):
                text = leading + ("alpha.beta gamma delta " * 18)
                for width in (112, 121, 160):
                    yield (width, tab, 14, 32, 0, marker, 0, "", text)
                    yield (width, tab, 14, 32, 1, marker, 0, "x\n   title ", text)


def motion_cases():
    """Sequences of j, k, gj and gk over wrapped lines with inline annotations."""
    rng = random.Random(6021)
    words = [["abc "], ["w", "o", "r", "d"], ["好", " "], ["a", ".", "b", " "], [" ", " "], ["\t"],
             ["e\u0301"], ["👨🏽‍🚒"], ["x"], list("foo(bar) "), ["_"], list("longlongword ")]
    hints = [": i32", "好", "x ", " a\nb", "\nfoo", "  ", "\t"]
    for _ in range(12000):
        graphemes = []
        for _ in range(rng.randint(1, 5)):
            for word in rng.choices(words, k=rng.choice([0, 1, 3, 8, 20])):
                graphemes += [c for part in word for c in ([part] if part in ("e\u0301", "👨🏽‍🚒") else part)]
            graphemes.append(rng.choice(["\n", "\n", "\r\n"]))
        if rng.random() < 0.4:
            graphemes.pop()
        places = [0]
        for g in graphemes:
            places.append(places[-1] + len(g.encode()))
        inlays = []
        if rng.random() < 0.5:
            inlays = sorted((rng.choice(places), rng.choice(hints)) for _ in range(rng.randint(1, 4)))
        at = rng.randrange(len(places))
        other = rng.randrange(len(places)) if rng.random() < 0.3 else min(at + 1, len(places) - 1)
        steps = [f"{places[at]},{places[other]}"]
        for _ in range(rng.randint(1, 5)):
            count = rng.choice([1, 2, 5, 30]) * rng.choice([1, -1])
            steps.append(rng.choice("vl") + rng.choice("mmx") + str(count))
        yield (rng.choice([11, 12, 16, 21, 32]), rng.choice([2, 4, 8]), rng.choice([2, 3, 7, 20]),
               rng.choice([0, 4, 40]), rng.randrange(2), rng.choice(["↪ ", "", ">", "\t"]),
               rng.choice([1, 1, 0]), "\x1e".join(f"{pos}={body}" for pos, body in inlays),
               ";".join(steps), "".join(graphemes))


def compare(samples, actual, expected):
    truncated = 0
    for i, (row, got, want) in enumerate(zip(samples, actual, expected, strict=True)):
        if got == want:
            continue
        # With max-wrap 0 or 1, a two-cell word grapheme at the right
        # edge can leave Rust's word buffer empty. Its iterator then
        # stops. Check every position it emitted and require Goose to
        # reach the end of the document in that case, too.
        eof = str(len(row[-1].encode())).encode() + b":"
        if row[2] < 2 and got.startswith(want) and got.split(b",")[-2].startswith(eof):
            truncated += 1
            continue
        raise AssertionError(f"case {i} {row!r}\nHelix {want!r}\nGoose {got!r}")
    assert truncated == 109, f"Unexpected number of truncated reference rows: {truncated}"
    print(f"{len(samples) - truncated} complete lines and {truncated} reference prefixes matched")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path,
                        help="Cargo deps containing the fork's built helix_core library")
    args = parser.parse_args()
    subprocess.run(["make", "build/test_tui_formatter"], cwd=ROOT, check=True)
    check(args, list(cases()), EXPECTED, compare, "soft-wrap layouts")
    check(args, list(motion_cases()), MOTIONS, compare_motions, "vertical motions")


def compare_motions(samples, actual, expected):
    for i, (row, got, want) in enumerate(zip(samples, actual, expected, strict=True)):
        assert got == want, f"motion {i} {row!r}\nHelix {want!r}\nGoose {got!r}"


def check(args, samples, digest, compare, name):
    data = b"".join(("\x1f".join(map(str, row)) + "\0").encode() for row in samples)
    actual = subprocess.check_output(
        [ROOT / "build/test_tui_formatter", "--allow-files", "/", "--allow-env", "*", "--"],
        input=data, timeout=60,
    )
    assert actual.count(b"\n") == len(samples), "Incomplete formatter output"
    if args.reference_dir:
        with TemporaryDirectory() as work:
            ref = compile_adapter(args.reference_dir.resolve(), Path(work), "reference",
                                  REFERENCE, ["helix_core"])
            expected = subprocess.check_output([ref], input=data, timeout=60)
        compare(samples, actual.splitlines(), expected.splitlines())
    got = hashlib.sha256(actual).hexdigest()
    assert got == digest, f"Unexpected {name} {got}. Compare with --reference-dir."
    print(f"{len(samples)} {name} checked")


if __name__ == "__main__":
    main()
