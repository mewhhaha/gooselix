// Compare TOML settings with helix_term::config::Config::load. Each
// request supplies a user file and optionally an already trusted local file.
import os;
import json;
import lsp.jsonrpc;
import term.config;
import term.config.load;
import term.config.field_table;
import term.commands.options;
import term.settings;

fn config_case(input: const u8[:]) {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let request, err = json::parse(input, nodes, strings);
    assert(err.len == 0);
    var c = editor::Config {};
    var message: u8[>..] = [];
    let global = rpc::text(rpc::nth(request, 0));
    let local = rpc::text(rpc::nth(request, 1));
    if !config::load(c, global, message) || (local.len > 0 && !config::load_workspace(c, global, local, message)) {
        print("null");
        return;
    }
    var out: u8[>..] = [];
    out.push('{');
    for field in split(config::GROUPS[0].fields, ' ') {
        if out.len > 1 { out.push(','); }
        json::format_key(out, field);
        if !editor::option_json(c, field, out) { print("failed: ", field); return; }
    }
    out.push('}');
    print(out);
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') { if line.len > 0 { config_case(line); } }
}
