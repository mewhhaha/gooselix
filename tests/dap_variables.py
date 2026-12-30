"""Replay scope and variable requests in reverse response order with Helix's debugger client."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import tempfile

from core_reference import compile_adapter

REFERENCE = r"""
use helix_dap::{requests::ScopesResponse, Client};
use helix_tui::text::Spans;
use std::io::{self, BufRead};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt,AsyncReadExt,AsyncWriteExt,BufReader,DuplexStream};

async fn request(peer: &mut BufReader<DuplexStream>) -> Value {
    let mut header = String::new();
    peer.read_line(&mut header).await.unwrap();
    let len = header.trim().strip_prefix("Content-Length: ").unwrap().parse::<usize>().unwrap();
    loop {
        header.clear();
        assert_ne!(peer.read_line(&mut header).await.unwrap(),0);
        if header.trim().is_empty() { break; }
    }
    let mut body = vec![0;len];
    peer.read_exact(&mut body).await.unwrap();
    serde_json::from_slice(&body).unwrap()
}

async fn reply(peer: &mut BufReader<DuplexStream>, req: Value, body: &Value) {
    let packet = json!({"type":"response","command":req["command"],"request_seq":req["seq"],
                       "success": !body.is_null(),"body":body,"message":"scope unavailable"}).to_string();
    peer.write_all(format!("Content-Length: {}\r\n\r\n{}",packet.len(),packet).as_bytes()).await.unwrap();
}

async fn serve(peer: &mut BufReader<DuplexStream>, v: &Value) -> Vec<u64> {
    let scope_request = request(peer).await;
    assert_eq!(scope_request["command"],"scopes");
    let mut requests = vec![scope_request["arguments"]["frameId"].as_u64().unwrap()];
    reply(peer,scope_request,&v["scopes"]).await;
    if let Ok(data) = serde_json::from_value::<ScopesResponse>(v["scopes"].clone()) {
        for start in (0..data.scopes.len()).step_by(4) {
            let mut queue = Vec::new();
            for index in start..(start+4).min(data.scopes.len()) {
                let req = request(peer).await;
                assert_eq!(req["command"],"variables");
                requests.push(req["arguments"]["variablesReference"].as_u64().unwrap());
                queue.push((req,index));
            }
            for (req,index) in queue.into_iter().rev() {
                reply(peer,req,&v["responses"][index]).await;
            }
        }
    }
    requests
}

async fn run() {
    let (client_io, server_io) = tokio::io::duplex(128*1024);
    let (rx,tx) = tokio::io::split(client_io);
    let (mut client, _messages) = Client::streams(Box::new(BufReader::new(rx)), Box::new(tx),
                                                 None, Default::default(), None).unwrap();
    let mut peer = BufReader::new(server_io);
    for line in io::stdin().lock().lines() {
        let v: Value = serde_json::from_str(&line.unwrap()).unwrap();
        let requester = client.requester();
        let stop = client.stop_guard();
        let selection = client.selection_guard();
        let guard = client.variables_guard();
        let request = requester.variables_for_frame(v["frame"].as_u64().unwrap() as usize,&stop,&selection,&guard);
        let (requests,loaded) = tokio::join!(serve(&mut peer,&v),request);
        let text = loaded.unwrap().ok().map(|loaded| {
            let scope_style = Default::default();
            let text_style = Default::default();
            let type_style = Default::default();
            RENDER
            variables.iter().map(|line| line.0.iter().map(|s| s.content.as_ref()).collect::<String>())
                .collect::<Vec<_>>().join("\n")
        });
        println!("{}",json!([requests,text]));
    }
}

fn main() {
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(run());
}
"""


def adapter(helix, deps, tmp):
    source = (helix / "helix-term/src/commands/dap.rs").read_text()
    start = source.index("let mut variables = Vec::new();", source.index(".variables_for_frame("))
    render = source[start:source.index("let popup = Popup::new(", start)]
    render = render.replace("use tui::text::Span;", "use helix_tui::text::Span;")
    return compile_adapter(deps, tmp, "debug_variables", REFERENCE.replace("RENDER", render),
                           ["helix_dap", "helix_tui", "serde_json", "tokio"])


def cases():
    ids = [0, 1, 21, 2**32, 2**63 - 1, 2**63, 2**64 - 1]
    texts = ["", " ", "λ", "a\x00b", "Hello\n🦆", "a\tb", "int", "x", "z\r\nx"]
    rng = random.Random(160352)
    for count in [1, 2, 4, 5, 9, 17, 0, *[rng.randrange(13) for _ in range(1200)]]:
        scopes = []
        replies = []
        for j in range(count):
            name, key = rng.choice(texts), rng.choice(ids)
            scope = dict(name=name, variablesReference=key, expensive=bool(j % 2))
            if rng.randrange(5) == 0:
                scope = [name, None, key, 0, None, False, None, None, None, None, None]
            scopes.append(scope)
            items = []
            for _ in range(rng.randrange(5)):
                n, value, ty = rng.choice(texts), rng.choice(texts), rng.choice(texts + [None])
                ref = rng.choice(ids)
                item = dict(name=n, value=value, type=ty, variablesReference=ref)
                if rng.randrange(4) == 0:
                    item = [n, value, ty, None, None, ref, None, None, None]
                items.append(item)
            mode = rng.randrange(8)
            if mode == 0:
                items.append(dict(name="bad", value="partial"))
            replies.append(None if mode == 1 else [items] if mode == 2 else dict(variables=items))
        yield dict(frame=rng.choice(ids), scopes=[scopes] if rng.randrange(6) == 0 else dict(scopes=scopes),
                   responses=replies)
    ok = dict(name="main", variablesReference=1, expensive=True)
    for field in ("name", "presentationHint", "source", "namedVariables", "variablesReference", "expensive"):
        for x in (None, True, "", 0, -1, 2**64, 1.0, {}, [], "x"):
            yield dict(frame=9, scopes=dict(scopes=[ok, dict(ok, **{field: x})]),
                       responses=[dict(variables=[]), dict(variables=[])])
    for body in (None, False, 7, {}, "scopes", [], [[ok], None]):
        yield dict(frame=9, scopes=body, responses=[])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=os.getenv("GOOSELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--helix", type=Path, default=Path("../helix"))
    args = parser.parse_args()
    batches = list(cases())
    data = b"".join(json.dumps(batch, ensure_ascii=False).encode() + b"\n" for batch in batches)

    def run(*cmd):
        rows = [json.loads(row) for row in subprocess.check_output(cmd, input=data, timeout=90).splitlines()]
        assert len(rows) == len(batches)
        return rows

    got = run(args.binary, "--dap-variables")
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = adapter(args.helix, args.reference_dir.resolve(), Path(work))
            want = run(exe)
        errors = [i for i, row in enumerate(got) if row != want[i]]
        if errors:
            i = errors[0]
            raise AssertionError((len(errors), i, batches[i], want[i], got[i]))
    digest = hashlib.sha256(json.dumps(got).encode()).hexdigest()
    assert digest == "d37cdc4428d3d32c1f0cb9919cdaea3d942d0fe80287be6f6da8a2014486f3e1", f"{digest}. Verify with --reference-dir"
    print(f"{len(got)} debugger variable popups and {sum(len(r[0]) for r in got)} requests matched")


if __name__ == "__main__":
    main()
