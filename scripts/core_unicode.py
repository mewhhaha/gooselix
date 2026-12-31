#!/usr/bin/env python3
"""Regenerate the Unicode tables and break tests from the Unicode Character Database.

Run with Python 3 from any directory. The regular Goose build uses the checked-in
tables, so it needs neither Python nor network access. The editor follows UAX #29
at Unicode 17.0, and the display widths from Helix's pinned unicode-width 0.1.12.
The bundled Unicode data is covered by src/core/LICENSE.unicode.
"""
from pathlib import Path
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "build" / "ucd"
VERSION = "17.0.0"
WIDTH_VERSION = "15.1.0"
LINK_VERSION = "15.1.0"
NUCLEO_VERSION = "15.0.0"
COUNT = 0x110000
GCB = "Other CR LF Control Extend ZWJ Regional_Indicator Prepend SpacingMark L V T LV LVT".split()
INCB = "None Linker Consonant Extend".split()
GC = ("Cn Lu Ll Lt Lm Lo Mn Mc Me Nd Nl No Pc Pd Ps Pe Pi Pf Po Sm Sc Sk So "
      "Zs Zl Zp Cc Cf Cs Co").split()


def read(name, version=VERSION):
    path = CACHE / ("" if version == VERSION else version) / Path(name).name
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        with urlopen(f"https://www.unicode.org/Public/{version}/ucd/{name}", timeout=60) as r:
            path.write_bytes(r.read())
    for line in path.read_text(encoding="utf-8").splitlines():
        stripped = line.partition("#")[0].strip()
        if stripped:
            yield [field.strip() for field in stripped.split(";")]


def spans(name, version=VERSION):
    for field, *data in read(name, version):
        bounds = field.split("..")
        yield range(int(bounds[0], 16), int(bounds[-1], 16) + 1), data


def width_data():
    widths = bytearray([1]) * COUNT
    for span, (kind,) in spans("EastAsianWidth.txt", WIDTH_VERSION):
        if kind in {"W", "F"}:
            for cp in span:
                widths[cp] = 2
    for name, zero in [("DerivedCoreProperties.txt", {"Default_Ignorable_Code_Point", "Grapheme_Extend"}),
                       ("HangulSyllableType.txt", {"V", "T"})]:
        for span, values in spans(name, WIDTH_VERSION):
            if values[0] in zero:
                for cp in span:
                    widths[cp] = 0
    for cp in [*range(32), *range(127, 160), 0xCC0, 0xCC7, 0xCC8, 0xCCA, 0xCCB, 0x1B3B, 0x1B3D, 0x1B43]:
        widths[cp] = 0
    # unicode-width 0.1.12 treats SOFT HYPHEN as one display cell.
    widths[0xAD] = 1
    widths[0x115F] = 2
    # Bit 2 marks a base for an emoji presentation sequence with FE0F.
    for seq, *_ in read("emoji/emoji-variation-sequences.txt", WIDTH_VERSION):
        base, vs = seq.split()
        if vs == "FE0F":
            widths[int(base, 16)] |= 4
    return widths


def matcher_identity(simple):
    """The pinned Nucleo table predates some editor case mappings."""
    old = {int(cp, 16): [int(target, 16)]
           for cp, status, target, *_ in read("CaseFolding.txt", NUCLEO_VERSION)
           if status in {"C", "S"}}
    if any(simple.get(cp) != target for cp, target in old.items()):
        raise ValueError("Nucleo requires an explicit folding override")
    return sorted(simple.keys() - old.keys())


def link_folds(simple):
    """Overrides to reproduce unicase 2.7.0 in Markdown link labels."""
    full = {}
    for cp, status, target, *_ in read("CaseFolding.txt", LINK_VERSION):
        if status in {"C", "F"}:
            values = [int(ch, 16) for ch in target.split()]
            # Fold::Three yields the final scalar first, then Fold::Two.
            if len(values) == 3:
                values = values[-1:] + values[:2]
            full[int(cp, 16)] = values
    return {cp: full.get(cp, [cp]) for cp in simple.keys() | full.keys()
            if full.get(cp, [cp]) != simple.get(cp, [cp])}


def properties():
    attrs = [w << 13 for w in width_data()]
    mappings = {"UPPER": {}, "LOWER": {}, "FOLD": {}}
    for fields in read("UnicodeData.txt"):
        cp = int(fields[0], 16)
        if fields[1].endswith(", First>"):
            first = cp
            continue
        start = first if fields[1].endswith(", Last>") else cp
        category = GC.index(fields[2]) << 16
        for c in range(start, cp + 1):
            attrs[c] |= category
        if fields[12]:
            mappings["UPPER"][cp] = [int(fields[12], 16)]
        if fields[13]:
            mappings["LOWER"][cp] = [int(fields[13], 16)]
    for cp, lower, _, upper, condition, *_ in read("SpecialCasing.txt"):
        if not condition:
            for name, values in [("LOWER", lower), ("UPPER", upper)]:
                mappings[name][int(cp, 16)] = [int(v, 16) for v in values.split()]
    for cp, status, target, *_ in read("CaseFolding.txt"):
        if status in {"C", "S"}:  # simple case folding used by Rust regex
            mappings["FOLD"][int(cp, 16)] = [int(target, 16)]
    mappings["LINK_FOLD"] = link_folds(mappings["FOLD"])
    for span, (value,) in spans("auxiliary/GraphemeBreakProperty.txt"):
        for cp in span:
            attrs[cp] |= GCB.index(value)
    bits = {"Extended_Pictographic": 6, "Alphabetic": 7, "Lowercase": 8, "Uppercase": 9,
            "White_Space": 10, "Cased": 11, "Case_Ignorable": 12,
            "Default_Ignorable_Code_Point": 29, "Emoji": 30}
    for name in ["DerivedCoreProperties.txt", "PropList.txt", "emoji/emoji-data.txt"]:
        for span, values in spans(name):
            if values[0] == "InCB":
                bit = INCB.index(values[1]) << 4
            elif values[0] in bits:
                bit = 1 << bits[values[0]]
            else:
                continue
            for cp in span:
                attrs[cp] |= bit
    aliases = {"Unknown": "Zzzz"}
    for kind, short, name, *_ in read("PropertyValueAliases.txt"):
        if kind == "sc":
            aliases[name] = short
    scripts = ["Unknown", *sorted(set(aliases) - {"Unknown"})]
    assert len(scripts) <= 256
    for span, (name,) in spans("Scripts.txt"):
        value = scripts.index(name) << 21
        for cp in span:
            attrs[cp] |= value
    return attrs, mappings, scripts, aliases


def array(f, name, values, ty="i32", per_line=12):
    f.write(f"\nconst {name}: {ty}[{len(values)}] = [\n")
    for start in range(0, len(values), per_line):
        row = values[start:start + per_line]
        f.write("    " + ", ".join(str(item) for item in row) + ",\n")
    f.write("];\n")


def intern_blocks(values, width):
    """Reuse identical blocks and return their IDs and flattened contents."""
    ids = {}
    blocks = []
    data = []
    assert len(values) % width == 0
    for start in range(0, len(values), width):
        block = tuple(values[start:start + width])
        if block not in ids:
            ids[block] = len(ids)
            data.extend(block)
        blocks.append(ids[block])
    return blocks, data


def write_properties(f, attrs):
    # Each 256-codepoint page contains IDs for 64 groups of four
    # characters. Repeated pages and groups share the same data.
    groups, values = intern_blocks(attrs, 4)
    pages, offsets = intern_blocks(groups, 64)
    assert max(pages) < 256 and max(offsets) < 65536
    for ch, expected in enumerate(attrs):
        page = pages[ch >> 8]
        group = offsets[page * 64 + ((ch >> 2) & 63)]
        assert values[group * 4 + (ch & 3)] == expected
    array(f, "PAGES", pages, "u8", 24)
    array(f, "GROUPS", offsets, "u16", 16)
    array(f, "ATTRS", values)


def write_tables():
    attrs, mappings, scripts, aliases = properties()
    with (ROOT / "src/core/unicode_tables.goose").open("w", encoding="utf-8") as f:
        f.write("// Generated by scripts/core_unicode.py. See LICENSE.unicode.\n"
                "// Unicode 17.0 character properties and Unicode 15.1 terminal widths.\n"
                "namespace ucd;\n\n")
        for i, cls in enumerate(GCB):
            f.write(f"const GCB_{cls.upper()} = {i};\n")
        for i, cls in enumerate(INCB):
            f.write(f"const INCB_{cls.upper()} = {i};\n")
        for name, names in [("CATEGORIES", GC), ("SCRIPTS", scripts),
                            ("SCRIPT_CODES", [aliases[s] for s in scripts])]:
            array(f, name, [f'"{s}"' for s in names], "const u8[:]", 8)
        write_properties(f, attrs)
        f.write("// Code points with a simple fold introduced after Unicode 15.0.\n")
        array(f, "NUCLEO_IDENTITY", matcher_identity(mappings["FOLD"]))
        for name, mapping in mappings.items():
            # Store a negative offset into EXPANSIONS for one-to-many mappings.
            if name == "LINK_FOLD":
                f.write("// unicase 2.7.0 overrides for Markdown labels, including identity mappings.\n")
            src, dst, expansions = [], [], []
            for cp, converted in sorted(mapping.items()):
                if converted == [cp] and name != "LINK_FOLD":
                    continue
                src.append(cp)
                if len(converted) > 1:
                    dst.append(-1 - len(expansions))
                    expansions.extend([len(converted), *converted])
                else:
                    dst.append(converted[0])
            array(f, name + "_SRC", src)
            array(f, name + "_DST", dst)
            if expansions:
                array(f, name + "_EXPANSIONS", expansions)


def write_tests():
    # Flatten the official vectors into codepoints marked +0x110000 when
    # preceded by a break. A negative sentinel terminates each test case.
    data = []
    for line, in read("auxiliary/GraphemeBreakTest.txt"):
        tokens = line.split()
        assert tokens[-1] == "÷"
        for sep, value in zip(tokens[::2], tokens[1::2]):
            data.append(int(value, 16) + (COUNT if sep == "÷" else 0))
        data.append(-1)
    with (ROOT / "src/core/unicode_tests.goose").open("w", encoding="utf-8") as f:
        f.write("// GraphemeBreakTest-17.0.0. Generated by scripts/core_unicode.py.\n"
                "// See LICENSE.unicode. Test data only. Not imported by the editor.\n"
                "namespace ucd;\n")
        array(f, "GRAPHEME_TESTS", data)


if __name__ == "__main__":
    write_tables()
    write_tests()
