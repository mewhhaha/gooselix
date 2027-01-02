"""Replay work-done notifications, status messages, spinners and diagnostic refreshes."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import tempfile

from core_reference import compile_adapter

HEADER = r"""
use helix_lsp::{LanguageServerId, LspProgressMap, lsp};
use std::io::{self, BufRead};

#[derive(Default)]
struct Settings { display_progress_messages: bool }
#[derive(Default)]
struct Editor { lsp: Settings, status: Option<String>, refresh: bool }
impl Editor {
    fn config(&self) -> &Editor { self }
    fn clear_status(&mut self) { self.status = Some(String::new()); }
    fn set_status(&mut self, message: String) { self.status = Some(message); }
}
mod handlers {
    pub mod diagnostics {
        pub fn request_all_document_diagnostics_for_language_server(e: &mut crate::Editor, _: crate::LanguageServerId) {
            e.refresh = true;
        }
    }
}

#[derive(Default)]
struct Spinner(bool);
impl Spinner {
    fn spinners_mut(&mut self) -> &mut Spinner { self }
    fn get_or_create(&mut self, _: LanguageServerId) -> &mut Spinner { self }
    fn stop(&mut self) { self.0 = false; }
}

#[derive(Default)]
struct App { editor: Editor, lsp_progress: LspProgressMap, spinner: Spinner }
impl App {
    fn notify(&mut self, params: lsp::ProgressParams, name: &str) {
        let server_id = LanguageServerId::default();
        let editor_view = &mut self.spinner;
"""
FOOTER = r"""
    }
}
fn main() {
    let mut apps = [App::default(), App::default()];
    let id = LanguageServerId::default();
    for row in io::stdin().lock().lines() {
        let e: serde_json::Value = serde_json::from_str(&row.unwrap()).unwrap();
        let i = e["server"].as_u64().unwrap() as usize - 1;
        let app = &mut apps[i];
        app.editor.refresh = false;
        app.editor.lsp.display_progress_messages = e["show"] == true;
        let mut reply = 0;
        if e["create"] == true {
            if let Ok(p) = serde_json::from_value::<lsp::WorkDoneProgressCreateParams>(e["params"].clone()) {
                app.lsp_progress.create(id, p.token);
                app.spinner.0 = true;
                reply = 1;
            } else {
                reply = -1;
            }
        } else if e["prompt"] != true {
            if let Ok(p) = serde_json::from_value(e["params"].clone()) {
                app.notify(p, ["rust", "lint"][i]);
            }
        }
        let count = app.lsp_progress.progress_map(id).map(|p| p.len()).unwrap_or_default();
        println!("{}", serde_json::json!([reply, count, app.spinner.0, app.editor.refresh, app.editor.status.take()]));
    }
}
"""


def adapter(helix, deps, tmp):
    # Use the status and refresh logic verbatim, substituting only the
    # display name for the live language_server!() lookup.
    source = (helix / "helix-term/src/application.rs").read_text()
    start = source.index("let lsp::ProgressParams {")
    body = source[start:source.index("Notification::ProgressMessage(_params)", start)]
    body = body[:body.rindex("}")].replace("language_server!().name()", "name")
    return compile_adapter(deps, tmp, "work_done", HEADER + body + FOOTER, ["helix_lsp", "serde_json"])


def cases():
    ids = ["", "\0", "5", "name\n😀", 5, -(2**31), 2**31 - 1, "é" * 2049]
    for token in ids:
        yield dict(create=True, params=dict(token=token))
        yield dict(params=dict(token=token, value=dict(kind="begin", title="λ" * 4097, percentage=3)))
        yield dict(params=dict(token=token, value=dict(kind="report", message="", percentage=0)))
        yield dict(params=dict(token=token, value=dict(kind="end")))
    rng = random.Random(1991)
    names = ["", "hi", "🐍", "\rnext\n", "a\0b"]
    for _ in range(6500):
        op = rng.choice(["create", "begin", "report", "report", "end", "end"])
        token = rng.choice(ids[:-1])
        fields = {"token": token}
        if op != "create":
            value = dict(kind=op)
            if op == "begin":
                value["title"] = rng.choice(names)
            if rng.randrange(3):
                value["message"] = rng.choice(names + [None])
            if rng.randrange(3):
                value["percentage"] = rng.choice([None, 0, 7, 42, 100, 255, 2**32 - 1])
            fields["value"] = value
        params = fields if rng.randrange(5) else list(fields.values())
        yield dict(server=rng.randint(1, 2), show=rng.randrange(3) > 0, prompt=rng.randrange(5) == 1,
                   create=op == "create", params=params)
    bad = [None, False, True, "", "λ", -1, 0, 256, 1.0, 2**32, -(2**31) - 1, 2**31, [], {}]
    for token in bad:
        yield dict(create=True, params=dict(token=token))
        for kind in ("begin", "report", "end"):
            yield dict(params=dict(token=token, value=dict(kind=kind, title="testing", message="")))
    for kind in ("begin", "report", "end"):
        for key in ("title", "message", "percentage", "cancellable", "kind"):
            for value in bad:
                start = dict(kind="begin", title="keep", message="old")
                yield dict(params=dict(token="A", value=start))
                body = dict(kind=kind, title="replace", message="new", percentage=30)
                body[key] = value
                yield dict(params=dict(token="A", value=body))
                yield dict(params=dict(token="A", value=dict(kind="end", message="last")))
        for value in ({}, dict(kind=kind), [kind], None, kind, True):
            yield dict(params=dict(token="B", value=value))
    for tag in (0, 1, 2, 3, 0.0, False, "0", "Begin"):
        yield dict(params=dict(token="tag", value=dict(kind="begin", title="original")))
        yield dict(params=dict(token="tag", value=dict(kind=tag, title="replacement", message="seen", percentage=7)))
        yield dict(params=dict(token="tag", value=dict(kind="end", message="done")))
    for params in ([], None, {}, 5, "a", [1], [1, 2], [1, 2, 3], [1, dict(kind="end"), "extra"]):
        yield dict(create=True, params=params)
        yield dict(params=params)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default=os.environ.get("GOOSE_HELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--helix", type=Path, default=Path("../helix"))
    args = parser.parse_args()
    events = [dict(dict(server=1, show=True, prompt=False, create=False), **e) for e in cases()]
    data = b"".join(json.dumps(e, ensure_ascii=False).encode() + b"\n" for e in events)

    def run(*cmd):
        rows = [json.loads(row) for row in subprocess.check_output(cmd, input=data).splitlines()]
        assert len(rows) == len(events)
        return rows

    got = run(args.binary, "--lsp-progress")
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = adapter(args.helix, args.reference_dir.resolve(), Path(work))
            want = run(exe)
        errors = [i for i, row in enumerate(got) if row != want[i]]
        if errors:
            i = errors[0]
            raise AssertionError((len(errors), i, events[i], want[i], got[i]))
    digest = hashlib.sha256(json.dumps(got, separators=(",", ":")).encode()).hexdigest()
    assert digest == "1d6752490e428376f8096bce6f3e1a8b446bd6b52e67bd32e8a753802fd75cf0", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} language server progress events matched")


if __name__ == "__main__":
    main()
