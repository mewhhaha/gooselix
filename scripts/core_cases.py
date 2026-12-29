#!/usr/bin/env python3
"""Convert literal Helix core unit vectors from character to UTF-8 byte gaps."""
import argparse
import ast
import json
import re
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STRING = r'"(?:\\.|[^"\\\n])*"'
CHAR = r"'(?:\\.|[^'\\])'"
RANGE = r"Range::new\((\d+),\s*(\d+)\)"
SAMPLE = re.compile(rf'\(\s*({STRING}),\s*vec!\[(.*?)\]\s*,?\s*\)', re.S)


def functions(file):
    source = file.read_text()
    clean = re.sub(rf'({STRING})|//[^\n]*', lambda m: m[1] or "", source)
    for name, body in re.findall(r"^    fn (\w+)\(\) \{(.*?)^    }", clean, re.M | re.S):
        yield name, body


def byte(text, pos):
    n = int(pos)
    if n < 0:
        return -1
    return len(text[:n].encode()) + max(0, n - len(text))


def annotated(sample, explicit_eol=False):
    a, rest = sample.split("#[")
    selected, b = rest.split("]#")
    forward = selected.endswith("|")
    value = selected.strip("|")
    # test::print skips the duplicated line ending after a marked EOL.
    if explicit_eol and (a + value).endswith("\n") and b.startswith("\n"):
        b = b[1:]
    start = len(a.encode())
    end = start + len(value.encode())
    return a + value + b, (start, end) if forward else (end, start)


def paragraphs(name, body):
    count = 2 if name.endswith("_double") else 1
    if "textobject" in name:
        op = "paragraph_object"
        flag = "around" in name
    else:
        op = "paragraph"
        if "_prev_" in name:
            count *= -1
        flag = name.endswith("_extend")
    rows = re.findall(rf'\(\s*({STRING})\s*,\s*({STRING})\s*,?\s*\)', body)
    assert rows and len(rows) == body.count("#[") // 2, name
    for before, after in rows:
        text, initial = annotated(ast.literal_eval(before), explicit_eol=True)
        same, expected = annotated(ast.literal_eval(after))
        assert same == text, (name,before,after,repr(same),repr(text))
        yield op, text, count, int(flag), *initial, *expected


def movements(src):
    for name, body in functions(src / "movement.rs"):
        if not name.startswith("test_behaviour_when_moving_to_"):
            continue
        if "_paragraph_" in name:
            yield from paragraphs(name, body)
            continue
        op = re.search(r"let range = move_(\w+)\(", body)[1]
        rows = SAMPLE.findall(body)
        assert len(rows) == body.count("vec!["), name
        n = 0
        for quoted, cases in rows:
            text = ast.literal_eval(quoted)
            for count, a, b, c, d in re.findall(rf"\(\s*(\d+),\s*{RANGE},\s*{RANGE}\s*,?\s*\)", cases):
                yield op, text, int(count), 0, *(byte(text, v) for v in (a, b, c, d))
                n += 1
        assert n and n * 2 == body.count("Range::new("), name


def objects(src):
    for name, body in functions(src / "textobject.rs"):
        if name.startswith("test_textobject_paragraph"):
            yield from paragraphs(name, body)
        elif name in ("test_textobject_word", "test_textobject_surround"):
            rows = SAMPLE.findall(body)
            assert len(rows) == body.count("vec!["), name
            for quoted, cases in rows:
                text = ast.literal_eval(quoted)
                pattern = rf"\((\d+),\s*(Around|Inside),\s*\((\d+),\s*(\d+)\)(?:,\s*({CHAR}),\s*(\d+))?\)"
                matches = re.findall(pattern, cases)
                assert matches and len(matches) == cases.count("Around") + cases.count("Inside"), cases
                for pos, obj, a, b, ch, count in matches:
                    op = ("pair_" if ch else "word_") + obj.lower()
                    arg = ord(ast.literal_eval(ch)) if ch else 0
                    end = int(pos) if ch else int(pos) + 1
                    yield op, text, int(count or 1), arg, *(byte(text, v) for v in (pos, end, a, b))


def selections(src):
    for name, body in functions(src / "selection.rs"):
        op = name.removeprefix('test_')
        if op not in ("line_range", "cursor", "put_cursor", "min_width_1", "grapheme_aligned"):
            continue
        text = ast.literal_eval(re.search(STRING, body)[0])
        checks = re.findall(rf"assert_eq!\({RANGE}\.{op}\(s(?:,\s*(\d+),\s*true)?\),\s*(.*?)\);", body)
        assert len(checks) == body.count("assert_eq!("), name
        for a, b, pos, output in checks:
            expected = [int(i) for i in re.findall(r"\d+", output)]
            if len(expected) == 1:
                expected *= 2
            assert len(expected) == 2, output
            yield op, text, 1, byte(text, pos or 0), byte(text, a), byte(text, b), *expected


def search(src):
    for name, body in functions(src / "search.rs"):
        if name != "test_find_nth_char":
            continue
        text = ast.literal_eval(re.search(STRING, body)[0])
        checks = re.findall(rf"find_nth_char\((\d+), text, ({CHAR}), (\d+), Direction::(\w+)\), (?:Some\((\d+)\)|None)", body)
        assert len(checks) == body.count("assert_eq!(")
        for count, ch, p, direction, result in checks:
            at = byte(text, p)
            end = byte(text, result or -1)
            n = int(count) * (1 if direction == "Forward" else -1)
            yield "find_char", text, n, ord(ast.literal_eval(ch)), at, at, end, end


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helix", type=Path, help="Checkout of mewhhaha/helix")
    args = parser.parse_args()
    src = args.helix / "helix-core" / "src"
    cases = [*movements(src), *objects(src), *selections(src), *search(src)]
    print(Counter(c[0] for c in cases))
    with (ROOT / 'src/core/helix_vectors.goose').open('w') as f:
        print('// Generated by scripts/core_cases.py from helix-core/src unit tests.', file=f)
        print('namespace vectors;\n', file=f)
        print('struct Case { op: const u8[:], text: const u8[:], count: i64, arg: i64, a: i64, b: i64, c: i64, d: i64 }', file=f)
        print(f'let CASES: Case[{len(cases)}] = [', file=f)
        for row in cases:
            print('    Case { ' + ', '.join(json.dumps(x, ensure_ascii=False) for x in row) + ' },', file=f)
        print('];', file=f)


if __name__ == "__main__":
    main()
