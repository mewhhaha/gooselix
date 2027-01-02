#!/usr/bin/env python3
"""Compare TOML loading and merging with helix_term::config::Config::load.

Run without Rust using the pinned reference digests, or compare each
result directly with the source libraries using --reference-dir.
"""

import argparse
import hashlib
import json
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

import configuration_cases as samples
from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
DEFAULTS = json.loads((ROOT / "tests/configuration_defaults.json").read_text())
REFERENCE = r"""
use helix_term::config::{Config,ConfigLoadError};
use std::io::{self,BufRead};

fn editor(user: &String, workspace: Option<String>) -> Result<String,ConfigLoadError> {
    let global = Config::load(Ok(user), Err(ConfigLoadError::default()))?;
    let result = if let Some(local) = workspace {
        let mut merged = Config::load(Ok(user), Ok(local))?;
        // Config::load_default keeps workspace trust in global scope.
        merged.editor.workspace_trust = global.editor.workspace_trust;
        merged
    } else { global };
    Ok(serde_json::to_string(&result.editor).unwrap())
}

fn main() {
    for line in io::stdin().lock().lines() {
        let (user, workspace): (String,Option<String>) = serde_json::from_str(&line.unwrap()).unwrap();
        match editor(&user,workspace) {
            Ok(out) => println!("{out}"),
            Err(_) => println!("null"),
        }
    }
}
"""

# Digests cover the two source documents, the acceptance decision and
# the whole serialized editor configuration. Sort map keys but preserve
# the order of every list, including concatenated workspace settings.
SUITES = {
    "settings": (
        lambda: samples.settings(DEFAULTS),
        "3888063dd3cb59797b0b169ba581e73733181741c988e995ba4e982146801a70",
    ),
    "strings": (samples.strings, "2a870b8e6001daa8e6d53e63a6c0eb068f6340817c68f2ab1ddcb47664aeda8b"),
    "lists": (samples.lists, "c60f653a8c12de47baa05ba88e6bd379fe05559b526842ac472e4a34d62316f6"),
    "nested": (samples.nested, "58ca2cb47026838330831f63ac3db37e937b4b3452a58c210916fb7c41f46de1"),
    "spacing": (samples.spacing, "bbd7324d1fa628a2e7ac507aaa8eef541f7b16cab69eb319810be63bb2fba042"),
    "clipboard": (samples.clipboard, "4c116ebc4cf6e5139767a99cf55b7ead87927d874c743d6057e1903f566a4747"),
    "enums": (samples.enums, "cf13f2298830747768ecac2eebc9036ec38bbb943d2feb89ec0a81bdf594ab28"),
}


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def run(command, data, count):
    # Automatic clipboard and terminal defaults depend on PATH, TMUX and
    # display variables. Keep them independent of the invoking desktop.
    output = subprocess.check_output(
        command, input=data, timeout=60, env={"PATH": "/nonexistent", "HOME": "/nonexistent"}
    )
    lines = output.splitlines()
    assert len(lines) == count, (command, len(lines), count)
    return lines


def check(suite, binary, reference):
    generate, pinned = SUITES[suite]
    cases = list(generate())
    requests = [canonical([user, local]) + b"\n" for _, user, local in cases]
    data = b"".join(requests)
    actual = run([binary, "--allow-env", "*", "--"], data, len(cases))
    if suite == "settings":
        assert canonical(json.loads(actual[0])) == canonical(DEFAULTS), "editor defaults changed"
    expected = run([reference], data, len(cases)) if reference else None
    digest = hashlib.sha256()
    for i, (row, raw) in enumerate(zip(requests, actual, strict=True)):
        value = canonical(json.loads(raw))
        if expected is not None:
            want = canonical(json.loads(expected[i]))
            if value != want:
                raise AssertionError(
                    f"{suite} case {i} {cases[i]!r}\nHelix {want.decode()}\ngoose-helix {value.decode()}"
                )
        digest.update(row)
        digest.update(value + b"\n")
    result = digest.hexdigest()
    if reference:
        print(f"Reference {suite} digest {result}")
    assert result == pinned, f"{suite} changed ({result}). Check with --reference-dir."
    print(f"{len(cases)} configuration {suite} cases passed")
    return len(cases)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_config")
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps for helix_term and serde_json")
    parser.add_argument("--suite", choices=SUITES)
    args = parser.parse_args()
    with TemporaryDirectory() as work:
        ref = None
        if args.reference_dir:
            ref = compile_adapter(
                args.reference_dir.resolve(),
                Path(work),
                "reference",
                REFERENCE,
                ["helix_term", "serde_json"],
            )
        names = [args.suite] if args.suite else SUITES
        count = sum(check(name, args.binary.resolve(), ref) for name in names)
        print(f"{count} startup configuration comparisons passed")


if __name__ == "__main__":
    main()
