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
    "default": "e92b949abace87617f0c24fa5b85729f41bd7f754dcc1fb6abe4d0abff68c402",
    "scopes": "534a2f84d7adac14831ec5ee514f8bf85c1d997f7f703886e90a4511630ea20c",
    "overrides": "a6d0954ffc63c6f3bd4b2148d564ccfe50aa7b951472a14a50efd45ad177dfe3",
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
    for line in labels.split_terminator('\n') {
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


def verify(name, cases, overlay, reference):
    data = (overlay + "\x1e" + "\n".join(cases) + "\n").encode()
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


if __name__ == "__main__":
    main()
