"""Inputs for the live Helix comparison in windows.py.

All command-mode cases use an isolated directory and the integration
backend. Only literal shell commands and known fixture text are used.
"""
from pathlib import Path
import re
import tomllib


def selections(commands, *, pipes=False):
    text = "hello world\nfoo bar\n"
    starts = [
        (text, [[0, 1]], 0),
        (text, [[0, 5], [6, 9], [18, 13]], 1),
        (text, [[0, 20]], 0),
        ("abc\r\n中文\r\nzzz", [[0, 5], [5, 13]], 1),
        ("hi\n", [[3, 3]], 0),
    ]
    if not pipes:
        starts.extend([
            ("abc\r\n中文\r\nzzz", [[5, 8]], 0),
            ("12 -34 0x7f 099 005\n", [[0, 2], [6, 3], [7, 11], [12, 15], [16, 19]], 2),
            ("𐐒é\n👩‍💻\n", [[7, 18]], 0),
        ])
    for text, ranges, primary in starts:
        for keys in commands:
            yield dict(input=text, primary=primary, ranges=ranges, keys=keys, commands=True)


def transforms():
    commands = []
    for command, values in [
        ("indent-style", "t tabs tab spaces 0 1 2 4 8 9 10 16 32 64 -1 weird 02 T"),
        ("line-ending", "LF lf crlf cr FF 1 weird"),
        ("encoding", "latin1 utf-16 UTF8 bad-name utf-32 cp1252"),
        ("goto", "foo 0 -1 2 200 +3"),
        ("earlier", "1 -1 1m 1h2m5s foo 0 1d 3min 2s2s"),
        ("later", "1 -1 1m 1h2m5s foo 0 1d 3min 2s2s"),
        ("theme", "default base16_default this-theme-is-unknown ../missing"),
        ("reflow", "1 3 5 15 100 foo -2"),
        ("sort", "-r -i -ir --insensitive"),
        ("set-language", "rust text foo Rust plaintext c++ python"),
        ("character-info", ""),
    ]:
        commands.append(f":{command}<ret>")
        commands.extend(f":{command} {arg}<ret>" for arg in values.split())
    commands.extend([
        "<C-a>", "<C-x>", "3<C-a>", '"#<C-a>', '"#3<C-x>', "v<C-a>", "v<C-x>",
        "~", "<A-~>", "<A-\x60>", "<A-:>", "<A-;>", "<A-,>", "<A-_>", "J", "<A-J>",
        "<gt>", "<lt>", "=", "<C-c>", ":line-ending crlf<ret>u",
        "iQ<esc>:earlier 1<ret>", "iQ<esc>:earlier<ret>:later<ret>",
        "iQ<esc>:earlier 1h<ret>", "iQ<esc>:earlier 10<ret>",
        ":line-ending crlf<ret>:line-ending<ret>", ":indent-style 4<ret>:indent-style<ret>",
    ])
    for duration in ["16 33", "seconds 22", "5s 3", "1 millennium", "2 seconds 6s",
                     "18446744073709551616minutes", "18446744073709551615m",
                     "2min 1day", "5 hr", "1m 20 seconds", "1d 3hr", "１s", "1x 3"]:
        commands.append(f":earlier '{duration}'<ret>")
    commands.extend([":reflow 0<ret>", ":reflow 18446744073709551616<ret>", ":encoding ''<ret>"])
    yield from selections(commands)


def command_previews():
    values = [
        "", "1", "2", "0", "01", "+3", "+0", "-1", "1.2", "3a", "2 1",
        "1<backspace>", "1<backspace>0", "4<backspace>+1", "2<backspace><backspace>",
        "2b<backspace>", "2b<backspace>4", "2<space>", "1<space>  3", "2<space><backspace>",
        "2xx", "2x 4", "2 %u{0001}", "%u{0032}", "'3'", "'003'", '"2"', "'a'", "''",
        "+", "-- -1", "---", "40", "2147483648", "9223372036854775808", "18446744073709551616",
        "9999999999999999999999999999", "2<left>4", "2<left><C-w>3", "2<home><C-k>",
        "2<home><C-k>echo x", "1<home><C-k>nosuch",
    ]
    commands = []
    for prefix in [":goto ", ":g ", ":"]:
        for end in ["<ret>", "<esc>", "<ret><C-o>"]:
            commands.extend(prefix + arg + end for arg in values)
    for name in ["", "default", "base16_default", "base16_default<backspace>", "no", "''", " ",
                 "default<backspace>", "defaultxx", "dark_plus", "onedark", "base16_terminal",
                 "adwaita-dark"]:
        for end in ["<ret>", "<esc>", "<ret>:theme<ret>"]:
            commands.append(":theme " + name + end)
    text = "abc\ndef\nghi\njkl\nmno\npqr\nstu\nvwx\nyz\n"
    many = [[0, 2], [9, 6], [12, 16]]
    for ranges, primary, mode in [([[5, 6]], 0, ""), (many, 2, ""), ([[10, 9]], 0, "v"), (many, 1, "v")]:
        for keys in commands:
            yield dict(input=text, primary=primary, ranges=ranges, keys=mode + keys, commands=True)


def shell_filters():
    commands = []
    for command in ["|", "<A-|>", "!", "<A-!>", "$", ":pipe ", ":pipe-to ", ":insert-output ", ":append-output "]:
        for program in [
            "cat", "tr a-z A-Z", "printf 'hello\\n'", "printf 'hêllo\\r\\n'", "printf '\\377'",
            "false", "exit 5", "printf X 1<gt>&2", "printf err 1<gt>&2; exit 4",
            "grep -q o", "grep -q w", "true",
        ]:
            commands.append(command + program + "<ret>")
    commands.extend([
        "|cat<ret>u", ":pipe tr a-z A-Z<ret>u", "|tr a-z A-Z<ret>u",
        "|tr a-z A-Z<ret><esc>u", "|tr a-z A-Z<ret>uU", ":set shell []<ret>|cat<ret>",
        ':set shell ["missing"]<ret>|cat<ret>', "|echo %{cursor_line}<ret>",
        "|echo -n '%{selection}'<ret>", "|tr a-z A-Z<ret>|<ret>",
    ])
    yield from selections(commands, pipes=True)


def encoding_commands():
    source = Path(__file__).resolve().parents[1] / "src/view/encoding_labels.goose"
    labels = re.findall(r'name: "([^"]+)", canonical: "([^"]+)"', source.read_text())
    for name, _ in labels:
        for label in [name, f"'  {name.upper()}  '"]:
            yield dict(input="A\n", ranges=[[0, 1]], primary=0, commands=True,
                       keys=f":encoding {label}<ret>:encoding<ret>")
    for cluster in ["A", "é", "я", "你", "😀", "\uf78a", "\0", "\u200d", "❤\ufe0f"]:
        for name in sorted({value for _, value in labels}):
            yield dict(input=cluster + "\n", ranges=[[0, len(cluster.encode())]], primary=0,
                       commands=True, keys=f":encoding {name}<ret>:character-info<ret>")


def insert_edges():
    """Backspacing between cursors after differently sized graphemes."""
    yield dict(input='  abc  (b c) "d" \n \t p_q \n', ranges=[[2, 0], [3, 5]], primary=1,
               keys="O*(é<A-del><backspace>'<esc>.")
    yield dict(input="äßéÉ αβ👩‍💻\n中。\né\n", ranges=[[0, 2], [8, 6]], primary=1,
               keys="O*中<A-d><S-backspace><down><A-backspace><C-s><esc>")
    yield dict(input="one\r\ntwo\r\nthree\r\n", ranges=[[2, 0], [3, 6]], primary=1,
               keys="2wr-3ei<backspace><esc>")
    yield dict(input="äßéÉ αβ👩‍💻\n中。\né\n", ranges=[[36, 36]], primary=0,
               keys="O<esc><A-,><A-C><lt>ghmawCXi<backspace><esc>")
    yield dict(input="äßéÉ αβ👩‍💻\n中。\né\n", ranges=[[17, 17]], primary=0,
               keys="a<A-d><backspace><C-s>[<esc>2.")
    for prefix in ["one\n", "α\r\n", "end ", "中文👩‍💻", "é\n"]:
        for body in ["--", "x", "中文", "👩‍💻x", "é", "é\u0301x", "a\r\nx", "a\n"]:
            start = len(prefix.encode())
            end = start + len(body.encode())
            for primary in [0, 1]:
                for tail in ["<esc>", "x<esc>", "<esc>u", "<esc>uU"]:
                    yield dict(input=prefix + body, ranges=[[start, end], [end, end]], primary=primary,
                               keys="i<backspace>" + tail)
    for before in ["abcde", "αβγ", "foo 👩‍💻", "hi 中"]:
        for pair in ["()", "{}", "[]", '""']:
            for marks in ["\u0301", "\u0301\u0301", "\ufe0f"]:
                for tail in ["<esc>", "z<esc>", "[<esc>", "<esc>uU"]:
                    start = len(before.encode())
                    yield dict(input=before + pair + marks + "\n", ranges=[[start, start + 1]],
                               primary=0, keys="a<backspace>" + tail)
    for text in ["αβγ abcd\n中。\né\n", "abcdef 中\r\nhi\r\n",
                 "123456  👩‍💻\n", "abcde é中\n", "aabbcc ✈️\n", "abcdef é́́\n"]:
        starts = [len(text[:i].encode()) for i in range(6)]
        ranges = [[starts[1], 0], [starts[2], starts[3]], [starts[5], starts[4]]]
        for typed in ["a", "é", "中", "🦊", "é", "(é"]:
            for action in ["<backspace>", "<S-backspace>'", "<C-h><down><A-backspace>", "<backspace>中"]:
                for tail in ["<esc>", "<esc>.", "<esc>u", "<esc>uU"]:
                    yield dict(input=text, ranges=ranges, primary=1, keys="O*" + typed + "<A-d>" + action + tail)


def adjacent_pairs():
    """An existing closer and an insertion at the next selection."""
    yield dict(input="äßéÉ αβ👩‍💻\n中。\né\n", ranges=[[4, 0], [6, 9]], primary=1, keys="3c)<esc>.")
    for closing in [")", "]", "}", "'", '"']:
        for following in ["β", "中", "🦊", "ά", "é", "👩‍💻", "✈️", "\r\n", "a", "…"]:
            # Some following graphemes allow a symmetric pair to be inserted.
            # Earlier selections can contribute a nonzero offset to the skip.
            for prefix in ["", "α  "]:
                start = len(prefix.encode())
                end = start + 1 + len(following.encode())
                before = [[0, 2]] if prefix else []
                for primary in [0, len(before) + 1]:
                    for rest in ["<esc>", "a<esc>", "<esc>.", "<esc>u", "<esc>uU"]:
                        yield dict(input=prefix + closing + following + "x\n",
                                   ranges=before + [[start + 1, start], [start + 1, end]],
                                   primary=primary, keys="i" + closing + rest)


def language_commands():
    """Language IDs, scopes and case variants entered in the prompt."""
    with (Path(__file__).resolve().parents[1] / "languages.toml").open("rb") as source:
        languages = tomllib.load(source)["language"]
    for item in languages:
        for label in (item["name"], item["scope"], item["name"].upper()):
            yield dict(input="Hello world\n", ranges=[[0, 1]], primary=0,
                       commands=True, keys=":lang " + label + "<ret>")
    for label in [
        '""', "''", "''''", "text", "Text", "source.rust", "text.html.basic",
        "%sh{printf %s ''}", '"foo bar"', "--", "'--'", "-- foo", "--invalid",
        "' - '", "a b", "Markdown", "λ", "'引号'",
    ]:
        yield dict(input="αβγ\n", ranges=[[0, 2]], primary=0,
                   commands=True, keys=":lang rust<ret>:lang " + label + "<ret>")


def argument_commands():
    """Compare explicit empty arguments, flag handling and expansions."""
    commands = [
        "set-language", "theme", "indent-style", "line-ending", "encoding", "character-info",
        "earlier", "later", "goto", "reflow", "set-option", "toggle-option", "get-option",
        "sort", "yank-join", "clear-register", "set-register", "echo", "noop", "redraw",
        "buffer-next", "buffer-previous", "hsplit", "vsplit", "vsplit-new", "hsplit-new",
        "format", "reload", "reload-all", "new", "tree-sitter-scopes",
        "tree-sitter-highlight-name", "tree-sitter-layers", "tree-sitter-subtree",
    ]
    values = [
        "", " ", "''", '""', '" "', "  ''  ", "'' ''", "1 ''", "'' x", "x ''", "'' '' ''",
        "--", "-- ''", "-- '' ''", "'' --", "--invalid", "-", "'--'", "--'x'", '-- ""',
        "'' --flag", "x", "true", "1", "-1", "2 4", "1.5", "0", "9" * 52, "foo Ⅴ",
        "漢字", '"δ"', "\\ ", "%{}", "%reg{x}", "%reg{}", "%{cursor_line}", "''%reg{x}",
        "%reg{x}''", "''#hi", "''%{}", "''%", "''''", "''a", '""a', "\"'\"", "'\"'",
    ]
    for cmd in commands:
        for value in values:
            yield dict(input="Hello world\nb a c\n", ranges=[[0, 1]], primary=0,
                       commands=True, keys=f":{cmd} {value}<ret>")
    # An expanded line ending separates JSON values but belongs to a word.
    for option, values in [("line-number", "relative"), ("scrolloff", "3"), ("rulers", "[1]"), ("mouse", "")]:
        for value in ["%{line_ending}" + values, f"'{values}'%{{line_ending}}{values}", f"' {values}  {values} '"]:
            yield dict(input="Hello world\nb a c\n", ranges=[[0, 1]], primary=0,
                       commands=True, keys=f":toggle {option} {value}<ret>:get {option}<ret>")
