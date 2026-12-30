#!/usr/bin/env python3
"""Replay multilingual edit sequences and optionally compare the Rust editor."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import differential as d

# Whole graphemes keep generated endpoints valid, including inside the
# Hangul syllable, regional indicator, and emoji sequences below.
GROUPS = [
    ("a", "b", "c", "d", " ", " ", " ", "\n", "\n", "\n", "\t", "\r\n", "a", "b", "a",
     "🎉", "न", "ß", "ẞ", "ø", "ξ", "İ", "e\u0301", "👩🏼‍💻", "🇦🇺", "👩‍👩‍👧‍👦", "♥️", "⚡",
     "가", "💡", "中", "→", "\u00a0", "！", "—", "あ", "形", "💣", "9", "0"),
    ("x", "Y", " ", " ", " ", "\n", "\t", "\r\n", "\r\n", "\n", "\t", ".", "!", "?", ":", ",",
     "#", "1", "3", "0", "f", "|", "+", "-", "_", "=", "(", ")", "[", "]", "{", "}", "\\",
     '"', "'", "(", ")", "<", ">", "`", "é", "ß", "💡", "👩‍💻", "ǅ", "中"),
    (" ", "\t", "\r\n", " ", "\r\n", "\n", " ", "\n", " ", "\t", "a", "a", "a", "b",
     ".", "-", "f", "0", "8", "3", "{", "}", "(", ")", "'", "#"),
]
TYPING = ("a", "b", "C", "é", "💡", "_", "中", "◌", "\u0301", "🇧", "👩🏿‍💻", "(", "[", "'", '"', ")",
          "]", "{", "}", "<space>", "<tab>", "<ret>", "<del>", "<backspace>", "<C-k>", "<C-u>", "<C-w>",
          "<A-d>", "<A-backspace>", "<left>", "<right>", "<home>", "<end>", "<up>", "<down>")

# The fork panics in graphemes.rs on eight backspace sequences. Exercise
# them separately for safe recovery. They never enter a reference digest.
SUITES = {
    "basic": (14000, 744613, set(), "c646df8adaeb0d362bbb414acd147afc5cc91c3119bcef6096e7550eb73b9e9d"),
    "insert": (19000, 56789, {82, 17369, 18325, 18874},
               "415ae93052c823f65e0ad5e8565a99e3248fa15bd794f5c86ac0ec27cbb152e1"),
    "mixed": (23000, 672106, {2029, 2693, 14917, 18423},
              "ec8d5067c62705c1590c15775f526d1367b09be9017760e6a81097e61135d427"),
}


def state(rng, groups=GROUPS):
    group = rng.choice(groups)
    graphemes = [rng.choice(group) for _ in range(rng.randint(1, 85))]
    offsets = [0]
    for g in graphemes:
        offsets.append(offsets[-1] + len(g.encode()))
    count = min(len(offsets) // 2, rng.choice([1, 1, 1, 2, 2, 3, 4, 5, 7]))
    pointers = sorted(rng.sample(offsets, 2 * count))
    ranges = []
    for i in range(count):
        a, b = pointers[i * 2:i * 2 + 2]
        if rng.random() < 0.45:
            b = a
        if rng.random() < 0.5:
            a, b = b, a
        ranges.append([a, b])
    return dict(input="".join(graphemes), ranges=ranges, primary=rng.randrange(count))


def sequences(name, count, seed):
    rng = random.Random(seed)
    for _ in range(count):
        case = state(rng)
        if name == "basic":
            keys = rng.choice(d.KEYS)
        elif name == "mixed":
            keys = "".join(rng.choices(d.ACTIONS, k=rng.randint(2, 10)))
        else:
            keys = rng.choice("ioaAOIc") + "".join(rng.choices(TYPING, k=rng.randint(1, 8)))
            keys += "<esc>" + rng.choice(["", "", "", ".", "u", "uU"])
        yield dict(case, keys=keys)


def run(cases, work):
    raw = subprocess.check_output(
        [ROOT / "build/test_cases", "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work, input=d.wire(cases), timeout=180,
    )
    result = [json.loads(row) for row in raw.splitlines()]
    assert len(result) == len(cases)
    return result


def fields(state):
    return [state[f] for f in d.EDITOR_FIELDS]


def recover(cases, work):
    if not cases:
        return
    flipped = [dict(case, keys=case["keys"] + "<A-;><A-;>") for case in cases]
    rows = run(cases + flipped, work)
    for case, got, again in zip(cases, rows[:len(cases)], rows[len(cases):], strict=True):
        assert got["mode"] == "normal" and not got["error"], (case, got)
        assert 0 <= got["index"] < len(got["selections"])
        data = got["text"].encode()
        end = 0
        for anchor, head in got["selections"]:
            assert end <= min(anchor, head) <= max(anchor, head) <= len(data)
            data[:anchor].decode()
            data[:head].decode()
            end = max(anchor, head)
        for key in ("text", "selections", "index"):
            assert got[key] == again[key], (case, got, again)


def compare(cases, rows, oracle, work):
    groups = [cases[i:i + 24] for i in range(0, len(cases), 24)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        for i, group in enumerate(pool.map(lambda chunk: d.reference(oracle, chunk, work), groups)):
            for j, result in enumerate(group):
                at = i * 24 + j
                case, got = cases[at], rows[at]
                if "panic" not in result and fields(result) == got:
                    continue
                # Helix orders search alternatives using a HashSet. Only
                # accept another order after observing all fields together.
                if "*" in case["keys"] and "panic" not in result:
                    retry = d.reference(oracle, [case] * 24, work)
                    if any("panic" not in row and fields(row) == got for row in retry):
                        print(f"Observed an alternative search order for {case['keys']}")
                        continue
                raise AssertionError((case, result, got))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--reference", type=Path, help="checkout of mewhhaha/helix")
    source.add_argument("--oracle", type=Path, help="prebuilt scripts/differential.py adapter")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = d.build(args.reference, work) if args.reference else args.oracle.resolve() if args.oracle else None
        for name, (count, seed, skip, expected) in SUITES.items():
            all_cases = list(sequences(name, count, seed))
            cases = [case for i, case in enumerate(all_cases) if i not in skip]
            recover([all_cases[i] for i in sorted(skip)], work)
            rows = [fields(row) for row in run(cases, work)]
            if oracle:
                compare(cases, rows, oracle, work)
            encoded = json.dumps(rows, separators=(",", ":"), ensure_ascii=False).encode()
            digest = hashlib.sha256(encoded).hexdigest()
            assert digest == expected, (name, digest)
            print(f"{len(rows)} multilingual {name} sessions and {len(skip)} recovery checks passed", flush=True)


if __name__ == "__main__":
    main()
