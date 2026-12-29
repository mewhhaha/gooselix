#!/usr/bin/env python3
"""Compare Rust indentation against the fork's engine, using Helix's pinned test corpus."""

import argparse
import subprocess
from collections import defaultdict
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
PIN = "af382768cdaf89ff547dbd8f644a1bddd90e7c8f"
SRC = "helix-term/src"


def corpus(repo, tmp):
    if (repo / ".git").exists():
        files = subprocess.check_output(["git", "ls-tree", "-r", "--name-only", PIN, SRC], cwd=repo)
        for file in files.decode().splitlines():
            dest = tmp / file
            dest.parent.mkdir(parents=True, exist_ok=True)
            data = subprocess.check_output(["git", "cat-file", "blob", f"{PIN}:{file}"], cwd=repo)
            dest.write_bytes(data)
        return tmp / SRC
    return repo / SRC


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", type=Path, help=f"Helix checkout with full history or unpacked {PIN} source")
    args = parser.parse_args()
    subprocess.run(["make", "build/test_core_indent"], cwd=ROOT, check=True)
    with TemporaryDirectory() as tmp:
        base = corpus(args.repo.resolve(), Path(tmp))
        # As in helix-core/tests/indent.rs, health.rs is mostly unsupported macro bodies.
        source = sorted(p for p in base.rglob("*.rs") if p.name != "health.rs")
        assert len(source) == 31, f"Expected 31 Rust source files at {base}"
        run = subprocess.run(
            [ROOT / "build/test_core_indent", "--allow-files", "/", "--allow-env", "*", "--", *source],
            check=True,
            cwd=ROOT,
            stdout=subprocess.PIPE,
        )
        seen = 0
        actual = defaultdict(dict)
        for line in run.stdout.decode(errors="replace").splitlines():
            if line.startswith("checked\t"):
                seen += int(line.split("\t")[1])
                continue
            name, number, before, suggested, _ = line.split("\t", 4)
            assert suggested != before, line
            actual[str(Path(name).relative_to(base))][int(number)] = int(suggested)
        expected = {}
        for line in (ROOT / "tests/core_indent.txt").read_text().splitlines():
            name, *overrides = line.split()
            expected[name] = dict(tuple(map(int, item.split("="))) for item in overrides)
        for name in sorted(actual.keys() | expected.keys()):
            old, new = expected.get(name, {}), actual[name]
            for row in sorted(old.keys() | new.keys()):
                assert old.get(row) == new.get(row), f"{name}:{row} expected {old.get(row)} got {new.get(row)}"
        assert seen == 18752
        print(f"{seen} Rust line indents match mewhhaha/helix")


if __name__ == "__main__":
    main()
