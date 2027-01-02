"""Replay DAP breakpoint events and setBreakpoints replies against the Helix handler."""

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
use helix_dap::{events, Event, requests::SetBreakpointsResponse};
use helix_view::editor::Breakpoint;
use std::{collections::HashMap, io::{self, BufRead}, path::{Path, PathBuf}};
use serde_json::{json, Value};
use log::warn;

#[derive(Default)]
struct Editor { breakpoints: HashMap<PathBuf, Vec<Breakpoint>>, status: Option<String> }
impl Editor {
    fn set_status(&mut self, message: String) { self.status = Some(message); }
    fn dispatch(&mut self, event: Event) -> bool {
        match event {
"""

MIDDLE = r"""
            _ => return false,
        }
        true
    }
    fn reply(&mut self, path: &Path, response: Value) {
        if let Ok(SetBreakpointsResponse { breakpoints: Some(ack) }) = serde_json::from_value(response) {
            if let Some(points) = self.breakpoints.get_mut(path) {
"""

FOOTER = r"""
            }
        }
    }
}

fn main() {
    let mut editor = Editor::default();
    for row in io::stdin().lock().lines() {
        let v: Value = serde_json::from_str(&row.unwrap()).unwrap();
        if v["clear"] == true { editor = Editor::default(); }
        if let Some(path) = v["reply"].as_str() {
            editor.reply(Path::new(path), v["body"].clone());
        } else if let Ok(event) = Event::parse("breakpoint", Some(v["body"].clone())) {
            editor.dispatch(event);
        }
        let mut result = Vec::new();
        for (i, name) in v["paths"].as_array().unwrap().iter().enumerate() {
            let path = Path::new(name.as_str().unwrap());
            if let Some(points) = editor.breakpoints.get(path) {
                for b in points {
                    result.push(json!([i,b.id,b.verified,b.message,b.line,b.column]));
                }
            }
        }
        println!("{}", json!([editor.status.take(), result]));
    }
}
"""


def adapter(helix, deps, tmp):
    source = (helix / "helix-view/src/handlers/dap.rs").read_text()
    events = source[source.index("Event::Breakpoint("):source.index("Event::Output(")]
    start = source.index("for (point, ack) in points.iter_mut().zip(ack)")
    reply = source[start:source.index("}", source.index("point.column = ack.column;", start)) + 1]
    return compile_adapter(deps, tmp, "debug_breakpoints", HEADER + events + MIDDLE + reply + FOOTER,
                           ["helix_view", "helix_dap", "serde_json", "log"])


PATHS = ("a", "b", "./a", "/p/x", "/p/q/../x", "", "🐍\0.c")
IDS = [0, 1, 2, 1 << 31, 1 << 63, 2**64 - 1, None]
MESSAGES = ["", " ", "Relocated", "a\nb", "🦀\0", None]


def event(reason, **point):
    return dict(body=dict(reason=reason, breakpoint={"verified": True, **point}))


def new(path, key, line):
    return event("new", source=dict(path=path), id=key, line=line, column=4, message="Created")


def cases():
    for key in IDS:
        yield dict(new("a", key, 0), clear=True)
        for name in ("b", "a", "./a", "/p/x", "/p/./x", "/p//x/", "/p/q/../x", "", "🐍\0.c"):
            yield new(name, key, 2**64 - 1)
        for msg in MESSAGES:
            yield event("changed", id=key, message=msg, verified=False, column=None)
        for _ in range(3):
            yield event("removed", id=key)
    yield event("changed", id=9, message="Absent")

    rng = random.Random(49012)
    numbers = [None, 0, 1, 2, 128, 2**63 - 1, 1 << 63, 2**64 - 1]

    def point():
        return dict(id=rng.choice(IDS), verified=rng.choice([True, False]),
                    message=rng.choice(MESSAGES), source=dict(path=rng.choice(PATHS)),
                    line=rng.choice(numbers), column=rng.choice(numbers))

    for i in range(5600):
        kind = rng.choice(["new", "new", "changed", "changed", "removed", "reply", "reply"])
        if kind == "reply":
            reply = [point() for _ in range(rng.randrange(5))]
            yield dict(reply=rng.choice(PATHS), body=dict(breakpoints=reply))
        else:
            yield dict(event(kind, **point()), clear=i % 24 == 0)

    bad = [None, "x", "", True, False, {}, [], [1], 0, 1, -1, 1.0, 1 << 63, 2**64 - 1]
    point = dict(id=1, verified=True, message="", source={"path": "a"}, line=0, column=1, endLine=3,
                 endColumn=9, instructionReference="x", offset=1)
    value = list(point.values())
    for item in [*bad, value, value[1:], value + [None], [1, True], point]:
        yield dict(body=["new", item], clear=True)
        yield dict(body=["changed", item])
        yield dict(body=["removed", item])
        yield dict(new("a", 9, 3), clear=True)
        yield dict(reply="a", body=[[item]])
    for field in point:
        for x in bad:
            item = dict(point, **{field: x})
            yield dict(body=dict(reason="new", breakpoint=item), clear=True)
            yield dict(new("a", 1, 3), clear=True)
            yield dict(body=dict(reason="changed", breakpoint=item))
            yield dict(body=dict(reason="removed", breakpoint=item))
            yield dict(new("a", 1, 2), clear=True)
            yield dict(reply="a", body=dict(breakpoints=[dict(id=4, verified=True), item]))
    for src in [["name", "a"] + [None] * 6, {"path": "a", "checksums": [1]},
                {"path": "a", "sources": [None]}, {"path": 0}, {"path": "a", "sourceReference": -1}]:
        yield dict(event("new", id=1, line=4, source=src), clear=True)
    for reason in ("new", "changed", "removed", "bogus", "", 0, False):
        for body in ([reason], [reason, point, 0], dict(reason=reason), dict(reason=reason, breakpoint=point)):
            yield dict(body=body, clear=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=os.getenv("GOOSE_HELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--helix", type=Path, default=Path("../helix"))
    args = parser.parse_args()
    events = [dict(e, paths=PATHS) for e in cases()]
    data = b"".join(json.dumps(e, ensure_ascii=False).encode() + b"\n" for e in events)

    def run(*cmd):
        rows = [json.loads(row) for row in subprocess.check_output(cmd, input=data).splitlines()]
        assert len(rows) == len(events)
        return rows

    got = run(args.binary, "--dap-breakpoints")
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = adapter(args.helix, args.reference_dir.resolve(), Path(work))
            want = run(exe)
        errors = [i for i, row in enumerate(got) if row != want[i]]
        if errors:
            i = errors[0]
            raise AssertionError((len(errors), i, events[i], want[i], got[i]))
    digest = hashlib.sha256(json.dumps(got, separators=(",", ":")).encode()).hexdigest()
    assert digest == "98ac209969bcb73848752435d814f5489b1b8bae5e1a3bdd9ce83d7bddb4b271", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} debugger breakpoint events and replies matched across {len(PATHS)} source paths")


if __name__ == "__main__":
    main()
