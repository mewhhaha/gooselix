"""Round-trip DAP records and method bodies with the fork's serde types."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use helix_dap_types::{*, events, requests};
use std::io::{self, BufRead};
fn main() {
    for row in io::stdin().lock().lines() {
        let row = row.unwrap();
        let (kind, raw) = row.split_once('\t').unwrap();
        let input: serde_json::Value = serde_json::from_str(raw).unwrap();
        let result = match kind {
            TYPED_CASES
            "debug" => Ok(format!("{input:?}")),
            _ => panic!("missing type {kind}"),
        };
        println!("{}", result.unwrap_or_else(|error| format!("!{error}")));
    }
}
"""


def shapes():
    source = ROOT / "src/dap_types"
    data = (source / "records.goose").read_text()
    wire = {name: text for text, name in re.findall(r'\{ "(\w+)", ((?:Command|Event)\.\w+) \}', (source / "lib.goose").read_text())}
    fields = {"EMPTY": []}
    for name, body in re.findall(r"^let (\w+) = \[(.*?)\];$", data.split("let RECORDS")[0], re.S | re.M):
        fields[name] = [(key, tag, presence or "Required", many or "false") for key, tag, presence, many in
                        re.findall(r'Field \{ "(\w+)", Tag\.(\w+), (?:Presence\.(\w+), )?(?:(\w+)|\.\.) \}', body)]
    records = {}
    types = {"ThreadId": "ThreadId", "ConnectionType": "ConnectionType"}
    for kind, constant in re.findall(r'Record \{ Tag\.(\w+), "\w+", (\w+) \}', data):
        records[kind] = fields[constant]
        prefix = ("events::" if kind.endswith("Body") else "requests::"
                  if kind.endswith(("Arguments", "Response")) else "")
        types[kind] = prefix + kind
    methods = {}
    for fn, enum, key, member in [("body", "Event", "event", "Body"), ("argument", "Command", "args", "Arguments"),
                                  ("response", "Command", "reply", "Result")]:
        section = data.split(f"fn {fn}_type(", 1)[1].split("\n}", 1)[0]
        for name, tag in re.findall(r"(\w+) => \{ return Tag\.(\w+)", section):
            label = f"{key}:{wire[f'{enum}.{name}']}"
            methods[label] = tag
            qualified = f"events::{name} as events::Event" if key == "event" else f"requests::{name} as Request"
            types[label] = f"<{qualified}>::{member}"
    assert len(records) == 57 and sum(map(len, records.values())) == 243 and len(methods) == 58
    return records, methods, types


SAMPLE = dict(Text="sample 🐍\n", Path="sample 🐍\n", Boolean=True, ThreadId=-1, Signed32=-10, Unsigned=2**64 - 1, Byte=255,
              Unsigned64=2**64 - 1,
              Unsigned32=2**32 - 1, Environment={"HOME": "tmp", "DISPLAY": None}, ConnectionType="launch",
              ModuleId=-2, Json={"n": [2**64 - 1, None, "data"]}, Unit=None)
NUMBERS = [-2**63 - 1, -2**63, -2**31 - 1, -2**31, -1, 0, 1, 255, 256, 2**31 - 1, 2**31,
           2**32 - 1, 2**32, 2**63 - 1, 2**63, 2**64 - 1, 2**64]
EDGES = [None, False, True, "", "🦀\0", "attach", 1.0, {}, {"n": None}, {"x": 1}, [], [None], [1], [""]]
DEBUG = [1e100, 1e-7, 0.1, 1e15, 1e16, -0.0, "a\u0301 \u200b\x7f\\'\"\t", {"\u0301\n": [[], {}]}, [None, [True, {"b": 1, "a": "x"}]]]


def cases(records, methods):
    def sample(kind, positional=False, minimal=False, depth=0):
        if kind in SAMPLE:
            return SAMPLE[kind]
        obj = {}
        for key, tag, presence, many in records[kind]:
            if presence != "Required" and (minimal or depth >= 3):
                if positional:
                    obj[key] = None
                continue
            value = sample(tag, positional, minimal, depth + 1)
            obj[key] = [value] if many == "true" else value
        return list(obj.values()) if positional else obj

    for value in [*EDGES, *NUMBERS, *DEBUG, *[sample(name) for name in records]]:
        yield "debug", value
    for kind in ["ThreadId", "ConnectionType", *records, *methods]:
        tag = methods.get(kind, kind)
        for positional in (False, True):
            for minimal in (False, True):
                yield kind, sample(tag, positional, minimal)
        for value in [*EDGES, *NUMBERS]:
            yield kind, value
        if tag not in records:
            continue
        seq = sample(tag, True)
        yield kind, seq + [None]
        yield kind, seq[:-1]
        obj = sample(tag)
        yield kind, dict(obj, unknown=1)
        if kind not in records:
            continue
        for i, (key, field, presence, many) in enumerate(records[kind]):
            yield kind, {k: v for k, v in obj.items() if k != key}
            for value in [*EDGES, *NUMBERS]:
                yield kind, dict(obj, **{key: value})
                yield kind, seq[:i] + [value] + seq[i+1:]
                if many == "true":
                    yield kind, dict(obj, **{key: obj[key] + [value]})


def run(command, data):
    raw = subprocess.check_output(command, input=data, timeout=120)
    return [row.decode() for row in raw.split(b"\n")[:-1]]


def normal(row, kind):
    if kind == "debug" or row.startswith("!"):
        return row
    return json.dumps(json.loads(row), separators=(",", ":"), sort_keys=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_dap_types")
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps for helix_dap_types and serde_json")
    args = parser.parse_args()
    records, methods, types = shapes()
    pairs = list(cases(records, methods))
    data = "".join(name + "\t" + json.dumps(obj, ensure_ascii=False) + "\n" for name, obj in pairs).encode()
    def answers(command):
        return [normal(row, kind) for row, (kind, _) in zip(run(command, data), pairs, strict=True)]

    got = answers([args.binary, "--"])
    if args.reference_dir:
        branches = "\n".join(f'"{name}" => serde_json::from_value::<{ty}>(input)'
                             '.map(|t| serde_json::to_string(&t).unwrap()),' for name, ty in types.items())
        with tempfile.TemporaryDirectory() as work:
            exe = compile_adapter(args.reference_dir.resolve(), Path(work), "debug_types",
                                  REFERENCE.replace("TYPED_CASES", branches), ["helix_dap_types", "serde_json"])
            want = answers([exe])
        errors = [i for i, (a, b) in enumerate(zip(want, got, strict=True)) if a != b]
        for i in errors[:5]:
            print(i, repr(pairs[i])[:180], "Helix", str(want[i])[:180], "goose-helix", str(got[i])[:180])
        assert not errors, f"{len(errors)} of {len(pairs)} DAP cases differ"
    digest = hashlib.sha256(json.dumps(got).encode()).hexdigest()
    assert digest == "2a31ec7464e80e81b78904ebc0826e89777540b2bf75888777af04e992477a80", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} DAP record and method body comparisons passed")


if __name__ == "__main__":
    main()
