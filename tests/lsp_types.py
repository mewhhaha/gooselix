"""Round-trip LSP values, optionally through the fork's actual serde code."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import random
import subprocess
import tempfile

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = "7d5d983f7a7e9c4563f50f3b371a452eff69c672929a7a3db02e2952d05ce87e"
REFERENCE = r"""
use helix_lsp_types::*;
use std::io::{self, BufRead};
fn main() {
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let (name, value) = line.split_once('\t').unwrap();
        let answer = match name {
            TYPED_CASES
            _ => panic!("Unknown protocol type {name}"),
        };
        println!("{}", answer.unwrap_or_else(|| "!".to_owned()));
    }
}
"""


def semantic_cases():
    rng = random.Random(2336)
    tokens = "SemanticTokens"
    modes = ["", "PartialResult", "RangeResult", "Result", "Delta", "FullDeltaResult"]
    for raw in [None, [], {}, {"resultId": "id"}, {"data": [], "edits": []},
                {"data": [], "resultId": False, "edits": []},
                {"edits": [], "resultId": 5}, {"data": [0], "edits": [{"start": 1}]}]:
        for suffix in modes:
            yield tokens + suffix, raw
    for index in range(1200):
        values = [rng.randrange(2**32) for _ in range(5 * rng.randrange(7))]
        if index % 4 == 0:
            values.extend(range(index % 5))
        elif values and index % 4 == 1:
            values[rng.randrange(len(values))] = rng.choice([-1, 2**32, 2.0, False, None, "1", {}])
        elif index % 4 == 2:
            values = [0, 0, 2**32 - 1, 2**31, 0x80000001]
        obj = {"data": values, "ignored": True}
        if index % 7:
            obj["resultId"] = rng.choice([None, 42, False, "", 'λ\n"x"', "next"])
        for suffix in ["", "PartialResult", "RangeResult", "Result", "FullDeltaResult"]:
            yield tokens + suffix, obj
        edits = []
        for j in range(1 + index % 5):
            edit = {"start": rng.randrange(2**32), "deleteCount": rng.randrange(2**32)}
            if j == 0 and index % 13 == 0:
                edit[rng.choice(["start", "deleteCount"])] = rng.choice([2**32, None, -1, "0"])
            if j % 4 != 3:
                edit["data"] = [values, None, [], []][j % 4]
            edits.append(edit)
            yield tokens + "Edit", edit
        result = {"edits": edits}
        if "resultId" in obj:
            result["resultId"] = obj["resultId"]
        yield tokens + "Delta", result
        yield tokens + "FullDeltaResult", result
    yield tokens, {"resultId": "", "data": [1, 2, 3, 4, 5] * 4096}


def cases():
    yield from semantic_cases()


def reference(deps, pairs, wire):
    names = sorted({name for name, _ in pairs})
    branches = "\n".join(f'"{name}" => serde_json::from_str::<{name}>(value).ok()'
                         '.map(|t| serde_json::to_string(&t).unwrap()),' for name in names)
    with tempfile.TemporaryDirectory() as d:
        executable = compile_adapter(deps.resolve(), Path(d), "protocol_reference",
                                     REFERENCE.replace("TYPED_CASES", branches),
                                     ["helix_lsp_types", "serde_json"])
        return subprocess.check_output([executable], input=wire, timeout=60)


def normalized(raw):
    return [None if s == b"!" else json.dumps(json.loads(s), sort_keys=True,
                                              separators=(",", ":"), ensure_ascii=False)
            for s in raw.splitlines()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps from a Helix build")
    args = parser.parse_args()
    pairs = list(cases())
    wire = "".join(name + "\t" + json.dumps(obj, ensure_ascii=False) + "\n"
                   for name, obj in pairs).encode()
    binary = ROOT / "build/test_lsp_types"
    actual = normalized(subprocess.check_output(
        [binary, "--allow-files", "/", "--allow-env", "*", "--"], input=wire, timeout=60))
    assert len(actual) == len(pairs)
    if args.reference_dir:
        expected = normalized(reference(args.reference_dir, pairs, wire))
        errors = [i for i, (a, b) in enumerate(zip(expected, actual, strict=True)) if a != b]
        for i in errors[:5]:
            print(i, repr(pairs[i])[:400], "Helix", str(expected[i])[:250],
                  "Goose", str(actual[i])[:250])
        assert not errors, f"{len(errors)} of {len(pairs)} cases differ"
    digest = sha256(json.dumps(actual).encode()).hexdigest()
    assert digest == EXPECTED, f"Protocol digest {digest}. Use --reference-dir for details."
    print(f"{len(pairs)} LSP type round trips and malformed input checks passed")


if __name__ == "__main__":
    main()
