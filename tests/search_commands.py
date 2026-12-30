"""Exercise Helix's search commands on directed, multilingual selections."""

import random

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
