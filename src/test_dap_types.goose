// Read and re-encode one DAP record per line. A rejected body emits "!".
import os;
import json;
import dap_types.codec;

fn fixture(line: const u8[:]) {
    let name,text,found = split_once(line,'\t');
    assert(found);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(text,nodes,strings);
    var out: u8[>..] = [];
    let kind,key,message = split_once(name,':');
    var tag = dap_wire::Tag.Unknown;
    var optional = false;
    if !message { tag = dap_wire::lookup(name); }
    else if kind == "event" { tag,optional = dap_wire::event_type(key); }
    else if kind == "args" { tag,optional = dap_wire::argument_type(key); }
    else if kind == "reply" { tag,optional = dap_wire::response_type(key); }
    if err.len > 0 || !dap_wire::decode(tag,root,optional) { print("!"); return; }
    if !rpc::nonnull(root) { print("null"); return; }
    dap_wire::encode(tag,root,out);
    print(out);
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input,'\n') { if line.len > 0 { fixture(line); } }
}
