"""Random sequences of all static commands and many typed ones for windows.py.

Every static command gets a key in a submenu, including the commands without
a default binding. Those that open a picker, wait for a service or depend on
time are left out, as is wclose, which panics in the fork on the last window.
Jumps are not bound in Insert mode, where the fork restores positions from
before the text typed since the last checkpoint.
"""
from pathlib import Path
import random
import re
import string

from unicode_editing import state

ROOT = Path(__file__).resolve().parents[1]
EXCLUDED = set("""
    no_op select_register wclose search_selection search_selection_detect_word_boundaries suspend completion
    record_macro replay_macro command_palette command_mode hover signature_help code_action rename_symbol
    goto_file goto_file_hsplit goto_file_vsplit global_search select_references_to_symbol_under_cursor
    goto_reference goto_definition goto_declaration goto_type_definition goto_implementation
""".split())
NAMES = re.findall(r'Command \{ name: "(\w+)"', (ROOT / "src/term/commands/static.goose").read_text())
COMMANDS = [
    name for name in NAMES
    if name not in EXCLUDED and not re.search("picker|explorer|^dap_", name)
]
TYPED = """
    yank-join|yank-join xx|clipboard-yank|clipboard-yank-join|primary-clipboard-yank|primary-clipboard-yank-join
    clipboard-paste-after|clipboard-paste-before|clipboard-paste-replace|primary-clipboard-paste-after
    primary-clipboard-paste-before|primary-clipboard-paste-replace|buffer-next|buffer-previous|new|vsplit|hsplit
    vsplit-new|hsplit-new|buffer-close!|character-info|goto 3|goto 99|goto 0|goto x|goto|2|10|0|$
    sort|sort -r|sort -i|reflow|reflow 12|reflow 3|toggle-option auto-pairs|get-option scrolloff
    insert-output echo hi|append-output printf x|pipe tr a-z A-Z|pipe-to cat|clear-register|clear-register a
    set-register a foo|set-register b %{selection}|echo %{cursor_line} %{selection}|echo %reg{a}|noop
    line-ending|line-ending crlf|line-ending lf|indent-style|indent-style t|indent-style 3|indent-style 17
    earlier 2|later 1|earlier x|yank-diagnostic|echo %{primary_selection_range_start}|bogus
    set auto-pairs false|set scrolloff 0|set text-width 20|set default-yank-register a|set soft-wrap.enable true
    set continue-comments false|set insert-final-newline false|set search.wrap-around false|set smart-tab.enable false
""".strip().replace("\n    ", "|").split("|")
KEYS = """
    iab<esc> a(x<esc> cé<esc> o-<space>y<esc> O"<esc> i<ret><esc> i<tab><esc> v <esc> ; % "ay "ap u U ms( ms<ret>
    mr({ md( mi( ma{ miw map s\\w+<ret> S,<ret> i<C-r>a<esc> & _ <C-s> , ) x d
""".split()
ENTRY = "ABCDEFGHIJKLMNOPQRSTUVWXYZ" + string.ascii_lowercase


def bindings():
    keys = {name: ENTRY[i // 26] + ENTRY[26 + i % 26] for i, name in enumerate(COMMANDS)}
    keymap = ""
    for mode in ("normal", "select", "insert"):
        section = ""
        for name, key in keys.items():
            if key[0] != section:
                section = key[0]
                keymap += f"[keys.{mode}.Q.{section}]\n"
            if mode != "insert" or not name.startswith("jump_") or "view" in name:
                keymap += f'{key[1]} = "{name}"\n'
    return keys, keymap


def argument(rng, name):
    if name == "surround_replace":
        return rng.choice(["({", "\"'", "m[", "xy"])
    if name.startswith("select_textobject"):
        return rng.choice([*"wWpmtface(\"xg", "<lt>"])
    if name in ("find_till_char", "find_next_char", "extend_till_char", "extend_next_char", "till_prev_char",
                "find_prev_char", "extend_till_prev_char", "extend_prev_char", "replace", "surround_add",
                "surround_delete", "insert_char_interactive", "append_char_interactive"):
        return rng.choice(["a", "(", '"', "x", "<ret>", "<tab>", "<space>", "é"])
    if name in ("search", "rsearch", "select_regex", "split_selection", "keep_selections", "remove_selections"):
        return rng.choice(["a", "\\w+", "^", "[^ ]", "<space>", "\\n"]) + "<ret>"
    if name.startswith("shell_"):
        return rng.choice(["cat", "tr<space>a-z<space>A-Z", "true", "false", "grep<space>a"]) + "<ret>"
    if name in ("goto_word", "extend_to_word"):
        return rng.choice(["aa", "ab", "zz", "a<esc>"])
    if name == "insert_register":
        return rng.choice('a"#.')
    return "ab" if name == "copy_between_registers" else ""


def command_mix(count=3000, seed=90210):
    rng = random.Random(seed)
    keys, keymap = bindings()
    for _ in range(count):
        steps = []
        for _ in range(rng.randint(1, 6)):
            kind = rng.random()
            if kind < 0.12:
                steps.append(":" + rng.choice(TYPED).replace(" ", "<space>") + "<ret>")
            elif kind < 0.25:
                steps.append(rng.choice(KEYS))
            else:
                name = rng.choice(COMMANDS)
                steps.append(rng.choice(["", "", "", "2", "7"]) + "Q" + keys[name] + argument(rng, name))
        yield dict(state(rng), keys="".join(steps) + rng.choice(["", "u", "<esc>"]), keymap=keymap, commands=True)


def closed_views():
    """Closing a view or buffer keeps the mode and any unfinished insertion."""
    keymap = "".join(
        f'[keys.{mode}]\nC-q = "wclose"\nC-z = "wonly"\nC-y = ":buffer-close!"\nC-g = ":buffer-close-others!"\n'
        for mode in ("normal", "select", "insert")
    ) + 'C-e = ":echo hi"\n'
    layouts = ["", ":vsplit<ret>", ":vsplit-new<ret>", ":new<ret>", ":new<ret>:hsplit<ret>",
               ":new<ret>:buffer-previous<ret>", ":vsplit<ret>:vsplit<ret>"]
    entries = ["v", "vl", "i", "a", "ihe", "ax", "c"]
    # Closing the only view exits the editor.
    for layout in layouts:
        for entry in entries:
            for close in ["<C-q>", "<C-z>", "<C-y>", "<C-g>"]:
                if close == "<C-q>" and "split" not in layout:
                    continue
                for end in ["", "x", "l", "<esc>", "x<esc>", "x<esc>u", "x<esc>uu", "<esc>."]:
                    # Dot would close the last view of an unmodified buffer.
                    if end == "<esc>." and close == "<C-q>":
                        continue
                    yield dict(input="abc def\nxyz\n", ranges=[[3, 5]], primary=0, keymap=keymap,
                               keys=layout + entry + close + end, commands=True)
    for keys in ["c<C-q>q<esc>.", ":vsplit<ret>c<C-q>q<esc>..", "cq<C-e><esc>.", "cq<C-e><esc>.l", "ms<ret>", "vlms<ret>u"]:
        yield dict(input="abc def\nxyz\n", ranges=[[3, 5]], primary=0, keymap=keymap, keys=keys)


def remembered_columns():
    """Every static command between vertical motions that keep the column."""
    rng = random.Random(515)
    keys, keymap = bindings()
    text = "a long (first) line\n\nif x {\n\tb  = \"cé\"\n}\n\nthe last line, too\nz\n"
    size = len(text.encode())
    # Start at both ends of the document, on blank and short lines and
    # with a backward range that covers several lines.
    starts = [[(0, 0)], [(12, 13)], [(20, 20)], [(27, 28)], [(size, size)], [(size - 1, size)],
              [(size - 5, size - 6)], [(30, 3)], [(8, 9), (47, 48)]]
    for name in COMMANDS:
        key = "Q" + keys[name] + argument(rng, name)
        for ranges in starts:
            for before, count, after in [("j", "", "k"), ("k", "", "j"), ("<C-d>", "", "<C-u>"), ("vj", "2", "j")]:
                yield dict(input=text, ranges=[list(r) for r in ranges], primary=len(ranges) - 1,
                           keymap=keymap, keys=before + count + key + after)
