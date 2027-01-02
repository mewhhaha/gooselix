"""Exercise Helix's search commands on directed, multilingual selections.

windows.py replays the generated sessions. Run this file for searches in
documents where the pinned Rust engine loses a match.
"""

import argparse
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import differential as d
from unicode_editing import GROUPS, state

PATTERNS = [
    r'needle', r'a', r'aa', r'a{1,4}', r'a{1,4}?', r'a*|b', r'aa|a', r'a|aa', r'b|ab',
    r'[ab]+', r'[a-zA-Z]?', r'(?m)^|$', r'^', r'$', r'\b', r'\B', r'^.+$', r'^$',
    r'\w+', r'\w+?', r'\S*', r'\s+', r'a\d*', r'\p{M}+', r'\pL+', r'α|e\p{M}*|🇵🇱',
    r'e', r'e\p{M}*', r'🇦', r'👩', r'💻', r'\p{RI}', r'\p{Greek}', r'\x{200d}',
    r'.', r'.+', r'.*', r'...', r'.{1,4}', r'(?s).', r'(?s).{1,4}', r'(?s).*?',
    r'\n', r'\r', r'\r?\n', r'\n+', r'[^\n]*', r'(?:a|b)*a', r'(?i)ss|ß', r'(?-i)A',
    r'a.*b', r'a.*?b', r'(?:ab|ac)(A?)', r'(\pL+)(\d*)', r'[1230a]+', r'\s', r'^[^X]+',
    r'(?:.)?', r'(?m)^\w+|\W', r'\b\w+\b', r'\b\w*', r'(a+)?b', r'(?s)(\n|.){2}', r'\d+', r'\W+',
]
DENSE = ("a", "a", "b", "a", "A", "A", "c", "a", "b", " ", "\t", "\r\n", "\n", "\n", "\n",
         "e\u0301", "e", "α", "α", "🇵🇱", "🇦🇺", "👩🏼‍💻", "👨‍👨‍👧‍👦", "♥️", "ß", "ẞ", "2")
ALPHABETS = GROUPS + [DENSE, DENSE]
# The first six texts come from commands/reverse_search.rs.
TEXTS = ["needle x needle\nneedle\n", "aaaaa b aaaaaaaaa\n", "baa baab aaaaaa\n", "abc\r\ndef\nabc\n",
         "αβ e\u0301 🇵🇱 α e\u0301\n", "aaaaa\n", "", "a", " \r\n\r\n\n", "a\n\n\n\n",
         "\r\n\n👩🏼‍💻e\u0301🇦🇺", "\n\n\n"]
NO_WRAP = ":set<space>search.wrap-around<space>false<ret>"
CASE = ":set<space>search.smart-case<space>false<ret>"


def search_commands(seed=60512, count=14400, filter_ranges=False):
    rng = random.Random(seed)
    for i in range(count):
        spec = state(rng, ALPHABETS)
        if i % 5 == 0:
            spec = dict(input=rng.choice(TEXTS), ranges=[[0, 0]], primary=0)
        prefix = rng.choice(["", "", "", NO_WRAP, CASE])
        pattern = rng.choice(PATTERNS)
        if filter_ranges:
            command = rng.choice(["s", "S", "K", "<A-K>", "%s", "%S", "%<A-s>K", "%<A-s><A-K>",
                                  "vS", "vs", "vK", "v<A-K>"])
        else:
            command = rng.choice(["/", "/", "?", "?", "v/", "v?"])
        move = rng.choice(["", "", "gg", "ge", "ge", "<A-;>", "v", "", "he", "jh", "l", "lh",
                           "iX<esc>u", "ix<esc>"])
        # Counts around 32 exercise the wrap-cycle shortcut.
        times = rng.choice(["", "2", "3", "4", "5", "8", "9", "11", "21", "31", "32", "47", "66"])
        direction = rng.choice(["n", "N", "N", "N"])
        suffix = rng.choice(["", "", "", "", "v3N", "4n", "nnNN", "NNnN", "n", "N", "u", "<esc>"])
        follow = move + times + direction + suffix
        if filter_ranges:
            follow = rng.choice(["", "", "", "", "", follow, "cX<esc>u", "n", "zN", "v2n", "s<ret>",
                                 "N", "3N", "C", "<A-;>"])
        yield dict(spec, keys=prefix + command + pattern + "<ret>" + follow)


def search_selections():
    yield from search_commands(733239, 13200, True)


PREVIEW_TEXTS = [
    "a😀alpha light\r\n" * 75 + "Tail\r\n", "a" * 1024 + "x\n", "x\n" * 512 + "a",
    "cat bat sat\n" * 144 + "alpha\n", ("a🌍a\ne\u0301 a b\n" * 99) + "xyz",
    "猫" * 550 + "ABC猫xy\n", "ab\n" * 1470 + "XY\n", "head\n" + "aa end\n" * 306,
]


def selection_previews():
    # The first update matches hundreds of positions, then the user edits,
    # reads or cancels that result while typing a second expression.
    prompts = [
        "a", ".", "a<left>", ".<home><right>", ".<backspace>", ".<C-s>", "a<C-s><ret>",
        ".<C-r>.<ret>", ".<C-r>#<ret>", ".<up>", ".<down>", ".<C-a><C-k>", ".<esc>",
        ".<backspace><ret>", ".x<ret>", ".x<ret><C-o>", ".<C-r>.<C-b><del><ret>",
        r"\A.|.\n\z<ret>", ".+<ret>", ".b<ret>H", "a.<ret>M", ".x<ret>L", ".x<ret>iQ<esc>u",
        ".<tab><ret>", ".<C-h>ab<ret>", ".<C-u>q<ret>", ".x<esc>L", "a<backspace>.<C-s><ret>",
    ]
    for text in PREVIEW_TEXTS:
        for command in ["%s", "%S", "%<A-;>s", "%<A-;>S", "%<A-s>K", "%<A-s><A-K>"]:
            for prompt in prompts:
                yield dict(input=text, ranges=[[0, 0]], primary=0, keys=command + prompt)


def motion_previews():
    prompts = [
        ".", ".<left>", r"\A.|.\n\z", r"\A.|.\n\z<ret>", r"\A.|.\n\z<ret>NN", "xy<ret>",
        ".<backspace>", ".<C-s>", "a<C-s><ret>", ".<C-r>.<ret>", ".<C-r>#<ret>",
        ".<up>", ".<C-a><C-k>", ".<esc>", ".<backspace><ret>", ".x<ret>", ".x<ret><C-o>",
        ".+<ret>N", ".b<ret>H", "a.<ret>M", ".x<ret>L", ".x<ret>iQ<esc>u", "a<backspace>.<C-s><ret>",
        r"(?s:a.*z)<ret>", r"[a-z]{3}<ret>nN", r".*\n<ret>nn", ".x<esc>L", "a.<C-r>.<ret>",
    ]
    for text in PREVIEW_TEXTS:
        for command in ["/", "?", "ge/", "ge?", "v?", "gev?", NO_WRAP + "?", NO_WRAP + "ge/"]:
            for prompt in prompts:
                yield dict(input=text, ranges=[[0, 0]], primary=0, keys=command + prompt)


def open_regex_prompts(seed=38417, count=16384):
    rng = random.Random(seed)
    for i in range(count):
        spec = state(rng, ALPHABETS)
        command = rng.choice(["s", "S", "K", "<A-K>", "%s", "%S", "%<A-s>K", "%<A-s><A-K>",
                              "vS", "vs", "vK", "v<A-K>"])
        pattern = rng.choice(PATTERNS)
        # A non-editing final key leaves the preview visible. It also
        # forces the driver to finish any outstanding scan before return.
        yield dict(spec, keys=command + pattern + "<left>")


# core_branch_search.py explains both defects. The first document loses the
# match crossing a chunk boundary while iterating over all matches. A new
# search from the preceding match still finds it. The third and later ones
# lose the span with the given index if a later match follows it.
LOSSY = [
    (r"HTTP|https?://", "_" * 699 + "HTTP https://" + "_" * 700, [(699, 703), (704, 712)], 1),
    (r"HTTP|https?://", "_" * 720 + "HTTP https://" + "_" * 700, [(720, 724), (725, 733)], None),
    (r"((?:ab|ac)(A?))*a", "-abA\na-", [(1, 2), (5, 6)], 0),
    (r"(?s)(?:a.{0,2})*([ab]+)", "-a私私私a-", [(1, 2), (11, 12)], 0),
    (r"(?:abc)*a", "-abca abc a-", [(1, 5), (6, 7), (10, 11)], 1),
]
# Keys before the search and the number of bytes they add at the start.
EDITS = [("", 0), ("i__<esc>", 2), ("i__<esc>u", 0), ("i__<esc>uU", 2), ("i<ret><esc>", 1)]


def boundary_sessions():
    """Yield each session with its selections in goose-helix and in the reference."""
    for pattern, text, spans, lost in LOSSY:
        crossing = pattern.startswith("HTTP")
        for edit, added in EDITS:
            want = [[a + added, b + added] for a, b in spans]
            kept = [span for i, span in enumerate(want) if i != lost]
            first = want if crossing else kept
            for command, found, reference in [
                ("%s{}<ret>", want, kept),
                ("gg/{}<ret>", want[:1], first[:1]),
                ("gg/{}<ret>n", want[1:2], first[1:2] or first),
                ("gegl?{}<ret>", want[-1:], kept[-1:]),
                # The search ends before the match that hides the lost one.
                ("gegl?{}<ret>N", want[-2:-1], kept[-1:] if crossing and lost else want[-2:-1]),
            ]:
                keys = edit + command.format(pattern)
                yield dict(input=text, ranges=[[0, 0]], primary=0, keys=keys), found, reference


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="Checkout of mewhhaha/helix")
    args = parser.parse_args()
    cases, expected, lossy = zip(*boundary_sessions())
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = d.build(args.reference.resolve(), work) if args.reference else None
        os.environ["HOME"] = tmp
        output = subprocess.check_output(
            [ROOT / "build/test_cases", "--allow-files", "/", "--allow-env", "*", "--"],
            cwd=work, input=d.wire(cases),
        )
        rows = [json.loads(line) for line in output.splitlines()]
        for case, got, want in zip(cases, rows, expected, strict=True):
            assert got["selections"] == want and not got["error"], (case["keys"], got["selections"], want)
        if oracle:
            for case, got, want in zip(cases, d.reference(oracle, list(cases), work), lossy, strict=True):
                assert got["selections"] == want, (case["keys"], got["selections"], want)
    print(f"{len(cases)} searches around matches lost by the reference passed")


if __name__ == "__main__":
    main()
