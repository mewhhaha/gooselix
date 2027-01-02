// Feed every selection through the command layer, including the same popup
// formatting and theme lookup used during a live :tree-sitter-* command.
import std;
import os;
import core.history;
import core.selection;
import core.syntax;
import core.syntax.transport;
import view.editor;
import view.register;
import term.settings;
import term.application;
import lsp.services;

fn inspect_document(lang: const u8[:], points: const u8[:], text: const u8[:], out: u8[>..]&) {
    var history = hx::History {};
    var registers = reg::Registers {};
    var cfg = editor::Config {};
    cfg.lsp = false;
    var e = editor::Editor { config: cfg, history: history, registers: registers, headless: true, .. };
    editor::init(e);
    let id = editor::new_buffer(e, "", text);
    editor::switch(e, id);
    e.docs[id].language = syntax::language_id(lang);
    for pair in split(points, ';') {
        let start, end, _ = split_once(pair, ',');
        let a, _ = parse_int(start);
        let b, _ = parse_int(end);
        e.ranges[0] = hx::range(a, b);
        for cmd in ["tree-sitter-scopes", "tree-sitter-layers", "tree-sitter-subtree",
                    "tree-sitter-highlight-name"] {
            editor::clear_status(e);
            e.popup.clear();
            var keys: u8[>..] = [];
            format(keys, ":", cmd, "<ret>");
            assert(editor::run_keys(e, keys));
            if e.service_active { let _ = editor::service_tick(e); }
            if e.error { out.append(e.status); }
            else {
                assert(e.popup.len == 0 || e.popup_kind == tui::PopupKind.Hover);
                // A newline stands for a popup without text.
                if e.popup != "\n" { out.append(e.popup); }
            }
            out.push('\0');
        }
    }
    if e.service_active { svc::stop(); }
    editor::release(e);
}

fn main() {
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\0') {
        if line.len == 0 { continue; }
        let lang, rest, _ = split_once(line, '\t');
        let points, text, _ = split_once(rest, '\t');
        inspect_document(lang, points, text, out);
    }
    write_stdout(out);
    ts::shutdown();
}
