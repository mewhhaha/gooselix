// Run upstream Helix integration fixtures through the real key dispatcher.
// The input contains only user operations and the initial document state.
// Expected text, selection direction and status are checked by tests/helix.py.
import os;
import json;
import core.history;
import core.line_index;
import core.selection;
import core.syntax.transport;
import view.document;
import view.editor;
import view.register;
import term.application;
import lsp.services;
import term.keymap;
import term.config;
import term.config.load;
import term.settings;
import term.state;
import lsp.jsonrpc;

fn fixture(s: const u8[:]) {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(s, nodes, strings);
    assert(err.len == 0);
    var history = hx::History {};
    var registers = reg::Registers {};
    var cfg = editor::Config {};
    // Match test_editor_config() and the integration terminal in the fork.
    cfg.lsp = false;
    cfg.word_completion = false;
    cfg.trust_level = editor::TrustLevel.Insecure;
    cfg.theme.clear(); cfg.theme.append("base16_default");
    cfg.auto_pairs = rpc::boolean(root, "pairs", true);
    var pair .= rpc::first(json::member(root, "pairs"));
    if pair { cfg.pairs.clear(); }
    while pair {
        cfg.pairs.append(pair.key);
        cfg.pairs.append(rpc::text(pair));
        pair .= pair.next;
    }
    let keymap = rpc::string(root, "keymap");
    if keymap.len > 0 {
        var err: u8[>..] = [];
        assert(config::load(cfg, keymap, err));
    }
    var binding .= rpc::first(json::member(root, "bindings"));
    while binding {
        assert(keys::bind(cfg, editor::Mode.Insert, "", binding.key, rpc::text(binding)));
        binding .= binding.next;
    }
    var e = editor::Editor { config: cfg, history: history, registers: registers, headless: true, .. };
    editor::init(e);
    // Upstream AppBuilder opens the file before injecting the annotated text.
    let id = editor::new_buffer(e, rpc::string(root, "file"), "");
    editor::switch(e, id);
    hx::load_text(hx::live, rpc::string(root, "input"), unix::document_limit());
    hx::index_lines(editor::active_text(e), e.docs[id].revision);
    e.docs[id].modified_since_accessed = editor::active_text(e).len > 0;
    var r .= rpc::first(json::member(root, "ranges"));
    if r { e.ranges.clear(); }
    while r {
        e.ranges.push(hx::range(rpc::number(rpc::nth(r, 0)), rpc::number(rpc::nth(r, 1))));
        r .= r.next;
    }
    e.primary = rpc::integer(root, "primary", 0);
    editor::normalize(e);
    assert(editor::run_keys(e, rpc::string(root, "keys")));
    if e.service_active { let _ = editor::service_tick(e); }
    var out: u8[>..] = [];
    editor::snapshot_json(e, out);
    if json::member(root, "scroll") {
        let vp = e.tree.nodes[e.tree.focus].vp;
        out.pop_n(out.len-rfind(out, "}"));
        format(out, ",\"scroll\":[", vp.top, ",", vp.wrap_offset, ",", vp.left, "]}\n");
    }
    write_stdout(out);
    if e.service_active { svc::stop(); }
    editor::release(e);
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') { if line.len > 0 { fixture(line); } }
    ts::shutdown();
}
