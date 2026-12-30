"""Inputs for the startup configuration comparison.

Yield (category, user TOML, optional workspace TOML). Keep the declaration
order in the pinned defaults when constructing positional sequences.
"""

import itertools
import json


def encode(x):
    return json.dumps(x, ensure_ascii=False, separators=(",", ":"))


def fields(o, base=""):
    for name, value in o.items():
        key = base + name
        yield key, value
        if isinstance(value, dict):
            yield from fields(value, key + ".")


def toml(x):
    if isinstance(x, dict):
        return "{" + ", ".join(f"{encode(k)}={toml(v)}" for k, v in x.items() if v is not None) + "}"
    if isinstance(x, list):
        return "[" + ", ".join(toml(v) for v in x) + "]"
    return encode(x)


def variants(v):
    yield from ("false", "true", "0", "1", "1.0", "[]", "{}", '"x"', '"none"', '"false"')
    if v is not None:
        yield toml(v)
    if type(v) is int or v is None:
        yield from (
            "-0",
            "-1",
            "+2",
            "010",
            "0x10",
            "0b11",
            "0o17",
            "1_2",
            "256",
            "65535",
            "65536",
            "4294967296",
            "9223372036854775807",
            "9223372036854775808",
            "'2'",
        )
    if isinstance(v, str) or v is None:
        yield from (
            '""',
            "'🪿'",
            '"\\t"',
            "'a b'",
            '"all"',
            '"block"',
            "'bar'",
            "'default'",
            "'error'",
            '"' + "x" * 81 + '"',
        )
    if isinstance(v, list):
        yield from (
            '["x"]',
            '[""]',
            '["sh","-c"]',
            '["error","hint"]',
            "[1,2]",
            '["a",7]',
            '["mode"]',
            '["line-numbers"]',
        )
    if isinstance(v, dict):
        yield from (
            "{z=1}",
            "{unused={f=true}}",
            '["x"]',
            '["block","bar","block"]',
            "[true,false]",
            "[1]",
            "[0,1]",
        )
        vals = [toml(x) for x in v.values() if x is not None]
        yield "[" + ",".join(vals) + "]"


def settings(initial):
    yield "defaults", "", None
    for key, v in fields(initial):
        group, name = key.rsplit(".", 1) if "." in key else ("", key)
        pre = "editor." + group if group else "editor"
        for value in dict.fromkeys(variants(v)):
            yield "values", f"[editor]\n{key} = {value}", None
        if v is not None:
            value = toml(v)
            yield "dotted", f"editor.{key} = {value}", None
            yield "table", f'[{pre}]\n"{name}" = {value}', None
            yield "inline", f"editor = {{ {key} = {value} }}", None
            yield "repeat", f"[{pre}]\n{name}={value}\n{name}={value}", None
        if isinstance(v, dict) or key in (
            "whitespace.render",
            "clipboard-provider",
            "terminal",
            "auto-pairs",
        ):
            base = f"editor.{key}"
            for extra in ["", "\nunknown=true", "\nunknown.child=42", "\nunknown={child=true}"]:
                yield "unknown", f"[{base}]" + extra, None
            yield "unknown", f"[{base}.unknown]\nfield=1", None
            yield "unknown", f"[[{base}.unknown]]\nfield=1", None
            yield "unknown", f"[editor]\n{key}={{unknown=1}}", None
            yield "unknown", f"editor={{ {key}.unknown=1 }}", None
    for k in (
        "terminal",
        "auto-pairs",
        "whitespace.render",
        "clipboard-provider",
        "gutters",
        "workspace-trust",
        "soft-wrap",
        "statusline",
    ):
        for val in [
            "{}",
            '{a="b"}',
            '{command="test"}',
            '{command="t",args=["a"]}',
            '{command="t",args=["a"],other=false}',
            '{args=["x"]}',
            '{command=""}',
            '{foo="all"}',
            '{default="all"}',
            '{space="all",dots="none"}',
            '{"😃"="✋","["="]"}',
            '{foo="bar"}',
            "[{other=1}]",
            "{enable=true,foo=42}",
            '["a",["b","c"]]',
            '{custom={yank={command="x"},paste={command="p"}}}',
        ]:
            yield "objects", f"editor.{k}={val}", None
    for key in [
        "cursorline",
        "mouse",
        "lsp.enable",
        "auto-save.focus-lost",
        "file-explorer.hidden",
        "search.smart-case",
    ]:
        pre, name = ("editor." + key).rsplit(".", 1)
        for val in [
            "tRuE",
            "FALSE",
            "yes",
            "0",
            '"true"',
            "[true]",
            "true .",
            "true #yes",
            "true #",
            "true",
        ]:
            yield "bool", f"[{pre}]\n{name}={val}", None
    for k in [
        "indent-guides.character",
        "statusline.mode.normal",
        "soft-wrap.wrap-indicator",
        "line-number",
        "search.smart-case",
        "mouse-yank-register",
        "jump-label-alphabet",
    ]:
        for s in [
            "a",
            "#",
            "abc def",
            "a\\n",
            "💧",
            "猫",
            "x" * 75,
            "😀" * 300,
            '"quoted"',
            "\\U00000061",
            "\\u0061",
            "\\x61",
        ]:
            for literal in ['"' + s + '"', "'" + s + "'", '"""' + s + '"""', "'''" + s + "'''"]:
                yield "literals", f"editor.{k}={literal}", None
    for k in [
        "rulers",
        "shell",
        "statusline.left",
        "workspace-trust.trusted",
        "gutters",
        "terminal.args",
    ]:
        for v in [
            "[1, 2,]",
            "[0x01,0x02,]",
            "[+1, 1_0]",
            "[1 2]",
            "[1,,2]",
            "[1,\n # c\n2]",
            "[1,,]",
            '["x","y",]',
            '["x",,]',
            '["x" "y"]',
            "['ok']",
            '["a",\n# c\n"b"]',
        ]:
            yield "arrays", f"editor.{k}={v}", None
    for report in (
        "level='none'",
        "prompt=false",
        "trusted=['a','b']",
        "level='insecure'\ntrusted=['a']",
    ):
        for local in (
            "level='insecure'",
            "level='servers'",
            "trusted=['ccc']",
            "prompt=true",
            "prompt=false",
            "level='blah'",
        ):
            yield "scope", "[editor.workspace-trust]\n" + report, "[editor.workspace-trust]\n" + local
    for k, variants2 in {
        "gutters": ['["diagnostics"]', '["diff"]', '{layout=["diff"]}', "{line-numbers={min-width=5}}"],
        "auto-pairs": ["false", "true", "{x='y'}", "{w='z'}", "{x='z'}", "{}"],
        "whitespace.render": [
            "'all'",
            "'none'",
            "{space='all'}",
            "{nbsp='none'}",
            "{default='all'}",
            "{}",
        ],
        "terminal": ["{command='x'}", "{command='abc',args=['ok']}", "{args=['hey']}", "{}"],
        "statusline": [
            "{left=['mode']}",
            "{mode={normal='N'}}",
            "{mode={insert='I'}}",
            "{separator='o'}",
            "{}",
        ],
        "cursor-shape": ["{normal='bar'}", "{insert='hidden'}", "{select='underline'}", "{}"],
        "auto-save": [
            "{focus-lost=true}",
            "{after-delay={enable=true}}",
            "{after-delay={timeout=2}}",
            "{}",
        ],
    }.items():
        for u, w in itertools.product(variants2, repeat=2):
            yield "merge", f"editor.{k}={u}", f"editor.{k}={w}"
    yield "all", "editor=" + toml(initial), None


def strings():
    yield "bom", "\ufeffeditor.statusline.mode.normal='hello'", None
    for quote in ("'", '"', "'''", '"""'):
        for content in (
            [
                "a",
                'b"',
                "c'",
                '"a"',
                "''x''",
                '""a""',
                "''''",
                '""""',
                "a\\",
                "a\\\\",
                "a\\\\\\",
                "a\nb",
                "a\r\nb",
                "a\rb",
                "a\tb",
                "\rb",
                "\nb",
                "\r\nb",
                "\tα",
                "\\\n    a \nb",
                "\\ \t\n   \nx",
                "\\  x",
                "a\\ \\t\\n",
                "a\\\r\n  b",
                "a\\\r b",
                "a\\ \t\r\n b",
                "a\\\n \r \n b",
                "x\x7f",
                "ab§§",
            ]
            + [chr(i) for i in range(32)]
            + ["a" + chr(i) + "b" for i in range(32)]
            + ["\\" + c for c in "abtnfrevxuU\\\"'/ 0"]
            + [
                r"\b\t\n\f\r\"\\",
                r"\uD83C\uDF75",
                r"\u+001",
                r"\U0001FABC",
                r"\U00110000",
                r"\U00000061",
                r"\uDDFF",
                r"\u00aC",
                r"\x7f",
                r"\xFF",
                r"\x+5",
                r"\e",
                r"\e\U00000061",
            ]
        ):
            yield quote, "editor.statusline.mode.normal=" + quote + content + quote, None
        for n in range(1, 13):
            yield "repeat", "editor.statusline.mode.normal=" + quote[0] * n, None
            yield "edge", "editor.statusline.mode.normal=" + quote + "a" + quote[0] * n, None
    for key in [
        "statusline.mode.normal",
        '"statusline.mode.normal"',
        '"statusline"."mode".normal',
        "statusline . mode . normal",
        "''",
        'statusline.mode."normal"',
        "statusline..mode.normal",
        "statusline.mode.normal.",
        "statusline.mode.'normal'.",
        'statusline.mode."""normal"""',
        "statusline.mode.nor mal",
        'statusline.mode."nor\\u006dal"',
        "statusline.mode.nor\\u006dal",
    ]:
        yield "keys", f'[editor]\n{key}="text"', None
    for data in [
        '\ufeffeditor.statusline.mode.normal = "bom"',
        'editor.statusline.mode.normal="test"\r\n',
        '\r[editor]\rstatusline.mode.normal="x"\r',
        '[editor] statusline.mode.normal="x"',
        '[editor]# hi\nstatusline.mode.normal = "x"',
        'editor.statusline.mode.normal="ok" #\r\n',
        'editor.statusline.mode.normal="ok" #\x01',
    ]:
        yield "line", data, None


def lists():
    arrays = [
        "[]",
        '[""]',
        '["", ""]',
        '["a", ""]',
        '["","a"]',
        '["a","", "b", ""]',
        '["\\u0000"]',
        '["a\\u0000b"]',
        '["\\u0000","\\u0000"]',
        '["sh", "x\\u0000y"]',
        '["sh", ""]',
        '["sh","-c",""]',
        "[1]",
        '["///"]',
        '["é", "\\n"]',
    ]
    for k in (
        "shell",
        "workspace-trust.trusted",
        "workspace-lsp-roots",
        "terminal.args",
        "clipboard-provider.custom.yank.args",
    ):
        pre = "editor.terminal.command='tmux'\n" if k == "terminal.args" else ""
        if k.startswith("clipboard"):
            pre = "editor.clipboard-provider.custom.yank.command='ct'\neditor.clipboard-provider.custom.paste.command='ct2'\n"
        for x in arrays:
            yield k, pre + "editor." + k + "=" + x, None
            yield k, pre + "editor." + k + "=" + x, "editor." + k + '=[""]'
    for k in ("terminal.command", "clipboard-provider.custom.yank.command"):
        pre = 'editor.clipboard-provider.custom.paste.command="paste"\n' if k.startswith("clip") else ""
        for x in ('""', '"\\u0000"', '"foo\\u0000bar"', "'x'"):
            yield k, pre + "editor." + k + "=" + x, None


def nested():
    for date in (
        "0000-01-01",
        "1999-02-29",
        "1900-02-29",
        "2000-02-29",
        "2024-12-31",
        "2024-04-31",
        "2023-02-29",
        "2024-1-02",
        "2024-01-02",
        "2026-03-15",
        "2024-00-01",
        "2024-13-01",
        "9999-12-31",
        "0001-01-01",
    ):
        yield "date", "editor.statusline.mode.normal=" + date, None
    for date in ("2024-12-31t", "2024-12-31T", "2024-12-31 ", ""):
        for clock in (
            "09:34",
            "09:34:12",
            "12:34:59",
            "23:59:60",
            "05:12:60",
            "23:59:61",
            "00:00:00",
            "00:00:00.0",
            "00:00:00.00",
            "00:00:00.1000",
            "00:00:00.000000000022",
            "00:00:00.12345678912345678",
            "00:00:01.",
            "23:59.0",
            "24:00:00",
            "1:02:03",
            "11:53:00.0000003",
        ):
            for zone in (
                "",
                "Z",
                "z",
                "+00:00",
                "-00:00",
                "+03:30",
                "-20:59",
                "+23:59",
                "+24:00",
                "-02:60",
                "+05:14:00",
            ):
                yield "datetime", "editor.statusline.mode.normal=" + date + clock + zone, None
    for v in (
        "1.0",
        "1.0e2",
        "1_2.0_1",
        "12e+1",
        "1e-9999",
        "1e309",
        "+inf",
        "-inf",
        "inf",
        "nan",
        "-nan",
        "+nan",
        ".1",
        "+.1",
        "1.",
        "1.2.",
        "1._12",
        "1_.2",
        "1.00_0",
        "1E_1",
        "1.e+5",
        "00.1",
        "-0e5",
        "___",
        "0e500",
        "1e",
        "1E+",
        "+1.2e-2_2",
        "0xA_F",
        "-0xA",
        "-0b1",
        "0x7fff_ffff_ffff_ffff",
        "0x8000000000000000",
        "9223372036854775808",
        "0000-01-01T22:20:10.333z",
        "2016-12-31T23:59:60Z",
        "01:02:03",
        "9999-99-99",
    ):
        for k in ("auto-save.unknown", "statusline.mode.normal", "scrolloff", "auto-save.focus-lost"):
            yield "scalars", "editor." + k + "=" + v, None
    for a, b in itertools.product(
        (
            "editor.auto-save = {}",
            "editor.auto-save = true",
            "editor.auto-save.focus-lost = true",
            "editor.auto-save.after-delay = {enable=false}",
            "editor.auto-save.after-delay.enable = true",
            "editor.auto-save.after-delay.timeout = 100",
            "[editor.auto-save]",
            "[editor.auto-save.after-delay]",
            "[editor.auto-save.after-delay]\nenable = true",
            "[editor]\nauto-save.focus-lost=true",
            "[editor]\nauto-save.after-delay.timeout=1",
            "[editor]",
            "[editor.auto-save.other]",
            "[[editor.auto-save.other]]",
            "[editor.auto-save.other]\nname='x'",
            "editor.auto-save.other.name='a'",
        ),
        repeat=2,
    ):
        yield "tables", a + "\n" + b, None
        yield "overlay", a, b
    for before, after in itertools.product(
        (
            "{}",
            "[]",
            "[2]",
            "[3,-5]",
            "[3,1,false]",
            '[2,3,true,"+",["sh","-c"]]',
            "{mouse=false}",
            "{scrolloff=12}",
            "{auto-save={focus-lost=true}}",
        ),
        repeat=2,
    ):
        yield "positional", "editor=" + before, "editor=" + after
    for literal in (
        "",
        " ",
        "[]",
        "[1]",
        "'x'",
        '["a",]',
        "[3,4,]",
        "[3 4]",
        "[,]",
        "[3,  4,,]",
        "[3, # hi\n4,]",
        "[3 # comment\n,4]",
        "[3\n4]",
        "[3,\n,4]",
        "[#comment\n]",
        "{}",
        "{a=1,}",
        "{a=1,b=2}",
        "{a=1,b=2,}",
        "{a=1,#comment\nb=2}",
        "{a=1\n,b=2}",
        "{a=1,,b=2}",
        "{a=1\nb=2}",
        "{a=\n1}",
        "{a.b=1,a.c=2}",
        "{c={a=1},c.b=2}",
        "{a=[1,2],b={k='okay'}}",
        "{a= ,}",
        "{a=1, b=2",
        "[{a='x'}, {b=[1, 2,],}]",
        "[" * 45 + "1" + "]" * 45,
        "{" + "x={" * 44 + "a=true" + "}" * 45,
    ):
        for k in ("auto-save.unknown", "rulers", "shell"):
            yield "containers", f"editor.{k}={literal}", None
    for key in (
        "x",
        "q",
        "é",
        "X",
        "space",
        "space.x",
        "' '",
        "minus",
        "'-'",
        "C-minus",
        "C--",
        "A-tab",
        "S-C-x",
        "C-A-f",
        "F1",
        "F+2",
        "F0",
        "F24",
        "F25",
        "F001",
        "C-C-x",
        "invalid",
        "ret",
        "enter",
        "esc",
        "'注'",
        "'+.'",
        "'.'",
        "'#'",
        "'['",
        "'\"'",
        "'é'",
        "'é'",
        "'✋'",
        '"\\u2605"',
        "Meta-x",
        "Win-x",
        "Cmd-x",
    ):
        for value in ('"no_op"', '"@w"', '[":echo hey", "yank"]', '{q="goto_last_line"}'):
            yield "keynames", f"[keys.normal]\n{key}={value}", None
    for cmd in (
        "",
        "not_a_command",
        "move_char_left",
        "move_char_right",
        "yank",
        "select_all",
        "no_op",
        "delete_selection",
        " normal_mode",
        " i ",
        "no-op",
        "insert-mode",
        "goto_last_line",
        "-",
        "@",
        "@<bad>",
        "@<esc>",
        "@<unclosed",
        "@foo",
        "@@",
        "@<A-a>",
        "@<C-x>",
        "@x<ret>",
        "@<lt>",
        ":",
        ":q",
        ":quit!",
        ":quit-all!",
        ":invalid",
        ":quit ?",
        ":echo ok",
        ":echo",
        ":echo hi\nthere",
        ":set foo bar",
        ":get mouse",
        ": q",
        ":  echo ok",
        ":echo\tok",
        ":w!",
        ":sh printf hi",
        "@<ret><esc>",
        ":set-option mouse false",
    ):
        for entry in (encode(cmd), encode([cmd]), encode([cmd, "no_op"]), "{a=" + encode(cmd) + "}"):
            yield "actions", f"keys.normal.F8={entry}", None
    for theme in (
        "'default'",
        '{dark="a",light="b"}',
        '{light="a",dark="b",fallback="c"}',
        "{}",
        '{dark="a"}',
        '{light="a",dark="b",extra="x"}',
        '["a", "b"]',
        '["a", "b","c"]',
        '["default"]',
        "true",
        "2",
    ):
        yield "theme", "theme=" + theme, None
    for yank, paste in itertools.product(
        (
            "{}",
            '{command="hello"}',
            '{command=""}',
            '{command="x",arg=["q"]}',
            '{command="x",args=[""]}',
            '["ok"]',
            '["x",["y"]]',
            '{args=["hello"]}',
        ),
        repeat=2,
    ):
        yield "clipboard", f"editor.clipboard-provider.custom = {{ yank={yank},paste={paste} }}", None
    for extra in ("primary-yank", "primary-paste", "yank-primary", "paste-primary", "other", "command"):
        for v in ("7", "{}", '{command="x"}', '{command="n",args=["z"]}'):
            yield (
                "custom",
                '[editor.clipboard-provider.custom]\nyank.command="x"\npaste.command="y"\n'
                + extra
                + "="
                + v,
                None,
            )
    for k in (
        "terminal",
        "auto-save",
        "gutters",
        "cursor-shape",
        "soft-wrap",
        "whitespace.render",
        "file-picker",
        "search",
        "workspace-trust",
    ):
        for v in (
            "[]",
            "[true]",
            "[true,false]",
            "[2,3]",
            '["q"]',
            '["x",["y"]]',
            '["bar", "block"]',
            '["all"]',
            '[["line-numbers"]]',
            '[["line-numbers"],[2]]',
            "[{}]",
            "[{},true]",
            '[false,20,23,"?",true]',
            "[true,30,7]",
            "[1,2,3,4,5,6,7,8,9,10,11,12]",
        ):
            yield "positions", f"editor.{k}={v}", None


def spacing():
    for value in (
        " ",
        "\t",
        "\n",
        "\r\n",
        "\r",
        " \n ",
        "#x\n",
        "\n# x \n   ",
        "\t# comment\r\n\t",
        "\u00a0",
    ):
        for loc in (
            "@editor.mouse=false",
            "editor@.mouse=false",
            "editor.@mouse=false",
            "editor.mouse@=false",
            "editor.mouse=@false",
            "editor.mouse=false@",
            "[@editor]\nmouse=true",
            "[editor@]\nmouse=false",
            "[editor]@mouse=false",
            "[editor]\nmouse=true@scrolloff=2",
            "[editor]\nmouse@=true",
            "[editor]\nmouse=@true",
            "[editor]\nmouse=true@#c\nscrolloff=2",
            "editor={@mouse=false}",
            "editor={mouse@=false}",
            "editor={mouse=@false}",
            "editor={mouse=false@}",
            "editor={mouse=true@,cursorline=true}",
            "editor={mouse=true,@cursorline=true}",
            "editor={mouse=true,@}",
            "editor={mouse=@,cursorline=true}",
            "editor={mouse=@#there\nfalse}",
            "editor={soft-wrap@.enable=true}",
            "editor={soft-wrap.@enable=true}",
            "editor={soft-wrap.enable@=true}",
            "editor={soft-wrap=@{enable=true}}",
            "editor={soft-wrap=@{enable=@true}}",
            "editor={rulers=@[1]}",
            "editor={rulers=@[1,2\n]}",
            "editor.rulers=[@1]",
            "editor.rulers=[1@]",
            "editor.rulers=[1@,2]",
            "editor.rulers=[1,@2]",
            "editor.rulers=[1,@]",
            "editor.rulers=[1@2]",
            "editor.rulers=[1@2,3]",
            'editor.statusline.mode.normal=@"hello"',
            'editor.statusline.mode.normal="hello"@"again"',
        ):
            yield "spacing", loc.replace("@", value), None
    for where in (
        "x",
        "name ",
        "name.",
        "name. x",
        "name .",
        "a",
        "table.t",
        '"a.b"',
        '"foo."',
        '""',
        "''",
        '"👋"',
        '""."hello"',
        '""."x"',
    ):
        for pre, post in (
            ("[editor.auto-save]\n", "=true"),
            ("[editor.auto-save.", "]\nz=1"),
            ("editor.auto-save.", "=1"),
            ("editor.auto-save={", "=1}"),
        ):
            yield "path", pre + where + post, None
    for cmd in (
        ":echo",
        "::echo",
        ":q",
        ":q ",
        ":q\t",
        ":\tq",
        ":q\n",
        ":q\nx",
        ":q\r\n",
        ":q\rx",
        ":q\u00a0",
        ":q\u0000x",
        ":q\u0019",
    ):
        yield "action", "keys.insert.F1=" + encode(cmd), None


def clipboard():
    cmd = '{command="echo"}'
    lst = '["echo",["abc"]]'
    for k in ("yank", "paste", "yank-primary", "paste-primary"):
        for arg in (
            '""',
            "1",
            "[]",
            "{}",
            "[1]",
            '["a"]',
            '["echo",[]]',
            '["a",["b","c"]]',
            '["a",1]',
            '["a",[],[]]',
            "{arg=3}",
            '{command=""}',
            "{command=2}",
            '{command="a",args=1}',
            '{command="z",other={hello="world"}}',
            '{command="a",args=["a", ""]}',
            '{command="a",args=[1]}',
        ):
            fields = {"yank": cmd, "paste": lst, k: arg}
            yield (
                "clipboard-fields",
                "editor.clipboard-provider.custom = {"
                + ",".join(f"{a}={b}" for a, b in fields.items())
                + "}",
                None,
            )
    for count in range(7):
        for command in (cmd, lst, "{}"):
            seq = "[" + ",".join([command] * count) + "]"
            yield "clipboard-seq", "editor.clipboard-provider.custom=" + seq, None
    for v in (
        "{}",
        "[]",
        '"custom"',
        '"none"',
        "'x-clip'",
        "'termcode'",
        "{termcode={}}",
        "{none={}}",
        '{custom={yank={command="y"},paste={command="p"}}, other=true}',
        '{custom={yank={command="y"},paste={command="p"}, other=true}}',
        '{custom=[["a"],["b"],["c"],["d"]]}',
    ):
        yield "clipboard-enums", "editor.clipboard-provider=" + v, None
    configs = (
        "true",
        '"none"',
        '{custom={yank={command="x"},paste={command="p"}}}',
        '{custom={yank={command="y",args=["q"]},paste={command="t",args=["test"]}}}',
        '{custom={yank=["x"],paste=["y"]}}',
        '{custom={yank={args=["arg"]}}}',
        '{custom={paste.command="cp"}}',
        '{custom={yank-primary={command="test"}}}',
        "{custom=[]}",
    )
    for global_file, local_file in itertools.product(configs, repeat=2):
        yield (
            "clipboard-overlay",
            "editor.clipboard-provider=" + global_file,
            "editor.clipboard-provider=" + local_file,
        )


def enums():
    for k, name in (
        ("clipboard-provider", "termcode"),
        ("cursor-shape.insert", "bar"),
        ("line-number", "relative"),
        ("buffer-picker.start-position", "previous"),
        ("workspace-trust.level", "insecure"),
        ("indent-heuristic", "simple"),
        ("kitty-keyboard-protocol", "auto"),
        ("popup-border", "menu"),
        ("end-of-line-diagnostics", "warning"),
        ("whitespace.render", "all"),
        ("whitespace.render.space", "all"),
        ("inline-diagnostics.cursor-line", "warning"),
        ("statusline.left", "mode"),
        ("statusline.diagnostics", "error"),
        ("gutters.layout", "diagnostics"),
        ("gutters", "diff"),
    ):
        for unit in ("[]", "{}", "{a=1}", "[1]", "false", "''", "1", "'none'", '"null"'):
            item = "{" + name + "=" + unit + "}"
            if k in ("statusline.left", "statusline.diagnostics", "gutters.layout", "gutters"):
                item = "[" + item + "]"
            yield "unit." + k, "editor." + k + "=" + item, None
