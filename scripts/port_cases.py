#!/usr/bin/env python3
"""Materialize Helix's parameterized editing tests as language-neutral fixtures.

This build is optional. Only the fixture exporter uses Cargo. The source checkout
is read-only. Running the upstream generators preserves their handling of Rust
strings, indoc, CRLF, interpolated pairs, selection direction and primary index.
"""
import argparse
import collections
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
# Use the fixture already normalized by helix-core/src/test.rs. All offsets in
# Gooselix are UTF-8 bytes. Upstream offsets are Rust scalar indices.
EXPORT = """
    let output = std::env::var("GOOSELIX_SETTINGS")?;
    if !std::path::Path::new(&output).exists() {
        let config = helix_view::editor::Config::default();
        std::fs::write(&output, serde_json::to_string(&config)?)?;
    }
    let c = test_case.into();
    let ranges = |text: &str, selection: &Selection| {
        let byte = |i| text.char_indices().nth(i).map_or(text.len(), |(p,_)| p);
        selection.iter().map(|r| [byte(r.anchor),byte(r.head)]).collect::<Vec<_>>()
    };
    let name = std::thread::current().name().unwrap().to_string();
    let file = app_builder.args.files.keys().next();
    let case = serde_json::json!({
        "name": name,
        "file": file,
        "pairs": app_builder.config.editor.auto_pairs,
        "input": c.in_text,
        "ranges": ranges(&c.in_text,&c.in_selection),
        "primary": c.in_selection.primary_index(),
        "keys": c.in_keys,
        "text": c.out_text,
        "selections": ranges(&c.out_text,&c.out_selection),
        "index": c.out_selection.primary_index(),
    });
    let mut f = std::fs::OpenOptions::new().create(true).append(true)
        .open(std::env::var("GOOSELIX_CASES")?)?;
    writeln!(f, "{}", case)?;
    Ok(())
}
"""


def keep_plain(cases, dest):
    """Keep what Helix does without a grammar, recorded with the adapter of differential.py."""
    def same(case):
        return json.dumps([case.get(key) for key in ("name", "keys", "file", "input", "ranges")])

    old = [json.loads(line) for line in dest.read_text().splitlines()] if dest.exists() else []
    plain = {same(case): {key: case[key] for key in ("grammar", "plain")} for case in old if "plain" in case}
    for case in cases:
        case.update(plain.get(same(case), {}))


def export(tree, work):
    helpers = tree / "helix-term/tests/test/helpers.rs"
    src = helpers.read_text()
    start = src.index("    let test_case =", src.index("pub async fn test_with_config"))
    stop = src.index("\npub async fn test<", start)
    helpers.write_text(src[:start] + EXPORT + src[stop:])
    # Run only tests using the helper. Others need a live editor or installed
    # grammar libraries. Also capture the command-line status assertions.
    cmdline = tree / "helix-term/tests/test/command_line.rs"
    src = cmdline.read_text()
    start = src.index("    test_key_sequence(", src.index("async fn test_statusline"))
    stop = src.index("\n}", start)
    cmdline.write_text(src[:start] + """
    use std::io::Write;
    let case = serde_json::json!({
        "name": std::thread::current().name().unwrap().to_string(),
        "keys": format!("{line}<ret>"),
        "status": expected_status,
        "error": expected_severity == Severity::Error,
    });
    let mut f = std::fs::OpenOptions::new().create(true).append(true)
        .open(std::env::var("GOOSELIX_CASES")?)?;
    writeln!(f,"{}",case)?;
    Ok(())""" + src[stop:])
    names = []
    for path in sorted((tree / "helix-term/tests").rglob("*.rs")):
        parts = path.relative_to(tree / "helix-term/tests").with_suffix("").parts
        prefix = "::".join(parts) if parts != ("integration",) else "test"
        for section in path.read_text().split("#[tokio::test")[1:]:
            m = re.search(r"async fn (\w+)\(", section)
            if m and re.search(r"(?m)^\s*(?:test|test_with_config|test_statusline)\(", section):
                names.append(f"{prefix}::{m[1]}")
    path = work / "cases.jsonl"
    settings = work / "settings.json"
    env = dict(os.environ, GOOSELIX_CASES=str(path), GOOSELIX_SETTINGS=str(settings),
               HELIX_DISABLE_AUTO_GRAMMAR_BUILD="1")
    subprocess.run(["cargo", "test", "--locked", "--features", "integration", "--test",
                    "integration", "--", "--test-threads=1", "--exact", *names],
                   cwd=tree, check=True, env=env)
    # helix-term/src/ui/mod.rs::completers::setting traverses the actual
    # serialized defaults. This includes nested fields renamed via serde.
    def setting_names(value, prefix=""):
        for key, v in value.items():
            name = prefix + key
            if isinstance(v, dict):
                yield from setting_names(v, name + ".")
            else:
                yield name, v

    defaults = dict(setting_names(json.loads(settings.read_text())))
    names = sorted(defaults)
    (ROOT / "src/term/commands/setting_names.goose").write_text(
        "// Generated by scripts/port_cases.py from helix_view::editor::Config. MPL-2.0.\n"
        "namespace keys;\n\n"
        f"let SETTINGS: const u8[:][{len(names)}] = [\n"
        + "".join(f'    "{name}",\n' for name in names) + "];\n\n"
        + "// Used by :get, :set and :toggle. Strings use literal command arguments.\n"
        + f"let STRING_SETTING: const bool[{len(names)}] = [\n"
        + "".join(f'    {str(isinstance(defaults[name], str)).lower()}, // {name}\n' for name in names)
        + "];\n"
    )
    print(f"Settings: {len(names)}")
    grouped = collections.defaultdict(list)
    for line in path.read_text().splitlines():
        case = json.loads(line)
        parts = case.pop("name").split("::")
        case = dict(name=parts[-1], **case)
        if case.get("file") is None:
            case.pop("file", None)
        if case.get("pairs") is True:
            case.pop("pairs")
        if "test_jump_undo_redo" == parts[-1]:
            case["bindings"] = {"C-i": "goto_file_start", "C-o": "goto_file_end"}
        grouped["/".join(parts[1:-1]) or "integration"].append(case)
    count = 0
    for name, cases in grouped.items():
        dest = ROOT / "tests/helix" / f"{name}.jsonl"
        dest.parent.mkdir(parents=True, exist_ok=True)
        cases.sort(key=lambda c: (c["name"], c["keys"], c.get("input", "")))
        keep_plain(cases, dest)
        dest.write_text("".join(json.dumps(c, ensure_ascii=False, sort_keys=True) + "\n"
                                for c in cases))
        count += len(cases)
        print(dest.relative_to(ROOT), len(cases))
    print("Total", count)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="mewhhaha/helix checkout")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as workdir:
        work = Path(workdir)
        tree = work / "helix"
        shutil.copytree(args.source, tree, ignore=shutil.ignore_patterns(".git", "target"))
        export(tree, work)
