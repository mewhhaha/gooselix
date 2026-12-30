#!/usr/bin/env python3
"""Compare injected language and Markdown fence labels with Helix."""

import argparse
import hashlib
import random
import re
import subprocess
import tomllib
from pathlib import Path
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = {
    "default": "21ba04a0ecbbc3d8f2ed0a0cc9b60fc13142c2cc39d996eceb10b4cdf683e0c4",
    "scopes": "544ef4b829cf514a888efdddda324989c5aa87e1ea35758f02a99b811628e9db",
    "overrides": "b4774ee670209517b479f60f94961c0f57c9b19902394828703f2b5b40c53ab6",
    "choices": "b94af9f60a612fd5921815454a2f6a4c38a1d883e6ce723ba48909701cb2b206",
    "multiline": "02d373e9ee753a71f3547817316659233b59a35e00a9ff1d04ab76c1b73868be",
}
REFERENCE = r"""
use helix_loader::{config::default_lang_config, merge_toml_values};
use std::io::{self, Read};

fn main() {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input).unwrap();
    let (overlay, labels) = input.split_once('\x1e').unwrap();
    let mut data = default_lang_config();
    if !overlay.is_empty() {
        data = merge_toml_values(data, toml::from_str(overlay).unwrap(), 3);
    }
    let loader = helix_core::syntax::Loader::new(data.try_into().unwrap()).unwrap();
    for line in labels.split_terminator('\x1f') {
        let id = loader.language_for_match(helix_core::RopeSlice::from(line));
        println!("{}", id.map(|lang| loader.language(lang).config().language_id.as_str())
                         .unwrap_or("?"));
    }
}
"""


def labels():
    with (ROOT / "languages.toml").open("rb") as source:
        languages = tomllib.load(source)["language"]
    words = [lang["name"] for lang in languages]
    for lang in languages:
        words.extend(re.findall(r"[A-Za-z0-9_#-]+", lang.get("injection-regex", "")))
    result = set()
    for word in words:
        result.update([
            word, word.upper(), word.title(), "z" + word, word + "-x",
            "cpp-" + word + "-md", "é" + word, word + "語",
            "s" + word + " javascript", ".r" + word + "js", "x" + word + "\0",
        ])
    # Competing expressions, including a shorter match at an earlier
    # position. Helix picks the longest match across all languages.
    rng = random.Random(243933)
    for _ in range(500):
        result.add("".join(rng.choices(words, k=4))[:96])
    return sorted(result)


OVERLAY = """
[[language]]
name = 'go'
injection-regex = '(?i)XYZZ|Æ|BÖRKE|LANG-*go|config[0-9]+|\\btoken\\b'
[[language]]
name = 'rust'
injection-regex = '(?i)XYZZ|Æ|BÖRK|LANG-*rs|config[1-7]+|RUSTFENCE'
[[language]]
name = 'fence-test'
scope = 'source.fence-test'
file-types = []
injection-regex = '^(?i:rustfence)$|(?i)BÖRKE|sample|config[0-9]+|go|\\d+'
[[language]]
name = 'typescript'
injection-regex = 'fence-test|sample|RUSTFENCE|token'
"""


def extra_labels():
    with (ROOT / "languages.toml").open("rb") as source:
        languages = tomllib.load(source)["language"]
    words = {
        "XYZZ", "xyzz", "BÖRK", "BÖRKE", "Börke", "Æ", "æ", "go", "Go", "rust",
        "lang-rs", "Lang----go", "CONFIG000", "config123", "config７", "xyzzconfig9",
        "token", "Token", "sample", "fence-test", "RustFence", "RUSTFENCE", "rustfence",
        "source.fence-test", "日本語", "typescript", "source.rust", "rust,ignore", "c++",
        "ts", "mjs", "sh", "txt", "jsx", "md", ".rs", "text/x-c", "text/plain", "λ",
    }
    names = {lang["name"] for lang in languages}
    words.update(lang["scope"] for lang in languages)
    words.update("source." + name for name in names)
    result = set()
    for word in sorted(words):
        for prefix, suffix in (("", ""), (" ", " "), ("é", "語"), ("# ", "#"),
                               ("javascript ", " go"), ("x" * 95, " lang-rs"), ("", ",ignore")):
            result.add(prefix + word + suffix)
    for count in (95, 96, 97, 1024, 65535, 65536, 65537, 131072):
        for tag in ("RustFence", "rust", "python"):
            result.add("z" * (count - len(tag)) + tag)
            result.add(tag + "z" * (count - len(tag)))
    return sorted(result)


def choices():
    # Earlier alternatives can beat a longer literal in the same
    # expression. Across languages, the longest first match wins.
    patterns = [
        "zxy|zxyq", "zxyq|zxy", "(Zx|Z)(qq?|xqq)", "z(x|xy)q",
        "yx(?:q|x)?z", "z(?:(x)|y)?(q|z)", "^Q{1,3}x$|zzq$", "zz{1,3}?x",
        "Z[xXq]x(?:xy|x)?", "yx[Y-Z]{1,2}", "[xy]qX|^xyqX",
        "X??Yq", "q(?:z{1,2}|xy|XY)y", "z[xz]?(?:qq|q|yy)", "qz[QXZ]?",
        "q(zy?|XY|Y)x", "^xx|qq$", "ZX(?:xy|xyzz)?", "X[xy]?[QX]?",
        "(qqyy|zyyx|xyxy)", "xX?Y{1,2}Z", "Q.{1,2}Z", r"\bqqqq\b",
        "x{2,}", "zq+?", "(?i)xqqY", "(qqq)?", "(?:xy)*", "q{1,97}",
        "[A-Za-z]{2,3}ZZ", "Z(?:Y|y|λ|X)qq", "x[0-9]+", "Y|yX|yXY$",
    ]
    config = "".join(
        f"[[language]]\nname='choice-{i}'\nscope='source.choice-{i}'\n"
        f"file-types=[]\ninjection-regex='{pattern}'\n"
        for i, pattern in enumerate(patterns)
    )
    rng = random.Random(1279374)
    words = {"q" * count for count in (1, 2, 4, 33, 95, 96, 97, 98)}
    for start in ("", "é", "c++", "Z", "xzq"):
        for word in ("qq", "zxyq", "qzyx", "zxy", "Qx", "ZXxyzz", "x123z", "Zλqq", "zyyx", "ZZZ"):
            for end in ("", "Z", "zzq", "xyqX"):
                words.add(start + word + end)
    for _ in range(6000):
        words.add("".join(rng.choices("xxyyzzqqqqXXYZQ", k=rng.randrange(2, 24))))
    return config, sorted(words)


def multiline():
    overlay = """[[language]]
name='go'
injection-regex='^GNOMON$|^AB?C'
[[language]]
name='rust'
injection-regex='(?m)^ferris$|^[a-d]{1,3}cd$'
[[language]]
name='zig'
injection-regex='(?-m)^LANG(?i:zig)$'
[[language]]
name='toml'
injection-regex='(?mR)^ini$'
"""
    result = set()
    for word in ("ck", "chuck", "luau", "gitlab-ci", "woodpecker-ci", "GNOMON", "ABC",
                 "AC", "ferris", "abcd", "LANGzig", "ini", "RUST", "rust", "go"):
        for prefix in ("", "word", "a\n", "\n", "é\r", "é\r\n"):
            for suffix in ("", "\r", "\r\n", "\n", "\nother", "other"):
                result.add(prefix + word + suffix)
    return overlay, sorted(result)


def verify(name, cases, overlay, reference):
    data = (overlay + "\x1e" + "\x1f".join(cases) + "\x1f").encode()
    actual = subprocess.check_output(
        [ROOT / "build/test_tui", "--allow-files", "/", "--allow-env", "*", "--", "aliases"],
        input=data,
    )
    assert actual.count(b"\n") == len(cases), "Incomplete alias results"
    if reference:
        expected = subprocess.check_output([reference], input=data)
        for label, got, want in zip(cases, actual.splitlines(), expected.splitlines(), strict=True):
            if got != want:
                raise AssertionError((name, len(label), label[:100], want, got))
    digest = hashlib.sha256(data + b"\x01" + actual).hexdigest()
    assert digest == EXPECTED[name], f"Unexpected {name} result {digest}. Compare with --reference-dir."
    print(f"{len(cases)} injected language labels matched ({name})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path,
                        help="Cargo deps containing the fork's built helix_core library")
    args = parser.parse_args()
    subprocess.run(["make", "build/test_tui"], cwd=ROOT, check=True)
    with TemporaryDirectory() as work:
        ref = None
        if args.reference_dir:
            ref = compile_adapter(args.reference_dir.resolve(), Path(work), "reference",
                                  REFERENCE, ["helix_core", "helix_loader", "toml"])
        verify("default", labels(), "", ref)
        extra = extra_labels()
        verify("scopes", extra, "", ref)
        verify("overrides", extra, OVERLAY, ref)
        config, words = choices()
        verify("choices", words, config, ref)
        config, words = multiline()
        verify("multiline", words, config, ref)


if __name__ == "__main__":
    main()
