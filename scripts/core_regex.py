#!/usr/bin/env python3
"""Convert Helix's pinned regex-syntax Unicode data into Goose range indexes.

No Rust compiler or network is needed for editor builds. This regeneration
tool reads a local cargo cache or fetches the specific public crate and
verifies the checksum published in the source fork's Cargo.lock.
"""

import ast
import hashlib
import io
import os
from pathlib import Path
import re
import tarfile
from urllib.request import urlopen

from core_unicode import array

PACKAGE = "regex-syntax-0.8.11"
CHECKSUM = "d6f6ff9a378485b298a5286656da665ba74413d36db0979633275d2e708145d4"
ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "src/core/search"
TABLES = {
    "Binary": "property_bool",
    "General_Category": "general_category",
    "Script": "script",
    "Script_Extensions": "script_extension",
    "Age": "age",
    "Grapheme_Cluster_Break": "grapheme_cluster_break",
    "Sentence_Break": "sentence_break",
    "Word_Break": "word_break",
}


def source():
    cache = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo")) / "registry/cache"
    path = next(cache.glob(f"*/{PACKAGE}.crate"), ROOT / f"build/ucd/{PACKAGE}.crate")
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        url = f"https://static.crates.io/crates/regex-syntax/{PACKAGE}.crate"
        with urlopen(url, timeout=60) as response:
            path.write_bytes(response.read())
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != CHECKSUM:
        raise ValueError(f"{path} does not match Cargo.lock")
    with tarfile.open(fileobj=io.BytesIO(raw)) as archive:
        def read(name):
            return archive.extractfile(f"{PACKAGE}/{name}").read().decode()
        (OUT / "LICENSE.regex").write_text(read("LICENSE-MIT") + "\n" + read("src/unicode_tables/LICENSE-UNICODE"))
        return {name: read(f"src/unicode_tables/{name}.rs") for name in [
            *TABLES.values(), "property_names", "property_values", "perl_word", "case_folding_simple",
        ]}


def literal(raw):
    # Convert Rust's Unicode escapes to Python's fixed-width notation.
    raw = re.sub(r"\\u\{([0-9a-fA-F]+)\}", lambda m: "\\U%08x" % int(m[1], 16), raw)
    return ast.literal_eval(raw.replace("&[", "["))


def arrays(data):
    return dict(re.findall(r"pub const (\w+): [^=]+?=\s*&(\[.*?\]);", data, re.S))


def intervals(data):
    return tuple(cp for a, b in literal(data) for cp in (ord(a), ord(b) + 1))


def make_tables(data):
    names = dict(literal(arrays(data["property_names"])["PROPERTY_NAMES"]))
    values = {k: dict(v) for k, v in literal(arrays(data["property_values"])["PROPERTY_VALUES"])}
    sets = {}
    for prop, file in TABLES.items():
        raw = arrays(data[file])
        by_name = re.findall(r'\(\s*"([^"]+)",\s*([A-Z0-9_]+),?\s*\)', raw["BY_NAME"])
        assert len(by_name) == len(raw) - 1
        sets[prop] = {name: intervals(raw[var]) for name, var in by_name}
    gc = sets["General_Category"]
    gc.update(ASCII=(0, 128), Any=(0, 0x110000))
    unassigned = gc["Unassigned"]
    gc["Assigned"] = (0, *unassigned[:-1]) if unassigned[-1] == 0x110000 else (0, *unassigned, 0x110000)
    values["General_Category"].update(ascii="ASCII", any="Any", assigned="Assigned")

    # An age class includes every earlier version. Store the introduction
    # version of each range once and resolve threshold comparisons at runtime.
    ages = sets["Age"]
    ages_sorted = sorted(ages, key=lambda a: tuple(map(int, a[1:].split("_"))))
    age_events = {}
    for index, name in enumerate(ages_sorted, 1):
        for a, b in zip(ages[name][::2], ages[name][1::2]):
            age_events[a] = index
            age_events.setdefault(b, 255)
    age_order = sorted(age_events)
    # A range list stores alternating inclusive starts and exclusive ends.
    word = intervals(arrays(data["perl_word"])["PERL_WORD"])
    indexes = {}
    for boundaries in (word, sets["Binary"]["White_Space"], gc["Decimal_Number"], gc["Any"]):
        indexes[boundaries] = len(indexes)
    aliases = {}
    for prop in ("Script", "General_Category", "Binary"):
        mapping = names if prop == "Binary" else values[prop]
        for alias, name in mapping.items():
            if name in sets[prop]:
                alias_id = indexes.setdefault(sets[prop][name], len(indexes))
                if prop != "Binary" and alias in names and alias not in {"cf", "sc", "lc"}:
                    continue
                aliases[alias] = alias_id
    for alias, prop in names.items():
        if prop not in values:
            continue
        for key, name in values[prop].items():
            if name not in sets[prop]:
                continue
            if prop == "Age":
                alias_id = -1 - ages_sorted.index(name)
            else:
                alias_id = indexes.setdefault(sets[prop][name], len(indexes))
            aliases[f"{alias}={key}"] = alias_id
    boundaries = []
    offsets = [0]
    for ranges in indexes:
        assert all(a <= b for a, b in zip(ranges, ranges[1:]))
        boundaries.extend(ranges)
        offsets.append(len(boundaries))

    # Each cyclic successor chain is one simple-fold equivalence class.
    pairs = literal(arrays(data["case_folding_simple"])["CASE_FOLDING_SIMPLE"])
    next_fold = {}
    for ch, others in pairs:
        group = sorted([ch, *others])
        next_fold[ord(ch)] = ord(group[(group.index(ch) + 1) % len(group)])
    with (OUT / "unicode.goose").open("w") as f:
        f.write("// Generated by scripts/core_regex.py from regex-syntax 0.8.11. See LICENSE.regex.\n"
                "// Unicode 16.0 search properties, distinct from the editor's segmentation data.\n"
                "namespace regex_ucd;\n")
        array(f, "ALIASES", [f'"{k}"' for k in sorted(aliases)], "const u8[:]", 6)
        array(f, "PROPERTY", [aliases[k] for k in sorted(aliases)], "i16")
        array(f, "OFFSETS", offsets)
        array(f, "BOUNDARIES", boundaries)
        array(f, "AGE_START", age_order)
        array(f, "AGE", [age_events[a] for a in age_order], "u8")
        array(f, "FOLD_FROM", list(next_fold))
        array(f, "FOLD_TO", list(next_fold.values()))


if __name__ == "__main__":
    make_tables(source())
