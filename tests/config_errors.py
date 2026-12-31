#!/usr/bin/env python3
"""Compare the explanation of rejected configuration files with Helix.

tests/config_errors.json holds the text that Helix prints before it offers to
continue with its defaults. Record it again, or add cases read from a file with
one source per line and a pilcrow for each line break, with
    tests/config_errors.py --record HELIX [--config FILE] [--languages FILE]
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
RECORDED = ROOT / "tests/config_errors.json"


def explain(command, name, source):
    with TemporaryDirectory() as work:
        config = Path(work, ".config/helix")
        config.mkdir(parents=True)
        (config / name).write_text(source)
        env = {"HOME": work, "PATH": "/usr/bin:/bin", "TERM": "dumb"}
        result = subprocess.run(command, cwd=work, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
        return result.stderr.decode()


def reference(binary, name, source):
    """Helix prints the problem, takes the end of input for ENTER and then fails to open a terminal."""
    text, asked, _ = explain([binary], name, source).partition("Press <ENTER>")
    return text.rstrip("\n") if asked else ""


def port(binary, name, source):
    text = explain([binary, "--strict", "--headless"], name, source)
    return text.removeprefix("gooselix: ").rstrip("\n")


def record(args, rows):
    for name in ("config", "languages"):
        if path := getattr(args, name):
            lines = path.read_text().split("\n")
            rows += [[name + ".toml", line.replace("¶", "\n"), ""] for line in lines if line]
    sources = dict.fromkeys((name, source) for name, source, _ in rows)
    with ThreadPoolExecutor(4) as pool:
        texts = pool.map(lambda case: reference(args.record, *case), sources)
        rows = [json.dumps([*case, text], ensure_ascii=False) for case, text in zip(sources, texts) if text]
    RECORDED.write_text("[\n" + ",\n".join(rows) + "\n]\n")
    print(f"Recorded {len(rows)} explanations, {len(sources) - len(rows)} sources are valid")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/gooselix")
    parser.add_argument("--record", type=Path, metavar="HELIX")
    parser.add_argument("--config", type=Path, help="new config.toml sources")
    parser.add_argument("--languages", type=Path, help="new languages.toml sources")
    args = parser.parse_args()
    rows = json.loads(RECORDED.read_text()) if RECORDED.exists() else []
    if args.record:
        record(args, rows)
        return
    with ThreadPoolExecutor(4) as pool:
        texts = pool.map(lambda row: port(args.binary.resolve(), *row[:2]), rows)
        wrong = 0
        for (name, source, expected), text in zip(rows, texts):
            if text != expected:
                wrong += 1
                print(f"{name}: {source!r}\nHelix {expected}\nGooselix {text}")
    assert wrong == 0, f"{wrong} of {len(rows)} explanations differ"
    print(f"{len(rows)} configuration explanations passed")


if __name__ == "__main__":
    main()
