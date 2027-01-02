"""Compare requests emitted by goose-helix with the fork's DAP client over in-memory pipes."""

import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import tempfile

from core_reference import compile_adapter
from dap_reference import TRANSPORT

REFERENCE = TRANSPORT + r"""
use helix_dap::{requests::{DisconnectArguments,TerminateArguments}, Client, ThreadId, SourceBreakpoint};

async fn packet<T>(peer: &mut BufReader<DuplexStream>, operation: impl std::future::Future<Output=T>) -> Value {
    let capture = async {
        let req = request(peer).await;
        let body = match req["command"].as_str().unwrap() {
            "initialize" => json!({"supportsConfigurationDoneRequest":true}),
            "stackTrace" => json!({"stackFrames":[]}),
            "scopes" => json!({"scopes":[]}),
            "variables" => json!({"variables":[]}),
            "evaluate" => json!({"result":"ok","variablesReference":0}),
            _ => json!({}),
        };
        reply(peer,req.clone(),&body).await;
        req
    };
    let (msg,_) = tokio::join!(capture,operation);
    msg
}

async fn run() {
    let (client_io, server_io) = tokio::io::duplex(128*1024);
    let (rx,tx) = tokio::io::split(client_io);
    let (mut client, _messages) = Client::streams(Box::new(BufReader::new(rx)), Box::new(tx),
                                                 None, Default::default(), None).unwrap();
    let mut peer = BufReader::new(server_io);
    packet(&mut peer,client.initialize("test".to_owned(),false)).await;
    for line in io::stdin().lock().lines() {
        let v: Value = serde_json::from_str(&line.unwrap()).unwrap();
        let thread: ThreadId = serde_json::from_value(v["thread"].clone()).unwrap();
        let frame = v["frame"].as_u64().unwrap() as usize;
        let reference = v["reference"].as_u64().unwrap() as usize;
        let params = v["params"].clone();
        let file = v["file"].as_str().unwrap().into();
        let points: Vec<SourceBreakpoint> = serde_json::from_value(v["points"].clone()).unwrap();
        let filters = serde_json::from_value(v["filters"].clone()).unwrap();
        macro_rules! send {
            ($operation:expr) => {{
                println!("{}", packet(&mut peer,$operation).await);
            }}
        }
        if v["launch"] == true { send!(client.launch(params)); } else { send!(client.attach(params)); }
        send!(client.configuration_done());
        send!(client.set_breakpoints(file,points));
        send!(client.set_exception_breakpoints(filters));
        send!(client.threads());
        send!(client.stack_trace(thread));
        send!(client.scopes(frame));
        send!(client.variables(reference));
        send!(client.eval(v["expr"].as_str().unwrap().to_owned(),Some(frame)));
        send!(client.pause(thread));
        send!(client.continue_thread(thread));
        send!(client.next(thread));
        send!(client.step_in(thread));
        send!(client.step_out(thread));
        send!(client.restart());
        send!(client.terminate(Some(TerminateArguments { restart:Some(false) })));
        send!(client.disconnect(Some(DisconnectArguments {
            restart:Some(v["restart"] == true), terminate_debuggee:None, suspend_debuggee:None,
        })));
    }
}

fn main() {
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(run());
}
"""


def adapter(deps, tmp):
    return compile_adapter(deps, tmp, "debug_packets", REFERENCE, ["helix_dap", "serde_json", "tokio"])


def cases():
    rng = random.Random(901991)
    numbers = [0, 1, 21, 2**31, 2**63 - 1, 2**63, 2**64 - 1]
    strings = ["foo", "a.λ[0]", "💡", " ", "a\0b", "β\r\nγ", 'x="y"', "value = {x}"]
    for i in range(384):
        points = []
        for _ in range(i % 5):
            item = dict(line=rng.choice(numbers[1:]))
            if rng.randrange(2):
                item["column"] = rng.choice(numbers)
            for key in ["condition", "logMessage"]:
                if rng.randrange(2):
                    item[key] = rng.choice(strings)
            points.append(item)
        yield dict(launch=bool(i % 2), frame=rng.choice(numbers), reference=rng.choice(numbers),
                   thread=rng.choice([-2**63, -1, 0, 2, 2**63 - 1]), file=rng.choice(["a", "/p/x.c", "/m/例 🐍.rs"]),
                   points=points, expr=rng.choice(strings), filters=rng.sample(strings, i % 4),
                   restart=rng.choice([True, False, None, {"target": "other"}]),
                   params=dict(args=rng.sample(strings, i % 3), target=rng.choice(numbers), cwd="/p"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=os.getenv("GOOSE_HELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    args = parser.parse_args()
    batches = list(cases())
    data = b"".join(json.dumps(batch, ensure_ascii=False).encode() + b"\n" for batch in batches)

    def run(*cmd):
        rows = [json.loads(row) for row in subprocess.check_output(cmd, input=data, timeout=90).splitlines()]
        assert len(rows) == len(batches) * 17
        return rows

    got = run(args.binary, "--dap-packets")
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = adapter(args.reference_dir.resolve(), Path(work))
            want = run(exe)
        errors = [i for i, row in enumerate(got) if row != want[i]]
        if errors:
            i = errors[0]
            print(Counter(want[i]["command"] for i in errors))
            raise AssertionError((i, want[i], got[i]))
    digest = hashlib.sha256(json.dumps(got, sort_keys=True).encode()).hexdigest()
    assert digest == "b31e45b0daf1fa08a9a93d54d76b3150abfafa1ef45e2c0d14922832a6163dc1", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} debugger requests matched across {len(batches)} launch and attach sessions")


if __name__ == "__main__":
    main()
