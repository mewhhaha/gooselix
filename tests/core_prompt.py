#!/usr/bin/env python3
"""Compare multicursor editing, regex searches and prompt input with Helix.

The default mode checks digests of the fork's results without Cargo or grammars.
Use --reference for a Helix checkout or --oracle to reuse its compiled adapter.
"""

import argparse
import json
import os
import random
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

from core_editor import ROOT, check, multi_ranges, positions

EXPECTED = {
    "multi_shift_macro": "136584fc2e53df0a65d1ad685ade17e7894286e7dcec995b26396cb7554052c2",
    "multi_mapped_sequence": "21d81c922428b0b1ce3d5272fa0b4c3108ec8135e184d780d8ae4c0483735e56",
    "multi_reentry_dot": "9e482c6b8b232b750f73e63103ea8e42a5a48504e804aa42dee2668f66aeed88",
    "multi_pending_history": "7af4ab4ad4619a27d936cb9a0c77e85e45893715634cbde1079b1dc29ddecd16",
    "multi_prompt_history": "1ed9bd93ca030ad86ba5e9561a22baa17c498a600efebcbebb3e30d465c932c9",
    "multi_line_dot": "88471382127ce0e6c888c665c021b2e943f401509c10caf761b5a6ea192e1085",
    "multi_tab_dot": "d07ac31f393cc60f56297086df3c8978d8f8f175e2181a48097744b9c3b4f405",
    "multi_indented_dot": "2c176a1a0c498286934ba32bbe0ef86d1bfcd980ed06ad1b659b9f60608db92a",
    "multi_spaced_tabs": "26c0f8c71aefbbc2d156eeb247bfba0e064d74a86a9bb00c7384b8a3667bc340",
    "multi_delete_dot": "01164a3136efebc4fc5f9307491979b0facd9de2c86bd3326b783c5f084e4f7e",
    "multi_plain_delete_dot": "cff6f03ddc70a3711c29c55e4dad27dd872029b5f0f81f2631951ef2aa16283d",
    "multi_mixed_endings": "7dd3390ec942c332f99d5df2b845efcfef3ba51439ec7c71d9b33e3cf73dc31d",
    "multi_dot_register": "70aa257d4c30f8a4c264723360616b58915e71f618a1f9e9cbc403dd956de416",
    "multi_mapped_register": "44170be453aba4a878490ed6099a865d7f5abcbf56739c8ff815d81f81331d63",
    "multi_register_macro": "444b36d8ae492a21eeb07fe4b455487d57ff6862bd5ad106d53c2cfecf50072e",
    "multi_pair_dot": "3de90be3b3f7451876db40ca650a703de1d8f226b91a824d3b2b1e67726bbae7",
    "multi_mapped_macro": "f9d290cac8efde93c50111ba5f11187fada678d2a922c12ed37a3c3bf690a6af",
    "multi_mapped_callbacks": "b808564eb4d721e48539345516d9e64f7b9c9114a0f98ce1797030963283dde1",
    "multi_dot": "741aea1be75755f3fd191e7bd02ccd4a23d7867d5d49c38997ddb53f8c3aff8e",
    "multi_movement_macro": "67403d8f62a1c7200e96f6e7fe7fb867bf60e42ed9bd2ac830eef99154c3f037",
    "multi_history": "0ab81024b7d787dc4a0ed8b7f464ea3629665368209de7d4612b169ff315bda8",
    "multi_interactive": "6fd4e6bd78fa19358755b6bbece4d5ac48b4bf421234928ff7379a53011dc4c8",
    "multi_pending": "d18e3ac94c3c73a589c7dbec58d6a9104639e37011f0457c445c0bc9f8e43559",
    "multi_pending_follow": "4ae2e2859bc708058ba77fab84ffdb861abe352e199e15465b462afde17498d7",
    "multi_macro": "5d303cca469e94c0c74bb31acea585ac39a692a1970478e2acaa8ba9a0df8cb2",
    "multi_repeat": "1fe17d5101321956107b0d17fc34da9e963cb7ba5b8eeb84ad2bc8df191cde8c",
    "multi_flag_edits": "7477042945a4aa2bfcdb51330b9bd6c2ebbf0fbc027d1bebbf3acfb2109ff019",
    "multi_flags": "0dca2ae5ab17fd8dfe2e0e17cc7a25a071d6f234dfe437c2d299cc97b6ce90f5",
    "multi_sticky": "b8c63b56433a77031db481348031ce8e374a02c2f5d57cae0f82f4cbde8ef50d",
    "multi_lines": "66fea9c77f0743e5de5ab23c42ec371c56a61ea8bc5ad25f937090c59c101487",
    "multi_reorder": "a7351fed88118a43573bd7430e513a0e543ebce3c53fc585524420084d205b5a",
    "multi_align": "8d0212def6a7e6ac8d11da7b961b27c723ab395d533a6e310f4655c4c0b9e31b",
    "selection_history": "80248382eb007a8a4619da84c8c59a92e250ba408d540d4a4533ec62029a7207",
    "copy_short_lines": "f77e72f901d39c51490853252992a14676f1a8934ec8f54d42a268171bf03afa",
    "multi_copy": "2472c04222a75286f43f54fca80ff8e764617df612fed4435b8b240524fbe67c",
    "multi_paste": "7a790d7b31d70b59cc515e0af6a48c18ccdad59e276801479648016f88c4f886",
    "search_cycles": "a27a7e9e659e46f6810d30908b5a4708dce6ae618111f24131b6c5abbc5023a4",
    "multi_search": "211c3cc8ab28b1bcc12d18d033c481be706efc7fd7a5e6723b9eea3037c43729",
    "multi_format": "1922c0273d866c72467cd135b0ea0f31d456d638b3e623e8081a2baa99586d87",
    "multi_transform": "7d0ae524586d9c6f571747d877a2206a1348b08b0e1bfebebe585484c424105e",
    "multi_objects": "56d58c9e35eb4cd024605bbed779f896efc3246a188b0fdf11daafa415f6dc58",
    "multi_delete": "1c602aad527bd302bfed0b569d3859b2f5b2d9af9e6997e7910dc7e7d426fdd2",
    "multi_motion": "63edd88075202fc727fbbf512fe7e2fc67c12a92bc58c306fadc3847cb991b6c",
    "multi_indent": "f798d04d0e15ffa2dfaac66d8259f7a5e3f03209e275273dce7fd64b48b6a9d0",
    "reverse_windows": "c989c59eb6abd158de93c1adf2ba59ec1c6c185628ba099d50265a50382642be",
    "multi_find": "275bc1a2ff8b1c89e616e2d1525bd41ac7a8d646c2df887f477c6f5402aea06d",
    "find": "a72aab14434776fc3ac850c78a5bcde412eadde445504ec84a22d9fcc99b2d5a",
    "viewport": "abe245151b6c9ba4617aa309270a732a87852ddff6c41f1e68d602d8d517da3e",
    "wrapped_search": "297ffe6f2ca4e3f4de0da5daf8016da81e55eb1eb4ae9faf4073d4f50384136a",
    "search": "a1357c672fb2ddef11d5323cb07ad62395f547dea70eb1cb2282e66ab341b922",
    "history": "a60d246f0f10ea86524f987fca39e5a5b49b5058aee912537cc3fa040db10161",
    "editing": "b0afc3641fb31cbc724b270eee9d47e8e8fb06a155915355710f981306f886fe",
    "empty_history": "8ba4816b87b0888a503ef433400fa7c18949858789a03908fe229dd80d3245ef",
    "clipboard": "b094ede9473e9379de8fcbba3b3bdf1bc45cf4fc227b5e918a75098af81b6652",
    "special": "8aec20c66d0d2b39557722209f1290018ba3a2805109d90c318028066327b65a",
    "registers": "794602e0a5ac844d2d78a5343abe42b85ac9f63921c7c656a6acdb66ea45889c",
}


def keyseq(text):
    return "".join({" ": "<space>", "<": "<lt>", ">": "<gt>"}.get(c, c) for c in text)


# fmt: off
DOCUMENTS = [
    "", "a", "b", "a\na\n", "aba abb c\nfoo aaa\n", "Aab A A B b a-b\n",
    "foo\nbar\nfoo", "foo bar\n \n", "a\r\nb\r\na\r\n", "Hi\nAA🍣\naabba\n",
    "HelloΚαλημέραΣςσÅabcdſxKk\n", "x 👨🏼‍💻 y\nz\n", "xxéé\nécafé\n",
    "أكله bbb foo αβ好\n", "a\n\nb\nc\n", "a\nb\rafoo\n", "a / 123 xx 1.1 true false\n",
]
PATTERNS = [
    "a", "A", ".", r"\w", r"\s", r"\pL+", r"\p{greek}", r"\b", r"\B", "^", "$",
    "(?m)^", "(?-m)^", "(?-m)$", "(?R)$", "(?R)^", "(?s).*", "(?s).+?", r"\A", r"\z",
    r"\b\w+\b", "a?", "a*", "a+", "a|b", "foo", "foo|bar", "oo", "a{0,2}", r"\w+",
    "[ab]*", r"\b{start}", r"\b{end}", "[^a]+", r"\r?\n", r"\r", r"\n", " ", " +",
    r"\d+", "🙂", "(?i)ss", "(?i)k", "s", r"(\w+)(.*)", "a*(b*)", "[^A-Z]+",
    "(?x) a* b? ", "not here", "(", "[", "(?P<x>x)(?P<x>b)", "(?=aa)", r"\p{Greek}",
    r"\x7f", r"\u{85}", "(?i)Σ", r"\p{ASCII}", "(?i:α+)", "x|", "|x", "(?:)",
    "[a-z&&[^a]]", "[^a&&[^x]]", "[A-Z]", "[a-z]", r"\x{301}", "👨",
]
OPERATIONS = [
    "/", "?", "2/", "3?", "v/", "v?", "s", "S", "%s", "%S", "K", "<A-K>", "vs", "vK",
    "vS", "v<A-K>", "%v/", "%v?",
]
REPEAT = [
    "", "", "", "", "n", "N", "2n", "3N", "vn", "vN", "v3n", "nN", "Nn", "n2n",
    "N2N", "2n2N", "n<esc>n", "<esc>n",
]
# fmt: on


def selection(rng, text, i):
    points = positions(text)
    if len(points) == 1:
        pairs = [[0, 0]]
    elif i % 11 == 0:
        pairs = [[points[-1], points[-1]]]
    elif i % 7 == 0:
        pairs = [[0, points[-1]]]
    elif i % 5 == 0:
        targets = sorted(rng.sample(range(len(points) - 1), min(4, len(points) - 1)))
        pairs = [[points[j], points[j + 1]] for j in targets]
        for pair in pairs:
            if rng.choice([True, False]):
                pair.reverse()
    elif i % 4 == 0:
        pairs = [rng.sample(points, 2)]
    else:
        at = rng.randrange(0, len(points) - 1)
        pairs = [[points[at], points[at + 1]]]
        if i % 2:
            pairs[0].reverse()
    return pairs


def find():
    rng = random.Random(12647)
    sources = DOCUMENTS + [
        "A\n\n\n\nβ\n\nC\n",
        "q\r\n\r\n\r\n\r\nZ",
        "πa\t👩‍👩‍👦q\nα\t👩‍👩‍👦β\n",
        "áábáác\nÁ áé\n",
        "🇦🇺🇨🇦🇨🇫🇩🇪🇨🇦",
        "αa\u200da\tz\n",
        "\t\t\t\n\n\n\t\t\t\n",
        "a\r\nb\nc\r\nd\ne,\n",
        "a\ra\ra\r",
        "a\u2003x\u2003Ω α",
    ]
    targets = [
        "<ret>",
        "<ret>",
        "<ret>",
        "<tab>",
        "<space>",
        "a",
        "x",
        "A",
        "\u0301",
        "👩",
        "\u200d",
        "🇨",
        "α",
        "\u2003",
    ]
    for i in range(5600):
        text = rng.choice(sources)
        pairs = selection(rng, text, i)
        ch = rng.choice(targets + [keyseq(c) for c in text if c not in "\r\n\t"])
        keys = (
            rng.choice(["", "v"])
            + rng.choice(["", "", "", "2", "3"])
            + rng.choice(["f", "t", "F", "T"])
            + ch
            + rng.choice(["", "", "", "", "", "<A-.>", "<A-.><A-.>", "<A-.>v<A-.>"])
        )
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }


MOTION_TEXT = [
    "a",
    "fooBar",
    "foo_bar",
    "__",
    "aa",
    "Z",
    "漢",
    "é",
    "🙂",
    "α",
    " ",
    "   ",
    "\t",
    "\u2003",
    "\u00a0",
    "\n",
    "\n\n\n",
    "\r\n",
    "\r\n\r\n",
    "[]",
    "()",
    "{}",
    "\n  ",
    "\u200b",
    "\ufeff",
    "\u0085",
    "\u180e",
    "\r",
    "\u200e",
    "\u2029",
    "،",
    "💻",
    "πρ",
    "ςΞ",
    "_𐐀",
    "🫠",
    "φ̂ο",
    "👨‍👨‍👦",
]


def multi_delete():
    rng = random.Random(22695)
    atoms = MOTION_TEXT
    actions = [
        "<C-u>",
        "<C-k>",
        "<C-w>",
        "<A-d>",
        "<C-d>",
        "<del>",
        "<C-u><C-u>",
        "<A-d><C-w>",
    ]
    commands = [
        "kill_to_line_start",
        "kill_to_line_end",
        "delete_word_backward",
        "delete_word_forward",
        "delete_char_forward",
    ]
    for i in range(4096):
        text = "".join(rng.choices(atoms, k=18 if i % 4 == 0 else 68))
        ranges = multi_ranges(rng, text, i, rng.choice([1, 2, 5, 15, 23]))
        text += "\nend\n"
        if i % 5 == 0:
            command = rng.choice(commands)
            keys = rng.choice(["", "3", "7", "1024"]) + "z"
            keymap = f"[keys.normal]\nz='{command}'\n"
        else:
            keymap = ""
            keys = (
                rng.choice(["i", "a", "I", "A"])
                + rng.choice(actions)
                + rng.choice(["", "<esc>", "X<esc>"])
            )
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_motion():
    rng = random.Random(4809)
    atoms = MOTION_TEXT
    words = [
        f"{d}_{kind}word_{side}"
        for d in ("next", "prev")
        for kind in ("", "long_", "sub_")
        for side in ("start", "end")
    ]
    custom = [prefix + "_" + word for prefix in ("move", "extend") for word in words]
    actions = [
        "w",
        "W",
        "e",
        "E",
        "b",
        "B",
        "]p",
        "[p",
        "gh",
        "gl",
        "gs",
        "g|",
        "gg",
        "ge",
        "h",
        "l",
        "h",
        "l",
    ]
    for i in range(6144):
        text = "".join(rng.choices(atoms, k=16 if i % 4 == 0 else 90))
        ranges = multi_ranges(rng, text, i, rng.choice([1, 2, 5, 15, 23, 45]))
        prefix = rng.choice(["", "", "2", "3", "7", "18", "1024"])
        if i % 3 == 0:
            mode = rng.choice(["normal", "select"])
            command = rng.choice(custom)
            keys = ("v" if mode == "select" else "") + prefix + "z"
            keymap = f"[keys.{mode}]\nz='{command}'\n"
        else:
            keymap = ""
            keys = rng.choice(["", "v"]) + prefix + rng.choice(actions)
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


# fmt: off
def multi_format():
    rng = random.Random(17763)
    parts = [
        "abc", "alpha", "AΣ", "Bς", " ÁΣ", "Ο'Σ", "OΣ:", "ΟΣ", "İı", "ß", "ẞ", "ﬀ",
        "ẖ", "Ɣ", "𐐀𐐨", "한글", "字", "छ", "😎", "👩‍👩‍👧‍👧", "x", "\n", "\r\n",
        "//", "#", "    ", "   ", "  ", " ", " ", "\t", "    - ", "  * ", "\u2003",
    ]
    for i in range(2048):
        text = "".join(rng.choices(parts, k=rng.randrange(2, 64)))
        pairs = multi_ranges(rng, text, i, rng.randint(2, 12))
        width = rng.choice(["1", "2", "7", "40", "80", "100", "3", "20"])
        wrap = ":reflow<space>" + width + "<ret>"
        cmd = rng.choice(["~", "`", "<A-`>", wrap, wrap, ":reflow<ret>"])
        keys = rng.choice(["", "", "v"]) + cmd + rng.choice(["", "", "", cmd, "u", "uU", "~"])
        yield {"input": text, "ranges": pairs, "primary": rng.randrange(len(pairs)),
               "keys": keys, "commands": True}


def multi_reorder():
    rng = random.Random(115921)
    # Include adjacent selections and counts both smaller and larger
    # than the number of cursors. The fork saturates backward rotation.
    examples = [
        "a\nb\nc\nd\ne\nf\n", "áb\n\t\nx\nác🦉\nxy\nsy\n", "αβγΣ\nλ\nσγ\nΣςσΑβ\n",
        "💡👨‍👩‍👧‍👦 👨‍👩‍👧‍👦\n\n", "a\r\nb\r\n\r\n\r\naaa\r\n",
        "a b aa b ab\n \n\nbaa\na b\na\n", "abcde\nxy\n\tdef\na\tbc\n bc\ndef",
        "\txy\n\tz\n  x\n  x\n   xy\n", "   a\n   b\n\n\n   c\n\n   d\n", " \t\r\n",
        " ́a ab á    \u2003ϕ\n", " \u200d🙂 ́ \u200d\n\r\n", " \u00a0  ₽\u2003\u200b\n",
        "X", "", "a\t\r\n   \t\t", "  \t\n__\t\nZ\n",
    ]
    ordinary = [",", "<A-,>", "(", ")", "<A-(>", "<A-)>", "<A-;>", "<A-:>", ";", "_", "<A-minus>", "<A-_>"]
    custom = ["rotate_selections_first", "rotate_selections_last", "reverse_selection_contents"]
    for i in range(6144):
        text = rng.choice(examples) * rng.randint(1, 4)
        pairs = multi_ranges(rng, text, i, rng.randint(2, 15)) if text else [[0,0]]
        keymap = ""
        cmd = rng.choice(ordinary)
        if i % 6 == 1:
            keymap = "[keys.normal]\nz='" + rng.choice(custom) + "'\n"
            cmd = "z"
        count = rng.choice(["", "", "2", "7", "99", str(len(pairs)), str(len(pairs)+1)])
        keys = ("" if keymap else rng.choice(["", "", "v"])) + count + cmd
        if i % 4 == 2:
            keys += rng.choice(ordinary)
        if i % 5 == 3:
            keys += rng.choice(["d","x","y","u","uU","j","<esc>"])
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_mapped_macro():
    rng = random.Random(971127)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    normal = [
        "@l", "@2l", "@h", "@miw", "@f<space>", "@iX<esc>", "@aA<esc>",
        "@i<C-r>a<esc>", "@f", "@mi", "@r", "@q", "@z", "@zz", "@x", "@<A-.>",
    ]
    insert = ["@x","@<esc>","@<C-r>a","@<C-r>","@<left>!","@q","@z","@iX<esc>","@<esc>l","@<esc>q"]
    for i in range(1536):
        text = rng.choice(texts)
        ranges = multi_ranges(rng, text, i, rng.randint(1,4))
        keys = rng.choice(['"ay', 'y', ''])
        if i%2 == 0:
            cmd = rng.choice(normal)
            keymap = f"[keys.normal]\nz='{cmd}'\n"
            keys += rng.choice(["z", "z", "2z", "5z", "QzQq", '"bQzQ"bq', "v2z", "QllQz"])
        else:
            cmd = rng.choice(insert)
            keymap = f"[keys.insert]\nz='{cmd}'\n"
            keys += rng.choice(["iz","az","iBz","iza<esc>", "iz<esc>.", "iz<esc>2.", "Qiz<esc>Qq", 'i<C-r>az<esc>.'])
        if i%3 == 2:
            keys += rng.choice(["d","u","uU","<esc>","i!<esc>","a!<esc>","w","zX",".","2."])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def mapped_callback_inputs():
    rng = random.Random(138829)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    normal = [
        "@l","@2l","@z","@iX<esc>","@a<space><esc>","@<A-.>","@i<C-r>a<esc>","@f","@mi",
        "@q","@2q",'@"bq','@iz<esc>',"@<esc>","@u","@X","@rX","@v",
    ]
    insert = ["@A","@<C-r>a","@<C-r>",'@<esc>"bq',"@z","@<backspace>","@Z","@<esc>q","@<left>!"]
    before = [
        "", "QllQ", '"bQhlQ', '"bQia<esc>Q', '"bQzQ', "QzQ", "y","\"ay",
    ]
    events = [
        'z','3z','QzQq','zz','z<esc>','za','z2q','z"bq','q','"bq','"b3q',
        'iza<esc>.','iz<esc>.','iz<esc>2.','iz<esc>.<esc>q','iz<esc>2.z',
        'i<C-r>az<esc>.','i<C-r>az<esc>2.','Qiz<esc>Qq','"bQiz<esc>Q"bq',
    ]
    for i in range(1024):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        keymap = f"[keys.normal]\nz='{rng.choice(normal)}'\n[keys.insert]\nz='{rng.choice(insert)}'\n"
        keys = rng.choice(before) + rng.choice(events)
        if i%3:
            keys += rng.choice(["q","u","uU","<esc>","d","<esc>.","zX",".","2.",'"bq'])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


# Two mapped Backspace inputs panic on out-of-bounds grapheme positions
# in the pinned Rust debug build. Check their invariants separately.
CALLBACK_RECOVERY = {366, 378}


def multi_mapped_callbacks():
    return (case for i, case in enumerate(mapped_callback_inputs()) if i not in CALLBACK_RECOVERY)


def multi_pair_dot():
    rng = random.Random(679013)
    texts = [
        "", "abc def\n\n  A\n\nB C\n", "a\r\n\r\nb\r\n\r\nabc\r\n", "a\r",
        "a(a(a)a)a [a] a\n\na b a\n", "🇦🇧🇨🇨🇦\n\n👩‍👩‍👧‍👦\n",
        "ábáábábác\t\n\n\n", "    indented\n      there", "x", " \t\t", "()(){}[]''",
        "\tfn foo(a,b) { }\n\t\tlet name = \"abc\";\n", "γειά σου", "́x\ń", "क्‍क् कक",
        "))))))\r\n", "(((\n", "((((()))))", '"""""', "}}}}}}", "]]]()", "'''''", "'' '''''",
        "{} () [[]]\n(( ))", "()", ")", "\"", "[]", " «» ", "\r\n\n", "🙂🌿",
    ]
    events = ["(", ")", "'", "[", "]", '"', "{", "}", "<space>", "<space>"]
    for i in range(4096):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8)) if text else [[0,0]]
        keys = rng.choice(["i","a"]) + rng.choice(events) + "<esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "mm", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","2","3","5","11"]) + "."
        if i % 3 == 2:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w",".","2."])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def multi_dot_register():
    rng = random.Random(6814399)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    for i in range(1024):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        keys = rng.choice(['"ay', 'y', 'yl"ay', '"ayly', '"ayl"by'])
        keys += rng.choice(["iX<esc>","aX<esc>","cX<esc>","o!<esc>", "i<C-r>a<esc>","", "IAB<esc>"])
        keys += '"' + rng.choice(["a","b",'"',"_",".","#","%"]) + rng.choice([".","2.","3."])
        keys += rng.choice(["p","P","R","rp","yP","dP","wP","vp","<esc>P","XyP"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def multi_mapped_register():
    rng = random.Random(394812)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        "select_register", "paste_after", "paste_before", "yank", "replace_with_yanked",
        "insert_register", "copy_between_registers", "insert_char_interactive",
        "@<esc>p", "@<esc>R", "@<C-r>a", "@<C-r>", "@<esc>y",
    ]
    for i in range(1536):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        keymap = f"[keys.insert]\nz='select_register'\nx='{rng.choice(commands)}'\n"
        reg = rng.choice(["a","b",'"',"_",".","#","%"])
        keys = rng.choice(['"ay', 'y', 'yl"ay', '"ayly', '"ayl"by'])
        event = rng.choice(["zx","x","x<esc>","xa","X","y","x<space>", "xx", "xab", "<C-r>a", "<C-r>b"])
        enter = rng.choice(["i","a","I", "c"])
        sequence = enter + "z" + reg + event + "<esc>"
        if i%4 == 0:
            keys += "Q" + sequence + "Q" + rng.choice(["q","2q","q."])
        elif i%4 == 1:
            keys += sequence + '"' + reg + rng.choice([".","2."])
        else:
            keys += sequence
        keys += rng.choice(["p","P","R","rp","yP","dP","wP","vp","<esc>P","XyP"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_shift_macro():
    # KeyEvent::from_str folds Shift plus lowercase ASCII into a capital,
    # then EditorView strips Shift only after the compositor records it.
    rng = random.Random(834497)
    entries = [
        "<S-A>", "<S-a>", "<S-I>", "<S-O>", "<S-o>", "<S-J>", "<S-space>", "<S-tab>",
        "<S-2>", "<S-C-A>", "<A-S-X>", "<S-É>", "<S-Ω>", "<S-!>", "<S-minus>", "<S-gt>",
    ]
    text = "ab é\nШa\ncd\nab\n"
    for prefix in ["", "i", "v", "r", "f", "mi", "g", '"']:
        for entry in entries:
            for end in ['"@p', 'q', 'j2q', 'u', 'j.', 'j.u', 'p', 'QllQq']:
                keys = "Q" + prefix + entry + "x<esc>Q" + end
                yield {
                    "input": text,
                    "ranges": [[0, 1]] if rng.randrange(2) else [[0, 1], [6, 8]],
                    "primary": 0,
                    "keys": keys,
                }


def multi_register_macro():
    rng = random.Random(328538)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    normal = ["@p", "@P", "@yP", "@R", "@.", "@2.p", "@ia<esc>.", "@i<C-r>a<esc>","@l"]
    events = [
        "p", "P", "R", "y", "w", "l", "fx", "rY", "maw", "x", "z",
        "i<C-r>a<esc>", "i<C-r>b<esc>", "cX<esc>", "aX<esc>", "iX<esc>",
        "q", "iz<esc>", "QllQ", "wz", "zP", ".", "2.", "3.",
    ]
    for i in range(1536):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        keymap = f"[keys.normal]\nz='{rng.choice(normal)}'\n"
        reg = rng.choice(["a","b",'"',"_",".","#","%"])
        keys = rng.choice(['"ay', 'y', 'yl"ay', '"ayly', '"ayl"by'])
        op = rng.choice(events)
        if op == "q":
            keys += '"aQiz<esc>Q'
            reg = "a"
        if i%3 == 2:
            keys += "Q" + '"' + reg + op + "Q" + rng.choice(["q","2q","q."])
        else:
            keys += '"' + reg + op
        keys += rng.choice(["p","P","R","rp","yP","dP","wP","vp","<esc>P","XyP"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def delete_dot_inputs():
    rng = random.Random(463825)
    texts = [
        "", "abc def\n\n  A\n\nB C\n", "a\r\n\r\nb\r\n\r\nabc\r\n", "a\r",
        "a(a(a)a)a [a] a\n\na b a\n", "αβγ έ ", "🙂🌿",
        "ábáábábác\t\n\n\n", "    indented\n      there", "x", " \t\t", "()(){}[]''",
        "\tfn foo(a,b) { }\n\t\tlet name = \"abc\";\n", "γειά σου", "́x\ń", "क्‍क् कक",
        "))))))\r\n", "(((\n", "((((()))))", '"""""', "}}}}}}", "]]]()", "'''''", "'' '''''",
        "{} () [[]]\n(( ))", "()", ")", "\"", "[]", " «» ", "\r\n\n", "  \t\t   \n🙂🌿",
    ]
    events = ["backspace", "del", "C-h", "C-d", "C-k", "C-u", "C-w", "A-d"]
    for i in range(4096):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8)) if text else [[0,0]]
        keys = rng.choice(["i","a","i","a","i","a","I","A"]) + "<" + rng.choice(events) + "><esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "mm", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","2","3","5","11"]) + "."
        if i % 3 == 2:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w",".","2."])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


# Repeated Backspace across adjacent selections can reach an invalid
# grapheme offset in the reference editor. Preserve those inputs too.
DELETE_RECOVERY = {
    7, 108, 147, 184, 347, 585, 612, 639, 1122, 1365, 1797, 1896, 1914,
    2142, 2148, 2598, 2862, 3147, 3228, 3642, 3819, 3921, 3960, 3999, 4053,
}


def multi_delete_dot():
    return (case for i, case in enumerate(delete_dot_inputs()) if i not in DELETE_RECOVERY)


def multi_plain_delete_dot():
    rng = random.Random(8014235)
    for i in range(1024):
        text = "".join(rng.choices("abcdefgABCDEG0987   ) \n(\r\t", k=rng.randint(8,80))) + "\n"
        a = rng.randrange(len(text)-1)
        b = rng.randint(a+1,len(text))
        ranges = [[a,b]] if i%2 else [[b,a]]
        keys = rng.choice(["i","a"]) + rng.choice(["<backspace>", "<del>"]) + "<esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "gg","ge","gl","u","uU"])
        keys += rng.choice(["2","5","11","50"]) + "."
        keys += rng.choice(["u","u","uU","uu","","","2.","a!<esc>","v","yP"])
        yield {"input":text,"ranges":ranges,"primary":0,"keys":keys}


def multi_mixed_endings():
    rng = random.Random(958217)
    examples = [
        "\r", "\r\r", "a\rb", "a\r\nb\rc\r\rd", "a\r\rb\nc\rd\n",
        "🙂\rΣ\u2028🌿\r\n", "a\r\r\nb\r\r\nc\r", "a\nb\rc\u0085d\r\n",
        "x\u000by\u000cz\r\u2029x\ry\r\n", "  \rαβγ έ \r\n\r\n\r", "\r \r\n\r\n",
    ]
    for i in range(1536):
        text = rng.choice(examples)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8))
        if not ranges:
            ranges = [[0,len(text.encode())]]
        keys = rng.choice(["y", "xy", "y%", "y,", "yC", "y;", "y2l", "y2k", "%y"])
        if i%4 == 2:
            keys += ":line-ending<space>crlf<ret>"
        keys += rng.choice(["p", "P", "R", "4p", "3P", "4R", "vp", "v4P", "i<C-r>\"<esc>", "a<C-r>\"<esc>"])
        if i%3 == 2:
            keys += rng.choice(["yP", "u", "uU", "x", ";", "i!<esc>"])
        yield {
            "input":text,
            "ranges":ranges,
            "primary":rng.randrange(len(ranges)),
            "keys":keys,
        }


LINE_DOT_TEXTS = [
    "", "abc def\n\n  A\n\nB C\n", "a\r\n\r\nb\r\n\r\nabc\r\n", "a\r",
    "a(a(a)a)a [a] a\n\na b a\n", "αβγ έ ", "🙂🌿",
    "ábáábábác\t\n\n\n", "    indented\n      there", "x", " \t\t", "()(){}[]''",
    "\tfn foo(a,b) { }\n\t\tlet name = \"abc\";\n", "γειά σου", "́x\ń", "क्‍क् कक",
    "#!/usr/bin/env python\n# hello world\n", "  \t\t   \n🙂🌿", " \r\r\n\r\n\r",
]


def multi_line_dot():
    rng = random.Random(738853)
    texts = LINE_DOT_TEXTS
    for i in range(4096):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8)) if text else [[0,0]]
        mode = rng.choice(["i","a","i","a","o","O","o","O"])
        event = rng.choice(["", "", "abc", "A", "(", "<space>", "🙂", "'"]) if mode in "oO" else rng.choice(["<ret>","<ret>","<C-j>"])
        keys = mode + event + "<esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "mm", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","2","3","5","11"]) + "."
        if i%2 == 0:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w",".","2."])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def multi_tab_dot():
    rng = random.Random(3009852)
    texts = LINE_DOT_TEXTS
    for i in range(2048):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8)) if text else [[0,0]]
        mode = rng.choice(["i","a"])
        event = rng.choice(["<tab>","<S-tab>"])
        keys = mode + event + "<esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "mm", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","2","3","5","11"]) + "."
        if i%2 == 0:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w",".","2."])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def multi_indented_dot():
    rng = random.Random(9582173)
    for i in range(1024):
        text = "".join(
            rng.choice([""," ","  ","    ","     ","        ","\t"," \t"," \t "])
            + rng.choice(["","x", "z ","  α ","🤓"])
            + rng.choice(["\n","\r\n","\n"])
            for _ in range(rng.randint(1,6))
        )
        ranges = multi_ranges(rng,text,i,rng.randint(1,8))
        if not ranges:
            ranges = [[0,0]]
        keys = rng.choice(["o","O"]) + rng.choice(["abc","xyz","A","🙂",""]) + "<esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","3","5","11"]) + "."
        if i%2 == 0:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w",".","2."])
        yield {"input":text,"ranges":ranges,"primary":rng.randrange(len(ranges)),"keys":keys}


def multi_spaced_tabs():
    rng = random.Random(984137)
    examples = [
        "     \n  \n    \n", "        \t      ", "   a\n   b\n", "a\r\n\tb\r\n\r\n  \t\r\n",
        "", "abc def\n\n  A\n\nB C\n", "a\r\n\r\nb\r\n", "a\r",
        "αβγ έ ", "🙂🌿", "ábáábábác\t\n", "    indented\n      there", "x", " \t\t",
        "\tfn foo(a,b) { }\n\t\tlet name = \"abc\";\n", "γειά σου", "́x\ń", "क्‍क् कक",
    ]
    for i in range(1536):
        text = rng.choice(examples)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8)) if text else [[0,0]]
        keys = ":indent-style<space>" + str(rng.randint(1,8)) + "<ret>"
        keys += rng.choice(["i","a"]) + rng.choice(["<tab>","<S-tab>","<S-tab>"]) + "<esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","3","5","11","19"]) + "."
        if i%2 == 0:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w",".","2."])
        yield {"input":text,"ranges":ranges,"primary":rng.randrange(len(ranges)),"keys":keys}


def multi_mapped_sequence():
    rng = random.Random(15978512)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        ["select_register","paste_after"], ["paste_before","select_register"], ["yank","paste_after"],
        ["insert_register","normal_mode"], ["select_register","normal_mode"],
        ["insert_mode","normal_mode","append_mode"], ["normal_mode","insert_mode","move_char_left"],
        ["record_macro","yank"], ["yank","record_macro"], ["record_macro","paste_after"],
        ["replay_macro","paste_before"], ["replay_macro","select_register"],
        ["copy_between_registers","insert_mode"], ["insert_char_interactive","move_char_right"],
    ]
    for i in range(1536):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        ops = rng.choice(commands)
        keymap = f"[keys.normal]\nz={json.dumps(ops)}\n"
        reg = rng.choice(["a","b",'"',"_",".","#","%"])
        keys = rng.choice(['"ay', 'y', 'yl"ay', '"ayly', '"ayl"by'])
        if "replay_macro" in ops:
            keys += '"aQiz<esc>Q'
            reg = "a"
        keys += '"' + reg + rng.choice(["z", "z", "2z"])
        keys += rng.choice(["p","P","R","rp","yP","dP","wP","vp","<esc>P","XyP","bP","abP"])
        if i%2 == 0:
            keys += rng.choice(["u","Q",'"aP','"bP','<esc>.','<esc>p'])
        yield {
            "input":text,"ranges":ranges,"primary":rng.randrange(len(ranges)),
            "keys":keys,"keymap":keymap,
        }


def multi_reentry_dot():
    rng = random.Random(15493925)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        ["normal_mode","insert_mode"], ["normal_mode","append_mode"], ["normal_mode","change_selection"],
        ["normal_mode","insert_mode","normal_mode"], ["normal_mode","insert_mode","move_char_left"],
        ["select_mode","append_mode"], ["select_mode","insert_mode","select_mode"],
        ["normal_mode","select_register"], ["select_register","normal_mode"],
        ["insert_register","normal_mode"], ["normal_mode","insert_register"],
        ["insert_mode","normal_mode"], ["normal_mode","replay_macro"], ["insert_register","append_mode"],
        ["move_char_left","normal_mode"], ["normal_mode","move_char_right","insert_mode"],
    ]
    for i in range(1536):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        ops = rng.choice(commands)
        keymap = f"[keys.insert]\nz={json.dumps(ops)}\n"
        keys = rng.choice(['"ay', 'y', 'yl"ay', '"ayly', '"ayl"by'])
        if "replay_macro" in ops: keys += 'QiA<esc>Q'
        keys += rng.choice(["i","a","I","A"]) + rng.choice(["z","xz","zz","za","zB","zxl","XzX","z"]) + "<esc>"
        keys += rng.choice([".","2.","3.",'\"a2.', "v.", "l.", "u.", "uU2."])
        if i%2 == 0:
            keys += rng.choice(["a","p","P","u","uU","z",'"aP','"bP','<esc>.','<esc>p'])
        yield {
            "input":text,"ranges":ranges,"primary":rng.randrange(len(ranges)),
            "keys":keys,"keymap":keymap,
        }


def multi_pending_history():
    rng = random.Random(183463)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        ("insert_register","a"), ("select_register","a"), ("find_next_char","a"),
        ("replace","X"), ("surround_add","("), ("copy_between_registers","ab"),
        ("select_textobject_inner","w"), ("append_char_interactive","!"),
    ]
    for i in range(1024):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        cmd, key = rng.choice(commands)
        ops = ["normal_mode",cmd] if i%2 else [cmd,"normal_mode"]
        keymap = f"[keys.insert]\nz={json.dumps(ops)}\n"
        keys = rng.choice(['"ay', 'y', 'yl"ay', '"ayly', '"ayl"by'])
        keys += rng.choice(["i","a","I","A"]) + rng.choice(["x","a(","<space>","XY"]) + "z" + key
        keys += rng.choice(["u", "uU", "uu", "u.", "uUp", "uP", "uU.", "2u"])
        yield {
            "input":text,"ranges":ranges,"primary":rng.randrange(len(ranges)),
            "keys":keys,"keymap":keymap,
        }


def multi_prompt_history():
    rng = random.Random(243759)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        ("command_mode","reflow 8<ret>"), ("command_mode","<esc>"),
        ("search","a<ret>"), ("select_regex","a<ret>"), ("split_selection","<esc>"),
        ("keep_selections","<esc>"), ("command_mode","echo hello<ret>"),
    ]
    for i in range(1024):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4))
        cmd, key = rng.choice(commands)
        ops = ["normal_mode",cmd] if i%2 else [cmd,"normal_mode"]
        keymap = f"[keys.insert]\nz={json.dumps(ops)}\n"
        keys = rng.choice(['"ay', 'y', 'yl"ay', '"ayly', '"ayl"by'])
        keys += rng.choice(["i","a","I","A"]) + rng.choice(["x","a(","<space>","XY"]) + "z" + key
        keys += rng.choice(["u", "uU", "uu", "u.", "uUp", "uP", "uU.", "2u"])
        yield {
            "input":text,"ranges":ranges,"primary":rng.randrange(len(ranges)),
            "keys":keys,"keymap":keymap,
        }


def multi_dot():
    rng = random.Random(941843)
    texts = [
        "", "abc def\n\n  A\n\nB C\n\nD\n\nx\n", "a\r\n\r\nb\r\n\r\nabc\r\n", "a\r",
        "a(a(a)a)a [a] a\n\na b a\n\nabbbcaade\n", "🇦🇧🇨🇨🇦\n\n🇦🇧🇨🇨🇦\n\n👩‍👩‍👧‍👦\n",
        "ábáábábác\t\n\n\n\n\n", "    indented\n      there", "x", " \t\t", "()(){}[]''",
        "\tfn foo(a,b) { }\n\t\tlet name = \"abc\";\n", "γειά σου", "́x\ń", "क्‍क् कक",
    ]
    events = [
        "a", "ζ", "🙂", "<space>", "(", ")", "'", "[", "]", '"', "<tab>", "<ret>",
        "", "", "xYz", "hello<space>world", "🙂💭", "🙂hi", "bc", "h<minus>y", "x́", "🇦", "क",
    ]
    for i in range(4096):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8)) if text else [[0,0]]
        keymap = ""
        if i%16 == 3:
            keymap = rng.choice([
                "[keys.insert]\nx='move_char_left'\n",
                "[keys.insert]\nx={Y='move_char_right'}\n",
                "[keys.insert]\nesc=['move_char_left','normal_mode']\n",
            ])
        keys = rng.choice(["i","a","i","a","i","a","c","I","A"]) + rng.choice(events) + "<esc>"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "mm", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","2","3","5","11"]) + "."
        if i % 3 == 2:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w",".","2."])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_movement_macro():
    rng = random.Random(675812)
    texts = [
        "", "abc def\n\n  A\n\nB C\n\nD\n\nx\n", "a\r\n\r\nb\r\n\r\nabc\r\n", "a\r",
        "a(a(a)a)a [a] a\n\na b a\n\nabbbcaade\n", "🇦🇧🇨🇨🇦\n\n🇦🇧🇨🇨🇦\n\n👩‍👩‍👧‍👦\n",
        "ábáábábác\t\n\n\n\n\n", "    indented\n      there", "x", " \t\t", "()(){}[]''",
        "\tfn foo(a,b) { }\n\t\tlet name = \"abc\";\n", "γειά σου", "́x\ń", "क्‍क् कक",
    ]
    events = ["h","l","j","k","w","b","e","W","B","E","x","X","<esc>","<home>","<end>","<left>","<right>"]
    for i in range(4096):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,8)) if text else [[0,0]]
        keymap = ""
        if i%16 == 3:
            keymap = rng.choice([
                "[keys.normal]\nx='move_char_left'\n",
                "[keys.normal]\nh='switch_case'\n",
                "[keys.normal]\nl='move_line_down'\n",
            ])
        keys = "Q" + rng.choice(events) + "Q"
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "mm", "x", "<esc>", "gg", "ge", "u", "uU", "%"])
        keys += rng.choice(["2","2","3","5","11"]) + "q"
        if i % 3 == 2:
            keys += rng.choice(["d","u","uU","uu","<esc>","i!<esc>","a!<esc>","w","q","2q"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            **({"keymap": keymap} if keymap else {}),
        }


def multi_history():
    rng = random.Random(199010)
    texts = ["", "abc def\n\n  A\n\nB C\n\nD\n\nx\n", "a\r\n\r\nb\r\n", "🌿\nαβ\n", "abc"]
    commands = [
        "u", "U", "2u", "2U", "3u", "3U", "12u", "12U", "2<A-u>", "2<A-U>",
        "3<A-u>", "3<A-U>", "12<A-u>", "12<A-U>", "100000000u", "100000000U",
        ":earlier<space>1<ret>", ":later<space>1<ret>",
        ":earlier<space>12<ret>", ":later<space>12<ret>",
    ]
    for i in range(2048):
        text = rng.choice(texts)
        ranges = multi_ranges(rng,text,i,rng.randint(1,4)) if text else [[0,0]]
        keys = rng.choice(["","iA<esc>","aX<esc>","cX<esc>","iA<esc>iB<esc>iC<esc>"])
        keys += rng.choice(["","u","U","uu","<A-u>","uix<esc>","uia<esc>u","uic<esc>iJ<esc>"])
        if i%4 == 2:
            keys += rng.choice(commands)
        keys += rng.choice(commands)
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def multi_interactive():
    rng = random.Random(901923)
    texts = [
        "", "abc def\n\n  A\n\nB C\n\nD\n\nx\n", "a\r\n\r\nb\r\n\r\naba\r\n\r\nabc\r\n",
        "a(a(a)a)a [a] a\n\na b a\n\nabbbcaade\n", "🇦🇧🇨🇨🇦\n\n🇦🇧🇨🇨🇦\n\n👩‍👩‍👧‍👦\n",
        "ábáábábác\t\n\n\n\n\n", "    indented\n      there", "x", " \t\t", "()(){}[]''",
        "\tfn foo(a,b) { }\n\t\tlet name = \"abc\";\n", "γειά σου",
    ]
    events = [
        "a", "ζ", "🙂", "<space>", "(", ")", "'", "<ret>", "<tab>", "<esc>", "<left>",
        "<backspace>", "<C-c>", "<C-ret>", "<S-tab>", "", "/", "<A-q>", "{", "<tab>",
    ]
    for i in range(4096):
        cmd = rng.choice(["insert_char_interactive", "append_char_interactive"])
        keymap = f"[keys.normal]\nz='{cmd}'\n[keys.select]\nz='{cmd}'\n"
        text = rng.choice(texts)
        ranges = multi_ranges(rng, text, i, rng.randint(1,8)) if text else [[0,0]]
        keys = rng.choice(["", "", "v"]) + rng.choice(["", "", "2", "3", "7"]) + "z" + rng.choice(events)
        if i % 3 == 2:
            keys += rng.choice(["d","u","uU","<esc>","i!<esc>","a!<esc>","w","zX",".","2."])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_pending():
    rng = random.Random(976843)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        ("insert_register", ["a","b",'"',"#","%","<esc>","<tab>"]),
        ("select_register", ["a","x",'"',"#","%","<esc>","<tab>"]),
        ("replace", ["a","κ","<ret>","<space>","<esc>","<tab>"]),
        ("find_next_char", ["a","b","é","<ret>","<space>","<esc>","<tab>"]),
        ("insert_char_interactive", ["a","(",")","<tab>","<esc>"]),
        ("append_char_interactive", ["a","(",")","<tab>","<esc>"]),
        ("copy_between_registers", ["ab", "bc", "ba", "ab", "a<esc>", "<esc>"]),
        ("select_textobject_inner", ["w","p","(","<esc>"]),
    ]
    for i in range(1536):
        cmd, events = rng.choice(commands)
        keymap = f"[keys.insert]\nz='{cmd}'\n"
        text = rng.choice(texts)
        ranges = multi_ranges(rng, text, i, rng.randint(1,4))
        keys = rng.choice(['"ay', 'y', '']) + rng.choice(["i","a","iA","i<C-r>a"])
        keys += "z" + rng.choice(events) + rng.choice(["","B","!" ,"","<left>"]) + "<esc>"
        keys += rng.choice(["", ".", ".","2.","l.","w."])
        if i % 2:
            keys += rng.choice(["a<esc>", "a", "<esc>", "u", "uU", "x", "d", "<esc>.", "l", "w"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_pending_follow():
    rng = random.Random(867838)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        "z(", "3z<tab>", "2z)", "z<ret>", "z<space>", "5za",
        "i<C-r>a<esc>", "a<C-r>a<esc>", "i<C-r>\"Q<esc>", "i<C-r>!<esc>",
        "o!<esc>", "2o.<esc>", "O!<esc>", "cX<esc>", "3iX<esc>",
    ]
    for i in range(1536):
        cmd = rng.choice(["insert_char_interactive", "append_char_interactive"])
        keymap = f"[keys.normal]\nz='{cmd}'\n"
        text = rng.choice(texts)
        ranges = multi_ranges(rng, text, i, rng.randint(1,4))
        keys = rng.choice(['"ay', 'y', '']) + rng.choice(commands)
        keys += rng.choice([".", "2.","3."]) + rng.choice(["a",'<tab>',"(",")","<esc>","<ret>",'"',"<C-r>a"])
        if i%2: keys += rng.choice(["<esc>", "<esc>u", "u", "uU", "x", "d", "<esc>.", "l", "w"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_macro():
    rng = random.Random(976208)
    texts = ["abc\ncd\n", "αβγ έ ", "a(a)b foo\n\n", "abc", "ab\ncd\r\n", "🙂🌿"]
    commands = [
        "i<C-r>a<esc>", "a<C-r>a<esc>", "i<C-r>\"Q<esc>", "i<C-r>!<esc>",
        "i<C-r><esc><esc>", "i<C-r>aQ<esc>", "i<C-r>ax<C-r>a<esc>",
        "i<C-r>a<esc>.a", "i<C-r>a<esc>.a<esc>", "i<C-r>a<esc>..",
        "r)", "f<ret>", "fb", "miw", "mi(", "ms(", "mr([", "md(",
        "3z(", "2z<tab>", "z<ret>", "z<esc>", "zA", "z'","z)aQ<esc>",
    ]
    for i in range(1536):
        cmd = rng.choice(["insert_char_interactive", "append_char_interactive"])
        keymap = f"[keys.normal]\nz='{cmd}'\n"
        text = rng.choice(texts)
        ranges = multi_ranges(rng, text, i, rng.randint(1,4))
        op = rng.choice(commands)
        keys = rng.choice(['"ay', 'y', '']) + "Q" + op + "Q"
        keys += rng.choice(["", "l","w","gg"]) + rng.choice(["q","q","2q","q."])
        if i % 2:
            keys += rng.choice(["a<esc>", "a", "<esc>", "u", "uU", "x", "d", "<esc>.", "l", "w"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_repeat():
    rng = random.Random(623478)
    texts = [
        "abc def\n\n  A\n\n\nB C\n\nD\n\nx\n", "a\r\n\r\nb\r\n\r\naba\r\n\r\nabc\r\n",
        "a(a(a)a)a [a] a\n\na b a\n\nabbbcaade\n", "🇦🇧🇨🇨🇦\n\n🇦🇧🇨🇨🇦\n\n👩‍👩‍👧‍👦\n",
        "ábáábábác\t\n\n\n\n\n", "a b c\n" * 7, "a\n\n" * 24,
        "0abcdefg\n\n1abcdefg\n\n2abcdefg\n\n3abcdefg\n\n4abcdefg\n\n5abcdefg",
    ]
    first = [
        "fa", "Fa", "ta", "Ta", "f<ret>", "T<ret>", "f🇧", "F🇨", "f\u0301", "f0", "miw", "maw",
        "mip", "map", "mi(", "ma(", "mam", "mim", "[p", "]p", "[p", "]p", "[f", "]f",
        "<A-o>", "<A-i>", "<A-n>", "<A-p>", "<A-a>", "<A-I>", "<A-N>", "<A-P>",
    ]
    for i in range(4096):
        text = rng.choice(texts)
        ranges = multi_ranges(rng, text, i, rng.randint(1, 8))
        keys = rng.choice(["", "", "v"]) + rng.choice(["", "", "2", "3"]) + rng.choice(first)
        keys += rng.choice(["", "", "h", "l", "w", "v", ";", "j", "k", "mm", "x", "<esc>", "gg", "ge", "fa]p", "Fa[p", "miw]p", "miw[p"])
        keys += rng.choice(["", "", "2", "5", "17"]) + "<A-.>"
        if i % 4 == 1:
            keys += rng.choice(["d", "u", "<A-.>", "v<A-.>", "w<A-.>", "<esc>"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def flag_cases(edits):
    # Pair boundaries depend on the parity of all preceding regional
    # indicators. Prepend and Extend scalars attach to the same cluster.
    rng = random.Random(451736 if edits else 723615)
    edges = ["", " ", "\r\n", "\u0600", "\u200d", "á", "́", "\u0600\u0600", "🙂", "\n"]
    commands = [
        "ia<esc>", "i(<esc>", "aX<esc>", "i<backspace><esc>", "i<del><esc>",
        "i<ret><esc>", "i<tab><esc>", "o<esc>", "O<esc>", "i<C-w><esc>", "i<C-u><esc>",
        "i🇦<esc>", "a🇧<esc>", "i🇦🇧<esc>", "c🇨<esc>", "r🇦", "I(<esc>", "A<esc>",
        "i(<backspace><esc>", "i<space><esc>", "a<ret><esc>", "a<backspace><esc>",
        "a<del><esc>", "a<tab><esc>", "a<space><esc>", "yP", "yp", "yR", "[<space>", "]<space>",
    ] if edits else [
        "j", "k", "C", "<A-C>", "h", "l", "gh", "gl", "ge", "gg", "gs", "gx",
        "w", "b", "e", "W", "B", "E", "]p", "[p", "miw", "maw", "mip", "map",
        "f🇧", "F🇨", "t🇦", "T🇧", "f<ret>", "t<ret>", "T<ret>", "F<ret>", ";", "rζ",
    ]
    for i in range(4096):
        lines = []
        for _ in range(rng.randint(1, 4)):
            run = "".join(rng.choices("🇦🇧🇨", k=rng.randint(2, 32)))
            lines.append(rng.choice(edges) + run + rng.choice(edges))
        text = rng.choice(edges).join(lines)
        if i % 2:
            ranges = multi_ranges(rng, text, i, rng.randint(2, 17))
            prefix = ""
        else:
            ranges = [[0, len(text.encode())]]
            prefix = rng.choice(["s.<ret>", "s(?s).<ret>", "s🇦<ret>", "s🇦🇧<ret>"])
        keys = prefix + rng.choice(["", "v"])
        if not edits:
            keys += rng.choice(["", "", "2", "7"])
        keys += rng.choice(commands)
        if i % 5 == 0:
            keys += rng.choice([";", "d", "<A-;>", "w", "u", "uU", "l"] if edits
                               else [";", "d", "<A-;>", "w", "vge", "l"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def multi_flags():
    return flag_cases(False)


# The pinned Rust debug build panics in graphemes.rs on these Backspace
# inputs. Check invariants separately as there is no reference result.
FLAG_RECOVERY = {
    236, 360, 363, 747, 776, 987, 1176, 1240, 1846, 1874,
    2394, 2471, 2826, 2889, 3214, 3543, 3764, 3957, 3963, 4011,
}


def multi_flag_edits():
    return (case for i, case in enumerate(flag_cases(True)) if i not in FLAG_RECOVERY)


def multi_sticky():
    # Adjacent edits can share a single replacement, which preserves
    # interior cursor offsets only if the scalar counts are the same.
    rng = random.Random(623175)
    choices = [
        "abc", "ΣςΟ", "aßçD", "áḊé", "🙋🌍", "世界", "👨‍👩‍👧‍👦", "각", "🇦🇲🇵🇬", "क्‍ष",
        " \\.", "_a", "foo!!", "\r\n", "\t", "ΐ", "a.b\n", "😀ñ_ x界", "αβ! γδ",
    ]
    for i in range(3072):
        text = "".join(rng.choices(choices, k=rng.randint(1, 12)))
        if i % 2:
            ranges = multi_ranges(rng, text, i, rng.randint(2, 17))
            prefix = ""
        else:
            ranges = [[0, len(text.encode())]]
            prefix = rng.choice(["s.<ret>", "s(?s).<ret>", "s\\w<ret>"])
        action = rng.choice(["rζ", "r🙂", "rx", "r<ret>", "~", "<A-`>", "`", "yR", "yP"])
        keys = prefix + action + rng.choice(["", "", "u", "uU", ";", "d", "<A-;>", "w"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def multi_lines():
    rng = random.Random(165783)
    commands = [
        "extend_line", "extend_line_above", "extend_line_below", "extend_to_line_bounds",
        "shrink_to_line_bounds", "select_line_above", "select_line_below", "select_line_above",
        "select_line_below",
    ]
    examples = [
        "a\nb\nc\nd\ne\nf\n", "áb\n\t\nx\nác🦉\nxy\nsy\n", "αβγΣ\nλ\nσγ\nΣςσΑβ\n",
        "💡👨‍👩‍👧‍👦 👨‍👩‍👧‍👦\n\n", "a\r\nb\r\n\r\n\r\naaa\r\n",
        "a b aa b ab\n \n\nbaa\na b\na\n", "abcde\nxy\n\tdef\na\tbc\n bc\ndef",
        "\txy\n\tz\n  x\n  x\n   xy\n", "   a\n   b\n\n\n   c\n\n   d\n", " \t\r\n",
        "X", "", "a\t\r\n   \t\t", "  \t\n__\t\nZ\n", "abc\n" * 24,
    ]
    for i in range(4096):
        text = rng.choice(examples) * rng.randint(1,4)
        ranges = multi_ranges(rng,text,i,rng.randint(1,17)) if text else [[0,0]]
        command = rng.choice(commands)
        keymap = f"[keys.normal]\nz='{command}'\n"
        count = rng.choice(["", "2", "3", "7", "99", "1000000000"])
        keys = count + "z"
        if i % 4:
            keys += rng.choice(["z", "3z", "x", "X", "j", "k", "d", "<A-x>", "<A-;>z", "xx"])
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": keymap,
        }


def multi_align():
    rng = random.Random(349723)
    atoms = [
        "a", "ALPHA", "é", "中", "🫠", "🫂", "👩‍👩‍👧‍👧", "🇬🇧", "🇨🇦", "\t",
        "\t\t", "x", "ß", "\u2003", "\u200b", " ", "   ", "¼", "☀️", "0", "ΑΒ",
    ]
    for i in range(3072):
        text = ""
        pairs = []
        p = 0
        for line in range(rng.randint(2, 8)):
            for _ in range(rng.randint(1, 6)):
                prefix = rng.choice(atoms)
                atom = rng.choice(atoms)
                a = p + len(prefix.encode())
                p = a + len(atom.encode())
                text += prefix + atom
                if rng.randrange(3):
                    pairs.append([a,p] if rng.randrange(2) else [p,a])
            eol = rng.choice(["\n", "\r\n"])
            text += eol
            p += len(eol)
        if not pairs or i % 8 == 3:
            pairs = multi_ranges(rng, text, i, rng.randint(2, 8))
        if i % 3 == 0:
            action = rng.choice(["&", "&&", "&u", "v&", "&uU", "&d", "&x"])
        elif i % 3 == 1:
            action = "r" + rng.choice(["🙂", "X", "é", "<ret>", "<tab>", "Σ", "🇨"])
            action += rng.choice(["", "", "u", "uU", "x"])
        else:
            action = ":line-ending<space>" + rng.choice(["crlf", "lf", "c", "L", "CRLF", "cr"]) + "<ret>"
            action += rng.choice(["", "", "u", "uU", "r<ret>", ":line-ending<ret>"])
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": action,
            "commands": True,
        }


def multi_transform():
    # Sorting uses str::to_lowercase, including contextual final sigma.
    # Preserve the input order for ties even when the sort is reversed.
    rng = random.Random(9843)
    orders = [
        ["οσ", "ΟΣ"], ["ΟΣ", "ος", "οσ"], ["Ο'Σ", "ο'σ", "ο'ς"],
        ["AΣ:B", "AΣ:\u0301", "Aς:b", "aσ:b"], ["K", "K", "k", "ß", "ẞ", "ss"],
        ["alpha", "Alpha", "ALPHA", "z", "z"], ["Σ", "σ", "ς", "ΣΣ"],
        ["α\nβ", "α\r\nβ", "γδ", "1", "🇬🇧"], ["👨‍👨‍👦‍👧", "👨", "👩‍🔬"],
        ["İ", "i\u0307", "I", "ı"], ["AΣ", "AΣ️", "AΣ️B", "aς", "aσ"],
    ]
    values = [
        "1", "9", "10", "9__9", "000", "-001", "+008", "-000", "0x0B_AF", "0xff", "0x_00",
        "0x_Ff_ff", "0o0777", "0b0111", "0b1111", "0x+ff", "0f", "0o9", str(2**127 - 1),
        str(-(2**127)), "23:59", "11:59:01 am", "12:01 PM", "2024-02-28", "2000/02/29 12:29:23",
        "2023-02-29", "Sat Jan 01 2000", "Feb 29, 2000", "0000-01-01", "9999-12-31",
        "-", "９", "NaN", "e\u0301", "🌿", "⏰ 23:59",
    ]
    corpus = [part for order in orders for part in order] + values
    for i in range(2048):
        if i < 1024:
            parts = (orders[i // 8] if i // 8 < len(orders)
                     else rng.choices(corpus, k=rng.randrange(1, 25)))
            flags = ["", " -i", " -r", " -r -i", " --insensitive", " --reverse",
                     " --insensitive --reverse", " -i --reverse"][i % 8]
            keys = ":sort" + flags.replace(" ", "<space>") + "<ret>"
        else:
            parts = rng.choices(values, k=rng.randrange(1, 21))
            keys = (rng.choice(["", "", '"#', '"#', '"a']) + rng.choice(["", "2", "7", "100", "12345"])
                    + rng.choice(["<C-a>", "<C-x>"]))
        gap = rng.choice([" ", " ", "\n", "\r\n", "—", "🐚\t"])
        ranges = []
        p = 0
        for part in parts:
            end = p + len(part.encode())
            ranges.append([p, end] if rng.randrange(2) else [end, p])
            p = end + len(gap.encode())
        if rng.randrange(5) == 0:
            keys = "v" + keys
        keys += rng.choice(["", "", "", "", "u", "uU", ";"])
        yield {"input": gap.join(parts) + rng.choice(["", "\n"]), "ranges": ranges,
               "primary": rng.randrange(len(ranges)), "keys": keys, "commands": True}


def multi_objects():
    rng = random.Random(78812)
    operators = [
        "miw", "maw", "miW", "maW", "mip", "map", "mip", "map",
        "mm", "mim", "mam", "mi(", "ma)", "mi[", "ma]", "mi{", "ma}",
        "mi<lt>", "ma<gt>", "mi«", "ma»", 'mi"', "ma'", "mi|", "ma/",
        "md(", "md]", "mdm", 'md"', "mr([", "mr](", "mrm[", 'mr"[',
    ]
    atoms = [
        "x", "aa", "_", "Z", "漢", "é", "🙂", "👨🏽‍🚒", "α", " ", "   ", "\t",
        "\u2003", "\u00a0", "\n", "\r\n", "\n\n", "\r\n\r\n", ",", "x-", "[",
        "]", "(", ")", ">", "<", "{", "}", "「y」", "“", "”", "（", "）",
        "«", "»", "'", '"', "|", "a/s/", "\u200b", "\ufeff", "\u0085",
    ]
    patterns = [
        '(["«' + "abc foo.bar" * 7 + '»"])',
        "\na\nb\nc\n\n xyz\n   \nx\ny\n" * 5,
        "foo\n\n\n   \r\n\r\n\r\nbar\r\n",
        "   \n" * 17 + "   " * 7,
        "([]{α}) ((中)) [abc] (α [)))",
        "[(xx){a}] x ((([[[]]])))",
        '"abc" «a» ||a|| /a/ \'q\' «xx»',
        "a\x20\u2003x\u2003Ω α",
        "é👨🏽‍🚒aββ\u00a0ab\r\n漢" * 6,
    ]
    for i in range(6144):
        if i % 4:
            text = "".join(rng.choices(atoms, k=rng.choice([9, 23, 71])))
        else:
            text = rng.choice(patterns)
        ranges = multi_ranges(rng, text, i, rng.choice([1, 2, 5, 15, 23, 45]))
        prefix = rng.choice(["", "", "", "2", "3", "7", "18"])
        keys = rng.choice(["", "v"]) + prefix + rng.choice(operators)
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }

    for first in [")(", "][", "}{", "><", "»«", "’‘", "”“", "」「", "）（"]:
        for operation in ["mim", "mam", "vmim", "vmam"]:
            for reverse in [False, True]:
                pair = [0, len(first[0].encode())]
                if reverse:
                    pair.reverse()
                yield {
                    "input": first + "x",
                    "ranges": [pair],
                    "primary": 0,
                    "keys": operation,
                }

    for n in [24, 50]:
        text = "(" * n + "w" + ")" * n + "\n"
        ranges = [[i, i + 1] for i in range(len(text))]
        for key in ["mim", "mam", "2mim", "3mam", "mi(", "3ma)", "mm", "vmm"]:
            yield {
                "input": text,
                "ranges": ranges,
                "primary": n,
                "keys": key,
            }
# fmt: on


def multi_indent():
    rng = random.Random(49091)
    atoms = [
        "a",
        "Z",
        "漢",
        "é",
        "🙂",
        "α",
        " ",
        "    ",
        "\t",
        "     ",
        "  ",
        "\u2003",
        "\u00a0",
        "\n",
        "\r\n",
        "[]",
        "()",
        "{}",
        "\n  ",
        "\u200b",
        "\ufeff",
        "\u0085",
    ]
    actions = [
        "i<ret><esc>",
        "a<ret><esc>",
        "i<ret><ret><esc>",
        "a<ret><ret><esc>",
        "i<ret>",
        "a<ret>X<esc>",
        "a<tab><esc>",
        "i<tab><esc>",
        "i<backspace><esc>",
        "a<backspace><esc>",
        "i<ret>X<esc>",
        "a<ret>",
        "2oX<esc>",
        "3OX<esc>",
        "o<esc>",
        "O<esc>",
        "[<space>",
        "]<space>",
        "i<C-t><esc>",
        "a<C-t><esc>",
        "i<C-d><esc>",
        "a<C-d><esc>",
        "<gt>",
        "<lt>",
        "2<gt>",
        "2<lt>",
        "I<esc>",
        "A<esc>",
    ]
    for i in range(4096):
        text = "".join(rng.choices(atoms, k=18 if i % 4 == 0 else 47))
        ranges = multi_ranges(rng, text, i, rng.choice([1, 2, 5, 15, 23]))
        keys = rng.choice(actions)
        # Leave space for temporary out-of-bounds cursor positions when
        # several selections remove the same run of indentation. The
        # reference editor's debug build asserts on those positions at EOF.
        if "<backspace>" in keys or "<ret>" in keys:
            text += "\nabcdefghijklmnop\n"
        if i % 3 == 0:
            keys = (
                ":indent-style<space>"
                + rng.choice(["2", "4", "6", "16", "tabs"])
                + "<ret>"
                + keys
            )
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
            "keymap": "[keys.insert]\ntab='insert_tab'\n" if i % 2 else "",
        }


def multi_find():
    rng = random.Random(49013)
    atoms = ["a", "b", "ab", "a" * 12, "🎁", "β", "α", "好", "é", "\t", "\r\n", "\n"]
    targets = ["a", "b", "z", "🎁", "β", "好", "\u0301", "<tab>", "<ret>", "<ret>"]
    for i in range(1024):
        text = "".join(rng.choices(atoms, k=120 if i % 4 == 0 else 56))
        points = positions(text)
        count = rng.choice([8, 24, 48, 96])
        indices = sorted(
            rng.sample(range(len(points) - 1), min(count, len(points) - 1))
        )
        ranges = [[points[j], points[j + 1]] for j in indices]
        for pair in ranges:
            if rng.randrange(2):
                pair.reverse()
        if i % 3 == 0:
            ranges.append([points[-1], points[-1]])
        keys = (
            rng.choice(["", "v"])
            + rng.choice(["", "2", "3", "7", "12", "101"])
            + rng.choice(["f", "F", "t", "T"])
            + rng.choice(targets)
            + rng.choice(["", "", "<A-.>"])
        )
        yield {
            "input": text,
            "ranges": ranges,
            "primary": rng.randrange(len(ranges)),
            "keys": keys,
        }


def view_moves(text, pattern, prefixes):
    # The final command exposes the viewport reached before a redraw.
    # This distinguishes centering an offscreen match from merely moving
    # the cursor within the scrolloff margin.
    for prefix in prefixes:
        for search in [
            "/{}<ret>",
            "?{}<ret>",
            "/{}<ret>n",
            "/{}<ret>2n",
            "/{}<ret>3n",
            "?{}<ret>N",
            "/{}<esc>",
            "/{}[<esc>",
            "/{}q<ret>",
        ]:
            for cmd in ["gt", "gc", "gb", "<C-f>", "<C-b>"]:
                yield {
                    "input": text,
                    "ranges": [[0, len(text[0].encode())]],
                    "primary": 0,
                    "keys": prefix + search.format(pattern) + cmd,
                }


def viewport():
    for pattern, locations in [
        ("quick", [3, 274, 421]),
        ("lazy", [177, 205, 252, 304]),
        ("x", [4, 147, 148, 149, 150, 151, 226, 395]),
    ]:
        text = "".join((pattern if n in locations else "α") + "\n" for n in range(500))
        yield from view_moves(text, pattern, ["", "ge", "220gg", "220ggzz"])


def wrapped_search():
    for text in [
        "".join(
            ("find" if n in [2, 80, 89] else "x") + "y" * 119 + "\n" for n in range(220)
        ),
        "a" * 115
        + "find"
        + "b" * 257
        + "\n"
        + "c" * 125
        + "\n"
        + "b" * 20000
        + "find"
        + "q" * 2500
        + "\n",
        "".join(
            ("find" if n in [11, 74, 108, 151, 226] else "x") + "y" * 222 + "\n"
            for n in range(230)
        ),
        "".join(
            ("find" if n in [2, 80, 89] else "x") + "z " * (n % 95) + "\n"
            for n in range(240)
        ),
    ]:
        yield from view_moves(
            text, "find", ["", ":set<space>soft-wrap.enable<space>true<ret>"]
        )


def reverse_windows():
    patterns = [
        ".",
        r"\w",
        r"\bAlpha\b",
        r"[a-z]",
        "k",
        "β",
        "(?i)σ",
        "(?i)Kſ",
        "(?i)Kσſ",
        "α🎁b",
        "needle",
        "absent",
        "aa",
        "α..",
        "ς$",
        "^A",
    ]
    text = "Alpha beta kKsſ βσς\r\n" * 150
    for i, pattern in enumerate(patterns):
        for j in range(16):
            size = 1024 * (1 + j % 4) + (i + j) % 17 - 8
            searches = text + " α🎁b Kσſ needle " + "x" * size
            pos = [0, len(text.encode()), len(searches.encode()), 31][j // 4]
            yield {
                "input": searches,
                "ranges": [[pos, pos]],
                "primary": 0,
                "keys": "?" + pattern + "<ret>" + ["", "N", "2n", "v2N"][j % 4],
            }


# fmt: off
def search_cycles():
    # The final viewport motion exposes the top, center or bottom row
    # after traversing the same matches through many complete wraps.
    rng = random.Random(5851)
    tall = "".join(("a" if n in [5, 151, 298, 307] else "x") + "\n" for n in range(330))
    wide = ("a" + "x " * 85) * 6 + "\n"
    examples = [
        ("aba bab aba\n\naba\n", ["a", "ab", "b", "aba|ba", r"\w+", r"\b"]),
        ("ababbabaabbabab\n", ["ab|ba", "aa", "a+", "b+", "[ba]{2}", "a"]),
        ("áxy áb áxy\nxy\n", ["a", r"\x{301}", "xy", "x", "y", "xy|a"]),
        ("αβγΣςσΑβΣσ\nαβγ\n", ["(?i)σ", "(?i)α", "β", r"\w", r"\p{Greek}"]),
        ("a\r\nb\r\na\r\na\r\n", ["a", r"\r", r"\n", "^", "$", r"\s+"]),
        (tall, ["a", "^a", "a$"]),
        (wide, ["a", "ax", "a."]),
    ]
    for i in range(512):
        text, patterns = rng.choice(examples)
        pairs = multi_ranges(rng, text, i, 1 + i % 4)
        keys = rng.choice(["/", "?", "v/", "v?"]) + keyseq(rng.choice(patterns)) + "<ret>"
        keys += rng.choice(["", "v"]) + str(rng.randint(32, 127)) + rng.choice(["n", "N"])
        if i % 3 == 0:
            keys += rng.choice(["<esc>gc", "<esc>gt", "<esc>gb", "<esc><C-f>"])
        if text == wide and i % 2:
            keys = ":set<space>soft-wrap.enable<space>true<ret>" + keys
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }


def multi_copy():
    # Repeated copies with shared visual columns should visit each target
    # once. Some lines are too short, tabs or wide cells hide a column,
    # and a backward copy can saturate at the first row.
    examples = [
        "a\nb\nc\nd\ne\nf\n", "áb\n\t\nx\nác🦉\nxy\nsy\n", "αβγΣ\nλ\nσγ\nΣςσΑβ\n",
        "💡👨‍👩‍👧‍👦\n\n👨‍👩‍👧‍👦x\nabc\na b c\n", "a\r\nb\r\n\r\n\r\naaa\r\n",
        "a b aa b ab\n \n\nbaa\na b\na\n", "abcde\nxy\n\tdef\na\tbc\n bc\ndef",
        "\txy\n\tz\n  x\n  x\n   xy\n", "   a\n   b\n\n\n   c\n\n   d\n",
    ]
    rng = random.Random(190414)
    for i in range(4096):
        text = rng.choice(examples) * rng.randint(1, 3)
        pairs = multi_ranges(rng, text, i, rng.randint(1, 12))
        keys = rng.choice(["C", "<A-C>", "4C", "7<A-C>", "5C2<A-C>", "3<A-C>7C", "13C", "12<A-C>"])
        if i % 4 == 0:
            keys += rng.choice(["j", "k", "x", "d", ";", ",", "<A-;>"])
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }


def copy_short_lines():
    rng = random.Random(9713)
    # Copy a row of cursors across partially and completely short blocks.
    # A target inside a tab or a wide character can become valid at the
    # next requested column. The surrounding short rows stay ineligible.
    for i in range(256):
        count = rng.choice([65, 129, 193, 258, 391])
        lines = [""] * count
        source = "0123456789abcdef"
        for row in [1, 62, 63, 64, 65, 190, 191, 192, 193, count-2]:
            if row < count:
                lines[row] = rng.choice(["\t", "一", "β", "🙂\tabc", "áβ\txyz", "xx xx", source])
        forward = i % 2 == 0
        lines[0 if forward else -1] = source
        text = rng.choice(["\r\n", "\n"]).join(lines)
        base = 0 if forward else len(text.encode()) - len(source)
        indexes = sorted(rng.sample(range(1, len(source)), 8))
        pairs = [[base + j, base + j + 1] for j in indexes]
        keys = str(rng.randint(1, 8)) + ("C" if forward else "<A-C>")
        if i % 5 == 0:
            keys += "k" if forward else "j"
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }


def multi_paste():
    # Normalize register line endings before repeating each fragment.
    examples = [
        "a\nb\nc\nd\ne\nf\n", "áb\n\t\nx\nác🦉\nxy\nsy\n", "αβγΣ\nλ\nσγ\nΣςσΑβ\n",
        "💡👨‍👩‍👧‍👦\n\n👨‍👩‍👧‍👦x\nabc\na b c\n", "a\r\nb\r\n\r\n\r\naaa\r\n",
        "a b aa b ab\n \n\nbaa\na b\na\n", "abcde\nxy\n\tdef\na\tbc\n bc\ndef",
        "foo\r\nbar\nbaz\r\nω\n", "abcd\nefgh\nij\r\n\r\nkl\r\n", "a\nb\r\nc\r\nd\n", "\n",
    ]
    rng = random.Random(10511)
    actions = ["p", "P", "R", "4p", "5P", "3R", "vp", "v4P", "3pu", "3Pu<C-r>"]
    for i in range(2048):
        text = rng.choice(examples)
        pairs = multi_ranges(rng, text, i, rng.randint(1, 10))
        keys = rng.choice(["y", "xy", "y%", "y,", "yC", "y<A-C>", "y;%s.<ret>", "y2l", "y2k"])
        keys += rng.choice(actions)
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }


def selection_history():
    rng = random.Random(679014)
    # Every selection points at the same fragment, with identical
    # boundaries. The native HashSet therefore has a stable output.
    fragments = [
        "a", "foo", "á", "a b", "zβK", "漢字", "ς", "🫠", "λ", "\\", r"\b",
        "/*", "#", ".", "[a-z]", "a+b?", "x|y", "\r\n", "$()^", "*.rs", "&&-#~",
    ]
    for i in range(1536):
        part = rng.choice(fragments)
        sep = rng.choice([".", "\n", " ", "(", "_", "A", "\t", "\u2003"])
        n = rng.randint(2, 24)
        text = sep + (part + sep) * n
        width = len(part.encode())
        gap = len(sep.encode())
        pairs = []
        for j in sorted(rng.sample(range(n), rng.randint(2, n))):
            a = gap + j*(width+gap)
            pairs.append([a,a+width] if rng.randrange(2) else [a+width,a])
        keys = rng.choice(["", '"x', '"a', '"s', '"@']) + rng.choice(["*", "<A-*>"])
        keys += rng.choice(["", "", "N", "4n", "vn", "v2N", "*", "<A-*>", "*3n", "yN", "P", "R"])
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }


def multi_search():
    # Replacement/extension can jump across and absorb existing ranges.
    # Include partial graphemes, overlapping alternatives, nullable rows,
    # backward cursors, counts and changes of direction after wrapping.
    rng = random.Random(97655)
    examples = [
        "ábx áábá\naéáax\n", "a a ααβa a\naaa aa\n", "ababbabab ababa\na\n\n",
        "💡👨‍👩‍👧‍👦 👨‍👩‍👧‍👦\n\n", "KkÅßΣσςİi\nΣσ  kKΣσς\n",
        "a\r\nb\r\n\r\n\r\naaa\r\n", "a b aa b ab\n\nb\na b\na\n",
    ]
    patterns = [
        "a", "a+", "a|b", "ab|ba", ".", r"\s+", r"\w+", r"\W", r"\n", r"\r",
        r"\b", "^", "$", r"\z", ".?", "ab?", r"\pL", "a*", ".*", r"\x{301}",
        "👨", "👧", "(?i)k", "(?i)σ", "a{1,2}", "(?s).+?", r"\b\w+\b",
    ]
    actions = ["n", "N", "4n", "5N", "v4n", "v5N", "7n4N", "11N8n", "9n", "13N"]
    for i in range(2048):
        text = rng.choice(examples) * rng.randint(1, 3)
        pairs = multi_ranges(rng, text, i, rng.randint(2, 15))
        keys = rng.choice(["/", "?", "v/", "v?"]) + keyseq(rng.choice(patterns))
        keys += "<ret>" + rng.choice(actions)
        if i % 11 == 0:
            keys = ":set<space>search.wrap-around<space>false<ret>" + keys
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }
# fmt: on


def search():
    rng = random.Random(13714)
    for i in range(5200):
        text = rng.choice(DOCUMENTS)
        pairs = selection(rng, text, i)
        keys = (
            rng.choice(OPERATIONS)
            + keyseq(rng.choice(PATTERNS))
            + "<ret>"
            + rng.choice(REPEAT)
        )
        if i % 17 == 0:
            # Helix orders distinct alternatives with a randomized HashSet.
            # Use one selection when checking the exact * register contents.
            keys = rng.choice(
                ["*", "*n", "*N", "<A-*>n", "<A-*>N", "*2n", "%*n", "*vn", "*vN"]
            )
            pairs = pairs[:1]
        if i % 13 == 0:
            keys = ":set<space>search.wrap-around<space>false<ret>" + keys
        if i % 19 == 0:
            keys = ":set<space>search.smart-case<space>false<ret>" + keys
        yield {
            "input": text,
            "ranges": pairs,
            "primary": rng.randrange(len(pairs)),
            "keys": keys,
        }


# fmt: off
HISTORY_TEXT = [
    "foo bar baz\nfoo baz bar\n", "a α a αβ λ foo\nλ α\n", "a\n\nb\nc\n",
    "a a bc/def b.c a 😼λ\n", "abab ABaz\nx\n'foo'.\n", "foo\n●bb.x ya. αβς\n",
    "", "abacaba\nbaba\n", "foo-bar/start/next.foo end\n", "abc\nxyz\n",
]
HISTORY_START = [
    "/a<ret>/b<ret>/c<ret>", "/foo<ret>?bar<ret>/baz<ret>", r"/a<ret>K.<ret>/b<ret>%s\w+<ret>",
    "/a<ret>/aa<ret>/a<ret>", "/abc<ret>/a<ret>/ab<ret>", r"/\w+<ret>/\b<ret>/\s<ret>",
    "/*<ret>/x<ret>", "/α<ret>?λ<ret>", "/b<ret>/[<ret>", "/a<ret>/foobar<esc>",
    "%s.<ret>", "%S.<ret>", "y", "w", "", "", "",
]
HISTORY_OPS = [
    "/", "?", "v/", "v?", "%s", "%S", "K", "<A-K>", "s", "vs", "vK", "vS", "/", "/", "/"
]
HISTORY_EDIT = [
    "<tab>", "<tab><tab>", "<S-tab>", "<S-tab><tab>", "<tab><C-q><S-tab>", "<up>",
    "<up><up><down>", "<down>", "<C-p><C-n>", "<C-p><C-p>", "<C-n><C-n>", "<C-r>/",
    "<C-r>.", "<C-s>", '<C-r>"', "a<backspace>", "f<backspace>", "a<C-u>", "<backspace>a",
    "<C-h>b", "a<left><C-d>", "foo<C-w>", "ab<C-a><C-k>", "a<left><tab>", "a<tab>",
    "a<C-b>b<C-e>c", "<tab><left><tab>", "<C-p><C-u>a", r"\w<tab>", "", "(", "a",
    "<up><tab>", "f<tab><S-tab>", "b<C-r>/", "<C-r>#",
]
HISTORY_END = [
    "<ret>", "<ret>", "<ret>n", "<ret>N", "<ret>nN", "<ret>v2n", "<ret><C-o>",
    "<ret><C-o><C-i>", "<ret>/<ret>", "<ret>?<ret>", "<ret>/<tab><ret>", "<esc>",
    "<esc>n", "", "",
]
# fmt: on


def history():
    rng = random.Random(8261)
    for i in range(2400):
        text = rng.choice(HISTORY_TEXT)
        offsets = positions(text)
        start = rng.randrange(max(len(offsets) - 1, 1))
        pair = [offsets[start], offsets[min(len(offsets) - 1, start + 1)]]
        if i % 3 == 0:
            pair.reverse()
        if i % 10 == 0:
            pair = [0, offsets[-1]]
        keys = "".join(
            rng.choice(part)
            for part in (HISTORY_START, HISTORY_OPS, HISTORY_EDIT, HISTORY_END)
        )
        yield {"input": text, "ranges": [pair], "primary": 0, "keys": keys}


# fmt: off
def editing():
    # Echo makes prompt edits observable in the command status.
    for text in [
        "abc foo.bar.baz", "abc ghi", "a b", "abc", "x/y.a/bb", "s/xy/z ", "λo/λ/🙂",
        "αβ.δ§¿π", "a  b  c", "one-two.", "abc_ç-🎲π", "foo ab!cd ghij", "abcdef    abc",
        "x y z ", "a/b/c/d",
    ]:
        for keys in [
            "<C-w>", "<C-w><C-w>", "<C-left>x", "<C-left><C-left>x", "<A-b>x",
            "<A-b><A-f>x", "<left><C-w>x", "<A-b><A-d>x", "<A-backspace>x", "<C-a><A-f>abc",
            "<C-a><A-f><C-del>abc", "<C-a><A-f><A-f>x", "<C-a><C-right><C-right><A-d>",
            "<left><left><left><left><C-del>x",
        ]:
            yield {"input": "abc\n", "ranges": [[0,1]], "primary": 0,
                       "keys": ":echo<space>"+keyseq(text)+keys+"<ret>","commands": True}

    # Unbound modified characters still insert their printable component.
    for mod in "AC":
        for char in "abcdefghijklmnopqrstuvwxyz012345":
            yield {"input": "abc hello\n", "ranges": [[0, 1]], "primary": 0,
                   "keys": f":echo<space>abc<{mod}-{char}>XYZ<ret>", "commands": True}


def empty_history():
    # Up and down first cancel the current preview. If no entry exists,
    # cancellation is the final state until the next edit or validation.
    for text in ["a abc\nabc\n", "a\n\nx\n", "123\r\nαα.\r\n", "foo\nxaabq\n"]:
        for place in [[0, 1], [1, 2]]:
            for command in ["/", "?", "v/", "v?", "%s", "%S", "K", "<A-K>"]:
                for key in [
                    "a<up>", "a<down>", "x<C-p>", "b<C-n>", ".<C-p>",
                    "a<up><ret>", "a<up>y", "a<up><esc>",
                ]:
                    yield {"input": text, "ranges": [place], "primary": 0, "keys": command+key}


def clipboard():
    for provider in [
        "", ":set<space>clipboard-provider<space>none<ret>", ":set<space>clipboard-provider<space>termcode<ret>",
    ]:
        for reg in ["*", "+"]:
            for key in [
                "*", "*n", "<A-*>", "/q<ret>n", "/q<ret>", "/a<ret>", "s.<ret>", "K.<ret>",
                "S.<ret>", "y", "p", 'y"'+reg+'*', 'y"'+reg+'/a<ret>n', 'y"'+reg+'/q<ret>n', "d", "R",
            ]:
                yield {"input": "xyz xxy\n", "ranges": [[1, 2]], "primary": 0, "commands": True,
                       "keys": provider+'"'+reg+key}


def special():
    # Prompt movement uses GraphemeCursor in legacy mode. Check spacing
    # marks, Indic conjuncts, prepend characters, flags and ZWJ sequences.
    for text in [
        "aि", "a\u0600b", "aा", "क्‍कि", "a\u0301", "😼😼😼", "🇬🇧🇻🇳🇯",
        "👨‍👨‍👦‍👧", "a✌️🏽", "नमस्ते", "אֲ", "x ย้ำ",
    ]:
        for key in [
            "<backspace>", "<left>x", "<left><left>x", "<left><del>", "<left><backspace>",
            "<left><C-d>", "<left><right>x", "<left><C-r>.",
        ]:
            yield {"input": "xyz\n", "ranges": [[1, 2]], "primary": 0, "commands": True,
                   "keys": ":echo<space>prefix"+keyseq(text)+key+"z<ret>"}

    # Ctrl-r consumes the next unbound character. Keybindings can execute
    # while that handler is pending.
    for key in [
        "<A-w>", "<C-w>z", "<C-k>z", "<C-b>z", "<C-r>z", "<C-r>.", "<C-s>z",
        "<A-z>", "<C-z>", "<tab>z", "<tab>", "<tab><tab>", "<C-q>z", "<A-.>", "<A-#>", "<C-x>",
    ]:
        yield {"input": "xyz xxy\n", "ranges": [[1, 2]], "primary": 0, "commands": True,
               "keys": '"zy:echo<space>foo<C-r>'+key+"q<ret>"}

    # Completing from a read-only register uses the opening snapshot even
    # if an intermediate search preview has changed the selection.
    for pre in [
        "/", "/x", "/y", "/a", "/x<left>", "/x<backspace>", "/x<up>", "/x<down>",
        "/x<C-r>.", "/x<C-r>#", "/x<C-s>", "/x<C-q>",
    ]:
        for cursor in [[0, 1], [1, 2], [4, 6]]:
            for reg in "._#":
                for end in [
                    "<tab><ret>", "<tab><tab><ret>", "<S-tab><ret>", "<ret>", "<up><ret>", "<down><ret>",
                ]:
                    yield {"input": "xyz xyz\n", "ranges": [cursor], "primary": 0,
                           "keys": '/a<ret>"'+reg+pre+end}


def registers():
    for register in ["a", "b", "/", "_", ".", "#", "%"]:
        for keys in [
            "/b<ret>", "/b<ret>n", "/[<ret>n", "s.<ret>n", "K.<ret>n", "S.<ret>n",
            "*", "*n", "<A-*>n", "/a<ret>/b<ret>n", "/b<ret>%sa<ret>n", "/<ret>n",
            "/b<ret>/b<ret>/<up><up><ret>", "/b<ret>/<C-r>/<ret>", "s[<ret>n",
            "/a<ret>/<esc>n", "?a<ret>%K.<ret>n", "s.<ret><C-o>",
        ]:
            yield {"input": "foo abba baba\n", "ranges": [[1,2]], "primary": 0,
                       "keys": '/a<ret>"'+register+keys}
# fmt: on


def backspace_recovery(adapter, work):
    cases = [case for i, case in enumerate(flag_cases(True)) if i in FLAG_RECOVERY]
    cases.extend(case for i, case in enumerate(mapped_callback_inputs()) if i in CALLBACK_RECOVERY)
    cases.extend(case for i, case in enumerate(delete_dot_inputs()) if i in DELETE_RECOVERY)
    # Two flips restore the direction and also re-run grapheme alignment.
    flips = [dict(case, keys=case["keys"] + "<A-;><A-;>") for case in cases]
    data = subprocess.check_output(
        [ROOT / "build/test_cases", "--allow-files", "/", "--allow-env", "*", "--"],
        cwd=work,
        input=adapter.wire(cases + flips),
    )
    states = [json.loads(line) for line in data.splitlines()]
    for case, state, flipped in zip(cases, states[: len(cases)], states[len(cases) :], strict=True):
        assert any(token in case["keys"] + case.get("keymap", "") for token in ("<backspace>", "<C-h>"))
        assert state["mode"] == "normal" and not state["error"], (case, state)
        for field in ("text", "selections", "index"):
            assert state[field] == flipped[field], (case, state, flipped)
        assert 0 <= state["index"] < len(state["selections"])
        text = state["text"].encode()
        previous = 0
        for anchor, head in state["selections"]:
            assert previous <= min(anchor, head) <= max(anchor, head) <= len(text)
            text[:anchor].decode()
            text[:head].decode()
            previous = max(anchor, head)
    print(f"{len(cases)} Backspace recovery checks passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--reference", type=Path, help="Checkout of mewhhaha/helix")
    source.add_argument(
        "--oracle", type=Path, help="Prebuilt scripts/differential.py adapter"
    )
    options = parser.parse_args()
    sys.path.insert(0, str(ROOT / "scripts"))
    import differential

    subprocess.run(["make", "build/test_cases"], cwd=ROOT, check=True)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = None
        if options.oracle:
            oracle = options.oracle.resolve()
        elif options.reference:
            oracle = differential.build(options.reference.resolve(), work)
        for group in (
            search,
            multi_search,
            selection_history,
            multi_copy,
            copy_short_lines,
            multi_paste,
            search_cycles,
            reverse_windows,
            find,
            multi_find,
            multi_indent,
            multi_motion,
            multi_objects,
            multi_transform,
            multi_align,
            multi_lines,
            multi_sticky,
            multi_mapped_macro,
            multi_mapped_callbacks,
            multi_pair_dot,
            multi_dot_register,
            multi_mapped_register,
            multi_register_macro,
            multi_shift_macro,
            multi_delete_dot,
            multi_plain_delete_dot,
            multi_mixed_endings,
            multi_line_dot,
            multi_tab_dot,
            multi_indented_dot,
            multi_spaced_tabs,
            multi_mapped_sequence,
            multi_reentry_dot,
            multi_pending_history,
            multi_prompt_history,
            multi_dot,
            multi_movement_macro,
            multi_history,
            multi_interactive,
            multi_pending,
            multi_pending_follow,
            multi_macro,
            multi_repeat,
            multi_flags,
            multi_flag_edits,
            multi_reorder,
            multi_format,
            multi_delete,
            viewport,
            wrapped_search,
            history,
            editing,
            registers,
            special,
            empty_history,
        ):
            name = group.__name__
            check(name, list(group()), differential, oracle, work, EXPECTED[name])
        backspace_recovery(differential, work)
        # Prevent provider discovery from accessing the host clipboard.
        with patch.dict(
            os.environ, PATH=str(work), DISPLAY="", WAYLAND_DISPLAY="", TMUX=""
        ):
            check(
                "clipboard",
                list(clipboard()),
                differential,
                oracle,
                work,
                EXPECTED["clipboard"],
            )


if __name__ == "__main__":
    main()
