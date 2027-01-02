"""Replay ordered LSP workspace edits through both editors in temporary directories."""
import argparse
import hashlib
import json
from pathlib import Path
import sys
import tempfile

from editor import Session

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import differential

EXPECTED = "d779990d0e0b5ee39249f5f8335cca8675c6cbf30d1dc175384db50e2b662b67"
REFERENCE = r"""
#![cfg(feature = "integration")]
#![allow(dead_code)]
#[path = "test/helpers.rs"] mod helpers;
use helix_loader::workspace_trust::WorkspaceTrust;
use helix_term::application::Application;
use helix_view::editor::Action;
use helix_lsp::{lsp, OffsetEncoding};
use std::io::{BufRead, Write};

#[tokio::test(flavor = "multi_thread",worker_threads = 1)]
async fn resources() -> anyhow::Result<()> {
    let source = std::fs::File::open(std::env::var("GOOSE_HELIX_INPUT")?)?;
    let mut output = std::fs::File::create(std::env::var("GOOSE_HELIX_OUTPUT")?)?;
    for line in std::io::BufReader::new(source).lines() {
        let spec: serde_json::Value = serde_json::from_str(&line?)?;
        let root = std::path::Path::new(spec["root"].as_str().unwrap());
        let mut app = Application::new(Default::default(),helpers::test_config(),
                                        Default::default(),WorkspaceTrust::fully_trusted())?;
        for file in spec["opened"].as_array().unwrap() {
            app.editor.open(&root.join(file.as_str().unwrap()),Action::Load)?;
        }
        let edit: lsp::WorkspaceEdit = serde_json::from_value(spec["edit"].clone())?;
        let applied = app.editor.apply_workspace_edit(OffsetEncoding::Utf16,&edit);
        let mut pending = serde_json::Map::new();
        for doc in app.editor.documents() {
            if doc.is_modified() {
                let name = doc.path().unwrap().strip_prefix(root)?.to_str().unwrap();
                pending.insert(name.into(),doc.text().to_string().into());
            }
        }
        writeln!(output,"{}",serde_json::json!({"applied":applied.is_ok(),"pending":pending}))?;
    }
    Ok(())
}
"""


def scenarios():
    """Each step names a path relative to the per-test directory."""
    a, b, c = "first.rs", "second.rs", "third.rs"
    for opened in [(), (a,)]:
        for middle in [b, "middle file.rs", "å.rs"]:
            yield {a: "original\n"}, opened, [
                ("rename", a, middle), ("insert", middle, "middle "),
                ("rename", middle, c), ("insert", c, "last "),
            ]
            yield {a: "original\n"}, opened, [
                ("rename", a, middle), ("create", a), ("insert", a, "new\n"),
                ("insert", middle, "moved "),
            ]
            yield {a: "first\n", c: "last\n"}, opened, [
                ("rename", a, middle), ("rename", c, a), ("rename", middle, c),
                ("insert", a, "now "), ("insert", c, "finally "),
            ]
    for file in [a, "modules/new.rs", "new/inner/δ.rs"]:
        yield {}, (), [("create", file), ("delete", file)]
        yield {}, (), [("create", file), ("rename", file, b), ("insert", b, "after\n")]
        yield {}, (), [("create", file), ("insert", file, "before\n"), ("rename", file, b),
                       ("create", file), ("insert", file, "second\n"), ("insert", b, "new ")]
        yield {file: "old\n"}, (), [("delete", file), ("create", file), ("insert", file, "fresh\n")]
        yield {file: "old\n"}, (), [("delete", file), ("skip-missing", file), ("create", file),
                                     ("skip-create", file), ("insert", file, "last\n")]
        yield {file: "old\n"}, (), [("truncate", file), ("rename", file, b), ("insert", b, "base\n")]
    for opened in [(), ("old/direct.rs", "old/nested/value.rs")]:
        files = {"old/direct.rs": "direct\n", "old/nested/value.rs": "nested\n"}
        yield files, opened, [
            ("rename", "old", "new"), ("insert", "new/direct.rs", "saved "),
            ("rename", "new/nested", "subfolder"), ("rename", "new", "final"),
            ("insert", "subfolder/value.rs", "also "), ("insert", "final/direct.rs", "here "),
        ]
        yield files, opened, [
            ("rename", "old", "new"), ("create", "old/other.rs"),
            ("insert", "old/other.rs", "generated\n"), ("rename", "new/direct.rs", "old/direct.rs"),
            ("insert", "old/direct.rs", "returned "), ("insert", "new/nested/value.rs", "moved "),
        ]
    yield {"old/a.rs": "A\n"}, (), [("delete", "old/a.rs"), ("delete", "old")]
    yield {"old/a.rs": "A\n"}, (), [("remove-tree", "old"), ("create", "old/another.rs")]
    yield {"old/a.rs": "A\n"}, (), [("rename", "old/a.rs", a), ("delete", "old")]
    yield {"old/a.rs": "A\n", "new/b.rs": "B\n"}, (), [
        ("delete", "new/b.rs"), ("replace", "old", "new"), ("insert", "new/a.rs", "changed "),
    ]
    yield {}, (), [("create", "old/inner/thing.rs"), ("rename", "old", "moved"),
                   ("insert", "moved/inner/thing.rs", "value\n")]
    yield {a: "A\n"}, (), [("create", "new/file.rs"), ("rename", a, "new/other.rs"),
                           ("rename", "new", "final"), ("insert", "final/other.rs", "value ")]
    yield {a: "A\n", b: "B\n"}, (), [("rename", a, c), ("skip-rename", b, c),
                                     ("replace", b, c), ("insert", c, "winner ")]


def prepare(root, files, opened, steps):
    root.mkdir()
    for name, value in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value)
    changes = []
    pos = dict(line=0, character=0)
    for op, name, *args in steps:
        uri = (root / name).as_uri()
        if op == "insert":
            changes.append(dict(textDocument=dict(uri=uri, version=None), edits=[
                dict(range=dict(start=pos, end=pos), newText=args[0]),
            ]))
        elif op in ("rename", "replace", "skip-rename"):
            changes.append(dict(kind="rename", oldUri=uri, newUri=(root / args[0]).as_uri(),
                                options=dict(overwrite=op == "replace", ignoreIfExists=op.startswith("skip"))))
        elif op in ("create", "truncate", "skip-create"):
            changes.append(dict(kind="create", uri=uri,
                                options=dict(overwrite=op == "truncate", ignoreIfExists=op.startswith("skip"))))
        else:
            assert op in ("delete", "remove-tree", "skip-missing")
            changes.append(dict(kind="delete", uri=uri,
                                options=dict(recursive=op == "remove-tree", ignoreIfNotExists=op == "skip-missing")))
    return dict(root=str(root), opened=opened, edit=dict(documentChanges=changes))


def snapshot(root):
    return {path.relative_to(root).as_posix(): None if path.is_dir() else path.read_text()
            for path in root.rglob("*")}


def rust(editor, cases, work):
    specs = [prepare(work / f"case{i}", *case) for i, case in enumerate(cases)]
    answers = differential.reference(editor, specs, work)
    for case, spec, answer in zip(cases, specs, answers, strict=True):
        assert answer.get("applied"), (case, answer)
        files = snapshot(Path(spec["root"]))
        yield [files, {**files, **answer["pending"]}]


def goose(case):
    session = Session()
    session.setUp()
    try:
        root = session.root / "project"
        spec = prepare(root, *case)
        session.resource_action(spec["edit"]["documentChanges"], session.source,
                                *(root / name for name in spec["opened"]))
        disk = snapshot(root)
        session.send(b":wa --no-code-actions --no-format\r:qa\r")
        session.finish()
        return [disk, snapshot(root)]
    finally:
        session.doCleanups()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="Checkout of mewhhaha/helix")
    parser.add_argument("--oracle", type=Path, help="Previously compiled resource adapter")
    options = parser.parse_args()
    cases = list(scenarios())
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        reference = options.oracle.resolve() if options.oracle else None
        if options.reference:
            reference = differential.build(options.reference, work, REFERENCE)
        expected = list(rust(reference, cases, work)) if reference else None
        results = []
        for i, case in enumerate(cases):
            try:
                pair = goose(case)
            except AssertionError as error:
                raise AssertionError((i, case, str(error))) from error
            if expected:
                assert pair == expected[i], (i, case, pair, expected[i])
            results.append(pair)
    digest = hashlib.sha256(json.dumps(results, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
    assert digest == EXPECTED, (digest, "Use --reference for a direct comparison")
    print(f"{len(cases)} ordered workspace edit sequences passed")


if __name__ == "__main__":
    main()
