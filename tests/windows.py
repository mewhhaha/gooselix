#!/usr/bin/env python3
"""Replay Helix's prompt and window results without requiring Rust.

For a new reference revision, run --reference ../helix to compare each case
with the real editor before checking the digest of the complete result set.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import differential as d

EXPECTED = {
    "options": "52f987744c1e56b863d8e26b13d453d923cb5f63d31a7f55ea9d7c9f1027d66d",
    "windows": "8a08640ad75a36f153d78dbdc79b5181bf1e20db5163bc146417a47588e4fe5b",
}


def check(work, name, cases, oracle, fields):
    binary = ROOT / "build/test_cases"
    output = subprocess.check_output(
        [binary, "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work, input=d.wire(cases),
    )

    def project(state):
        return [state[field] for field in fields]

    rows = [project(json.loads(line)) for line in output.splitlines()]
    assert len(rows) == len(cases)
    if oracle:
        chunks = [cases[i:i + 80] for i in range(0, len(cases), 80)]
        with ThreadPoolExecutor(max_workers=3) as pool:
            groups = pool.map(lambda group: d.reference(oracle, group, work), chunks)
            reference = [row for group in groups for row in group]
        for case, got, ref in zip(cases, rows, reference, strict=True):
            assert "panic" not in ref, (case, ref)
            assert project(ref) == got, (case, ref, got)
    encoded = json.dumps(rows, separators=(",", ":"), ensure_ascii=False).encode()
    digest = hashlib.sha256(encoded).hexdigest()
    if oracle:
        print(f"Reference {name} digest: {digest}", flush=True)
    assert digest == EXPECTED[name], (name, digest, "Use --reference for a direct comparison")
    print(f"{len(rows)} {name} sessions passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--reference", type=Path)
    source.add_argument("--oracle", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = args.oracle.resolve() if args.oracle else None
        if args.reference:
            oracle = d.build(args.reference.resolve(), work)
        # Match the integration backend without inheriting desktop clipboard
        # providers, user grammars or a caller's workspace configuration.
        os.environ.clear()
        os.environ.update(HOME=tmp, PATH="/usr/bin:/bin", LANG="C.UTF-8")
        check(work, "options", list(d.commands()), oracle, (*d.FIELDS, "status"))
        check(work, "windows", list(d.window_sequences()), oracle,
              (*d.FIELDS, "status", "modified", "views", "buffers", "buffer_index"))


if __name__ == "__main__":
    main()
