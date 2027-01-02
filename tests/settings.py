"""Generate settings sessions from the serialized Helix editor::Config.

The initial values are covered by the pinned options digest in windows.py.
Generate the same cases for Goose and the optional live reference, including
failed writes followed by reads to catch accidental partial updates.
"""
import json
import random


# The pinned Rust debug build panics when computing terminal coordinates
# at these values. Test them directly on goose-helix in cli.py.
OVERFLOWS = {
    "gutters.line-numbers.min-width": {"65534", "65535", "2147483647", "4294967295"},
    "inline-diagnostics.min-diagnostic-width": {"65535"},
    "inline-diagnostics.prefix-len": {"65534", "65535"},
}


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def change(key, value):
    command = f"set {key} {value}"
    yield command
    yield f"{command}<ret>:get {key}"
    yield f"toggle {key} {value}"


def typed_options(defaults):
    for key, current in defaults.items():
        default = encode(current)
        if isinstance(current, bool):
            for value in ("false", "null", "1", "TRUE", '"false"'):
                yield f"set {key} {value}"
            yield f"toggle {key}"
            yield f"toggle {key}<ret>:get {key}"
        elif isinstance(current, int) or current is None:
            for value in (
                "-1", "0", "1", "7", "254", "255", "256", "600", "601", "1000", "4096",
                "65534", "65535", "65536", "999999", "2147483647", "2147483648", "4294967295",
                "4294967296", "0.1", "1.0", "1e2", "-0", "null", '"1"',
            ):
                if value not in OVERFLOWS.get(key, ()):
                    yield from change(key, value)
        elif isinstance(current, str):
            for value in (
                current, "x", "🪿", "0", "false", "null", "TRUE", "default",
                '""', r'"\t"', '"foo bar"', "[1,2]",
            ):
                if value and "<" not in value:
                    yield from change(key, value)
            yield f"toggle {key} {current} a b"
        elif isinstance(current, list):
            for value in (
                "[]", default, "[1]", '["a"]', "[null]", "false", "true", "[2,3]",
                '["sh","-c"]', "[1,2,3]", '["mode","file-name"]', '["diagnostics"]',
            ):
                yield from change(key, value)
                yield f"toggle {key} {default} {value}"
            for index in ("-1", "0", "1", "2", "3", "01", "9999", "x", "0.extra"):
                yield f"get {key}.{index}"
                yield f"set {key}.{index} x"
                yield f"set {key}.{index} x<ret>:get {key}"
                yield f"toggle {key}.{index} x y"
        else:
            field = next(iter(current))
            partial = [json.dumps({field: v}) for v in (current[field], 99, None, "hello")]
            for value in ("{}", default, encode(dict(reversed(current.items()))), '{"unknown":true}', *partial):
                yield from change(key, value)
                yield f"toggle {key} {value} {default}"


def group_options(defaults):
    for key, current in defaults.items():
        if isinstance(current, dict):
            first = next(iter(current))
            partial = {first: current[first]}
            values = (
                None, False, True, [], [1], [False], [True], [True, False], [None],
                list(current.values()), "xx", 1, 3.5, {"unknown": {}}, {"unknown.key": True},
                {"": 99}, partial | {"other": True}, {first: False}, {first: []}, {first: {}},
                {first: "none"},
            )
            for field, initial in current.items():
                values += tuple({field: value} for value in (initial, None, [], "xx", 1))
        elif current is None:
            values = (
                {}, [], [1], [False, False], False, True, "abc", ["foo", []], [True, False],
                {"unknown": True}, {"command": "ok"}, {"args": []},
            )
        elif isinstance(current, list):
            values = (
                [0, 256], [70000], [0.2], [None, 2], [[1]], [{}], ["", "x"],
                [{"x": None}], ["x" * 100], ["x,y", '"a"', "\t", "a\\b"],
            )
        else:
            continue
        for value in values:
            yield from change(key, encode(value))

    for key in ("auto-pairs", "whitespace.render", "terminal", "buffer-picker",
                "auto-save", "auto-save.after-delay", "clipboard-provider"):
        for value in (
            "{}", "[]", '{"start-position":"previous","extra":false}', '{"space":"all","extra":true}',
            '{"render":"bad"}', '{"unknown":true}', '{"enable":true}', "[0,1]", "[false,2]",
            r'{"\u0078":"()","x":"X"}', '{"a":"b","b":"c"}',
        ):
            yield from change(key, value)

    for key in ("search", "workspace-trust", "file-picker", "buffer-picker", "whitespace.characters",
                "cursor-shape", "statusline.mode", "word-completion", "cursor-smear"):
        fields = list(defaults[key].items())[:2]
        value = "{" + ",".join(json.dumps(k) + ":" + json.dumps(v) for k, v in reversed(fields)) + "}"
        yield f"toggle {key} {value} {{}}"
        yield f"toggle {key} {encode(defaults[key])} {value}"
        yield f"set {key} {value}<ret>:get {key}"


def option_edges(_defaults):
    for key in ("scrolloff", "word-completion.trigger-length", "cursor-smear.duration",
                "cursor-smear.frame-rate", "scroll-lines", "rulers", "search"):
        for arg in (
            "1 3.2", "1 0", "true false null", "true xyz", "{} junk", "10.", "1a", "01", "+1", "-",
            "1e", "1e1000", "[", "]", '"abc', "{}{}", "[1] [2,]", "[ok]", "[true,]", "nullx", "t",
            "tru", "FALSE", r'"\ud801"', r'"\z"', r'"\u017z"', '{"x":01}', '{"x":1,}',
            '{"z":false "a":true}', '{"a":true,"a":false}', "1{}", '1"2"', "1[]", "[]1", "null/",
            "-0.12300", "-9223372036854775809", "18446744073709551616", "1e30", "-9e-15", "1e-1",
            r'"a\u0000b"', "[] [",
        ):
            for cmd in ("set", "toggle"):
                yield f"{cmd} {key} {arg}"

    # Externally tagged unit variants are also valid in a nested JSON value.
    units = (None, True, "bad", {}, [])
    for key, variant in (("gutters.layout", "line-numbers"), ("statusline.left", "mode"),
                         ("statusline.diagnostics", "info")):
        for unit in units:
            for tag in (variant, "bad"):
                yield from change(key, encode([{tag: unit}]))
    for key, field, variants in (
        ("cursor-shape", "insert", ("block", "bar", "underline", "hidden", "bad")),
        ("buffer-picker", "start-position", ("current", "previous", "bad")),
        ("inline-diagnostics", "cursor-line", ("warning", "disable", "error", "bad")),
    ):
        for tag in variants:
            for unit in units:
                yield from change(key, encode({field: {tag: unit}}))

    for key in ("default-yank-register", "whitespace.characters.tab", "indent-guides.character",
                "line-number", "jump-label-alphabet", "bufferline", "buffer-picker.start-position",
                "statusline.separator", "whitespace.render"):
        for arg in (
            r'"\t"', '"🪿"', '" "', "''", '""', '"a""b"', r'"x\ny"', r'"a\u00b7"', "“hi”", '"abc',
            "'hello", r'"\\"', '"a b"', r'"\u0301"', "e\u0301", "\u0301", r'"\u0000"', "🪿 \u0301",
            "'abc def' 'foo'",
        ):
            yield f"toggle {key} {arg}"
    for key in ("auto-save", "buffer-picker", "file-explorer", "whitespace", "cursor-shape",
                "statusline", "smart-tab", "auto-save.after-delay", "whitespace.characters"):
        for value in (
            '{"enable":true,"enable":false}', '{"enable":"xx","enable":true}', '{"a":0,"x":1}',
            '{"unknown":true,"a":null}', '{"bar.baz":true}', '{"a":0,"":0}',
            '{"y":"a","x":{"b":1,"a":2}}', '{"a":true}', '{"normal":"block","normal":"hidden"}',
        ):
            yield f"set {key} {value}"
            yield f"toggle {key} {value}"
    for key, values in (
        ("rulers", [1, 2]), ("statusline.center", ["mode", "file-name"]),
        ("shell", ["abc", "a", "sh"]), ("workspace-trust.trusted", ["a", "b"]),
    ):
        for count in (0, 1, 7, 9, 23, 24, 63, 64, 65, 84, 255, 256):
            yield from change(key, encode([values[i % len(values)] for i in range(count)]))


def option_syntax(_defaults):
    inputs = [
        "-", "---", "-0", "-.", "-.2", "-00", "01", "+", "+2", "-1.", "-2.E1", "2.1e", "2e-",
        "2e+A", "2e64", "2e999", "2.12e-400", "1e+123456789", "3e-01", "3.0", "1e-10", "0.0000001",
        "1e+20", "1.2e100", "1.234567890123456789", "123.0.0", "1\u00a02", "2. 4", "x", "\u0301",
        "hhh", "truee", "true false null", "n", "no", "nnn", "fak", "fals", "numm", "null!", "-1true",
        "1{}", "1[]", "[]1", "1:", "{}1", 'true""', "true:", "false,", "1.1 true", "[1] 3 xxx",
        "1 false x", "[] {} xxxx", "t false", "", "[", "]", "{", "}", "{}", "[]", "{1", "[[", "{  ",
        "{,", "[,", "[1,", "[1,,2]", "[true ] [", "[[1],]", '["a" "b"]', "{[", "{}]", "[1}", '["a"}',
        "[1 2]", '{"":', '{"a":0', '{"a":0,', '{"a":0, }', '{"a":true, "b" 1}', '{"a":1}{"a":2}',
        '"', '""', '"\\', r'"\u', r'"\u00z0"', r'"\u0z"', r'"\uD800"', r'"\uDC00"', r'"\uD800\u000A"',
        r'"\uD837\udf08"', r'"\uD801\z"', r'"a\z"', r'"\"b"', "[1,null,{},2.0,1e2]", "0.1 0.2",
        r'["\ud800"]', r'{"\udc00":0}', "[[]", "1" + "0" * 400,
    ]
    for depth in (123, 127, 128, 129, 160):
        inputs.extend(["[" * depth + "0" + "]" * depth, '{"foo":' * depth + "1" + "}" * depth])
    for key in ("scrolloff", "rulers", "search"):
        for arg in inputs:
            yield f"toggle {key} {arg}"
    for arg in ("true", "null", '"foo"', "-", "00", "1 2", "0.1", "2e9", "2e999", r'"\ud801"'):
        yield f'set search {{"smart-case":{arg}}}'
        yield f'set indent-guides {{"unknown":{arg}}}'


def option_numbers(_defaults):
    rng = random.Random(13714)
    numbers = [
        f"{v}e{e}"
        for v in ("0", "1", "1.2", "42.01", "73423.259", "18446744073709551615",
                  "18446744073709551616", "123456789012345678901.25")
        for e in (-1000, -371, -361, -330, -325, -324, -322, -321, -312, -309, -308, -21, -16, -15,
                  -9, -8, -7, -6, -5, -4, -1, 0, 1, 2, 5, 7, 10, 14, 15, 16, 17, 18, 19, 21, 30,
                  31, 32, 55, 87, 98, 100, 300, 306, 307, 308, 309, 310, 313, 400)
    ]
    for _ in range(600):
        value = str(rng.randrange(10 ** rng.randrange(1, 33)))
        k = rng.randrange(len(value)) + 1
        if k < len(value):
            value = value[:k] + "." + value[k:]
        numbers.append(f"{value}e{rng.randrange(-345, 309)}")
    for value in numbers:
        sign = rng.choice(["", "-"])
        yield f"toggle scrolloff {sign}{value}"
        yield f"toggle search {sign}{value}"


def setting_groups(defaults):
    for generate in (typed_options, group_options, option_edges, option_syntax, option_numbers):
        yield generate.__name__, [
            dict(input="abc\nbar baz\n", primary=0, ranges=[[0, 1]], keys=f":{cmd}<ret>", commands=True)
            for cmd in dict.fromkeys(generate(defaults))
        ]
