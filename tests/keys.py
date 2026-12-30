"""Check macro decoding, recording and errors against helix-view."""
import argparse
import hashlib
from itertools import permutations
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "6b82cb2007e628bba697e178be15786c83b9ee7961fb1c10d8583fb3e5b133c8"
REFERENCE = r"""
use std::io::{self, BufRead};
fn main() {
    for s in io::stdin().lock().lines().map(Result::unwrap) {
        match helix_view::input::parse_macro(&s) {
            Ok(keys) => {
                let mut out = String::new();
                for key in keys {
                    let k = key.to_string();
                    if k.chars().count() == 1 { out.push_str(&k) }
                    else { out.push('<'); out.push_str(&k); out.push('>'); }
                }
                println!("{out}");
            }
            Err(err) => println!("!{err}")
        }
    }
}
"""


def macros():
    # Include every named key plus letters, Unicode, punctuation, function
    # numbers and malformed tokens. Exercise modifier order independently.
    source = (ROOT / "src/term/keymap/codes.goose").read_text()
    codes = re.findall(r'"([^"]+)"', source)
    codes += [
        "a", "Ž", "A", "Z", "x", "0", "_", "=", "😍", "i", "💻", "á", "F", "F0",
        "F01", "F24", "F25", "F-2", "F257", "FOO", "F" + "9" * 31, "no-such", "Q",
        " ", "-", "", "C", "Meta",
    ]
    prefixes = ["-".join(perm) + "-" if perm else "" for n in range(5)
                for perm in permutations(["A", "C", "S", "Meta"], n)]
    prefixes += [
        "Win-", "Meta-Win-", "Win-Cmd-", "Cmd-", "Cmd-S-", "a-", "D-",
        "C-C-", "C-S-C-", "super-", "-", "A--", "A-B-", "foo-C-",
    ]
    for code in codes:
        for prefix in prefixes:
            yield f"<{prefix}{code}>"
    yield from [
        "<>", "<unknown>", "<invalid><x>", "<^>>", "abc<hello", ">", "<<", "hi >",
        "a-<space>", "-", "<C-->", "<A-->", "<F0><foo", "<F0>>", "🙂 ➕-<Meta-C-s>",
        "<C-S-a>é<A-J>",
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="Rust target/debug/deps from Helix")
    args = parser.parse_args()
    cases = list(macros())
    data = ("\n".join(cases) + "\n").encode()
    got = subprocess.check_output([ROOT / "build/test_keys", "--"], input=data)
    if args.reference_dir:
        deps = args.reference_dir.resolve()
        rlib = max(deps.glob("libhelix_view-*.rlib"), key=lambda f: f.stat().st_mtime)
        with tempfile.TemporaryDirectory() as work:
            exe = Path(work) / "key_reference"
            subprocess.run(["rustc", "--edition=2021", "-", "-L", f"dependency={deps}",
                            "--extern", f"helix_view={rlib}", "-o", exe],
                           input=REFERENCE.encode(), check=True)
            expected = subprocess.check_output([exe], input=data)
        for case, actual, ref in zip(cases, got.splitlines(), expected.splitlines(), strict=True):
            assert actual == ref, (case, actual, ref)
    digest = hashlib.sha256(got).hexdigest()
    assert digest == DIGEST, (digest, "Run with --reference-dir to compare each key sequence")
    print(f"{len(cases)} key notation cases passed")


if __name__ == "__main__":
    main()
