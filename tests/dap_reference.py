"""Content-Length framing for in-memory tests of the fork's DAP client."""

TRANSPORT = r"""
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
"""
