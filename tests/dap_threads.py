"""Replay debugger events against a Helix client without starting a debuggee."""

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
use helix_dap::{events, Client, Event, Thread, ThreadId};
use std::{fmt::Write, io::{self, BufRead}};

struct Adapters(Client);
impl Adapters {
    fn get_client_mut(&mut self, _: ()) -> Option<&mut Client> { Some(&mut self.0) }
}

struct Editor { debug_adapters: Adapters, status: Option<String> }
impl Editor {
    fn set_status(&mut self, message: String) { self.status = Some(message); }
    fn set_error(&mut self, message: String) { self.status = Some(message); }
    fn dispatch(&mut self, event: Event, threads: Vec<Thread>) -> bool {
        let id = ();
        match event {
"""
FOOTER = r"""
            _ => return false,
        }
        true
    }
}
fn main() {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let _guard = runtime.enter();
    let (client, _incoming) = Client::streams(Box::new(tokio::io::empty()), Box::new(tokio::io::sink()),
                                             None, Default::default(), None).unwrap();
    let mut editor = Editor { debug_adapters: Adapters(client), status: None };
    for row in io::stdin().lock().lines() {
        let v: serde_json::Value = serde_json::from_str(&row.unwrap()).unwrap();
        if v["resume"] == true { editor.debug_adapters.0.begin_resume(); }
        let event = Event::parse(v["event"].as_str().unwrap(), Some(v["body"].clone()));
        if let Ok(event) = event {
            let threads = serde_json::from_value(v["threads"].clone()).unwrap_or_default();
            editor.dispatch(event, threads);
        }
        let client = &editor.debug_adapters.0;
        let ids: Vec<ThreadId> = serde_json::from_value(v["ids"].clone()).unwrap();
        let states = ids.iter().map(|id| client.thread_states.get(id)
            .map(String::as_str).unwrap_or("unknown")).collect::<Vec<_>>();
        println!("{}", serde_json::json!([editor.status.take(), client.thread_id, client.thread_states.len(), states]));
    }
}
"""


def adapter(helix, deps, tmp):
    # Compile the actual event arms. Deliver all-stopped thread lists
    # immediately, in place of waiting for a transport round trip.
    source = (helix / "helix-view/src/handlers/dap.rs").read_text()
    stopped = source.index("Event::Stopped(events::StoppedBody")
    body = source[stopped:source.index("let threads_request = all_threads_stopped", stopped)]
    body += """
        if all_threads_stopped {
            for thread in &threads { debugger.thread_states.insert(thread.id, reason.clone()); }
            if debugger.thread_id.is_none() {
                if let Some(thread) = threads.first() { debugger.select_thread(thread.id); }
            }
        }
"""
    body += source[source.index("let scope = match thread_id", stopped):source.index("Event::Breakpoint(", stopped)]
    body += source[source.index("Event::Output(", stopped):source.index("Event::ProgressStart(", stopped)]
    start = source.index("Event::Exited(resp)")
    body += source[start:source.index("ev => {", start)]
    return compile_adapter(deps, tmp, "debug_threads", HEADER + body + FOOTER,
                           ["helix_dap", "serde_json", "tokio", "log"])


IDS = [-2**63, -1, 0, 1, 7, 9, 2**63 - 1]


def cases():
    for key in IDS:
        yield dict(event="stopped", body=dict(threadId=key, reason="step", text="", description=""))
        yield dict(event="continued", body=dict(threadId=key))
    for reason in ("", "λ" * 257, "x" * 255 + "🦀\n", "a\0b", "started"):
        yield dict(event="stopped", body=dict(reason=reason, allThreadsStopped=True),
                   threads=[dict(id=i, name=str(i)) for i in IDS])
        yield dict(event="thread", body=dict(reason="exited", threadId=7))
        for key in IDS:
            yield dict(event="continued", body=dict(threadId=key))
    rng = random.Random(1992)
    texts = ["", " ", "why", "a\nb", "é\x00😀", "reason\n\t", "\t\tfoo\r\n"]
    for _ in range(6500):
        name = rng.choice(["stopped", "stopped", "continued", "thread", "output"])
        thread = rng.choice(IDS)
        if name == "stopped":
            body = dict(reason=rng.choice(texts), description=rng.choice(texts + [None]), text=rng.choice(texts + [None]))
            if rng.randrange(3):
                body["threadId"] = thread
            if rng.randrange(3) == 0:
                body["allThreadsStopped"] = True
                threads = [dict(id=i, name=str(i)) for i in rng.sample(IDS, rng.randint(1, len(IDS)))]
                yield dict(event=name, body=body, threads=threads, resume=rng.choice([True, False]))
            else:
                yield dict(event=name, body=body, resume=rng.choice([True, False]))
        elif name == "continued":
            yield dict(event=name, body=dict(threadId=thread, allThreadsContinued=rng.choice([True, False, None])))
        elif name == "thread":
            yield dict(event=name, body=dict(threadId=thread, reason=rng.choice(["started", "exited", "other"])))
        else:
            yield dict(event=name, body=dict(output=rng.choice(texts), category=rng.choice(["stderr", "", None, "telemetry"])))
    for name, spec in [
        ("stopped", dict(reason="step", description="desc", threadId=1, preserveFocusHint=True, text="",
                         allThreadsStopped=False, hitBreakpointIds=[-1, 0, 4])),
        ("continued", dict(threadId=1, allThreadsContinued=False)),
        ("thread", dict(reason="exited", threadId=-1)),
        ("output", dict(output=" out\n", category="console", group="start", line=1, column=1, variablesReference=2,
                        source=None, data={})),
    ]:
        fields = list(spec.values())
        for body in [None, {}, [], fields, fields[:-1], fields + [None]]:
            yield dict(event=name, body=body)
        for key in spec:
            for value in (None, True, 0, -1, "", "🦀", 1.0, {}, [], [1 << 31], [-(1 << 31)], 1 << 63):
                yield dict(event=name, body=dict(spec, **{key: value}))

    for field in ("name", "path", "origin", "sources", "sourceReference", "presentationHint", "checksums", "adapterData"):
        for value in (None, True, 0, -1, "", "🦀", 1.0, {}, [], ["a"], [None], [{}], ["abc", "def"],
                      [{"algorithm": "x", "checksum": "y"}], [["algorithm", "checksum"]], 1 << 63):
            yield dict(event="output", body=dict(output=" 🦀\n", source={field: value}))
    for body in ({"sources": [{"sources": [{"checksums": [{"algorithm": "x", "checksum": "y"}]}]}]},
                 {"sources": [{"sources": [1]}]}, {"checksums": [["a", None]]}, [None] * 8, ["a", "path"] + [None] * 6):
        yield dict(event="output", body=dict(output="a", source=body))
    for value in ([], [dict(id=-1, name="-1")], [dict(id=4, name="first"), dict(id=4, name="second")]):
        yield dict(event="continued", body=dict(threadId=0))
        yield dict(event="stopped", body=dict(reason="all", allThreadsStopped=True), threads=value)

    for code in (None, True, False, "", -1, 0, 1, 2**31, 2**63, 2**64 - 1, 2**64, 1.0, {}, []):
        for body in ({"exitCode": code}, [code], [code, 1], code):
            yield dict(event="stopped", body=dict(threadId=9, reason="pause"))
            yield dict(event="exited", body=body)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default=os.environ.get("GOOSE_HELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--helix", type=Path, default=Path("../helix"))
    args = parser.parse_args()
    events = [dict(e, ids=IDS) for e in cases()]
    data = b"".join(json.dumps(e, ensure_ascii=False).encode() + b"\n" for e in events)

    def run(*cmd):
        rows = [json.loads(row) for row in subprocess.check_output(cmd, input=data).splitlines()]
        assert len(rows) == len(events)
        return rows

    got = run(args.binary, "--dap-threads")
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = adapter(args.helix, args.reference_dir.resolve(), Path(work))
            want = run(exe)
        errors = [i for i, row in enumerate(got) if row != want[i]]
        if errors:
            i = errors[0]
            raise AssertionError((len(errors), i, events[i], want[i], got[i]))
    digest = hashlib.sha256(json.dumps(got, separators=(",", ":")).encode()).hexdigest()
    assert digest == "4da140f0ba77a0821e61f59ac1c2c4ee5b3c04e8eab9606dd70906d496519b89", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} debugger thread events matched with {len(IDS)} state lookups per event")


if __name__ == "__main__":
    main()
