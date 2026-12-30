#!/usr/bin/env python3
"""Compare CSS colors, LSP composites, swatches and contrast with Helix."""

import argparse
import hashlib
import itertools
import json
from pathlib import Path
import random
import re
import subprocess
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
#[path = SOURCE]
mod color;

use helix_view::graphics::{Color, Modifier, Style, UnderlineStyle};
use helix_view::document::composite_rgba;
use std::io::{self, Read, Write};

fn packed(color: Option<Color>) -> i64 {
    match color {
        Some(Color::Rgb(r,g,b)) => (r as i64) << 16 | (g as i64) << 8 | b as i64,
        Some(Color::Reset) => -1,
        Some(Color::Indexed(i)) => (1 << 24) + i as i64,
        _ => -2,
    }
}

fn unpacked(value: i64) -> Option<Color> {
    match value {
        -2 => None,
        -1 => Some(Color::Reset),
        n if n >= 1 << 24 => Some(Color::Indexed(n as u8)),
        n => Some(Color::Rgb((n>>16) as u8,(n>>8) as u8,n as u8)),
    }
}

fn contrast() -> io::Result<()> {
    let mut bits = vec![0u8; 1 << 21];
    for rgb in 0..(1usize << 24) {
        let (r,g,b) = ((rgb>>16) as u8, (rgb>>8) as u8, rgb as u8);
        let style = Style::color_preview(r,g,b);
        assert_eq!(style.bg, Some(Color::Rgb(r,g,b)));
        assert_eq!(style.sub_modifier, Modifier::DIM | Modifier::REVERSED);
        assert!(style.add_modifier.is_empty());
        assert_eq!(style.underline_color, None);
        assert_eq!(style.underline_style, None);
        match style.fg {
            Some(Color::Rgb(0,0,0)) => bits[rgb >> 3] |= 1 << (rgb & 7),
            Some(Color::Rgb(255,255,255)) => (),
            _ => panic!("unexpected preview text"),
        }
    }
    io::stdout().write_all(&bits)
}

fn main() -> io::Result<()> {
    if std::env::args().nth(1).as_deref() == Some("contrast") {
        return contrast();
    }
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let mut out = io::BufWriter::new(io::stdout().lock());
    for record in input.split_terminator('\0') {
        let (mode,rest) = record.split_once(' ').unwrap();
        let (bg,value) = rest.split_once(' ').unwrap();
        let bg: i64 = bg.parse().unwrap();
        let bg = unpacked(bg);
        match mode {
            "s" => {
                let v: Vec<i64> = value.split(' ').map(|x|x.parse().unwrap()).collect();
                let base = Style {
                    fg: unpacked(v[0]), bg,
                    underline_color: Some(Color::Indexed(128)),
                    underline_style: Some(UnderlineStyle::Dotted),
                    add_modifier: Modifier::from_bits(v[1] as u16).unwrap(),
                    sub_modifier: Modifier::from_bits(v[2] as u16).unwrap(),
                };
                let s = base.color_swatch(Color::Rgb(0x82,0x17,0xca));
                assert_eq!(s.underline_color, base.underline_color);
                assert_eq!(s.underline_style, base.underline_style);
                write!(out,"{},{},{},{}",packed(s.fg),packed(s.bg),
                       s.add_modifier.bits(),s.sub_modifier.bits())?;
            }
            "p" => write!(out,"{}",packed(color::parse_css_color(value,bg)))?,
            "r" => for (span,color) in color::css_color_ranges(value,bg) {
                write!(out,"{},{}:{},",span.start,span.end,packed(Some(color)))?;
            },
            "a" => {
                let v: Vec<f32> = value.split(' ').map(|x|x.parse().unwrap()).collect();
                let (r,g,b) = composite_rgba(v.try_into().unwrap(),bg);
                write!(out,"{}",packed(Some(Color::Rgb(r,g,b))))?;
            }
            _ => unreachable!(),
        }
        writeln!(out)?;
    }
    Ok(())
}
"""

BACKGROUNDS = (-2, 0, 0x0000FF, 0xFFFFFF, 0x123456, 0x101018, 0x100000D)
FUNCTIONS = ("rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch")


def literals():
    names = re.findall(r'name: "([a-z]+)"', (ROOT / "src/term/ui/css_names.goose").read_text())
    assert len(names) == 148
    for name in names + [
        "transparent",
        "currentColor",
        "inherit",
        "notacolor",
        "none",
        "beef",
        "bad",
        "abcdef",
        "café",
        "--red",
        "url(red)",
    ]:
        for sample in (name, name.upper(), " \t" + name.capitalize() + "\r", "\u2003" + name + "\u3000"):
            yield "p", 0xABBCCC, sample
    rng = random.Random(2773)
    for n in range(12):
        for i in range(144):
            v = "".join(rng.choices("0123456789ABCDEFabcdef" if i % 4 else "abcgh! _-123", k=n))
            yield "p", rng.choice(BACKGROUNDS), "#" + v
    for n in range(256):
        for base in BACKGROUNDS:
            yield "p", base, f"#1f067e{n:02x}"


def components():
    rng = random.Random(63211)
    fixed = (0, 0.1, 0.25, 0.5, 0.8, 1)
    for base, r, g, b, a in itertools.product(BACKGROUNDS, fixed, fixed, fixed, fixed):
        yield "a", base, f"{r} {g} {b} {a}"
    for i in range(5400):
        v = [rng.randrange(1001) / 1000 for _ in range(4)]
        yield "a", rng.randrange(1 << 24), " ".join(map(str, v))


def precise():
    return functional(True)


def functional(extended=False):
    rng = random.Random(310 if extended else 73441)
    scale = 10 if extended else 1

    def scaled(value):
        return value / scale if extended else value

    for name in FUNCTIONS:
        for i in range(33000 if extended else 2100):
            if name in ("rgb", "rgba"):
                channels = [
                    str(scaled(rng.randrange(-40, 300 * scale)))
                    if rng.randrange(2)
                    else f"{scaled(rng.randrange(-5, 131 * scale))}%"
                    for _ in range(3)
                ]
            elif name in ("hsl", "hsla", "hwb"):
                channels = [
                    rng.choice(
                        [
                            str(
                                rng.randrange(-98000000, 108000000)
                                if extended
                                else rng.randrange(-900, 1080)
                            ),
                            f"{rng.randrange(-300, 302) / 100}turn",
                            f"{rng.randrange(-600, 900)}grad",
                            f"{rng.randrange(-36000, 72000) / 100 if extended else rng.randrange(-360, 720)}deg",
                            f"{rng.randrange(-760, 1761) / 100}rad",
                        ]
                    )
                ]
                channels += [
                    rng.choice(
                        [
                            f"{scaled(rng.randrange(-10, 120 * scale))}%",
                            str(rng.randrange(0, 125 * scale) / (100 * scale)),
                        ]
                    )
                    for _ in range(2)
                ]
            else:
                ok = name.startswith("ok")
                channels = [
                    rng.choice(
                        [
                            f"{scaled(rng.randrange(-10, 120 * scale))}%",
                            str(rng.randrange(-100, 1234 * scale) / (scale * (1000 if ok else 10))),
                        ]
                    )
                ]
                for k in range(2):
                    if name.endswith("lch") and k:
                        channels.append(f"{rng.randint(-4000 * scale, 8000 * scale) / (10 * scale)}deg")
                    else:
                        channels.append(
                            rng.choice(
                                [
                                    f"{scaled(rng.randint(-90 * scale, 100 * scale))}%",
                                    str(
                                        rng.randint(-400 * scale, 400 * scale + 1)
                                        / (scale * (1000 if ok else 4))
                                    ),
                                ]
                            )
                        )
            alpha = rng.choice(["", "", "", "0.5", "50%", str(rng.randrange(-5, 120) / 100)])
            sep = rng.choice([" ", ", ", "\t", "  ", "\r\n"])
            if sep == ", " and alpha:
                channels.append(alpha)
            args = sep.join(channels)
            if sep != ", " and alpha:
                args += " / " + alpha
            yield "p", rng.choice(BACKGROUNDS), name + "(" + args + ")"


def syntax():
    for name in FUNCTIONS + (
        "hsva",
        "hsv",
        "hwba",
        "cmyk",
        "color",
        "RGB",
        "rGb",
        "HSL ",
        "rebeccapurple",
        "var",
    ):
        for args in (
            "",
            ",",
            "1 2",
            "1 2 3",
            "1, 2 3",
            "1 2,3",
            "1,2, 3 / .5",
            "1, 2 , 3, .5",
            "1 2 3 4",
            "1 2 3,4",
            "1 2 3,",
            "1,2,3,4,5",
            "1 / 2 / 3",
            "1 2 3//4",
            "1 2 3/0.1",
            "1,,2,3",
            "  0 0 0  ",
            "0 0 0 1 2",
            "1 .2 .3 / 100%",
            "none none NONE / none",
            "NoNe 0 0",
            "3e2 +.4 -1.",
            "inf 0 0",
            "nan 0 0",
            "1e40 0 0",
            "1e38 0 0",
            "-1e-57 0 0",
            "10% 20% 30%",
            "100 100,10 %",
            "a 0 0",
            "120deg 1 1",
            "1\t2\n3",
            "1\r2\x0c3",
            "1\u00a02 3",
            "2 3 4/50% ",
            "0x11 0 0",
            "1_000 0 0",
            "2.1e+3 0.1e-2 -.5",
            " -0 0 0 / 1e999",
            "0" * 128 + "1 2 3",
            "1" + " " * 600 + "2 3",
        ):
            yield "p", 0x304050, f"{name}({args})"


def ranges():
    rng = random.Random(22152)
    names = [
        "color",
        "BACKGROUND",
        "border-color",
        "box-shadow",
        "border",
        "border-bottom",
        "font",
        "transition",
        "outline",
        "--color",
        "--other",
        "color /* note */",
        "co/**/lor",
        "text-decoration",
        "fill",
        "cursor",
        "stroke",
        "stop-color",
        "caret-color",
        "width",
        "content",
        "🔶",
        "border-inline",
        "scrollbar-color",
    ]
    values = [
        "#bbb",
        "#08a8",
        "#ff3300",
        "red",
        "GREEN",
        "currentColor",
        "Black",
        "transparent",
        "auto",
        "red blue",
        "rgb(255 0 0 / 50%)",
        "hsl(32 65% 45%)",
        "oklch(63.7% .237 25.331)",
        "lab(52% 12 70)",
        "rgb(1 2 3 4)",
        "var(--c, red)",
        "var(--color-red-500) /* oklch(63.7% .237 25.331) */",
        "/* red #abc rgb(1 2 3) */",
        "url(red#abc)",
        "url('#fff') red",
        "linear-gradient(red,blue)",
        "linear-gradient(#abc, rgb(1,2,3))",
        "red!important",
        r"'red\'#000'",
        "/*#abc*/ #ff00ff",
        "calc(var(--color) /* #abc */)",
        "###abc",
        "#fe0z",
        "##abcd",
        "💠#fff",
        "中文red",
        "redβ",
        "red-white",
        "rgb(1 2 3",
        "(red)",
        "[red]",
        '"red #000"',
        "rgb(0 0 0 / none)",
        "HWB(1 .1 .9)",
    ]
    for i in range(6400):
        name = rng.choice(names)
        candidates = rng.choices(values, k=rng.randint(1, 4))
        declaration = name + rng.choice([":", ": ", ":\n", " /**/ : "]) + " ".join(candidates)
        sample = (
            rng.choice(
                [
                    "%s",
                    "%s;",
                    "p { %s }",
                    ".red:hover { %s; color:#123; }",
                    "/* #fff */ .x:y { %s; }",
                    "🌈 .x { %s; color: red }",
                    "/* %s */",
                    "\t%s\n",
                ]
            )
            % declaration
        )
        yield "r", rng.choice(BACKGROUNDS), sample


def variable_names(name):
    return {"rgba": "rgb", "hsla": "hsl", "oklab": "lab", "oklch": "lch"}.get(name, name)


def formula(rng, v):
    return rng.choice(
        [
            v,
            v,
            v,
            str(rng.randrange(-50, 310) / 10),
            f"calc({v}*{rng.randrange(11, 170) / 100})",
            f"calc({v}+{rng.randrange(-45, 46)})",
            f"calc(({v} + {v}) / 2)",
        ]
    )


def relative():
    rng = random.Random(826022)
    origins = (
        "red",
        "transparent",
        "rebeccapurple",
        "gray",
        "black",
        "White",
        "#8888",
        "#1f40e0bc",
        "#def",
        "#446788",
        "abcdef",
        "BAD",
        "redx",
        "rgb(16 132 227 / 0.6)",
        "hsl(47.3deg 46% 61%)",
        "hsv(240 60% 88%)",
        "hsva(123 65% 80%/.5)",
        "hwba(-145 70% 8% / .35)",
        "lab(50% 20 30)",
        "lch(90 70 -105deg / 40%)",
        "oklab(.7 -.34 .2)",
        "oklch(51% .18 200)",
        "hsl(from red calc(h+90) s l / .4)",
        "rgb(from #4321 g b r / calc(alpha*2))",
        "hsv(from lime h s v)",
        "oklab(from red l b a)",
    )
    for name in FUNCTIONS:
        keys = variable_names(name)
        x, y, z = keys
        for color in origins:
            for params in (
                f"{x} {y} {z}",
                f"{y} {z} {x} / alpha",
                f"{x} {y} {z}/.5",
                f"{x} {y} {z} / calc(alpha * .75)",
                f"calc({x}*0.8) calc({y} - 10) calc({z} + 30)",
                f"calc(({x}+{y})/2) {y} calc({z}*-1)",
                "calc((1-0.1)*0.4) 1 1 / .3",
                "0 0 0 / 1.5",
            ):
                value = f"{name}(from {color} {params})"
                yield "p", rng.choice(BACKGROUNDS), value
                yield "r", rng.choice(BACKGROUNDS), "🌈 { color: " + value + "; border-color: #120; }"
        for i in range(650):
            color = f"#{rng.getrandbits(32):08x}"

            yield (
                "p",
                rng.choice(BACKGROUNDS),
                f"{name}(from {color} {formula(rng, x)} {formula(rng, y)} {formula(rng, z)} / {formula(rng, 'alpha')})",
            )
    for expr in (
        "r",
        "-r",
        "+2",
        "2%",
        "none",
        "inf",
        "NaN",
        "1e60",
        "r+g",
        "(r+g)",
        "calc(r)",
        "calc()",
        "calc((r))",
        "calc(g/0)",
        "calc(g/-0)",
        "calc( r + g )",
        "calc(r+g+b)",
        "calc(r + +1)",
        "calc(50% + 50%)",
        "calc(1e-2+b)",
        "calc((r+g)*b)",
        "calc(r+calc(b/2))",
        "calc(-1--2)",
        "calc(  (r+g) / (alpha*8) )",
        "CALC(Alpha*205)",
        "calc( +r + )",
        "calc(r*2",
        "calc(r,2)",
    ):
        yield "p", 0, f"rgb(from #f80a {expr} g b)"
    for params in (
        "from",
        "from blue",
        "from red r g",
        "from red r g b alpha",
        "from red r g b/",
        "from red r g b,1",
        "from red r,g,b",
        "from red r g b / alpha,",
        "from red r g b/alpha",
        " FROM\tRed R\nG\rB  / Alpha  ",
        "from #f00 r g b / 50%",
        "from#f00 r g b",
        "from red r g b / 0.4 .3",
        "from var(--color) r g b",
    ):
        yield "p", 0x131940, f"rgb({params})"
    for n in (1, 2, 30, 31, 32, 33, 34, 65, 250):
        yield "p", 0, "rgb(from " * n + "red" + " g b r)" * n
        yield "p", 0, "rgb(from #800 calc" + "(" * n + "r" + "+1)" * n + " g b)"


def nested():
    rng = random.Random(826495)
    for name in FUNCTIONS:
        keys = variable_names(name)
        for i in range(25000):
            color = f"#{rng.getrandbits(32):08x}"
            if i % 4 == 0:
                color = f"rgb(from {color} calc(r*.5) b g / .5)"
            elif i % 4 == 1:
                color = f"oklab({rng.randrange(1000) / 1000} {rng.randrange(-400, 400) / 1000} {rng.randrange(-400, 400) / 1000})"
            elif i % 4 == 2:
                color = f"hsl({rng.randrange(360)} {rng.randrange(101)}% {rng.randrange(101)}%)"
            terms = " ".join(formula(rng, key) for key in keys) if i % 3 else " ".join(keys)
            alpha = formula(rng, "alpha") if i % 5 else ".5"
            yield "p", rng.choice(BACKGROUNDS), f"{name}(from {color} {terms} / {alpha})"


def large_angles():
    rng = random.Random(652133)
    for name in ("lch", "oklch"):
        for exponent in range(-38, 39):
            for i in range(98):
                angle = (
                    rng.choice(["-", ""])
                    + str(rng.randint(1, 3400) / 1000)
                    + "e"
                    + str(exponent)
                    + rng.choice(["deg", "rad", "grad", "turn", ""])
                )
                light = rng.randrange(36, 89)
                chroma = rng.randrange(12, 75)
                yield "p", rng.choice(BACKGROUNDS), f"{name}({light}% {chroma}% {angle})"


def swatches():
    # Cover omitted and explicitly reset colors independently. When reversed
    # the displayed background can be inherited even if the style has a bg.
    colors = (-2, -1, 0, 0xFFFFFF, 0xAB897F, 0x1000000, 0x10000FF)
    for bg, fg in itertools.product(colors, repeat=2):
        for add in range(512):
            if add & 8:
                continue
            sub = (add * 37 + 19) & ~add & 0x1F7
            yield "s", bg, f"{fg} {add} {sub}"


def contrast(binary, reference):
    actual = subprocess.check_output([binary, "--", "contrast"])
    assert len(actual) == 1 << 21
    if reference:
        expected = subprocess.check_output([reference, "contrast"])
        for i, (a, b) in enumerate(zip(actual, expected, strict=True)):
            if a != b:
                rgb = 8 * i + ((a ^ b) & -(a ^ b)).bit_length() - 1
                raise AssertionError(f"Different foreground at #{rgb:06x}")
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == "2b2c0a88802786d22c2e9a79c8e77e5e20f4cab85ba4b08816fa01aa35ad5bd2", digest


SUITES = (
    (swatches, "1fc82a68a7d62cecf06fb60e55af361bca26e9e3db02bd70c28f337135c050db"),
    (relative, "5e84d0159ad0b28d5aba54decbc4bbd345595ed60752d0ac3d00567e8763bc37"),
    (literals, "d5dce957061b7f6dfffda11a832ddc24538e99cf4dc9f5ede0fb9c3cfc2a46b2"),
    (components, "4666fb423df6f27903054fdee13a1ef525f54f2dbc477d9d6ca0be4f4376ed47"),
    (functional, "cd71bfce6067889c8d8c501adfc539b514e995a4d31958c171956e2b6dc6a30d"),
    (syntax, "9e1078e1823c5248de6d992728fa54294423fa549ee2923dfbae7fbfdf3d7405"),
    (ranges, "940f0cf00ce0d69e46f45817098f3d9abf9f19d6d72dac10dd119e9f2926633a"),
)


EXTENDED = (
    (precise, "33b87af3dc52ce1af9b288dde992f5b6874773371ca1339b19f0c2262de39d6f"),
    (nested, "ff83d1326d1959868483950d9bd8f0f6aea7c134264a9d5c0730b9dc931b5fa3"),
    (large_angles, "3f54978d5a3fe36991fa184b233d4436e821f1f3bca3491b34996276ed82c783"),
)


def verify(binary, reference, samples, digest):
    rows = list(samples())
    data = b"".join((mode + " " + str(bg) + " " + text + "\0").encode() for mode, bg, text in rows)
    actual = subprocess.check_output([binary, "--", "rows"], input=data)
    if reference:
        expected = subprocess.check_output([reference], input=data)
        for row, want, got in zip(rows, expected.splitlines(), actual.splitlines(), strict=True):
            if want != got:
                raise AssertionError(f"{row!r} produced {got!r}, expected {want!r}")
    checksum = hashlib.sha256(data + b"\1" + actual).hexdigest()
    assert checksum == digest, (
        f"Unexpected {samples.__name__} results ({checksum}). Recheck with --helix."
    )
    return len(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helix", type=Path, help="Helix checkout with a debug build of hx")
    parser.add_argument("--reference-dir", type=Path, help="override the debug/deps directory")
    parser.add_argument(
        "--extended",
        action="store_true",
        help="also exercise nested expressions, finer component steps and larger angles",
    )
    args = parser.parse_args()
    binary = ROOT / "build/test_tui_color"
    subprocess.run(["make", "-s", "build/test_tui_color"], cwd=ROOT, check=True)
    with TemporaryDirectory() as work:
        reference = None
        if args.helix:
            path = (args.helix / "helix-term/src/ui/color.rs").resolve()
            deps = (args.reference_dir or args.helix / "target/debug/deps").resolve()
            source = REFERENCE.replace("SOURCE", json.dumps(str(path), ensure_ascii=False))
            reference = compile_adapter(
                deps, Path(work), "color_reference", source, ["helix_view", "csscolorparser"]
            )
        contrast(binary, reference)
        suites = SUITES + EXTENDED if args.extended else SUITES
        count = sum(verify(binary, reference, *suite) for suite in suites)
    print(f"{count} CSS, LSP and swatch comparisons and all 16,777,216 RGB backgrounds matched")


if __name__ == "__main__":
    main()
