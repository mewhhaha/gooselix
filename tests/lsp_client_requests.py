"""Compare responses to requests from a language server with the pinned fork's parser."""

import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import subprocess
import tempfile

from core_reference import compile_adapter

DRIVER = r"""
use helix_lsp::{lsp, Error, MethodCall as Call, Notification};
use serde_json::{json, Value};
use std::{collections::HashMap, io::{self, BufRead}};

fn message(typ: lsp::MessageType, text: String) -> Value {
    let severity = match typ { lsp::MessageType::ERROR => 3, lsp::MessageType::WARNING => 2, _ => 1 };
    json!([severity, text])
}

fn main() {
    let config = json!({"a":{"b":42,"":false},"":1,"b":[1,2],"x.y":8,"λ":null});
    let mut registrations = HashMap::new();
    for row in io::stdin().lock().lines() {
        let v: Value = serde_json::from_str(&row.unwrap()).unwrap();
        let method = v["method"].as_str().unwrap();
        let args = serde_json::from_value(v["params"].clone()).unwrap();
        if v["reset"] == true { registrations.clear(); }
        let mut status = Value::Null;
        let mut refresh = false;
        let reply = |value: Value| json!({"id":1,"jsonrpc":"2.0","result":value});
        let error = |code: i32, title: &str| json!({"id":1,"jsonrpc":"2.0","error":{
            "code":code,"message":format!("{title}: {method}")}});
        let result = if method == "window/showMessage" {
            if let Ok(Notification::ShowMessage(p)) = Notification::parse(method, args) {
                status = message(p.typ,p.message);
            }
            Value::Null
        } else {
            match Call::parse(method, args) {
                Ok(Call::WorkspaceConfiguration(p)) => {
                    let values = p.items.into_iter().map(|item| {
                        let mut result = &config;
                        if let Some(section) = item.section.filter(|x| !x.is_empty()) {
                            for part in section.split('.') { result = result.get(part)?; }
                        }
                        Some(result)
                    }).collect::<Vec<_>>();
                    reply(json!(values))
                }
                Ok(Call::WorkspaceFolders) => reply(json!([])),
                Ok(Call::WorkspaceDiagnosticRefresh) => { refresh = true; reply(Value::Null) }
                Ok(Call::RegisterCapability(p)) => {
                    for reg in p.registrations {
                        if reg.method != "workspace/didChangeWatchedFiles" { continue; }
                        if let Some(options) = reg.register_options {
                            if let Ok(w) = serde_json::from_value::<lsp::DidChangeWatchedFilesRegistrationOptions>(options) {
                                registrations.insert(reg.id, w.watchers.len());
                            }
                        }
                    }
                    reply(Value::Null)
                }
                Ok(Call::UnregisterCapability(p)) => {
                    for reg in p.unregisterations {
                        if reg.method == "workspace/didChangeWatchedFiles" { registrations.remove(&reg.id); }
                    }
                    reply(Value::Null)
                }
                Ok(Call::ShowMessageRequest(p)) => {
                    if let Some(actions) = p.actions.filter(|a| !a.is_empty()) {
                        let mut dialog = vec![json!(p.message)];
                        dialog.extend(actions.into_iter().map(|a| json!(a)));
                        json!(dialog)
                    } else {
                        status = message(p.typ,p.message);
                        reply(Value::Null)
                    }
                }
                // Use a non-file URI for the local branch. Record the URL handed
                // to the opener in the external branch without launching it.
                Ok(Call::ShowDocument(p)) => {
                    if p.external == Some(true) { json!(p.uri) } else { reply(json!({"success": false})) }
                }
                Ok(_) => unreachable!(),
                Err(Error::Unhandled) => error(-32601, "Method not found"),
                Err(_) => error(-32700, "Malformed method call"),
            }
        };
        println!("{}", json!([result,status,registrations.values().sum::<usize>(),refresh]));
    }
}
"""


def cases():
    atoms = [None, True, 0, -1, 1.0, 1 << 31, 1 << 32, "", "λ", "a.b", [], {}, ["a", "b"], {"a": "x"}]
    reg = "client/registerCapability"
    unreg = "client/unregisterCapability"
    method = "workspace/didChangeWatchedFiles"
    config = "workspace/configuration"
    show = "window/showMessage"
    request = show + "Request"
    document = "window/showDocument"
    opts = dict(watchers=[dict(globPattern="**/*.probe")])
    sample = dict(id="", method=method, registerOptions=opts)
    for name in (reg, unreg, config, show, request, document, "workspace/workspaceFolders",
                 "workspace/diagnostic/refresh", "workspace/codeLens/refresh", "workspace/semanticTokens/refresh",
                 "experimental/unknown"):
        for params in (None, {}, [], [None], [1], {"ignored": True}):
            yield name, params, True
    for target, key in [(reg, "registrations"), (unreg, "unregisterations")]:
        original = sample if target == reg else dict(id="", method=method)
        for field, value in itertools.product(original, atoms):
            entry = dict(original, **{field: value})
            for record in (entry, list(entry.values())):
                for members in ([record], [record, {}], [dict(original, id="a"), record]):
                    yield reg, dict(registrations=[sample, dict(sample, id="a")]), True
                    yield target, {key: members}, False
                    yield target, [members], False
        for invalid in [None, 42, False, {}, ""]:
            yield target, {key: invalid}, True
        yield unreg, dict(unregistrations=[dict(id="", method=method)]), True
    for section in atoms + ["a", "a.", ".a", "b.0", "b", "x.y", "a.b.c", "λ\0c"]:
        for scope in [None, "file:///a", "", 0, [], {}]:
            item = dict(scopeUri=scope, section=section)
            for record in (item, list(item.values())):
                items = [dict(section="a.b"), record, {}, dict(section="")]
                yield config, dict(items=items), True
                yield config, [items], True
    for level in atoms + [1, 2, 3, 4, -(1 << 31), (1 << 31) - 1]:
        for message in ["notice", "\tλ\n", None, {}, 3]:
            base = dict(type=level, message=message)
            yield show, base, True
            yield show, list(base.values()), True
            for actions in (None, [], [{"title": "a", "foo": {"bar": [True, 1]}}, {"title": ""}],
                            [{"title": "one"}, {}], [["title"]], [None], 0):
                p = dict(base, actions=actions)
                yield request, p, True
                yield request, list(p.values()), True
    pos = dict(line=0, character=3)
    selection = dict(start=pos, end=pos)
    for external, focus in itertools.product((None, True, False, 1), repeat=2):
        for span in atoms + [selection, [pos, [0, 3]], dict(start=pos), dict(start=pos, end=[0, -1]),
                             dict(start=pos, end=[0, 2**32]), dict(start=pos, end=[0, 2**32 - 1])]:
            doc = dict(uri="untitled:example", external=external, takeFocus=focus, selection=span)
            yield document, doc, True
            yield document, list(doc.values()), True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default=os.environ.get("GOOSE_HELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    args = parser.parse_args()
    events = [dict(id=1, method=name, params=params, reset=reset) for name, params, reset in cases()]
    data = b"".join(json.dumps(e, ensure_ascii=False).encode() + b"\n" for e in events)

    def run(*cmd):
        rows = [json.loads(row) for row in subprocess.check_output(cmd, input=data).splitlines()]
        assert len(rows) == len(events)
        return rows

    got = run(args.binary, "--client-requests")
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = compile_adapter(args.reference_dir.resolve(), Path(work), "client_requests", DRIVER,
                                  ["helix_lsp", "serde_json"])
            want = run(exe)
        errors = [i for i, row in enumerate(got) if row != want[i]]
        if errors:
            i = errors[0]
            raise AssertionError((len(errors), i, events[i], want[i], got[i]))
    digest = hashlib.sha256(json.dumps(got, separators=(",", ":"), sort_keys=True).encode()).hexdigest()
    assert digest == "02f23472db4028991f6ccc43ddc141e4371a95b3b35606d3e4ced4e281a3721d", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} language server requests and messages matched")


if __name__ == "__main__":
    main()
