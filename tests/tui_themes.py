#!/usr/bin/env python3
"""Compare the Goose theme loader with independent TOML parsing and merging."""

import subprocess
import tomllib
from functools import cache
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
FILES = {path.stem: path for path in (ROOT / "runtime/themes").glob("*.toml")}
FILES.update(default=ROOT / "theme.toml", base16_default=ROOT / "base16_theme.toml")
ANSI = (
    "black red green yellow blue magenta cyan light-gray "
    "gray light-red light-green light-yellow light-blue light-magenta light-cyan white"
).split()
FLAGS = {
    "bold": 1,
    "dim": 2,
    "italic": 4,
    "slow_blink": 16,
    "rapid_blink": 32,
    "reversed": 64,
    "hidden": 128,
    "crossed_out": 256,
}
UNDERLINES = {"line": 1, "double_line": 2, "curl": 3, "dotted": 4, "dashed": 5}


@cache
def resolve(name):
    theme = tomllib.loads(FILES[name].read_text(encoding="utf-8"))
    parent = theme.pop("inherits", None)
    base = resolve(parent) if parent else {}
    theme["palette"] = {**base.get("palette", {}), **theme.get("palette", {})}
    return {**base, **theme}


def color(name, palette):
    value = palette.get(name, name)
    if not value:
        return -2
    if value.startswith("#"):
        digits = value[1:]
        if len(digits) == 3:
            digits = "".join(c * 2 for c in digits)
        return int(digits, 16)
    if value == "default":
        return -1
    if value.isdigit():
        return 0x1000000 + int(value)
    if value in ANSI:
        return 0x1000000 + ANSI.index(value)
    return -2


def scopes(name):
    theme = resolve(name).copy()
    palette = theme.pop("palette")
    rainbow = theme.pop("rainbow", None) or ["1", "3", "2", "4", "6", "5"]
    for i, paint in enumerate(rainbow):
        theme[f"rainbow.{i}"] = paint
    for scope, paint in theme.items():
        if isinstance(paint, str):
            paint = {"fg": paint}
        underline = paint.get("underline", {})
        modifiers = set(paint.get("modifiers", []))
        yield (name, scope), (
            color(paint.get("fg"), palette),
            color(paint.get("bg"), palette),
            color(underline.get("color"), palette),
            1 if "underlined" in modifiers else UNDERLINES.get(underline.get("style"), -1),
            sum(FLAGS.get(m, 0) for m in modifiers),
        )


def main():
    subprocess.run(["make", "build/test_tui"], cwd=ROOT, check=True)
    data = subprocess.check_output([ROOT / "build/test_tui", "--", "themes"], cwd=ROOT, text=True)
    expected = {key: value for name in FILES for key, value in scopes(name)}
    actual = {}
    for line in data.splitlines():
        name, scope, *fields = line.split("|")
        actual[name, scope] = tuple(map(int, fields))
    missing = expected.keys() ^ actual.keys()
    assert not missing, sorted(missing)[:10]
    for key, value in expected.items():
        assert actual[key] == value, (key, value, actual[key])
    print(f"Validated {len(actual)} resolved scopes in {len(FILES)} bundled themes")


if __name__ == "__main__":
    main()
