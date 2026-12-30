// Thread picker, stack selection and lazy variable expansion.
namespace dap;

import dap.breakpoints;
import dap.parameters;
import lsp.symbols;

namespace msg = dap_types;

fn receive_threads(body: json::Node?, context: i64) {
    var thread .= rpc::first(json::member(body, "threads"));
    guard thread else { svc::status("No debug threads"); return; }
    let first = rpc::integer(thread, "id", -1);
    if context == 3 {
        let reason = session().stop_reason;
        while thread {
            remember_thread(rpc::integer(thread, "id", -1), reason);
            thread .= thread.next;
        }
        if active() && session().thread < 0 { select_thread(first); }
        return;
    }
    if !active() { return; }
    if context == 0 || thread.next == null {
        if context == 2 { pause_thread(first); }
        else { select_thread(first); }
        return;
    }
    svc::begin_menu("Threads");
    while thread {
        let id = rpc::integer(thread, "id", -1);
        var label: u8[>..] = [];
        format(label, rpc::string(thread, "name"), "  ", thread_state(id));
        var source: u8[>..] = [];
        var row = 0;
        var last = 0;
        for stack in session().stacks {
            if stack.thread != id || stack.first == stack.past { continue; }
            let frame = session().cached_frames[stack.first];
            source.append(field(session().frame_data, frame.path));
            row = frame.line;
            last = frame.last_line;
            break;
        }
        svc::add_item(label, svc::Item { kind: svc::ItemKind.Thread, row: row, col: context, last_row: last, index: id,
                                         provider: session().stop_generation, .. }, source);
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
        svc::open_location(svc::Item { row: frame.line, col: frame.col, index: 16, .. }, path);
    }
}

fn show_stack(stack: ThreadStack) {
    session().frames.clear();
    var first = -1;
    for i in stack.first..stack.past {
        let frame = session().cached_frames[i];
        if first < 0 && frame.path.start != frame.path.end { first = session().frames.len; }
        session().frames.push(frame);
    }
    if session().frames.len == 0 { svc::status("No frames in thread"); return; }
    if active() { select_frame(max(0, first)); }
    else { session().selected = max(0, first); }
}

fn select_thread(id: i64) {
    if id < 0 { return; }
    invalidate();
    session().thread = id;
    session().selected = -1;
    session().frames.clear();
    for stack in session().stacks {
        if stack.thread == id { show_stack(stack); return; }
    }
    stack_trace(id);
}

fn receive_stack(body: json::Node?, thread: i64) {
    let first = session().cached_frames.len;
    var item .= rpc::first(json::member(body, "stackFrames"));
    while item {
        let name = store(session().frame_data, rpc::string(item, "name"));
        let src = rpc::string(json::member(item, "source"), "path");
        var file: u8[>..] = [];
        if starts_with(src, "file:") { let _ = lsp::decode_uri(src, file); }
        else if src.len > 0 { path::join(session().cwd, src, file); }
        let source = store(session().frame_data, file);
        session().cached_frames.push(Frame {
            id: rpc::integer(item, "id"), name: name, path: source,
            line: max(0, rpc::integer(item, "line") - 1), col: max(0, rpc::integer(item, "column") - 1),
            last_line: rpc::integer(item, "endLine") - 1
        });
        item .= item.next;
    }
    let stack = ThreadStack { thread, first, session().cached_frames.len };
    session().stacks.push(stack);
    if session().thread == thread && session().selected < 0 { show_stack(stack); }
}

fn frame_picker() {
    if session().thread < 0 { svc::status("No thread is currently active", event::Severity.Error); return; }
    if session().frames.len == 0 { svc::status("Stack frames are still loading."); return; }
    svc::begin_menu("Stack frames");
    for frame, i in session().frames {
        var label: u8[>..] = [];
        format(label, field(session().frame_data, frame.name), " (", thread_state(session().thread), ")");
        svc::add_item(label, svc::Item { kind: svc::ItemKind.Frame, row: frame.line,
                                         last_row: frame.last_line, index: i, provider: session().generation, .. },
                      field(session().frame_data, frame.path));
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

fn append_rows(first: i64, past: i64) {
    for i in first..past {
        let row = session().var_rows[i];
        svc::add_item(field(session().vars, row), svc::Item {
            kind: svc::ItemKind.Variables, index: session().references[i], provider: session().generation, ..
        }, field(session().vars, row));
    }
}

fn variable_menu() {
    if session().var_rows.len == 0 { svc::status("No variables available"); return; }
    svc::begin_menu("Variables");
    if session().scope_rows.len == 0 { append_rows(0, session().var_rows.len); }
    else { for rows in session().scope_rows { append_rows(rows.start, rows.end); } }
}

fn fetch_variables(reference: i64, scope: i64) -> bool {
    var params: u8[>..] = [];
    format(params, "{\"variablesReference\":", reference, "}");
    guarded(msg::Variables, params, scope)
}

// Match helix-dap's buffered(4) window. Hold rows by scope, advancing the
// window past the longest completed prefix so late replies cannot reorder
// the picker or create an unbounded queue of outstanding variables requests.
fn pump_variables() {
    while session().scope_first < session().scopes.len {
        if session().scope_rows[session().scope_first].start >= 0 {
            session().scope_first++;
            continue;
        }
        let next = session().scope_sent;
        if next >= session().scopes.len || next >= session().scope_first + 4 { return; }
        session().scope_sent++;
        if !fetch_variables(session().scopes[next], next) { session().scope_rows[next] = Field {}; }
    }
    variable_menu();
}

fn receive_scopes(body: json::Node?) {
    var item .= rpc::first(json::member(body, "scopes"));
    while item {
        let reference = rpc::integer(item, "variablesReference");
        if reference > 0 {
            let key = store(session().vars, rpc::string(item, "name"));
            session().scopes.push(reference);
            session().scope_names.push(key);
            session().scope_rows.push(Field { -1, 0 });
        }
        item .= item.next;
    }
    pump_variables();
}

fn receive_variables(body: json::Node?, scope: i64) {
    if scope >= session().scope_rows.len { return; }
    let from = session().var_rows.len;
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
    if scope < 0 { variable_menu(); return; }
    session().scope_rows[scope] = Field { from, session().var_rows.len };
    pump_variables();
}

fn accept(item: svc::Item, payload: const u8[:]) {
    if item.kind == svc::ItemKind.Template { choose_template(payload); return; }
    if item.kind == svc::ItemKind.Thread {
        if item.provider != session().stop_generation { svc::status("The debug context has changed"); return; }
        if item.col == 2 { pause_thread(item.index); }
        else { select_thread(item.index); }
        return;
    }
    if item.provider != session().generation { svc::status("The debug context has changed"); return; }
    if item.kind == svc::ItemKind.Frame { select_frame(item.index); }
    else if item.kind == svc::ItemKind.Variables {
        if item.index <= 0 { svc::show("Variable", payload); }
        else { invalidate(); let _ = fetch_variables(item.index, -1); }
    }
}
