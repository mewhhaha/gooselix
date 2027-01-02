#!/usr/bin/env python3
"""Compare query text before compilation with helix_core::syntax::read_query."""
import argparse
import hashlib
import itertools
import os
from pathlib import Path
import struct
import subprocess
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "ded2966790428fe649aea7dc94534232677d40beb348bc9b9253616fad69819b"
RUST = r"""
use std::io::{self, BufRead, Write};

fn main() {
    let mut out = io::BufWriter::new(io::stdout().lock());
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let (lang, kind) = line.split_once('\t').unwrap();
        let query = helix_core::syntax::read_query(lang, &format!("{kind}.scm"));
        out.write_all(&(query.len() as u32).to_le_bytes()).unwrap();
        out.write_all(query.as_bytes()).unwrap();
    }
}
"""


def extra_queries():
    yield "qa", b"A"
    yield "qb", b"B\n"
    yield "qc", b"; inherits: qa,qb\nC\r\n"
    yield "qd", b"before\n ; inherits: qa\nmiddle; inherits: qc,qa\nafter"
    yield "_ex", "á\n; inherits: qc\n🌱".encode()
    yield "broken_query", b"(id) @name\n\xff"
    yield "wide_query", b"; inherits: " + b",".join([b"qa", b"qb"] * 100)
    yield "mixed_query", b"; inherits: qa,broken_query,qc\n"
    yield "zero", b"before\x00after"
    yield "empty_query", b""
    yield "space_query", b" \t\r\n "
    variants = itertools.product(
        (";", ";;; ", " ;;\t", ";; \n", "; ; ", "left;"),
        ("inherits: ", "inherits", "inherits   :", "inherits\n:\u3000", "inheriting "),
        ("qa", "qa,qb", "qc,,qa", "qa, qb", "qd", "qa2", "_ex", "missing_query", "(qa)", "QA"),
        ("", "\r\n  (id) @variable", "\n; inherits: qb\n"),
    )
    for n, parts in enumerate(variants):
        yield f"query test {n}", "".join(parts).encode()


def invoke(command, cases, root, runtime, override=None):
    env = dict(os.environ, HOME=str(root), XDG_CONFIG_HOME=str(root / "config"),
               GOOSE_HELIX_RUNTIME=str(override or runtime), HELIX_RUNTIME=str(runtime))
    data = "".join(f"{lang}\t{kind}\n" for lang, kind in cases).encode()
    raw = subprocess.check_output(command, input=data, env=env, cwd=root, timeout=60)
    outputs = []
    pos = 0
    for _ in cases:
        size, = struct.unpack_from("<I", raw, pos)
        pos += 4
        outputs.append(raw[pos:pos + size])
        pos += size
    assert pos == len(raw)
    return outputs


def digest(cases, values):
    h = hashlib.sha256()
    for (lang, kind), value in zip(cases, values, strict=True):
        h.update(f"{lang}/{kind}\0".encode())
        h.update(struct.pack("<I", len(value)))
        h.update(value)
    return h.hexdigest()


def compare(cases, values, expected):
    differences = [i for i in range(len(cases)) if values[i] != expected[i]]
    if differences:
        for i in differences[:5]:
            print(cases[i], "expected", expected[i][:80], "got", values[i][:80])
        raise AssertionError(f"{len(differences)}/{len(cases)} expanded queries differ")


def layered_queries(command, reference, root, runtime):
    # Outside the primary runtime, each included language has its own
    # precedence lookup. A present empty file suppresses the lower copy.
    overrides = root / "overrides"
    config = root / "config"

    def write(base, lang, body):
        path = base / "queries" / lang / "highlights.scm"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(body)

    write(runtime, "from_base", b"BASE")
    write(runtime, "from_user", b"shadowed")
    user = config / "helix/runtime"
    write(user, "from_user", b"USER; inherits: from_base")
    write(user, "empty_override", b"")
    write(runtime, "empty_override", b"shadowed")
    write(runtime, "chain", b"chain; inherits: from_user,empty_override")
    case = [("chain", "highlights")]
    initial = invoke(command, case, root, runtime, overrides)
    assert initial == [b"chain\nUSER\nBASE\n\n\n\n"], initial
    if reference:
        compare(case, initial, invoke([reference], case, root, runtime, overrides))
    # Both absolute directory links and a linked query file must retain
    # their position in the search order.
    target = root / "linked-runtime"
    user.rename(target)
    user.symlink_to(target)
    body = target / "queries/from_user/highlights.scm"
    body.rename(root / "linked.scm")
    body.symlink_to(root / "linked.scm")
    linked = invoke(command, case, root, runtime, overrides)
    assert linked == initial, linked
    if reference:
        compare(case, linked, invoke([reference], case, root, runtime, overrides))
    write(config / "goose-helix/runtime", "from_base", b"CUSTOM")
    assert invoke(command, case, root, runtime, overrides) == [b"chain\nUSER\nCUSTOM\n\n\n\n"]
    write(overrides, "from_user", b"EXPLICIT")
    assert invoke(command, case, root, runtime, overrides) == [b"chain\nEXPLICIT\n\n\n"]
    write(overrides, "chain", b"")
    assert invoke(command, case, root, runtime, overrides) == [b""]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_tree_sitter")
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps containing the built helix_core")
    args = parser.parse_args()
    command = [args.binary.resolve(), "--allow-files", "/", "--allow-env", "*", "--", "queries"]
    with TemporaryDirectory() as work:
        root = Path(work)
        runtime = root / "runtime"
        queries = runtime / "queries"
        queries.mkdir(parents=True)
        for folder in (ROOT / "runtime/queries").iterdir():
            (queries / folder.name).symlink_to(folder)
        cases = sorted((file.parent.name, file.stem) for file in queries.glob("*/*.scm"))
        embedded = invoke(command, cases, root, root / "empty")
        count = len(cases)
        for lang, data in extra_queries():
            (queries / lang).mkdir()
            (queries / lang / "highlights.scm").write_bytes(data)
            cases.append((lang, "highlights"))
        values = invoke(command, cases, root, runtime)
        reference = None
        if args.reference_dir:
            reference = compile_adapter(args.reference_dir.resolve(), root, "queries", RUST, ["helix_core"])
            expected = invoke([reference], cases, root, runtime)
            print("Helix query digest", digest(cases, expected))
            compare(cases, values, expected)
        compare(cases[:count], embedded, values[:count])
        result = digest(cases, values)
        assert result == DIGEST, f"Unexpected queries ({result}). Check with --reference-dir."
        # The Rust loader expands cyclic queries recursively. Test our
        # bounded handling separately, without sending cycles to it.
        for lang, other in [("cycle_a", "cycle_b"), ("cycle_b", "cycle_a")]:
            (queries / lang).mkdir()
            (queries / lang / "highlights.scm").write_text(f"; inherits: {other}\n{lang}")
        cycle, = invoke(command, [("cycle_a", "highlights")], root, runtime)
        assert cycle.count(b"cycle_a") == cycle.count(b"cycle_b") == 1
        layered_queries(command, reference, root, runtime)
        print(f"{count} embedded, {count} runtime and {len(cases) - count} custom queries passed")


if __name__ == "__main__":
    main()
