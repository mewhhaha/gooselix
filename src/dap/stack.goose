// Thread picker, stack selection and lazy variable expansion.
namespace dap;

import dap.breakpoints;
import lsp.symbols;

namespace msg = dap_types;

fn receive_threads(body: json::Node?, context: i64) {
    var thread .= rpc::first(json::member(body, "threads"));
    guard thread else { svc::status("No debug threads"); return; }
    if context == 3 { return; }
    if context == 0 { stack_trace(rpc::integer(thread, "id")); return; }
    if context == 2 {
        session().thread = rpc::integer(thread, "id");
        step(msg::Pause);
        return;
    }
    svc::begin_menu("Threads");
    while thread {
        let id = rpc::integer(thread, "id", -1);
        var label: u8[>..] = [];
        format(label, if session().thread == id { "* " } else { "  " }, id, "  ", rpc::string(thread, "name"));
        svc::add_item(label, svc::Item { kind: svc::ItemKind.Thread, index: id, provider: session().generation, .. });
        thread .= thread.next;
    }
}

fn current_line(file: const u8[:]) -> i64 {
    if !stopped() || session().selected < 0 { return -1; }
    let frame = session().frames[session().selected];
    if field(session().frame_data, frame.path) != file { return -1; }
    frame.line
}

fn select_frame(index: i64) {
    if index < 0 || index >= session().frames.len { return; }
    invalidate();
    session().selected = index;
    let frame = session().frames[index];
    let path = field(session().frame_data, frame.path);
    event::request_redraw(svc::redraw);
    if path.len == 0 { svc::status("Stack frame has no source path"); return; }
    if path == svc::buffer.path {
        let doc = lsp::Document { svc::buffer.text, svc::buffer.starts, lsp::OffsetEncoding.Utf16 };
        let pos = lsp::lsp_pos_to_pos(doc, lsp::Position { frame.line, frame.col });
        svc::select(hx::range(pos, hx::next_grapheme(doc.text, pos)));
    } else {
        svc::open_location(svc::Item { index: 16, row: frame.line, col: frame.col, .. }, path);
    }
}

fn receive_stack(body: json::Node?) {
    session().frames.clear();
    session().frame_data.clear();
    var first = -1;
    var item .= rpc::first(json::member(body, "stackFrames"));
    while item {
        let name = store(session().frame_data, rpc::string(item, "name"));
        let src = rpc::string(json::member(item, "source"), "path");
        var file: u8[>..] = [];
        if starts_with(src, "file:") { let _ = lsp::decode_uri(src, file); }
        else if src.len > 0 { path::join(session().cwd, src, file); }
        let source = store(session().frame_data, file);
        if first < 0 && file.len > 0 { first = session().frames.len; }
        session().frames.push(Frame {
            id: rpc::integer(item, "id"), name: name, path: source,
            line: max(0, rpc::integer(item, "line") - 1), col: max(0, rpc::integer(item, "column") - 1)
        });
        item .= item.next;
    }
    if session().frames.len == 0 { svc::status("No frames in thread"); return; }
    if active() { select_frame(max(0, first)); }
}

fn frame_picker() {
    if session().frames.len == 0 { svc::status("No frames in thread"); return; }
    svc::begin_menu("Stack frames");
    for frame, i in session().frames {
        var label: u8[>..] = [];
        format(label, if session().selected == i { "* " } else { "  " }, i, "  ",
               field(session().frame_data, frame.name), "  ",
               path::relative(field(session().frame_data, frame.path), session().cwd), ":", frame.line + 1);
        svc::add_item(label, svc::Item { kind: svc::ItemKind.Frame, index: i, provider: session().generation, .. });
    }
}

fn request_variables() {
    if !stopped() || session().selected < 0 {
        svc::status("Cannot access variables while target is running");
        return;
    }
    invalidate();
    var params: u8[>..] = [];
    format(params, "{\"frameId\":", session().frames[session().selected].id, "}");
    let _ = guarded(msg::Scopes, params);
}

fn variable_row(label: const u8[:], ref_id: i64) {
    let text = store(session().vars, label);
    session().var_rows.push(text);
    session().references.push(ref_id);
}

fn variable_menu() {
    if session().var_rows.len == 0 { svc::status("No variables available"); return; }
    svc::begin_menu("Variables");
    for row, i in session().var_rows {
        svc::add_item(field(session().vars, row), svc::Item {
            kind: svc::ItemKind.Variables, index: session().references[i], provider: session().generation, ..
        }, field(session().vars, row));
    }
}

fn fetch_variables(reference: i64, scope: i64) {
    var params: u8[>..] = [];
    format(params, "{\"variablesReference\":", reference, "}");
    let _ = guarded(msg::Variables, params, scope);
}

fn receive_scopes(body: json::Node?) {
    var item .= rpc::first(json::member(body, "scopes"));
    while item {
        let reference = rpc::integer(item, "variablesReference");
        if reference > 0 {
            let name = rpc::string(item, "name");
            if rpc::boolean(item, "expensive") {
                var label: u8[>..] = [];
                format(label, "▸ ", name);
                variable_row(label, reference);
            } else {
                let key = store(session().vars, name);
                session().scopes.push(reference);
                session().scope_names.push(key);
            }
        }
        item .= item.next;
    }
    if session().scopes.len == 0 { variable_menu(); }
    else { fetch_variables(session().scopes[0], 0); }
}

fn receive_variables(body: json::Node?, scope: i64) {
    var item .= rpc::first(json::member(body, "variables"));
    while item {
        var label: u8[>..] = [];
        let reference = rpc::integer(item, "variablesReference");
        if reference != 0 { label.append("▸ "); }
        if scope >= 0 && session().scopes.len > 1 {
            format(label, field(session().vars, session().scope_names[scope]), "  ");
        }
        label.append(rpc::string(item, "name"));
        let typ = rpc::string(item, "type");
        if typ.len > 0 { format(label, ": ", typ); }
        format(label, " = ", rpc::string(item, "value"));
        variable_row(label, reference);
        item .= item.next;
    }
    let next = scope + 1;
    if scope >= 0 && next < session().scopes.len { fetch_variables(session().scopes[next], next); }
    else { variable_menu(); }
}

fn accept(item: svc::Item, payload: const u8[:]) {
    if item.kind == svc::ItemKind.Template {
        svc::result.prompt.append("debug-start ");
        let quote = find(payload, " ") >= 0;
        if quote { svc::result.prompt.push('\''); }
        for byte in payload {
            if quote && byte == '\'' { svc::result.prompt.push('\''); }
            svc::result.prompt.push(byte);
        }
        if quote { svc::result.prompt.push('\''); }
        svc::result.prompt.push(' ');
        event::request_redraw(svc::redraw);
        return;
    }
    if item.provider != session().generation { svc::status("The debug context has changed"); return; }
    if item.kind == svc::ItemKind.Thread { stack_trace(item.index); }
    else if item.kind == svc::ItemKind.Frame { select_frame(item.index); }
    else if item.kind == svc::ItemKind.Variables {
        if item.index <= 0 { svc::show("Variable", payload); }
        else { invalidate(); fetch_variables(item.index, -1); }
    }
}
