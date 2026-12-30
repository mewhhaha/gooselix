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
EXPECTED = "9cceb421ff37c0f7f23b316078850b744f2e06049dcc542e51fb68b4bdd41908"
REFERENCE = r"""
use std::io::{self, BufRead};

fn main() {
    let loader = helix_core::config::default_lang_loader();
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let id = loader.language_for_match(helix_core::RopeSlice::from(line.as_str()));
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path,
                        help="Cargo deps containing the fork's built helix_core library")
    args = parser.parse_args()
    cases = labels()
    data = ("\n".join(cases) + "\n").encode()
    subprocess.run(["make", "build/test_tui"], cwd=ROOT, check=True)
    actual = subprocess.check_output(
        [ROOT / "build/test_tui", "--allow-files", "/", "--allow-env", "*", "--", "aliases"],
        input=data,
    )
    assert actual.count(b"\n") == len(cases), "Incomplete alias results"
    if args.reference_dir:
        with TemporaryDirectory() as work:
            ref = compile_adapter(args.reference_dir.resolve(), Path(work), "reference",
                                  REFERENCE, ["helix_core"])
            expected = subprocess.check_output([ref], input=data)
        for label, got, want in zip(cases, actual.splitlines(), expected.splitlines(), strict=True):
            assert got == want, f"{label!r} Helix {want!r}, Goose {got!r}"
    digest = hashlib.sha256(actual).hexdigest()
    assert digest == EXPECTED, f"Unexpected alias result {digest}. Compare with --reference-dir."
    print(f"{len(cases)} injected language labels matched")


if __name__ == "__main__":
    main()
