"""Replay debug progress through Helix's typed events and the editor dispatcher."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import tempfile

from core_reference import compile_adapter

DRIVER = r"""
use helix_dap::{Event, ProgressMap, ProgressState};
use std::io::{self, BufRead};

fn main() {
    let mut tasks = ProgressMap::new();
    for row in io::stdin().lock().lines() {
        let v: serde_json::Value = serde_json::from_str(&row.unwrap()).unwrap();
        let event = Event::parse(v["event"].as_str().unwrap(), Some(v["body"].clone()));
        let status = match event {
            Ok(Event::ProgressStart(e)) => {
                let state = ProgressState::new(e.title, e.message, e.percentage);
                let line = state.status_line();
                tasks.insert(e.progress_id, state);
                Some(line)
            }
            Ok(Event::ProgressUpdate(e)) => tasks.get_mut(&e.progress_id).map(|state| {
                state.update(e.message, e.percentage);
                state.status_line()
            }),
            Ok(Event::ProgressEnd(e)) => tasks.remove(&e.progress_id)
                .map(|state| state.end_status_line(e.message.as_deref())),
            _ => None,
        };
        println!("{}", serde_json::json!([tasks.len(), status]));
    }
}
"""


def cases():
    ids = ["", "1", "\0", "multi\nline", "x" * 256, "x" * 256 + "y", "x" * 256 + "z", "λ😀" * 300]
    names = [None, "", "start", "a\0b", "🐍", "\n\t\r"]
    for token in ids:
        yield "Start", dict(progressId=token, title="🦀" * 450, message="ü" * 1600, percentage=0)
        yield "Update", dict(progressId=token, percentage=42)
        yield "End", dict(progressId=token)
    for i in range(383):
        yield "Start", dict(progressId=str(i), title="job", message=str(i))
    for i in range(383):
        yield "Update", dict(progressId=str(i), percentage=100)
        yield "End", dict(progressId=str(i))
    rng = random.Random(1381)
    for _ in range(6000):
        op = rng.choice(["Start", "Update", "Update", "End"])
        data = dict(progressId=rng.choice(ids))
        if op == "Start" or rng.randrange(3) == 0:
            data["title"] = rng.choice(names[1:])
        if rng.randrange(3):
            data["message"] = rng.choice(names)
        if rng.randrange(3):
            data["percentage"] = rng.choice([None, 0, 7, 42, 100, 255])
        yield op, data
    for op in ("Start", "Update", "End"):
        for key in ("progressId", "title", "requestId", "cancellable", "message", "percentage"):
            for value in (None, True, False, "", "λ", -1, 0, 256, 1.0, 255, 2**64 - 1, [], {}):
                data = dict(progressId="A", title="first", message="original", percentage=64)
                yield "Start", data
                yield op, dict(data, **{key: value})
                yield "End", dict(progressId="A")
        keys = {"Start": ["A", "title", 45, True, "message", 85],
                "Update": ["A", "message", 100], "End": ["A", "message"]}[op]
        for body in [None, {}, {"progressId": "A"}, {"title": "test"}, [], keys, keys[:-1], keys + [None]]:
            yield "Start", dict(progressId="A", title="test")
            yield op, body
            yield "End", dict(progressId="A")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default=os.environ.get("GOOSE_HELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    args = parser.parse_args()
    events = [dict(type="event", event="progress" + name, body=body) for name, body in cases()]
    data = b"".join(json.dumps(e, ensure_ascii=False).encode() + b"\n" for e in events)

    def run(*cmd):
        rows = [json.loads(row) for row in subprocess.check_output(cmd, input=data).splitlines()]
        assert len(rows) == len(events)
        return rows

    got = run(args.binary, "--dap-progress")
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = compile_adapter(args.reference_dir.resolve(), Path(work), "debug_progress", DRIVER,
                                  ["helix_dap", "serde_json"])
            want = run(exe)
        errors = [i for i, row in enumerate(got) if row != want[i]]
        if errors:
            i = errors[0]
            raise AssertionError((len(errors), i, events[i], want[i], got[i]))
    digest = hashlib.sha256(json.dumps(got, separators=(",", ":")).encode()).hexdigest()
    assert digest == "82b3a0ea05c0f7a35a317da2b57a9b4a57ae5ba607de03d832ed2f76a3f34079", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} debug progress messages and active task counts matched")


if __name__ == "__main__":
    main()
