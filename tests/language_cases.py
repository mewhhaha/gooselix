"""Layered languages.toml inputs for the pinned Helix language loader."""

import itertools
import json
from pathlib import Path
import tomllib

root = Path(__file__).resolve().parents[1]


def encode(x):
    return json.dumps(x, ensure_ascii=False, separators=(",", ":"))


defaults = tomllib.loads((root / "languages.toml").read_text(encoding="utf-8"))
names = [x["name"] for x in defaults["language"]]


def defaults_cases():
    for name in names:
        yield "defaults", [name, "", []]
    for name in defaults["language-server"]:
        yield "servers", ["rust", name, []]


def layers(name, *values):
    return [name, "", ["[[language]]\nname=" + encode(name) + "\n" + x for x in values]]


def variants():
    for field in (
        "scope",
        "grammar",
        "injection-regex",
        "shebangs",
        "comment-token",
        "comment-tokens",
        "block-comment-tokens",
        "auto-pairs",
        "auto-format",
        "rulers",
        "text-width",
        "rainbow-brackets",
        "indent",
        "indent.unit",
        "indent.tab-width",
        "formatter",
        "formatter.command",
        "formatter.args",
        "soft-wrap",
        "soft-wrap.enable",
        "soft-wrap.max-wrap",
        "soft-wrap.wrap-indicator",
        "soft-wrap.wrap-at-text-width",
        "soft-wrap.max-indent-retain",
        "file-types",
    ):
        values = (
            "true",
            "false",
            "1",
            "0",
            "-1",
            "65535",
            "65536",
            '"a"',
            '""',
            "[]",
            "{}",
            '["a"]',
            '["a","b"]',
            '{a="b"}',
            '["a",3]',
            "{x=true}",
            "1979-05-27",
        )
        for v in values:
            for name in ("rust", "go"):
                yield field, layers(name, f"{field}={v}")
    for field, values in {
        "indent": (
            "[]",
            "[2]",
            '[2,"  "]',
            '[4,"\\t",1]',
            '{unit=" "}',
            "{tab-width=8}",
            '{tab-width=0,unit=" "}',
            '{tab-width=1,unit=""}',
            '{tab-width=16,unit=" "}',
            '{tab-width=17,unit=" "}',
            '{tab-width=4,unit="abc"}',
            '{tab-width=4,unit="   ",unknown=42}',
            '{tab-width=4,unit="' + " " * 17 + '"}',
        ),
        "formatter": (
            '{command="test"}',
            '{command="abc", args=["a","b"]}',
            '{command="echo",args=[]}',
            '{args=["x"]}',
            '{command="test", extra=true}',
            '["hello", ["a","b"]]',
            '["hello",["abc"],1]',
            '["abc",1]',
            '{command="x",args=[""]}',
            '{command="x",args=["a\\u0000b"]}',
        ),
        "soft-wrap": (
            '{enable=true,wrap-indicator=">"}',
            "{enable=true,unknown=1}",
            '[true,2,4," x",false]',
            '[true,0,0,""]',
            "[false]",
            '[true,0,0,"",false,true]',
            "{max-wrap=0xffff}",
            '{wrap-indicator="' + "x" * 180 + '"}',
        ),
        "comment-token": ('["a", "b", "c"]', '[""]', '"  "', "['#', '//']"),
        "comment-tokens": (
            '["a", "b", "c"]',
            '[""]',
            '"  "',
            "['#', '//']",
            '[";", "", "!!"]',
            r'["\n", "a\u0000b"]',
            r'"//\n!!"',
            r'["\u0000", ""]',
        ),
        "block-comment-tokens": (
            '{start="/*",end="*/"}',
            r'["\n", "\u0000"]',
            r'[["x\n", ""], ["\u0000", ""]]',
            '[["", ""], ["(*", "*)"]]',
            '["", "-"]',
            '{start="a"}',
            '{end="b"}',
            '{start="",end=""}',
            '{start="a",end="b",extra=true}',
            '[{start="a",end="b"},{start="c",end="d"}]',
            '[["a","b"],["c","d"]]',
            '[["x","y"]]',
            '["x","y","z"]',
            '[["a","b"],{start="X",end="Y"}]',
        ),
        "auto-pairs": (
            '{"("=")","["="]"}',
            '{x="y",a="z"}',
            '{"🎯"="😀"}',
            '{x="abc"}',
            '{"ab"="a"}',
            '{" "=" "}',
            '{é="é"}',
        ),
        "file-types": (
            r'["", "x\ny", "", {glob="*\n**"}, "", {glob="\n"}]',
            r'["\u0000", {glob="test\u0000name"}, "a\u0000b"]',
            r'[""]',
            '["rs",{glob="foo.rs"}]',
            '[{glob="*/*.rs"}]',
            '[{glob="/foo.rs"}]',
            '[{glob="**/foo.rs"}]',
            '[{glob="["}]',
            '[{suffix=".file"}]',
            '[{glob="foo",x="x"}]',
            '[{glob=""}]',
            "[{}]",
            '[["x","y"]]',
        ),
        "shebangs": (
            r'["", "abc\ndef", ""]',
            r'["\u0000", "hello\u0000world"]',
            r'[""]',
        ),
        "injection-regex": (
            '"["',
            '"(?i)foo|bar"',
            '"foo*+"',
            '"(abc"',
            '"a{0,12}"',
            "'(?=foo)'",
            "'(?-u:.)'",
        ),
        "text-width": ("-0", "16", "1_000_000", "9223372036854775807"),
        "rulers": (
            "[0,16,65535]",
            "[-1]",
            "[0x1,0x2]",
            "[1 2]",
            "[2,,3]",
            "[70000]",
            "[1,2.0]",
            "[" + ",".join(map(str, range(180))) + "]",
        ),
    }.items():
        for v in values:
            yield field, layers("rust", f"{field}={v}")
    for field, seq in {
        "formatter": [
            '{command="hello",args=["a"]}',
            '{command="empty"}',
            '{args=["A","B"]}',
            "{}",
            '["cmd"]',
            '["c",["--a"]]',
        ],
        "indent": ['{tab-width=4,unit="   "}', "{tab-width=3}", '{unit=" "}', "{}", '[2,"  "]'],
        "soft-wrap": [
            '{enable=true,wrap-indicator="->"}',
            "{max-indent-retain=16}",
            "{max-wrap=3}",
            "{}",
            "[true,3]",
        ],
        "auto-pairs": ['{a="A"}', '{b="B"}', "true", "false", "{}"],
        "rulers": ["[]", "[3]", "[5, 6]"],
        "file-types": ['["rs"]', '["abc"]', "[]"],
        "comment-tokens": ['["//","///"]', '"#"', "[]"],
    }.items():
        for a, b in itertools.product(seq, repeat=2):
            yield "merge-" + field, layers("rust", f"{field}={a}", f"{field}={b}")
    for value in (
        "",
        'name="extra"\n',
        'name="extra"\nfile-types=["gx"]\n',
        'name="extra"\nscope="s"\n',
        'file-types=[]\nscope="s"\n',
        'name="extra"\nfile-types=[]\nscope="s"\nextra=1\n',
        'file-types=[]\nscope="s"\nname="extra"\n',
        'file-types=["extra"]\nscope="s"\nname="extra"\nname="extra"\n',
        'name=1\nfile-types=[]\nscope="s"',
    ):
        yield "custom", ["extra", "", ["[[language]]\n" + value]]
    for value in (
        'language={name="rust"}',
        '[language]\nname="rust"',
        'language=[{name="rust",auto-format=false}]',
        "language=[]",
        'language=[{name="rust",formatter={command="test"}}]',
        'language=["rust"]',
        'language=[{name="rust",soft-wrap.enable=true}]',
        'language=[{name="rust",comment-tokens="#",auto-pairs={a="B"}}]',
        '[[language]]\nname="rust"\n[language.auto-pairs]\n"(" = ")"\n"[" = "]"\n',
        '[[language]]\nname="rust"\n[[language.block-comment-tokens]]\nstart="A"\nend="B"\n',
        '[[language]]\nname="rust"\n[[language.file-types]]\nglob="**/*.txt"\n',
        '[[language]]\nname="rust"\nextra-name=true',
        '[[language]]\nname="rust"\nunknown=1',
        '[[language]]\nname="rust"\n"soft-wrap.enable"=true',
        '[[language]]\nname="rust"\nfile-types = ["gx", ,]',
        '[[language]]\nname="rust"\nauto-format=true\nauto-format=false',
    ):
        yield "forms", ["rust", "", [value]]


def server_layers(name, *values):
    return ["rust", name, ["[language-server." + encode(name) + "]\n" + x for x in values]]


def service_variants():
    values = (
        "true",
        "false",
        "1",
        "0",
        "-1",
        "255",
        "256",
        "65536",
        '"a"',
        '""',
        "[]",
        "{}",
        '["a"]',
        '["a","b"]',
        '{a="b"}',
        '["a",3]',
        "{x=true}",
        "1979-05-27",
    )
    for key in (
        "language-id",
        "language-servers",
        "roots",
        "workspace-lsp-roots",
        "path-completion",
        "word-completion",
        "word-completion.enable",
        "word-completion.trigger-length",
        "code-actions-on-save",
        "persistent-diagnostic-sources",
        "diagnostic-severity",
    ):
        for v in values:
            yield key, layers("rust", f"{key}={v}")
    for key, options in {
        "persistent-diagnostic-sources": (
            '[""]',
            '["", "rustc", ""]',
            '["a\\u0000b", "a", "b"]',
            '["line\\nfeed", "tab\\tstop", "\\u0000"]',
        ),
        "code-actions-on-save": (
            '[""]',
            '["", "source", ""]',
            '["a\\u0000b", "a", "b"]',
            '["line\\nfeed", "tab\\tstop", "\\u0000"]',
        ),
        "language-servers": (
            '["clang", "rust-analyzer"]',
            '["abc.def"]',
            '[{name="one"},{name="two"}]',
            '["a","a"]',
            '["one", {name="one", only-features=["hover"]}]',
            '[["foo",[],[]]]',
            '[[[],[],"foo"]]',
            '[{name="two",except-features=["hover"],only-features=["hover","completion"]}]',
            '[{name="s",junk=true}]',
            '[{name="s",args=[]}]',
            '[{name="s",except-features=["unknown"]}]',
            '[{name="s",only-features=["format","document-colors","pull-diagnostics","workspace-command"]}]',
            '[{name="s",only-features=["hover","hover"]}]',
            '[{name="s",only-features=[{hover={}}]}]',
            '[{name="s",only-features=[{hover=[]}]}]',
            '[{name="s",only-features=[]}]',
            '[{name="s",only-features="hover"}]',
            '[{name="s",only-features=[true]}]',
            '[{name="s",only-features=[""]}]',
            '[""]',
            '["first", "", "last"]',
            '["one\\u0000two", "one", "two"]',
            '[{name="one\\u0000two", only-features=["hover"]}, "one", "two"]',
            '[{name="", except-features=["completion"]}]',
            '["line\\nfeed", "tab\\tstop", "carriage\\rreturn"]',
            '[{name=""}]',
            '[{name="s",except-features=[]}]',
        ),
        "roots": (
            '["*.rs","Cargo.toml"]',
            '["["]',
            '["a{b"]',
            '["[!x]"]',
            '["a\\\\"]',
            '["[[]"]',
            '[""]',
            '["**/target"]',
        ),
        "word-completion": (
            "[true]",
            "[false, 0x07]",
            "[true,0]",
            "[true,256]",
            "[true,4,0]",
            "{enable=true,unknown=true}",
            "{enable=false,trigger-length=12}",
        ),
        "diagnostic-severity": (
            '"error"',
            '"info"',
            '"hint"',
            '"warning"',
            '"warn"',
            "{warning={}}",
            "{info=[]}",
            "{hint=0}",
            '{error="x"}',
        ),
    }.items():
        for v in options:
            yield key, layers("rust", f"{key}={v}")
    for key, options in {
        "language-servers": ['["x","y"]', '["z"]', '[{name="one",only-features=["format"]}]', "[]"],
        "word-completion": [
            "{enable=true,trigger-length=2}",
            "{trigger-length=4}",
            "[false]",
            "{}",
            "{enable=true}",
        ],
        "workspace-lsp-roots": ['["docs","tests"]', "[]", '["tests","docs"]'],
    }.items():
        for a, b in itertools.product(options, repeat=2):
            yield "merge-" + key, layers("markdown", f"{key}={a}", f"{key}={b}")
    for key in (
        "command",
        "args",
        "environment",
        "timeout",
        "config",
        "required-root-patterns",
        "extra",
    ):
        for name in ("rust-analyzer", "my.lsp"):
            for v in values:
                arg = f"{key}={v}"
                if key != "command" and name == "my.lsp":
                    arg = "command='real'\n" + arg
                yield "server-" + key, server_layers(name, arg)
    for key, options in {
        "config": (
            "0x1234",
            "-0.0",
            "1.2e30",
            '{x.y=true, "x.z"=0x5, "a.b"={c=-1},a.d=[true,"f"]}',
            "nan",
            "inf",
            "{x=[1,2], y={q=3}}",
            '[1, "two", false, 1979-05-27T14:00:00Z]',
        ),
        "args": ('["--stdio"]', '["","a b",""]', '[""]', '["a\\u0000b"]', '["", ""]'),
        "environment": (
            '{X="abc",Y="def"}',
            '{"X.Y"="foo"}',
            '{"X.Y"="quoted", X.Z="test"}',
            '{"B"=true}',
            '{"X"=""}',
        ),
        "required-root-patterns": ('["*.rs"]', '["["]', '["**/*.css","packages/*"]', '["*.{rs,go}"]'),
        "timeout": ("1_000", "0x10", "9223372036854775807"),
    }.items():
        for v in options:
            yield "server-" + key, server_layers("rust-analyzer", f"{key}={v}")
    for key, options in {
        "config": ["{a={b=1},nested=true}", '{a.b=2,"a.c"="new"}', "{}", "[]", "{z=[1,2]}"],
        "args": ['["-a","b"]', "[]", '["ok"]', '[""]'],
        "environment": ['{A="1", B="b"}', '{A="2",Z="val"}', "{}"],
    }.items():
        for a, b in itertools.product(options, repeat=2):
            yield "merge-server-" + key, server_layers("rust-analyzer", f"{key}={a}", f"{key}={b}")
    for value in (
        "language-server='no'",
        "language-server={x={}}",
        "language-server=[]",
        "[language-server.x]\nargs=[]",
        "language-server.x={command='hello',args=['ok'],config={one='foo'}}",
        "language-server.x=['foo']",
        "language-server.x=['foo',['arg']]",
        "language-server.x=['foo',[],{},false,0,[]]",
        "language-server.x=[1]",
        "[language-server.x.config]\na.b=1",
        "[language-server.x]\ncommand='run'\n"
        "[language-server.x.config]\n'a.b'=1\na.c=2\n[[language-server.x.config.plugins]]\nname='ok'\n",
    ):
        yield "server-forms", ["rust", "x", [value]]
    for key in ("command", "args", "environment", "timeout", "required-root-patterns"):
        yield "server-missing-command", server_layers("x", key + "=[]")
    for x in ("rust-analyzer", "efm", "gopls", "typescript-language-server"):
        yield "server-missing-command", server_layers(x, "")


def debugger_variants():
    values = (
        "true",
        "false",
        "1",
        "0",
        "-1",
        '"a"',
        '""',
        "[]",
        "{}",
        '["a"]',
        '["a","b"]',
        '{a="b"}',
        '["a",3]',
        "{x=true}",
        "1979-05-27",
    )
    base = {"name": '"my-adapter"', "transport": '"stdio"', "templates": "[]"}

    def adapter(**values):
        return "{" + ",".join(f"{k}={v}" for k, v in (base | values).items() if v is not None) + "}"

    for field in ("name", "transport", "command", "args", "templates", "port-arg", "quirks", "extra"):
        for value in (None, *values):
            yield "adapter-" + field, layers("rust", "debugger=" + adapter(**{field: value}))
    for spec in (
        '["a","tcp","b",[],"--port",[]]',
        '["a","stdio"]',
        '["a","stdio","b",[],"",[],[true]]',
        '["a","stdio","b",[],"",[],[true],0]',
        "{}",
        '{command="my-command"}',
        "[]",
        "false",
        '""',
        adapter(args='[""]'),
        adapter(quirks="{absolute-paths=true}"),
        adapter(quirks="{absolute_paths=true}"),
        adapter(quirks="{absolute_paths=3}"),
        adapter(quirks="[false]"),
    ):
        yield "adapter", layers("go", "debugger=" + spec)
    for field in ("name", "request", "args", "completion"):
        for value in (None, *values):
            data = {"name": '"demo"', "request": '"launch"', "args": '{path="foo"}', field: value}
            template = "{" + ",".join(k + "=" + v for k, v in data.items() if v is not None) + "}"
            yield (
                "template-" + field,
                layers("go", "debugger=" + adapter(templates="[" + template + "]")),
            )
    for entry in (
        "[]",
        '["hi"]',
        '["test","run",[],{}]',
        '["test","run",["binary"],{"a.b"="{0}"}]',
        '["test","run",[],{},1]',
        '{name="test",request="launch",args={num=0x44, dt=1979-05-27, f=nan, flag=false, obj.v="x"}}',
    ):
        yield "template", layers("rust", "debugger=" + adapter(templates="[" + entry + "]"))
    for option in (
        '"binary"',
        "{}",
        "[]",
        '[""]',
        '["x", "filename","abc"]',
        '["x", "filename"]',
        "{hello=1}",
        '{name="hello", completion="dir", default=3}',
        "1",
        '{name="x",completion="dir",default="d"}',
        "1979-05-27",
        '["a","b","c","d"]',
        "{name=3}",
        "{default=false}",
        '{completion="filename"}',
    ):
        template = '{name="hi",request="launch",args={a=1},completion=[' + option + "]}"
        yield "completion", layers("rust", "debugger=" + adapter(templates="[" + template + "]"))
    for a, b in itertools.product(
        (
            adapter(),
            adapter(command='"hello"', args='["a","b"]'),
            "{templates=[]}",
            '{name="no"}',
            adapter(command='"cmd"', args='[""]'),
        ),
        repeat=2,
    ):
        yield "merge-debugger", layers("go", f"debugger={a}", f"debugger={b}")
    for value in (
        '[[language]]\nname="rust"\n[language.debugger]\nname="a"\ntransport="stdio"\n[[language.debugger.templates]]\n'
        'name="run"\nrequest="launch"\n[language.debugger.templates.args]\n"a.b"="xyz"\na.c=1\n',
        '[[language]]\nname="rust"\ndebugger.name="x"\ndebugger.transport="tcp"\ndebugger.templates=[]',
    ):
        yield "forms", ["rust", "", [value]]
