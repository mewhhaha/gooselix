"""Compare both persistent-source matching paths with Helix's typed diagnostics."""

import argparse
from copy import deepcopy
from hashlib import sha256
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", ROOT / "build/test_services")).resolve()
EXPECTED = "a1eea63da81bf812e7ddaf155a4633055ff5eecc0f34bde628d3d50b34187079"
REFERENCE = r"""
use helix_lsp_types::Diagnostic;
use std::io::{self, BufRead};

fn sorted(raw: &str) -> Vec<Diagnostic> {
    let mut list: Vec<Diagnostic> = serde_json::from_str(raw).unwrap();
    list.sort_by_key(|d| (d.severity, d.range.start));
    list
}

fn main() {
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let (a, b) = line.split_once('\t').unwrap();
        let a = sorted(a);
        let b = sorted(b);
        let mut out = String::new();
        for name in ["rustc", "clippy", "lint", "", "a\0b", "\0"] {
            let from_source = |d: &&Diagnostic| d.source.as_deref() == Some(name);
            let unchanged = a.iter().filter(from_source).eq(b.iter().filter(from_source));
            out.push(if unchanged { '1' } else { '0' });
        }
        println!("{out}{out}");
    }
}
"""


def span(i):
    return {"start": {"line": i, "character": 0}, "end": {"line": i, "character": 4}}


def cases():
    simple = {"source": "rustc", "range": span(0), "message": "problem"}
    note = {"message": "earlier", "location": {"range": span(2), "uri": "file:///test.rs"}}
    desc = {"href": "https://example.org/help"}
    for field, variants in {
        "severity": [None, -(2**31), -1, 0, 1, 4, 2**31 - 1],
        "code": [None, 0, "0", "E500", -2],
        "codeDescription": [None, desc, {**desc, "unused": 7}, {"href": "https://example.org/other"}],
        "source": [None, "rustc", "", "clippy", "lint", "other", "a\0b", "\0", "a", "b"],
        "tags": [None, [], [1], [1, 2], [2, 1], [1, 1, 2], [-3]],
        "relatedInformation": [None, [], [note], [dict(reversed(note.items()))],
                               [{**note, "other": 1}], [note, note]],
        "data": [None, "abc", 1, 1.0, False, [], {}, [1, {"b": True, "a": []}],
                 [1, {"a": [], "b": True}], {"x": None}, {"a": None}, {"a": [1, 2]},
                 -(2**63), 2**63 - 1, 2**63, 2**63 + 1, 2**64 - 2, 2**64 - 1,
                 float(2**63), {"id": 2**64 - 2}, {"id": 2**64 - 1}],
    }.items():
        values = [simple] + [{**simple, field: value} for value in variants]
        for a in values:
            for b in values:
                yield [a], [b]

    for key in ["targetUri", "targetRange", "unrecognized"]:
        extended = {**note, "location": {**note["location"], key: "ignored"}}
        yield [{**simple, "relatedInformation": [note]}], [{**simple, "relatedInformation": [extended]}]
    nested = {"first": 0, "last": [False, {}, None]}
    reverse = dict(reversed(nested.items()))
    for _ in range(50):
        nested, reverse = [nested], [reverse]
    yield [{**simple, "data": nested}], [{**simple, "data": reverse}]
    fields = {f"key-{i}": [i, None, {"b": True, "a": []}] for i in range(4500)}
    yield [{**simple, "data": fields}], [{**simple, "data": dict(reversed(fields.items()))}]
    yield [{**simple, "data": fields}], [{**simple, "data": {**fields, "key-1025": [1]}}]

    rng = random.Random(52109)
    for i in range(2600):
        before = []
        for j in range(rng.randrange(1, 13)):
            item = {"source": rng.choice(["rustc", "clippy", "lint", "other", "", None, "a\0b", "\0"]),
                    "message": f"problem {j} 🪿\n", "range": span(rng.randrange(3)),
                    "data": {"j": j, "details": [{"item": i, "extra": None}]}}
            if rng.randrange(3):
                item["severity"] = rng.choice([-1, 0, 1, 2, 4])
            before.append(item)
        after = deepcopy(before)
        if i % 3:
            rng.shuffle(after)
        target = rng.choice(after)
        op = i % 8
        if op == 1:
            target["data"]["details"][0]["extra"] = True
        elif op == 2:
            target["severity"] = 0
        elif op == 3:
            after.pop()
        elif op == 4:
            after.append(deepcopy(target))
        elif op == 5:
            target["data"] = dict(reversed(target["data"].items()))
        elif op == 6:
            target["message"] += "!"
        elif op == 7:
            target["source"] = "clippy"
        yield before, after

    # Cross multiple input windows and keep tied positions in wire order.
    large = [{**simple, "message": str(i), "range": span(i % 41)} for i in range(3000)]
    yield large, sorted(large, key=lambda x: -x["range"]["start"]["line"])
    yield large, large[::-1]
    yield large, []
    yield [], large
    yield [], []


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps containing helix-lsp-types and serde_json")
    args = parser.parse_args()
    pairs = list(cases())
    wire = "".join(json.dumps(a) + "\t" + json.dumps(b, ensure_ascii=False, separators=(",", ":")) + "\n"
                   for a, b in pairs).encode()
    actual = subprocess.check_output(
        [SERVICES, "--allow-files", "/", "--allow-env", "*", "--", "--diagnostic-sources"],
        input=wire, timeout=60)
    assert len(actual.splitlines()) == len(pairs)
    if args.reference_dir:
        sys.path.insert(0, str(ROOT / "tests"))
        from core_reference import compile_adapter

        with tempfile.TemporaryDirectory() as d:
            binary = compile_adapter(args.reference_dir.resolve(), Path(d), "source_reference",
                                     REFERENCE, ["helix_lsp_types", "serde_json"])
            expected = subprocess.check_output([binary], input=wire, timeout=60)
        errors = [i for i, (a, b) in enumerate(zip(expected.splitlines(), actual.splitlines(), strict=True)) if a != b]
        for i in errors[:4]:
            print(i, repr(pairs[i])[:400], "Helix", expected.splitlines()[i], "Goose", actual.splitlines()[i])
        assert not errors, f"{len(errors)} of {len(pairs)} source comparisons differ"
    digest = sha256(actual).hexdigest()
    assert digest == EXPECTED, f"Source comparison digest {digest}. Use --reference-dir for details."
    print(f"{len(pairs)} diagnostic report pairs passed for six sources in both matching paths")


if __name__ == "__main__":
    main()
