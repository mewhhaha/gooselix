"""Compare argument streams with the JSON reader used by :lsp-workspace-command."""

import argparse
import hashlib
from itertools import product
import json
from pathlib import Path
import random
import subprocess
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use serde_json::{Deserializer, Value};
use std::io::{self, BufRead};

fn main() {
    for line in io::stdin().lock().lines() {
        let raw = serde_json::from_str::<String>(&line.unwrap()).unwrap();
        let args = Deserializer::from_str(&raw).into_iter().collect::<Result<Vec<Value>, _>>();
        match args {
            Ok(items) => println!("{}", Value::Array(items)),
            Err(err) => println!("{}", Value::String(format!(
                "'lsp-workspace-command': failed to parse arguments: {err}"
            ))),
        }
    }
}
"""


def arguments():
    yield ""
    yield " \r\n\t"
    atoms = ["true", "false", "null", "-0", "0", "1", "3.14", "1e2", "18446744073709551615",
             "-9223372036854775808", "1.2e31", "1E-320", "23e307", "[]", "{}", '"λ 💻"', '""',
             '{"z":false,"a":2,"z":"last"}', '"\\uD83C\\uDF89"', '[{"a":[1,2]},true]']
    for left, right, gap in product(atoms, atoms, ["", " ", "\r\n", ",", ":", "\t", "\u00a0"]):
        yield left + gap + right
    malformed = ["a", "tr", "truw", "nullt", "falsee", "-", "--", "-.", "01", "0.", "5e", "1e+",
                 "1e-.", "1e400", "[", "[]]", "]", "[1", "[1,", "[1,]", "[0 0]", "[[[]] ", "{",
                 "{x}", "{}", '{"a"}', '{"a":}', '{"a":2,}', '{"a":2 "b":3}', '{"a":', '"', '"\\',
                 '"\\x"', '"\\u123"', '"\\u000Z"', '"abc\t"', '"abc\n"', '"\\udfff"', '"\\udabe"',
                 '"\\ud800\\u0000"', '"\\uD800\\n"', '"\\uD800\\u12xZ"', '"\\uD800💡"', "\x00"]
    for prefix, token, suffix in product(("", "\n", '"é"  ', "[1,2]\r\n", "0 true\n\t"), malformed, ("", " null")):
        yield prefix + token + suffix
    for depth in (1, 2, 9, 64, 126, 127, 128, 129, 256, 2000):
        yield "[" * depth + "0" + "]" * depth
        yield '{"k":' * depth + "true" + "}" * depth
    rng = random.Random(51147)
    for _ in range(12000):
        values = rng.choices(atoms, k=rng.randint(1, 8))
        raw = rng.choice([" ", "\t", "\n", ""]).join(values)
        at = rng.randrange(len(raw))
        yield raw[:at] + rng.choice(malformed + ["", "\r", "\b", "\\", "9", '"', "[", "]", "e"]) + raw[at + 1:]


def extended():
    # Exercise long mantissas and both overflow paths for exponents.
    rng = random.Random(134566)
    for _ in range(43000):
        val = ''.join(rng.choices("0123456789", k=rng.choice([1, 1, 2, 4, 8, 13, 17, 18, 19, 20, 32, 90, 300])))
        val = val.lstrip('0') or '0'
        if rng.random() < 0.6:
            val += '.' + ''.join(rng.choices("0123456789", k=rng.choice([1, 4, 8, 18, 30, 70, 300])))
        if rng.random() < 0.75:
            big = rng.randint(-550, 550) if rng.random() < 0.93 else rng.randint(-10**30, 10**30)
            val += rng.choice(("e", "E")) + ("+" if big >= 0 and rng.random() < 0.5 else "") + str(big)
        yield rng.choice(("-", "")) + val
    # Insert, remove and replace characters in a mix of JSON values and fragments.
    chars = '["b123+-f0alnut.4e2}]:%,\\t bbcfns"[]{}🇧🇷é 9\n\r\t'
    base = ['1e2', '1e-', '1.2', '0', 'true', '[]', '{"a":1}', 'false', 'null', '[{}]',
            '{"k":4,"b":true}', '["test",0]', '"\\uD804\\uDF44"', '"a💡💔🤎xz"']
    for _ in range(49000):
        raw = ' '.join(rng.choices(base, k=rng.randint(1, 8)))
        pos = rng.randrange(len(raw))
        replacement = ''.join(rng.choices(chars, k=rng.randint(0, 7)))
        yield raw[:pos] + replacement + raw[pos + rng.randint(0, 4):]
    # A malformed second escape must keep its own failure position.
    for _ in range(11000):
        raw = '"'
        for _ in range(rng.randint(1, 6)):
            raw += rng.choice(["\\u1234", "\\uDE00", "\\uD800", "\\n", "\\uD800\\uDFFF", "a", "b", "ç",
                               "\\u04", "#\t", "\\x", "\\u+012", "\\u-023", "\\uFFFg", "\\uFFFF"])
        raw += rng.choice(["", " ", '"', '"\r', '"'])
        yield raw


def run(command, data):
    raw = subprocess.check_output(command, input=data, timeout=90)
    return [json.loads(row) for row in raw.splitlines()]


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode()


def check(binary, reference, source, expected):
    cases = list(dict.fromkeys(source))
    data = b"".join(encode(raw) + b"\n" for raw in cases)
    rows = run([binary, "--allow-files", "/", "--allow-env", "*", "--", "--workspace-arguments"], data)
    assert len(rows) == len(cases)
    if reference:
        wanted = run([reference], data)
        for raw, got, want in zip(cases, rows, wanted, strict=True):
            assert encode(got) == encode(want), (raw, got, want)
    digest = hashlib.sha256(data + encode(rows)).hexdigest()
    assert digest == expected, digest
    print(f"{len(cases)} workspace command argument streams passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_services")
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--extended", action="store_true")
    args = parser.parse_args()
    with TemporaryDirectory() as work:
        ref = None
        if args.reference_dir:
            ref = compile_adapter(args.reference_dir.resolve(), Path(work), "reference", REFERENCE, ["serde_json"])
        check(args.binary.resolve(), ref, arguments(),
              "860ae8799836d263f692b6105340bebccb3a55a8c8102cd348740749e19e0032")
        if args.extended:
            check(args.binary.resolve(), ref, extended(),
                  "7ca327fd93abdf30fe616905a347b987fcca4107fbbc1511f5a5eb515e918e0c")


if __name__ == "__main__":
    main()
