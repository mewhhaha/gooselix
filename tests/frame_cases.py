"""Interactive scenarios for tests/frames.py.

Each case lists the raw bytes typed at every step, or a (rows, columns)
tuple to resize. No step shows the temporary directory. The files have no
language, except in cases with grammars.
"""

import json
from pathlib import Path

PROSE = (
    "alpha beta gamma delta\n"
    "\tone tab and trailing  \n"
    "    four spaces\n"
    "        eight spaces, then a tab\there\n"
    " 漢字かな wide 🇺🇸 flag e\u0301 combining\n"
    "nbsp\u00a0here and\u202fnarrow\n"
    "\n"
    "swatch #ff8800 and (brackets [nested {deep}])\n"
    "a long line " + "with many words that keep going " * 5 + "until the end\n"
    + "".join(f"line {i} beta\n" for i in range(10, 60))
).encode()

FILES = {
    "a.txt": PROSE,
    "b.txt": b"other\nfile\n",
    "crlf.txt": b"a\r\nb\r\n",
    "empty.txt": b"",
    "binary.dat": b"\0\1\2" * 50,
    ".hidden": b"hidden\n",
    "docs/readme.txt": b"Title\n\nsome text\n",
    "docs/deep/er/still/a_rather_long_file_name_for_a_picker.txt": b"x\n",
    "sub dir/with space.txt": b"space\n",
    "漢字.txt": "漢字かな\n".encode() * 5,
    "tab\there.txt": b"tab\n",
    "new\nline.txt": b"newline\n",
    "control\x01\x7f.txt": b"control\n",
}

FORMATTER = '''[[language]]
name = "rust"
language-servers = []
auto-format = true
formatter = { command = "%s", args = [%s] }
'''
# The output popup is a block of shell code, which would depend on a grammar.
PLAIN_SHELL = '[[language]]\nname = "bash"\ninjection-regex = "^never$"\n'
PLAIN_QUERY, PLAIN_JSON = (f'[[language]]\nname = "{name}"\ngrammar = "missing"\n' for name in ("tsq", "json"))
BASE = '[editor]\nlsp.enable = false\nclipboard-provider = "none"\n'

UP, DOWN, LEFT, RIGHT = (b"\x1b[" + key for key in (b"A", b"B", b"D", b"C"))
SERVED = {"a.fk": b"alpha beta gamma\n  let foo = 1;\n    nested(line)\nmulti\nline range\nabc def\n"
          b"same line deprecated\ntail\n" + b"filler text here\n" * 25}
SERVER_FILE = Path(__file__).with_name("frame_server.py")
SERVER = f"""[language-server.frames]
command = "python3"
args = ["{SERVER_FILE}"]
[[language]]
name = "fk"
scope = "source.fk"
file-types = ["fk"]
language-servers = ["frames"]
"""

ESC, TAB, BACKTAB = b"\x1b", b"\t", b"\x1b[Z"


LONG = {"long.txt": b"short\n" * 30 + b"abc " * 60 + b"end\n" + b"x\n" * 30}


SELECTION = '"ui.selection" = { bg = "blue" }\n"ui.text" = "white"\n'
THEMES = {
    "incomplete": '"ui.text" = "white"\n',
    "syntax": '"ui.text" =\n',
    "orphan": 'inherits = "nothere"\n',
    "numeric": "inherits = 3\n",
    "circle": 'inherits = "circle"\n',
    "colors": SELECTION + '"ui.cursor" = { bg = "#12", modifiers = ["bold", "zip"] }\n"ui.linenr" = 3\n'
              '"ui.background" = { bg = "black", other = 1 }\n',
    "palette": SELECTION + '"ui.cursor" = { bg = "mine" }\n"ui.linenr" = "good"\n'
               '[palette]\nmine = "red"\ngood = "#112233"\n',
    "nested": SELECTION + '[ui.cursor]\nbg = "red"\n',
    "reversed": SELECTION + '"ui.cursor" = { modifiers = ["reversed"] }\n',
    "trail": SELECTION + '"ui.cursor.smear" = { bg = "yellow", fg = "red" }\n',
    "child": 'inherits = "dracula"\n"ui.cursor" = { bg = "pink" }\n[palette]\npink = "#00ff00"\n',
    "sub/theme": SELECTION + '"ui.cursor" = "+7"\n"ui" = { fg = "cyan" }\nrainbow = 1\n',
}


def case(*steps, config="", files=FILES, theme="", **options):
    top = f'theme = "{theme}"\n' if theme else ""
    return {"files": files, "config": top + BASE + config, "steps": list(steps), **options}


def served(*steps, config="", **options):
    """A buffer whose language server gives the answers of frame_server.py."""
    base = BASE.replace("lsp.enable = false\n", "")
    return {"files": SERVED, "config": base + config, "steps": list(steps),
            "languages": SERVER, "args": ["a.fk"], **options}


def answered(answers, *steps, config="", **options):
    """A buffer whose language server gives answers of the scenario itself."""
    return served(*steps, config=config, languages=SERVER.replace('.py"', '.py", "answers.json"'),
                  files={**SERVED, "answers.json": json.dumps(answers).encode()}, **options)


def signatures(*labels, documentation=None, **answer):
    extra = {} if documentation is None else {"documentation": documentation}
    return {"textDocument/signatureHelp": {"signatures": [{"label": label, **extra} for label in labels], **answer}}


def hover(markdown):
    return {"textDocument/hover": {"contents": {"kind": "markdown", "value": markdown}}}
def scripted(*steps, servers, config="", **options):
    """A buffer with a language server for each script."""
    names = [f"s{i}" for i, _ in enumerate(servers)]
    languages = "".join(
        f'[language-server.{name}]\ncommand = "python3"\nargs = ["{SERVER_FILE}", "--script", "$ROOT/server{i}.json"]\n'
        for i, name in enumerate(names))
    languages += f'[[language]]\nname = "fk"\nscope = "source.fk"\nfile-types = ["fk"]\nlanguage-servers = {names}\n'
    for script in servers:
        script["initialize"] = {"capabilities": {"textDocumentSync": 2, **script.pop("capabilities", {})}}
    return {"files": SERVED, "config": BASE.replace("lsp.enable = false\n", "") + config, "steps": list(steps),
            "languages": languages, "servers": servers, "args": ["a.fk"], **options}


def span(line, start, last, end):
    return {"start": {"line": line, "character": start}, "end": {"line": last, "character": end}}


def link(*area, **fields):
    return {"range": span(*area), **fields}


def click(x, y, button=0):
    return b"\x1b[<%d;%d;%dM\x1b[<%d;%d;%dm" % (button, x, y, button, x, y)


def press(x, y, button=0):
    return b"\x1b[<%d;%d;%dM" % (button, x, y)


def release(x, y, button=0):
    return b"\x1b[<%d;%d;%dm" % (button, x, y)


DOWNWARD, UPWARD, DRAG = 65, 64, 32
F1, F2, F3 = b"\x1bOP", b"\x1bOQ", b"\x1bOR"
DIRECTORY_KEYS = """[keys.normal]
F1 = "file_picker_in_current_buffer_directory"
F2 = "file_explorer_in_current_buffer_directory"
F3 = "copy_between_registers"
"""
UNUSUAL_KEYS = r'''[keys.normal.q]
a = ":echo a\tb"
b = ":echo \"x\\y\""
c = ":echo caf\u00e9 \u200b\u0301"
d = ":w  foo   bar "
e = [":w", "no_op"]
f = []
g = "@ab<lt>c"
h = "no_op"
i = ":echo 'it''s'"
j = ":wq! "
k = ":w"
C-x = ":write"
A-C-S-F5 = ":w"
"Meta-b" = ":w"
minus = ":w"
del = "delete_char_backward"
"漢" = "delete_char_backward"
"é" = "@漢字"
space = { a = "@b", b = {} }
l = ":echo \u001b"
"lt" = "@x"
"gt" = "@y"
[keys.normal]
Q = {}
g = { g = { a = "no_op" }, h = "@zz", Z = ":w" }
X = { y = "no_op" }
Z = { j = "@1", q = "move_char_left", y = {} }
z = "no_op"
"[" = [":w"]
space = { f = "no_op" }
'''
SMEAR = "[editor.cursor-smear]\nenabled = true\nduration = 60\n"
TINY = [(1, 80), (3, 80), (4, 80), (6, 80), (7, 80), (3, 4), (6, 3), (12, 5), (2, 3)]
TINY_KEYS = [b":w", ESC, b" ", ESC, b" e", ESC, b" b", ESC, b"/al", ESC, b"z", ESC, b":echo hi\r"]
GOOD_THEME = """"ui.selection" = { bg = "blue" }
string = "green"
constant = "red"
punctuation = "yellow"
"""

FILE_PICKER = (
    b" f", DOWN, DOWN, DOWN, b"\x10", b"\x04", b"\x15", b"\x1b[F", b"\x1b[H", b"txt", b" !a",
    b"\x15", b"^docs", b"\x15", b"\x14", b"\x14", b"zzz", b"\x17", b"%p", b"ath do", b"\x0b",
    b"\x01", RIGHT, b"\x0b", b"b.txt", b"\x16",
)
OPTION_TOUR = (
    b"5jv3w", ESC, b"\x06", b"i foo(\t\r", ESC, b"\x17v", b"\x17s", b"10l", b"/be\r", b"n",
    b"zt", b":vs b.txt\r", b"\x17w", b"G", b"\x02", b":o a.txt\r", b"ge", b"%", ESC,
    b";ggVv12j", b":bc!\r",
)

MARKUP = {"a.html": b"""<!DOCTYPE html>
<html lang="en">
<!-- A comment -->
<head>
  <title>One &amp; two</title>
  <script>
  {
    "name": "helix", "list": [1, [2.5, null], {"a": true}],
    "nested": {"b\\n": ["(", ")"]}
  }
  </script>
</head>
<body class='a b' data-x>
  <ul>
    <li>one
    <li>two <em>nested <b>tags</b></em>
  </ul>
  <p>First<br>line</p>
  </section>
</body>
</html>
"""}
DATA = {"a.json": b"""{
  // A comment
  "name": "helix",
  "list": [1, 2.5, null, [3, [4]]],
  "nested": {
    "alpha": 1,
    "beta": {"gamma": [true, false], "delta": "\\u00e9x"},
    "broken": [1,, 2
  },
  "last": 0
}
""", "b.json": b'{"alphabet": {}, "other": 3}\n'}
# A language without a grammar, whose text Gooselix does not color either.
UNPARSED = """[[language]]
name = "fk"
scope = "source.fk"
file-types = ["fk"]
comment-token = "//"
indent = { tab-width = 4, unit = "    " }
"""


def parsed(*steps, config="", files=DATA, **options):
    return case(*steps, config=config, files=files, args=[next(iter(files))], grammars=True, **options)


# Commands without a key of their own, on keys after Z and Q.
UNBOUND = {
    "Z": """yank_to_primary_clipboard yank_joined_to_clipboard yank_joined_to_primary_clipboard
        yank_main_selection_to_primary_clipboard replace_selections_with_primary_clipboard
        paste_primary_clipboard_after paste_primary_clipboard_before reverse_selection_contents
        yank_joined rotate_selections_first rotate_selections_last extend_line extend_line_above
        select_line_above select_line_below extend_to_line_end_newline extend_to_first_nonwhitespace
        extend_to_file_end goto_file_end make_search_word_bounded""".split(),
    "Q": """half_page_up half_page_down page_cursor_up page_cursor_down rotate_view_reverse
        extend_prev_word_end extend_prev_long_word_end extend_next_sub_word_start
        extend_prev_sub_word_start extend_next_sub_word_end extend_prev_sub_word_end
        file_picker_in_current_buffer_directory file_explorer_in_current_directory symbol_picker
        syntax_symbol_picker workspace_symbol_picker syntax_workspace_symbol_picker""".split(),
}
UNBOUND_KEYS = "".join(
    f'[keys.{mode}.{key}]\n' + "".join(f'{chr(97 + i)} = "{name}"\n' for i, name in enumerate(names))
    for mode in ("normal", "select") for key, names in UNBOUND.items())

# The value is the rest of a TOML table that starts with the command.
CLIPBOARD = """
clipboard-provider.custom.yank = { command = %s }
clipboard-provider.custom.paste = { command = %s }
"""


CASES = {
    "file picker": case(*FILE_PICKER),
    "file picker, 8 rows": case(*FILE_PICKER, size=(8, 24)),
    "file picker, 3 rows": case(*FILE_PICKER, size=(3, 8)),
    "file picker, wide": case(*FILE_PICKER, size=(40, 210)),
    "file explorer": case(
        b" e", DOWN, b"\r", DOWN, b"\r", DOWN, b"\r", b" E", b"docs", b"\r", b"\r"),
    "buffers and jumps": case(
        b":o crlf.txt\r", b":o tab\there.txt\r", b" b", DOWN, b"\r", b" b", b"\x04", ESC,
        b"%", b"\x13", b" j", DOWN, b"\r", b" '", b"\x0e", b"\r", b"vjj ", b"j", ESC,
        config='bufferline = "always"\n'),
    "resize a picker": case(b" f", b"txt", (10, 60), (30, 120), (5, 12), (24, 80), DOWN, ESC),
    "command palette": case(
        b" ?", b"goto", DOWN, DOWN, b"\x04", b"\x15", b" %b", b"ind g", b"\r"),
    "prompts": case(
        b"/al", b"pha", ESC, b"/[", b"\r", b"/\x12", b"/", ESC, b"s\\w", b"+", b"\r", b",",
        b"%s", b"alpha", ESC, b"/be\r", b"/", UP, DOWN, ESC, b":echo a b c", b"\x01", b"\x05",
        b"\x02\x02", b"\x17", b"\x15", ESC, b":e" + UP, ESC, b"|cat", b"\r", b"!echo x", b"\r",
        b"S,\r", b"K.\r", b"&", b":goto 3", ESC, b":5", b"0", b"\x7f\x7f", b"\r"),
    "completed arguments": case(
        b":theme \t", TAB, TAB, TAB * 5, BACKTAB, b"\r", b":theme gru", TAB, ESC, b":set \t",
        TAB * 3, ESC, b":toggle cur\t", ESC, b":lang r", TAB, ESC, b":w ", ESC, b":write-", ESC,
        b":help", ESC, b":open ./d", TAB, TAB, ESC, b":cd ", TAB, ESC, b":bc ", TAB, ESC),
    "info boxes": case(
        b"g", ESC, b"m", b"i", ESC, b"ma", ESC, b"ms", ESC, b"z", ESC, b"Z", b"j", ESC, b" ",
        b"w", ESC, b"\x17", b"n", ESC, b"[", ESC, b"]", ESC, b" G", ESC, b"i\x18", ESC, b"r",
        ESC, b"f", ESC, b"12", b"3", ESC, b'"ay', b'"', ESC, b'"a', ESC, b"i\x12", b"a", ESC),
    "jump labels": case(
        b"gw", b"b", b"a", b"vgw", b"c", ESC, b"gw", ESC, b"5ggzt", b"zz", b"zb", b"gt", b"gc",
        b"gb", b"\x04", b"\x15", b"\x02"),
    "insert": case(
        b"i", b"al", b"\x0e", b"\x0e", b"\x03", ESC, b"oxx(", b"[", b"{", b"\r", b"\x7f", b'"',
        b"'", b"\x17", b"\x15", b"\x0b", b"\x1b[3~", b"\x04", TAB, BACKTAB,
        b"\x1b[200~pasted\ntext\there\x1b[201~", ESC, b"\x1b[200~p2\n\x1b[201~", b"u", b"U"),
    "repeat a register paste": case(b'"ay', b"i\x12a", ESC, b".", b"j.", b"i\x12@", ESC, b"."),
    "mouse": case(
        click(10, 3), b"\x1b[<0;10;5M", b"\x1b[<32;20;6M", b"\x1b[<0;20;6m", b"\x1b[<65;20;6M",
        b"\x1b[<64;20;6M", click(2, 4), click(8, 7, 16), click(8, 9, 8), b"\x17v", click(10, 3),
        click(60, 3), click(40, 3), click(60, 23), click(60, 8, 2), click(60, 8, 1), b"\x1b[I",
        b"\x1b[O"),
    "mouse selections": case(
        click(10, 3), click(12, 5) * 3, click(12, 5, 8), press(8, 2) + press(12, 3, DRAG) + press(20, 8, DRAG),
        press(20, 1, DRAG), release(20, 1), b"d", b"u", click(3, 5), click(70, 4), click(10, 20), click(10, 23),
        b"v", click(12, 8), ESC, b"i", click(12, 8), b"X", press(14, 2) + press(20, 2, DRAG) + release(20, 2), ESC),
    "mouse over layers": case(
        b" f", click(10, 6), press(10, 6, DOWNWARD), press(60, 8, DOWNWARD), ESC, b"\x17v", b"\x17s",
        press(10, 3, DOWNWARD), press(60, 3, DOWNWARD), press(60, 18, DOWNWARD), click(40, 5),
        press(38, 3) + press(60, 3, DRAG) + release(60, 3), b":set mouse false\r", click(10, 3),
        config="scroll-lines = 1\n"),
    "mouse paste": case(
        press(8, 2) + press(12, 3, DRAG) + release(12, 3), click(10, 8, 1), b'"aP',
        b":set middle-click-paste true\r", click(10, 8, 1), click(10, 9, 9),
        config='middle-click-paste = false\nmouse-yank-register = "a"\n'),
    "focus and pasted text": case(
        b"\x1b[O", b"\x1b[I", b"\x1b[200~multi\nline\tpaste\x1b[201~", b"i\x1b[200~x\ry\r\nz\x1b[201~", ESC,
        b" f\x1b[200~b.txt\x1b[201~", ESC, b":\x1b[200~echo a\nb\x1b[201~", b"\r", b"/\x1b[200~be\x1b[201~", b"\r",
        b"v\x1b[200~Q\x1b[201~", ESC, b"f\x1b[200~e\x1b[201~", b"\x1b[200~\x1b[201~", b"u"),
    "underlines and modifiers": case(
        b":theme lines\r", b"%", ESC, b":set cursorline true\r", b"j", b"5l", b"v2w", ESC, config="undercurl = true\n",
        themes={"lines": '"ui.text" = { underline = { style = "curl", color = "red" } }\n'
                '"ui.selection" = { bg = "blue", underline = { style = "dotted" } }\n'
                '"ui.linenr" = { underline = { style = "double_line" }, modifiers = ["dim", "italic",'
                ' "crossed_out", "slow_blink", "rapid_blink", "hidden"] }\n'
                '"ui.cursorline.primary" = { underline = { style = "dashed", color = "#102030" } }\n'
                '"ui.statusline" = { underline = { style = "line", color = 7 }, modifiers = ["reversed", "bold"] }\n'}),
    "shell filters": case(
        b"%|tr a-z A-Z\r", b"u", b"%s\\w+\r", b"|cat; echo x\r", b"\x1b;", b",", b"|echo err >&2; exit 4\r",
        b"|nonexistent\r", b"!echo hi\r", b"!printf 'a\\nb'\r", b"!printf '\\377x'\r",
        b"!echo %{cursor_line} %sh{echo in}\r", b"%s\\w+\r", b"$grep -q a\r", b"$false\r", ESC,
        files={"a.txt": b"alpha beta\ngamma\ndelta\n"}),
    "shell output": case(
        b":pipe tr a b\r", b":insert-output echo 1\r", b":append-output echo 2\r", b":sh echo e >&2; exit 3\r",
        ESC, b":run-shell-command seq 60\r", b"\x04", b"\x04", b"\x15", ESC, b":sh kill -9 $$\r", ESC,
        b":sh printf '\\033[31mred\\tx\\r\\nb\\001l\\177u\\re\\302\\205'\r", ESC, b":echo %sh{echo a; echo b}\r",
        b":echo %sh{false}\r", files={"a.txt": b"alpha beta\ngamma\ndelta\n"}, languages=PLAIN_SHELL),
    # Helix lists the registers in the random order of a hash map, so the
    # keys never pause while that list is open.
    "registers": case(
        b"wy", b"/\x12\"", b"\r", b":\x12\"", b"\x15", b":\x12%", ESC, b"\"#p", b"\"%P", b"\".P", b"\"%y",
        b"\"/p", b"\":p", b"\"_p", b"%s\\w+\r", b"y", b",", b":yank-join ,\r", b"\"cY", b"\"cR", b"3\"cp",
        b"Qi1\x1bQ", b"q", b"\"@p", b"\"zQjQ", b"\"zq", b"\"yq", b"i\x12c",
        files={"a.txt": "alpha beta\ngamma 界\ndelta\n".encode()}),
    "formatter": case(
        b":fmt\r", b"u", b"ix\x1b", b":w\r", files={"a.rs": b"fn main(){}\n"},
        languages=FORMATTER % ("sed", '"s/main/other/"')),
    "failed formatter": case(
        b":fmt\r", b"ix\x1b", b":w\r", files={"a.rs": b"fn main(){}\n"},
        languages=FORMATTER % ("sh", '"-c", "echo no >&2; exit 2"')),
    "missing formatter": case(
        b":fmt\r", b"ix\x1b", b":w\r", files={"a.rs": b"fn main(){}\n"},
        languages=FORMATTER % ("nosuch", "")),
    "cursor smear": case(
        b"w", b"5j", b"gg", b"jw", b"3jl", b"i", b"x", ESC, b"ve", ESC, b" ", ESC, b":", ESC, b"\x17v",
        b"\x17w", b"\x04", b"ge", b"gg", b"jjglhh", b"4j", b"\x1b[O", b"\x1b[I", b"wwgg", b"gw", b"ab", (10, 40),
        b"j", b":theme colors\r", b"i", ESC, b":theme reversed\r", b"l",
        b":theme trail\r", b"%", b":set cursor-smear.enabled false\r",
        b"j", config=SMEAR, env={"TERM": "xterm-kitty"}, themes=THEMES),
    "cursor smear shapes": case(
        b"2jw", b"i", b"\x0e", ESC, b"v5l", b"j", ESC, b"gl", b"5j", b"ge", (10, 26), b"gg", b"8jll", b"4h",
        config=SMEAR + 'max-distance = 3\n[editor.cursor-shape]\nnormal = "bar"\ninsert = "underline"\n'
        "[editor.soft-wrap]\nenable = true\n", env={"TERM": "xterm-kitty"}),
    "resize splits": case(
        b"\x17v", b"\x17s", b"\x17v", (24, 30), (6, 30), (4, 9), (3, 4), (24, 80),
        b"\x17o", (12, 200)),
    "gutters": case(
        *OPTION_TOUR, config='gutters.layout = ["spacer", "line-numbers", "diagnostics"]\n'
        'gutters.line-numbers.min-width = 1\nline-number = "relative"\ncursorline = true\n'
        "cursorcolumn = true\nrulers = [10, 40, 200]\n"),
    "soft wrap": case(
        *OPTION_TOUR, config="soft-wrap.enable = true\nsoft-wrap.max-wrap = 60\n"
        'soft-wrap.wrap-indicator = "漢>"\ntext-width = 40\n'
        "soft-wrap.wrap-at-text-width = true\n"),
    "whitespace and guides": case(
        *OPTION_TOUR, config='whitespace.render = "all"\nwhitespace.characters.tabpad = "-"\n'
        'indent-guides = { render = true, character = "┆", skip-levels = 1 }\n'),
    "selected whitespace": case(
        *OPTION_TOUR, config='whitespace.render = { default = "all", tab = "none" }\n'
        'indent-guides = { render = true, rainbow-option = "dim" }\n'),
    "themes": case(
        *(step for name in THEMES for step in (f":theme {name}\r".encode(), b"vj", ESC)),
        b":theme adwaita-dark\r", b"vj", ESC, b":theme catppuccin_latte", ESC, b":theme no\r",
        themes=THEMES, config='whitespace.render = "all"\nindent-guides.render = true\nbufferline = "always"\n'
        "cursorline = true\ncursorcolumn = true\nrulers = [30]\ncolor-modes = true\n", size=(18, 70)),
    "invalid settings": case(b"\r", b"x", b":conf\t", config='cursorline = true\nscrolloff = "x"\n'),
    "invalid languages": case(
        b"\r", b"x", b":conf\t", config="cursorline = true\n",
        languages='[[language]]\nname = "rust"\nindent = { tab-width = 30, unit = "x" }\n'),
    "no syntax tree": case(
        b" s", b"\x1bo", b"\x1bi", b"\x1bn", b"\x1ba", b"]f", b"mam", b"mif",
        b":tree-sitter-highlight-name\r", ESC, b":tree-sitter-layers\r", ESC, b":tree-sitter-subtree\r",
        ESC, b" S", b"alpha", b"\x1b[B", ESC),
    "no repository": case(b" g", b"a", b"\r", ESC, b" ga\r", b"l"),
    "diagnostics": served(
        b"j", b"j", b"3j", b"j", b"]d", b"]d", b"[d", b"]D", b"[D", b"ix", ESC, b" d", DOWN, ESC,
        b":set end-of-line-diagnostics disable\r", b"gg", b"j", ESC),
    "diagnostics in a small window": served(b"3j", b"]D", b"[D", b"]d", b"20j", b"[d", size=(8, 34)),
    "inline diagnostics": served(
        b"j", b"3j", b"j", b"w", b"l", b"gg", b"\x05\x05\x05", b"20j", b"gg", b":set soft-wrap.enable true\r",
        (24, 40), b"j", (24, 30), config='inline-diagnostics.cursor-line = "hint"\n'
        'inline-diagnostics.other-lines = "hint"\nend-of-line-diagnostics = "hint"\n'),
    "limited inline diagnostics": served(
        b"j", b"6j", b"w", b"gg", config='inline-diagnostics.cursor-line = "warning"\n'
        "inline-diagnostics.max-wrap = 5\ninline-diagnostics.prefix-len = 3\n"
        'inline-diagnostics.max-diagnostics = 2\nend-of-line-diagnostics = "disable"\n'),
    "diagnostics on the cursor line": served(
        b"j", b"3l", b"j", b"3j", b"gg", b"10l", b"\x05", b"/abc\r", b":theme gruvbox\r", b"j",
        b"3Cl", config="cursorline = true\ncursorcolumn = true\nlsp.display-color-values = true\n"
        'inline-diagnostics.cursor-line = "hint"\ninline-diagnostics.other-lines = "warning"\n'),
    "color swatches and hints": served(
        b"w", b"j", b"izz", ESC, b"v3l", ESC, b"x", b"d", b"u", config="lsp.display-inlay-hints = true\n"),
    "server popups": served(
        b" k", b"\x04", b"\x04", b"\x15", ESC, b" s", b"be", ESC, b"20j", b" h", b"l"),
    "reopened server pickers": served(
        b" s", b"be", b"\r", b" '", b"\x15", DOWN, ESC, b" '", ESC, b":new\r", b" '", DOWN, b"\r",
        b" d", DOWN, b"\r", b" '", DOWN, b"\r", b" D", ESC, b" '", ESC, b" '"),
    "completion": served(
        b"o", b"al", b"\x0e", b"\x0e", b"\x0e", ESC, b"o", b"foo(", b"1,", ESC, b"ofoo ", ESC, b"o.", ESC,
        b"jllla", b"b\x7f\x7f", ESC, b"i", ESC),
    "wide hints and labels": served(
        b"40l", b"3h", b"h", b"h", b"h", b"h", b"h", b"h", b":vs\r", b"40l", b"3h", b"h", b"h", b"h", b"oal", b"\x0e", b"\x0e",
        languages=SERVER.replace('.py"', '.py", "wide"'), config="lsp.display-inlay-hints = true\n", size=(24, 27)),
    "control characters in labels": served(
        b"oal", b"\x0e", b"\x0e", b"\x0e", ESC, b" s", DOWN, ESC, b" d", ESC, b" D", ESC,
        languages=SERVER.replace('.py"', '.py", "control"'), config="lsp.display-inlay-hints = true\n"),
    "suggestions in every pane": served(
        b":vs\r", b"oa", b"\x0e\x0e", b"\x0e", b"\x0e", b"\x10", ESC, b"h", b":hs\r", b"oal", b"\x0e", b"\x0e", b"x", b"\x17k",
        size=(24, 80)),
    "completion below the mouse": served(
        b"oal", press(12, 5, DOWNWARD), b"\x0e", b"\x0e", press(12, 5, DOWNWARD), b"\x0e", b"\x03", ESC,
        b"oal", b"\x0e", press(12, 5, DOWNWARD) * 2, b"\x10", b"x", ESC, size=(14, 66)),
    "views of prompt commands": case(
        b"ix\x1b", b"3G%", b":hsplit\r", b"\x17k", b":vsplit\r", b"l", b"ggd", b"ge", b":earlier\r", b"l",
        b"\x1b\x1b;", b"vggy", b"ge", b":later\r", b":vsplit b.txt\r", size=(16, 60)),
    "locations on long lines": case(
        b"l", b":goto 1", ESC, b":goto 1\r", b" j", b"\x1b[B\r", b"h", b" /end", b"\r", b"h", b":goto 2\r",
        b"/end", ESC, b"/end\r", b":goto x\r", b"gg", b":goto 40", ESC, files=LONG, args=("long.txt:31:200",), size=(12, 40)),
    "statusline": case(
        *OPTION_TOUR, config='color-modes = true\npopup-border = "all"\n'
        'cursor-shape = { insert = "bar", normal = "block", select = "underline" }\n'
        '[editor.statusline]\nleft = ["mode", "spacer", "file-base-name", "read-only-indicator",'
        ' "file-modification-indicator"]\ncenter = ["file-name", "separator",'
        ' "total-line-numbers"]\nright = ["position-percentage", "file-encoding",'
        ' "file-line-ending", "file-type", "register", "file-indent-style",'
        ' "primary-selection-length"]\nseparator = "|"\n'
        'mode = { normal = "NORMAL", insert = "INSERT", select = "漢" }\n'),
    "syntax movements": parsed(
        b"jjwl", b"\x1bo", b"\x1bo", b"\x1bi", b"\x1bn", b"\x1bp", b"\x1ba", b",", b"\x1bI", b",", b"\x1be",
        b"\x1bb", b"4ggf[mm", b"mm", b"mi[", b"ma{", b"2mam", b"mie", b"mae", b"]e", b"2]e", b"[e", b"mic",
        b"ggmac", b"]c", b"]f", b"v]e", b"]e", ESC, b"%\x1bs", b"\x1bo", b","),
    "syntax editing": parsed(
        b"3ggo", b'"x": {', b"\r", b'"y": [', b"\r", b"1", ESC, b"u", b"U", b"5gg", b"O", b"a", ESC, b"%=", b"\x03",
        b"\x03", b"ggd", b"u", b"f{r[", b"mm", b"u", b"3ggA\r\r", ESC, b"4ggms(", b"md(", b"mr[{", b"7ggxd", b"p", b".",
        b"ge", b"o", ESC, b"4gg13li\t", ESC, b"\x1b.", b"2\x1b."),
    "syntax pickers": parsed(
        b" s", b"a", b"%kind struct", ESC, b" S", b"alpha", DOWN, b"\r", b" '", ESC, b" s", DOWN, b"\r",
        files={**DATA, ".git/HEAD": b"ref: refs/heads/main\n"}),
    "syntax commands": parsed(
        b"4gg14l", b":tree-sitter-scopes\r", b":tree-sitter-highlight-name\r", b":tree-sitter-layers\r",
        b"\x1bo:tree-sitter-subtree\r", ESC, b"8gg14l", b":tree-sitter-scopes\r", b":tree-sitter-highlight-name\r",
        b":tree-sitter-layers\r", b"\x1bo:tree-sitter-subtree\r", ESC, b"%:tree-sitter-subtree\r", b"\x04", ESC,
        b"3gg:tree-sitter-highlight-name\r", files=MARKUP, size=(40, 100), languages=PLAIN_QUERY),
    "injected syntax": parsed(
        b"8gg", b"f{", b"\x1bo", b"\x1bo", b"\x1bo", b"\x1bi", b"mm", b"mix", b"max", b"o1", ESC, b"o[\r", ESC, b"uu",
        b"6ggdd", b"u", b"14ggo", b"<b>", b"\r", ESC, b"\x03", b"u", b"]x", b"[x", b"v]x", b"]x", ESC, b"17ggO", ESC,
        b"x\x03", b"%\x03", files=MARKUP, size=(26, 70)),
    "syntax colors": parsed(
        b"8ggf[", b":theme gruvbox\r", b":theme github_light\r", b":theme base16_transparent\r", b":theme onedark\r",
        b":set rainbow-brackets false\r", b"i(", ESC, b"6ggx", b"v3j", ESC, b":sp a.html\r", b"iz", ESC, files=MARKUP,
        config="rainbow-brackets = true\ncursorline = true\nindent-guides.render = true\n"
        'whitespace.render = "all"\n', size=(26, 70)),
    "completed paths and patterns": case(
        b"o./x\x7f", b"d", ESC, b"o" + b"./dir/ho", ESC, b"gg%*", b"s", ESC, b"/", UP, ESC,
        files={"a.txt": b"one foo(\n  bar\tx \x01 \r\n z\x7f\xe2\x80\x8bend\n",
               "dir/hood": b"", "dir/shoe/a": b"", "dir/much_longer_name_of_a_file": b""}),
    "clipboard commands without keys": case(
        b"Z", ESC, b"%s\\w+\r", b"Za", b":reg\r", ESC, b"Zb", b":reg\r", ESC, b"Zc", b":reg\r", ESC, b",Zd", b":reg\r",
        ESC, b"wZe", b"Zf", b"Zg", b"xs\\w+\r", b"2Zc", b"Zi", b"Zh", b"Zk", b"Zj", b":reg\r", ESC,
        b":primary-clipboard-yank-join ,\r", b":primary-clipboard-paste-after\r", b":primary-clipboard-paste-before\r",
        b":primary-clipboard-paste-replace\r", b":clipboard-yank-join -\r", b":clipboard-paste-after\r",
        b":clipboard-paste-before\r", b":clipboard-paste-replace\r", b"u",
        files={"a.txt": b"one two\n  three four_five\n\nsix\n"}, config=UNBOUND_KEYS, size=(20, 80)),
    "custom clipboard commands": case(
        b'"*p', b"w", b'"+yw', b'"+yy', b'"*P', b"%", b'"*y', b'"*p', b":show-clipboard-provider\r", b":reg\r",
        files={"a.txt": b"one two\n", "clip": b"CLIP", "prim": b"PRIM"}, size=(20, 80), config="""
clipboard-provider.custom.yank = { command = "cat", args = ["clip"] }
clipboard-provider.custom.paste = { command = "tee", args = ["clip"] }
clipboard-provider.custom.yank-primary = { command = "cat", args = ["prim"] }
clipboard-provider.custom.paste-primary = { command = "tee", args = ["prim"] }
"""),
    "movements without keys": case(
        b"Q", ESC, b"5gg", b"Qb", b"Qb", b"Qa", b"Qd", b"Qc", b"9gg4wvQf", b"Qg", b"Qh", b"Qj", b"Qi", b"Qk", ESC, b"Zn",
        b"2Zn", b"3Zo", b"Zl", b"2Zl", b"Zm", b"2Zm", b"kvZq", b"Zp", b"*Zt", b"/", ESC, b"gg", b"vZr", ESC, b"Zs",
        b":vs\r", b":hs\r", b"Qe", b"Qe", config=UNBOUND_KEYS, size=(20, 80)),
    "pickers without keys": parsed(
        b"Qn", ESC, b"Qo", b"last", b"\r", b"Qp", ESC, b"Qq", b"other", b"\r", b"Qm", ESC, b"Ql", ESC,
        b":config-open-workspace\r", b"Ql", ESC, b"Qm", files={**DATA, ".git/HEAD": b"ref: refs/heads/main\n",
        ".helix/config.toml": b""}, config=UNBOUND_KEYS),
    "no grammar": case(
        b"o{\ra(\r", ESC, b"k", b"\x1bo", b"\x1bn", b"\x1ba", b"mm", b"mam", b"]f", b"mif", b" s", b" S", b"abc", ESC,
        b"x\x03", b"%=", b":tree-sitter-scopes\r", b":tree-sitter-layers\r", b":tree-sitter-subtree\r",
        b":tree-sitter-highlight-name\r", files={"a.fk": b"one {\n  two(\"three)\")\n}\n"}, args=["a.fk"],
        languages=UNPARSED + PLAIN_JSON),
    **{f"tiny windows{' with a tab bar' * bool(tabs)}{' and splits' * bool(splits)}": case(
        *splits, *[step for size in TINY for step in [size, *TINY_KEYS]],
        config=f'bufferline = "{"always" if tabs else "never"}"\n')
       for tabs in (False, True) for splits in ((), (b"\x17s", b"\x17v", b"\x17s"))},
    "wide characters at the edges": case(
        b"\"", ESC, b" ", ESC, b"g", ESC, b" f", ESC, b" b", ESC, (24, 81), b" ", ESC, b" f", ESC, b" b", ESC, b"mi", ESC,
        (23, 72), b" e", ESC, "%s漢\r".encode(), b"g", ESC, b" ", b"/", files={
            "a.txt": "".join(" " * (i % 2) + "漢字かな混じり文" * 9 + "\n" for i in range(30)).encode(),
            "漢" * 18 + ".txt": b""}, args=["a.txt", "漢" * 18 + ".txt"],
        config='statusline.right = ["file-name", "mode"]\nstatusline.center = ["file-name"]\n'),
    "mouse without an effect": case(
        click(60, 23), click(20, 24), press(20, 24, UPWARD), release(20, 5), click(3, 5), click(12, 5, 3), b"\x17v",
        click(41, 7), press(60, 6, DOWNWARD), b"v", click(41, 9), ESC, b"i", click(12, 2, 2), b"l", ESC),
    "mouse paste register": case(
        b'v3l"ay', ESC, b"wv2ly", ESC, click(12, 4, 1), b"u", click(12, 5, 9), b"u", b"\x17v", click(60, 6, 9),
        click(60, 1, 1), b"%", click(20, 3, 9), b"u", config='mouse-yank-register = "a"\n'),
    "no lines per scroll": case(
        b"8j", press(12, 4, DOWNWARD), b"20j", b"zt", press(12, 4, UPWARD), press(12, 4, DOWNWARD), b"\x17v",
        press(5, 4, UPWARD), press(60, 4, DOWNWARD), config="scroll-lines = 0\nsoft-wrap.enable = true\n"),
    "two escapes": case(
        b"v2l", b"\x1b\x1b", b"v2l", b"\x1b\x1b[B", b"ix", b"\x1b\x1b", b":", b"\x1b\x1b", b"\x1b[27;5;120~", b"\x1b[E",
        b"\x1b[1;2Z", b"\x1bOE", b"j"),
    "scratch buffer commands": case(
        b" d", ESC, b" D", ESC, b":lang \t", ESC, b":set-language \x1b[Z", ESC, click(3, 1), b"ga", b"gf", b":o b.txt\r",
        b":o docs/\r", b"..", ESC, b" b", DOWN, ESC, args=[]),
    "buffer picker order": case(
        b":o b.txt\r", b":o crlf.txt\r", b":o empty.txt\r", b"ga", b" b", ESC, b":b a.txt\r", b" b", DOWN, b"\r",
        b"\x17v", b":o docs/readme.txt\r", b"\x17w", b" b", ESC, b":bc\r", b" b", b"zz", ESC),
    "prompt keys": case(
        b":o b", b"\t", b"\x1b[Z", b"\x04", b"\x0b", b"\x1bd", b"\t", b"\x01", b"\x7f", b"\x17", b"\x15", ESC,
        b"v3ly", ESC, b":echo ", b"\t", b"\x12", b'"', b"\x13", b"\x01", b"\x13", ESC, b"$a", b":\x13", ESC,
        b":theme a", b"\t", b"\x10", ESC, b":goto 9", b"\x10", b"0", ESC, b"/four", b"\x10", b"\x0e", ESC),
    "pages of a resized picker": case(
        b" f", b"\x04", (12, 80), b"\x04", b"\x15", b"\x1b[6~", b"\x1b[F", (30, 100), b"\x15", ESC, b" '", b"\x04",
        ESC, b" ?", b"\x04", b"\x04", (12, 80), b"\x15", ESC,
        files={"a.txt": PROSE, **{f"d{i % 3}/file_{i:02}.txt": b"x\n" * i for i in range(40)}}),
    "reloaded views": parsed(
        b"2n3x", b"\x17F", b"\x17t", b":rla\r", b"\x17k", b"j", b":vs\r", b"gg", b":rla\r", size=(12, 40)),
    "missing directory entries": case(b":open /~", ESC, b":open ./~", ESC),
    "names after shell commands": case(
        b":sh cat   ", ESC, b":sh cat  ./", b"  ", ESC, b":sh cat 'su", b"b'", b" ", ESC, b"|", b"cat  ", b"b", b".txt  ", ESC,
        b"!c", b"at ", b"x ", ESC, b":sh   ", b'cat "b', b'" ', b"\t", ESC, b":pipe cat ", b"b.txt b", b" ", b"\x1b[Z", ESC),
    "crlf in a small window": case(b"O\r", ESC, b":line-ending crlf\r", b"j", size=(6, 30)),
    "panes sharing a row": case(
        b"\x17s", b"\x17s", b"\x17v", b"j", b"\x17k", b"5j", b"\x17w", b"x", size=(5, 20)),
    "unknown flags": case(b":w -x ", ESC, b":w -x a", b"\t", ESC, b":sort -q -", b"\t", ESC),
    "counts across the mouse": case(
        b"3\x1b[200~ab\x1b[201~", b"l", b"3", press(20, 9), b"l", release(20, 9),
        b'"a', click(9, 3), b"y", b"Z", b"\x1b[200~c\x1b[201~", b"j", click(9, 4), b"k", ESC,
        config="mouse = true\n"),
    "paste under a menu": served(
        b"oal", b"\x1b[200~ph\x1b[201~", ESC, b"oal", b"\x1bOP", b"\x1b[2~", b"\x0e", b"x", ESC),
    "deletion under a menu": served(
        b"oal beta gamma", b"\x1b[D" * 11, b"\x18", b"\x1bd", b"\x1b[3~", b"\x0e", b"\x0e", b" ", ESC,
        config="[editor.lsp]\ndisplay-color-swatches = false\n"),
    "documentation with a color": served(
        b"ofoo(", b"\x10", b"\x10", ESC, config="[editor.lsp]\ndisplay-color-swatches = false\n"),
    "signature after a movement": served(b"ofoo(x", b"\x03", b"\x1b[F", b"\x1b[H", ESC),
    "theme without a selection": parsed(
        b"vj", ESC, b":theme\r", b"/a(b|c)", ESC, b":theme good", ESC, b":theme bad", ESC, b":config-reload\r",
        b":theme good\r", b"j", b":theme bad\r", b":config-reload\r",
        b":theme\r", b" f", b"a.json", ESC, themes={"bad": '"ui.text" = "white"\n', "good": GOOD_THEME},
        theme="bad"),
    "names of unfocused modes": case(
        b"v", b"\x17v", b"i", ESC, files={"t\tb\x01\u200b漢.txt": b"a\n"}, args=["t\tb\x01\u200b漢.txt"],
        config='statusline.mode = { normal = "N\\tO\\u0001漢", insert = "", select = "é\\nS" }\n'
               'statusline.right = ["file-name", "mode", "position"]\n'),
    "clipboard programs that stay": case(
        b'"+y', b'"+p', b'"*y', files={"a.txt": b"one two\n", "clip": b"CLIP"}, size=(10, 60), config=CLIPBOARD % (
            '"sh", args = ["-c", "cat clip; sleep 7 >/dev/null &"]', '"sh", args = ["-c", "sleep 7 &"]')),
    "clipboard programs without a name": case(b'"+y', b'"+p', size=(10, 60), config=CLIPBOARD % ('""', '""')),
    "clipboard programs that stop reading": case(
        b'%"+y', files={"a.txt": b"x\n" * 100000}, size=(10, 60), config=CLIPBOARD % (
            '"false"', '"sh", args = ["-c", "exec <&-; exit 4"]')),
    "suspending a session leader": case(b"\x1a", b"j", b"x"),
    "tabs as wrap indicators": case(
        b"4l", b"l", b"10l", files={"a.txt": "漢字 ab\tcd ".encode() * 12 + b"\n"}, size=(12, 30),
        config='cursorcolumn = true\nsoft-wrap.enable = true\nsoft-wrap.wrap-indicator = "\\t"\n'),
    "rulers over cursor columns": case(
        b"gl", b"C", b"C", files={"a.txt": b"one two\nthree four\nfive\n"}, theme="t",
        themes={"t": '"ui.cursorcolumn" = { bg = "blue", fg = "red" }\n"ui.virtual.ruler" = { bg = "yellow" }\n'},
        config="cursorcolumn = true\nrulers = [7, 10]\n"),
    "patterns without a grammar": case(
        b"/o", b"\x1b[D", ESC, b"sx", ESC, theme="t", themes={"t": '"ui.text" = { bg = "blue", modifiers = ["italic"] }\n'}),
    "fields without a name": case(
        b":o b.txt\r", b" b", b"%f ", b"%", b" ", b"*", b"\x1b[D" * 4, b"\x05", b"%%", b" 2", b"\x1b[D" * 3, ESC,
        theme="t", themes={"t": '"ui.picker.header.column" = "red"\n"ui.picker.header.column.active" = "blue"\n'}),
    "files in the root directory": case(b":o /nothing:here\r", b" b", ESC, b" j", ESC),
    "register names for a hidden picker": case(
        b"w", b"y", b" f", b"\x12", b"\x06", ESC, b" '", b'"', b"b", ESC, b" /", b"\x12\x17", b"\x13", b" '", b"ab", ESC),
    "patterns that are not finished": case(b" /", b"(", b"a", b"\x0e", b"*)", ESC),
    "headings in a narrow picker": case(
        b" ?", b"w", ESC, size=(12, 40), theme="t", themes={"t": '"ui.picker.header.column" = { bg = "red" }\n'}),
    "line breaks in the jump list": case(
        b":o d/ddd.zzz\r", b":o a.txt\r", b" j", b".", ESC, b"x", b"\x13", b"2x", b"\x13", b" j", b"%c b", ESC, b" j", b"%c d g",
        ESC, files={"a.txt": b"\nab\r\ncd\r\nef gh\r\n", "d/ddd.zzz": b"beta\n\n"}, size=(20, 100)),
    "register names while a prompt is open": case(
        b'"a', b"/", b"o", ESC, b'"b', b":", ESC, b'"c', b"|", ESC, b'"d', b" f", ESC, b'"e', b"s", b"o\r",
        config='statusline.right = ["register", "position"]\n'),
    "popup over a restored view": case(
        b"%", b"s", b"[", (8, 60), b"\r", ESC, b"j", files={"a.txt": b"line\n" * 20}, size=(24, 60)),
    "fields that are empty or left out": served(
        b"o", b"al", b"\x18", b"\x0e", b"\x0e", b"\x0e", b"\x0e", ESC, b"u", b"gg", b" d", ESC,
        languages=SERVER.replace('.py"', '.py", "bare"'), config='end-of-line-diagnostics = "hint"\n'),
    "words after an empty request": served(
        b"o", b"\x18", b"a", b"l", b"p", ESC, languages=SERVER.replace('.py"', '.py", "bare"')),
    "words that the menu keeps": case(
        b"o", b"Al", b"\x18", b"P", b"s", ESC, b"o", b"'bet", b"\x18", b"a", b"\x7f", b"a", b"\x0e", ESC,
        files={"a.txt": b"Alps beta gamma\n"}),
    "signature past the end of the list": answered(
        signatures("f(a)", "g(b)", activeSignature=5), b"a", b"\x1bp", b"\x1bp", b"\x1bn", b"\x1bn", b"(", ESC),
    "signatures without text": answered(signatures("", "f(\n  a,\n\n  b)", documentation=""), b"a", b"\x1bn", ESC),
    "counter in a narrow signature popup": answered(
        signatures(*["f(a)"] * 12, documentation="x " * 30), b"a", b"\x1bp", (12, 9), (12, 7), (12, 5), (5, 30),
        size=(12, 14)),
    "signature with an empty code block": answered(signatures("f(a)", documentation="```\n\n```"), b"a", ESC),
    "blanks at the edge of a popup": answered(
        {**hover("```\n" + "x" * 30 + " " * 12 + "def\n" + "x" * 36 + " \n" + "x" * 30 + "\u00a0" * 12 + "y\n"
                 + "x" * 20 + " " * 50 + "z\n```"),
         **signatures("f(a)", documentation="```\n" + "x" * 36 + " \n" + "ab" + " " * 60 + "\nz\n```")},
        b" k", ESC, b"a", ESC, size=(18, 40)),
    "hints past the end of a line": answered(
        {"textDocument/inlayHint": [
            {"position": {"line": 6, "character": 10}, "label": ": u8", "kind": 2, "paddingRight": True},
            {"position": {"line": 6, "character": 8}, "label": "a\tlong hint", "kind": 2},
            {"position": {"line": 6, "character": 14}, "label": "   ", "kind": 1}]},
        b"O", ESC, config="lsp.display-inlay-hints = true\nlsp.inlay-hints-length-limit = 6\n"),
    "scrolling to new lines below a diagnostic": served(
        b"5j", b"2jO", ESC, b"\x04", b"O", b"x", ESC, b"P", b"uu", config='inline-diagnostics.other-lines = "hint"\n', size=(18, 120)),
    "deletion at the start of the text": answered(
        {"textDocument/completion": [{"label": "gamut"}, {"label": "Aphid"}], **signatures("f(a)")},
        b"O", b"\x7f", b"\x04", b"\x18", b"\x0e", ESC, config='completion-timeout = 5\nbufferline = "always"\n'),
    "completion without room for its border": answered(
        {"textDocument/completion": [{"label": f"item{i}"} for i in range(9)]}, b"i", b"\x0e", b"\x0e", ESC, size=(7, 40),
        config='popup-border = "menu"\nbufferline = "always"\ncompletion-timeout = 5\nword-completion.enable = false\nlsp.auto-signature-help = false\n'),
    "accepted item that ends in a trigger character": answered(
        {"textDocument/completion": [{"label": "al."}], **signatures("f(a)", "g", "hhhhhhh", activeSignature=5)},
        b"o", b"\x18", b"\x0e", b"\x0e", b"\r", b"\x0e", b"x", ESC,
        config='completion-timeout = 5\nword-completion.enable = false\n'),
    "explorer with links to directories above": case(
        b" e", b"\x0e", ESC, b" e", b"s/", b"\r", b"back", b"\r", b"\r", ESC,
        b":toggle file-explorer.follow-symlinks\r", b" e", b"\x0e", ESC,
        files={"a.txt": b"x\n", "d/e/f/x": b"1", "s/q": b"", "s/r/t/y": b""},
        links={"here": ".", "up": "..", "d2": "d", "only/me": ".", "s/back": "../s"}, size=(20, 200)),
    "files with a UTF-32 mark": case(
        b"x", b":w\r", b":o b.txt\r", b"gex",
        files={"a.txt": b"\xff\xfe\0\0h\0\0\0\xe9\0\0\0\n\0\0\0", "b.txt": b"\0\0\xfe\xff\0\0\0h\0\0\0\xe9\0\0\0\n"},
        size=(10, 70), config='statusline.left = ["file-encoding", "position"]\n'),
    "link into a directory that is missing": case(
        b":o gone\r", b"ix\x1b", b":w\r", b":w! \r", b":o d\r", b":o b.txt\r",
        b":sh python3 -c \"import os;os.remove('b.txt');os.mkdir('b.txt')\"\r", b":reload\r", b":w\r",
        files={"a.txt": b"x\n", "b.txt": b"y\n", "d/c.txt": b"z\n"}, links={"gone": "no/where"}, size=(10, 90)),
    "diagnostics through changes of several steps": served(
        b"c", b"z", ESC, b":earlier 2\r", b"4jr\r", b"xd", b":earlier 3\r", b":later 9\r", size=(18, 120),
        files={"a.fk": b"\n" + SERVED["a.fk"]}),
    "hint that leaves the line of the cursor": served(
        b"2j", b"j", b"k", config='inline-diagnostics.other-lines = "hint"\ninline-diagnostics.cursor-line = "error"\n', size=(18, 120)),
    "closing a scratch buffer whose save fails": case(
        b":hnew\r", b":wq\r", b":vnew\r", b"ix\x1b", b":x\r", b":wq!\r", b":hnew\r", b":wq --no-format\r",
        files={"a.txt": b"x\n"}, size=(14, 90)),
    "diagnostics that an edit brings to the same place": answered(
        {"diagnostics": [
            {"range": {"start": {"line": 0, "character": 4}, "end": {"line": 0, "character": 4}}, "message": "", "severity": 2},
            {"range": {"start": {"line": 1, "character": 0}, "end": {"line": 1, "character": 0}}, "message": "second", "severity": 2}]},
        b"x", b"d", b"u", config='inline-diagnostics.cursor-line = "hint"\ninline-diagnostics.max-diagnostics = 0\n'),
    "write-quit-all with a scratch buffer": case(
        b"ix\x1b", b":hnew\r", b":wqa\r", b"iy\x1b", b":wqa\r", b"\x17k", b"x", b":wqa --no-format\r",
        files={"a.txt": b"x\n"}, size=(14, 90)),
    "save that adds a line without scrolling to it": case(
        b"\x17s", b"o\x1b", b"onew\r\x1b", b"5j", b"c", b"zz", ESC, b":w\r", b":echo a\r", b"h",
        files={"a.txt": b"x\n"}, config='bufferline = "always"\n', size=(24, 80)),
    "global search in a narrow window": case(b" /line", *[(12, width) for width in (6, 7, 8, 9, 20)], ESC,
        files={"a.txt": b"a line\n" * 3}, size=(12, 60)),
    "mouse events without a target": case(
        b"jyy\x1b[<66;10;5M", b"jyy\x1b[<2;5;23M", b"kf\x1b[<67;10;5M", files={"a.txt": b"alpha beta\n" * 5}),
    "jump labels beside color swatches": served(b"gw", ESC, b"jgw"),
    "clicks on diagnostics": served(
        b"5j", b"\x1b[<0;80;1M\x1b[<0;80;1m", b"\x17s", b"\x1b[<0;29;2M", b"\x17j", b"\x1b[<0;30;3M", b"\x1b[<0;30;1M"),
    "leaving a search in a view that starts between diagnostics": served(
        b"\x1b[<4;62;23M\x1b[<36;76;18M\x1b[<4;76;18m", b"/al", ESC, b"/fo", ESC,
        config='inline-diagnostics.other-lines = "warning"\n'),
    "replacing with the middle button": case(
        b"7j", b"\x04", b"\x1b[<9;5;2M\x1b[<9;5;2m", b"\x1b[<0;9;3M\x1b[<32;14;3M\x1b[<0;14;3m", b"gg", b"\x1b[<9;5;5M\x1b[<9;5;5m",
        files={"a.txt": b"alpha beta\n" * 40}, config='default-yank-register = "a"\n', size=(14, 60)),
    "signature help that a click moves over the menu": served(
        b"oal\x18", b"\x1b[<0;45;7M\x1b[<0;45;7m", b"\x1b[<0;50;4M\x1b[<0;50;4m", b"\x03", b"Z"),
    "click beside text that a long diagnostic ran into": served(
        b"\x1b[<0;60;4M", b"gg", b"\x1b[<0;60;5M", size=(30, 100)),
    "pickers in a missing directory": case(
        F1, b"abc", ESC, F2, ESC, F2, b"\r", b"a.t", b"\r", F2, args=["nope/x.txt"], config=DIRECTORY_KEYS),
    "parent of a linked directory": case(
        F2, b"\r", b"a.t", b"\r", args=["link/f.txt"], links={"link": "x/real"}, config=DIRECTORY_KEYS,
        files={"a.txt": b"a\n", "x/real/f.txt": b"f\n", "x/other.txt": b"o\n"}),
    "invalid search patterns": case(b" /", b"foo(", b"bar", ESC, b" S", b"foo(", b"bar", b"\r", b" S", b"[z-", ESC),
    "copied special registers": case(
        b"v3l", ESC, F3 + b"_a", b":clear-register a\r", b":clear-register a\r", F3 + b"ab", F3 + b".c", b'"cp', F3 + b"c.",
        F3 + b"#d", F3 + b"%d", F3 + b"_b", F3 + b"bd", b'"dp', config=DIRECTORY_KEYS),
    "help for unusual bindings": case(
        b"q", b" ", b"b", ESC, b"qg", b"Q", b"x", b"X", b"Z", b"y", ESC, ESC, b"[", b"g", b"g", ESC, b" ", b"f",
        b" ?", b"%bindings q", ESC, size=(50, 110), config=UNUSUAL_KEYS),
    "modes entered from a sticky key": case(
        b"Z", b"i", b"j", b"x", b"zj", b"jk", ESC, b"j", b"Zv", b"j", b"2", b"j", ESC, b"x", b"Zd", b"3", b"3", ESC, ESC,
        b"vg", b"1", ESC, b"ij", b"1", b"j2", ESC, ESC, config="""[keys.insert]
j = { k = "normal_mode", "1" = ":w" }
[keys.select]
g = { g = ["no_op"], 1 = "@x" }
[keys.normal.Z]
i = "insert_mode"
v = "select_mode"
2 = "@x"
d = { 3 = "move_char_right" }
"""),
    "keys of a workspace": case(
        b":workspace-trust\r", b":config-reload\r", b"X", b"c", ESC, b"g", b"g", b"g", b"1", b"q", ESC, b"z", b"z",
        b" ?", ESC, size=(50, 110), config="""[keys.normal]
X = { a = ":w", b = "no_op", c = {d = "@x"} }
g = "move_char_right"
q = "move_char_left"
z = { z = "@a" }
""", files={"a.txt": b"abc def\nghi\n", ".git/HEAD": b"", ".helix/config.toml": b"""[keys.normal]
X = { c = { a = "@y" }, A = ":w", b = ":q" }
g = { 1 = ":w" }
q = { 1 = "@1" }
z = "no_op"
"""}),
    "document links from two servers": scripted(
        b"gf", b"w", b"gf", b"ga", b"2w", b"gf", b"2j", b"gf", b"ga", b"ggd", b"gf", b"%", b"gf",
        files={**SERVED, "b.fk": b"other\n"}, servers=[
            {"capabilities": {"documentLinkProvider": {}}, "textDocument/documentLink": [
                link(0, 0, 0, 5, target="/etc/passwd#3"), link(0, 9, 0, 3, target="/nothing")]},
            {"capabilities": {"documentLinkProvider": {"resolveProvider": True}},
             "textDocument/documentLink": [
                 link(0, 9, 0, 3, target="file:///dev"), link(0, 5, 0, 8, target="file://$ROOT/work/b.fk?1#2"),
                 link(0, 11, 0, 16, data=1), link(2, 2, 2, 10, data=2)],
             "documentLink/resolve": {"$turns": [link(0, 0, 0, 1), link(0, 0, 0, 1, target="nothing")]}}]),
    "deletions before the completions arrive": scripted(
        b"oalph", *[b""] * 4, b"\x7f\x7f", b"", b"", b"\x0e", b"\r", ESC, servers=[
            {"capabilities": {"completionProvider": {}}, "textDocument/completion": {
                "$after": 2500, "$value": [{"label": "alpha"}, {"label": "alto"}]}}]),
    "filters of a completion menu": scripted(
        b"oal.", b"\x7f", b"t", b"\x7f", b"\x7f", b"\x7f", b" \x18", b"g", b"\x7f", b"ga", b"\x0e", ESC,
        b"oal", b"\x1b[200~ph\x1b[201~", b"a", b"\x7f", b"\x7f", b"\x7f", ESC, servers=[
            {"capabilities": {"completionProvider": {"triggerCharacters": ["."]}},
             "textDocument/completion": [{"label": "alpha"}, {"label": "alto"}, {"label": "gala"}]}]),
    "stops of a snippet": scripted(
        b"oal", b"\x0e", b"\r", b"xy", b"\t", b"\t", b"\x1b[Z", ESC, b":vs\r", b"i", b"\t", ESC,
        b"\x17qggOal", b"\x0e\x0e", b"\r", b"\t", ESC, b"oal", b"\x0e\x0e\x0e", b"\r", b"x", ESC, servers=[
            {"capabilities": {"completionProvider": {}}, "textDocument/completion": [
                {"label": "al1", "insertTextFormat": 2, "insertText": "for ${1:i} in ${2:list} {\n\t${3:body $1}\n}$0"},
                {"label": "al2", "insertTextFormat": 2, "insertText": "${2:one} ${1:two $2 x} ${3:a ${4:b} c} $2$4"},
                {"label": "al3", "insertTextFormat": 2, "insertText": ""}]}]),
    "files named by unset variables": case(
        b"xgf", b"jxgf", ESC, b":o docs/a.txt\r", b"xgf", ESC,
        files={"a.txt": b"$UNSET_NAME\n.\n", "docs/a.txt": b"$UNSET_NAME\n"}),
    "closing after a failed save": case(
        b":vnew\rihey" + ESC, b":wq\r", b":bn\r", b"ix" + ESC, b":x\r", b":vs\r", b":wq!\r", b":o b.txt\r",
        b":bc docs//readme.txt b.txt/\r", b":o docs/readme.txt\r", b":bc docs/./readme.txt\r", b":bn\r", b"ix" + ESC,
        b":x!\r"),
    "closing during a slow save": case(
        b"ihey" + ESC, b":w\r", b":q\r", b":x\r", size=(12, 80), args=["a.slow"], files={"a.slow": b"text\n"},
        languages="""[[language]]
name = "slow"
scope = "source.slow"
file-types = ["slow"]
auto-format = true
formatter = { command = "sh", args = ["-c", "sleep 2; tr a-z A-Z"] }
"""),
    "a second shell popup": case(
        b":sh printf ':'\r", b"2j2l", b":sh printf ': :'\r", b"l", b":sh printf ': : :'\r", b"k", ESC),
    "moves and reloads": case(
        b":mv b.txt/\r", b":mv ./docs/.\r", b":mv! z/.\r", b":sh python3 -c \"import os; os.remove('z'); os.mkdir('z')\"\r",
        b":rl\r", b":rla\r"),
}
