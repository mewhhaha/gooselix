"""Compare DAP argument substitution with the original Helix template functions."""

import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import subprocess
import tempfile

from cli import EXE
from core_reference import compile_adapter

SERVICES = Path(os.environ.get("GOOSE_HELIX_TEST_SERVICES", EXE.parent / "test_services")).absolute()

IMPORTS = """
use helix_core::syntax::config::{DebugConfigCompletion, DebugTemplate};
use serde_json::{to_value, Value};
use std::io::{self, BufRead};
"""
DRIVER = r"""
fn main() {
    for line in io::stdin().lock().lines() {
        let case: Value = serde_json::from_str(&line.unwrap()).unwrap();
        let template: DebugTemplate = serde_json::from_value(case["template"].clone()).unwrap();
        let values = case["params"].as_array().unwrap().iter()
            .map(|s| std::borrow::Cow::Borrowed(s.as_str().unwrap())).collect::<Vec<_>>();
        let params = prepare_dap_params(&template, &values);
        let mut result = Value::Object(template.args.iter()
            .map(|(key,value)| (key.clone(), map_value(value, &params))).collect());
        result["cwd"] = to_value(std::env::current_dir().unwrap()).unwrap();
        println!("{result}");
    }
}
"""


def adapter(helix, deps, tmp):
    module = (helix / "helix-term/src/commands/dap.rs").read_text()
    functions = module[module.index("fn prepare_dap_params("):module.index("pub fn dap_launch(")]
    return compile_adapter(deps, tmp, "templates", IMPORTS + functions + DRIVER, ["helix_core", "serde_json"])


def template(args, params, completion=()):
    return {"template": {"name": "trial", "completion": completion, "request": "launch", "args": args},
            "params": params}


def values():
    strings = ["0", "00", "+0", "-0", "1", "01", " 1", "1 ", "0x45", "０", "true", "3e4", "1.0", "1_2",
               "", "+", "1\n", "a'b", "\\", "{1}", "{2}", "{0}", "{00}", "{3}{1}", "}{", "ß", "\t", "1" * 50]
    for width in (31, 32, 63, 64):
        for delta in (-1, 0, 1):
            for prefix in ("", "-", "+", "000"):
                strings.append(prefix + str((1 << width) + delta))
    for arg, next_arg in itertools.product(strings, ["abc", "012", "{2}", "00", "-0", ""]):
        yield template({"path": "{0}", "cwd": "ignored", "numbers": ["{1}", "0{0}", "+{0}", "1{0}2", "-0"],
                        "nested": [True, False, None, 12, {"source": "-{0}", "next": "{2}"}],
                        "mixed": ["foo{0}bar", "a{1}{0}", "{2}{0}{1}", "{{0}}", "{01}", "{00}"]},
                       [arg, next_arg, "fin"])


def placeholders():
    tokens = ["", "{}", "{0}", "{1}", "{2}", "{3}", "{10}", "{11}", "{12}", "{+2}", "{0000}", "{-1}",
              "{{1}", "0}", "{", "{1", "}}", "{1}{2}", "{0}{0}", "{0xff}", "{18446744073709551616}"]
    for a, b in itertools.product(tokens, repeat=2):
        for count in (0, 1, 3, 12):
            params = ["{1}", "v{10}", "{01}", "x", "5", "", "7", "{9}", "up", "{8}", "{0}", "ok"][:count]
            yield template({"single": a + b, "many": [a, b, b + a, a + " {2} " + b],
                            "map": {"{0}": "{0}" + a + b, "{1}": a + b + "{1}"}}, params)


def nested():
    for depth in (1, 8, 63, 64, 65, 80, 96, 110):
        item = "{0}"
        for i in range(depth):
            item = {"{1}": item} if i % 2 else [item]
        yield template({"payload": item}, ["{1}", "18446744073709551615"])


def paths():
    names = ["", ".", "..", "lib", "lib/source", "./lib/source", "lib/missing", "lib/../lib/source",
             "alias", "linked", "linked/../source", "lib/file link", "missing/../lib", "dangling",
             "invalid", "lib/source/..", "lib/sub/.", "lib/sub/../file link", "lib/我", "lib/x'y", "linkdir/",
             "doubled", "absent", "007", "file:///nowhere", "loop"]
    for name in names:
        for mode in ("filename", "directory", "other", None):
            option = {"name": "binary", "completion": mode}
            for spec in ([option], [mode or "path"], [option, option], ["plain", option]):
                yield template({"binary": "{0}", "other": "{1}", "prefix": "--bin={0}", "list": ["{0}", "{1}"]},
                               [name, name], spec)


def fixture(root):
    (root / "lib/sub").mkdir(parents=True)
    for name in ("source", "我", "x'y", os.fsdecode(b"bad-\xff")):
        (root / "lib" / name).touch()
    (root / "007").touch()
    for link, target in [("lib/file link", "source"), ("alias", "lib/sub/../source"), ("linked", "lib/sub"),
                         ("linkdir", "lib"), ("doubled", "linkdir/file link"), ("dangling", "not-here"),
                         ("invalid", os.fsdecode(b"lib/bad-\xff")), ("loop", "loop")]:
        (root / link).symlink_to(target)


CASES = {
    "values": (values, "31e5653bb7e639e48e9f9ba173a666726d66a3622369c738147aa941d83ee387"),
    "placeholders": (placeholders, "e098edb75067ad5270db64e13856faf6bb7bc7a952cadaa7fabc2e614f82792a"),
    "paths": (paths, "1e1dd5944a5aeb9e875502cfec9a4a0d29c3df52da3f9194cae3e9d4fa6db14b"),
    "nested": (nested, "f54c5c11b94f28d7233d8a66b4be5b7c8b19d3ecf48381790cdc567ac6f3849c"),
}


def run(args, cwd, payload):
    result = subprocess.run(args, cwd=cwd, input=payload, capture_output=True, timeout=60)
    if result.returncode:
        raise RuntimeError((args, result.stderr[-500:], result.stdout[-500:]))
    return [json.loads(row) for row in result.stdout.splitlines()]


def digest(rows, root):
    rendered = json.dumps(rows, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(rendered.replace(str(root), "$DIR").replace(str(root.parent), "$PARENT").encode()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helix", type=Path, help="read helix-term/src/commands/dap.rs from this checkout")
    parser.add_argument("--reference-dir", type=Path, help="compiled Helix directory ending in debug/deps")
    args = parser.parse_args()
    if bool(args.helix) != bool(args.reference_dir):
        parser.error("--helix and --reference-dir must be used together")
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp).resolve()
        root = base / "demo"
        fixture(root)
        reference = adapter(args.helix, args.reference_dir.resolve(), base) if args.helix else None
        for name, (generate, expected) in CASES.items():
            cases = list(generate())
            payload = b"".join((json.dumps(case, ensure_ascii=False) + "\n").encode() for case in cases)
            got = run([SERVICES, "--allow-files", "/", "--allow-env", "*", "--", "--debug-templates"], root, payload)
            assert len(got) == len(cases), (name, len(got), len(cases))
            if reference:
                want = run([reference], root, payload)
                assert len(want) == len(cases)
                if got != want:
                    indices = [i for i in range(len(got)) if got[i] != want[i]]
                    i = indices[0]
                    raise AssertionError((name, len(indices), i, cases[i], got[i], want[i]))
            checksum = digest(got, root)
            assert checksum == expected, (name, checksum)
            print(f"{len(got)} debugger template comparisons passed ({name})")


if __name__ == "__main__":
    main()
