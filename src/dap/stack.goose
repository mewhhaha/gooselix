// Thread picker, stack selection and scoped variable display.
namespace dap;

import dap.breakpoints;
import dap.parameters;
import lsp.symbols;


fn receive_threads(body: json::WireNode?, purpose: rpc::Purpose) {
    let items .= json::member(body, "threads");
    var thread .= rpc::first(items);
    let first = if thread { rpc::integer(thread, "id") } else { 0 };
    let only = if thread { thread.next == null } else { false };
    if purpose == rpc::Purpose.Refresh {
        guard thread else { return; }
        let reason = session().stop_reason;
        while thread {
            remember_thread(rpc::integer(thread, "id"), reason);
            thread .= thread.next;
        }
        if active() && !session().has_thread { select_thread(first); }
        return;
    }
    if !active() { return; }
    if only {
        if purpose == rpc::Purpose.Pause { pause_thread(first); }
        else { select_thread(first); }
        return;
    }
    svc::begin_menu(pick::Table.Threads);
    svc::result.preview = true;
    svc::result.empty_menu = thread == null;
    while thread {
        let id = rpc::integer(thread, "id");

        var source: u8[>..] = [];
        var row = 0;
        var last = 0;
        for stack in svc_pool::view(stack_pool, session().stacks) {
            if !stack.valid || stack.thread != id || stack.first == stack.past { continue; }
            let frame = svc_pool::view(frame_pool, session().cached_frames)[stack.first];
            source.append(field(svc_pool::bytes(session().frame_data), frame.path));
            row = frame.line;
            last = frame.last_line;
            break;
        }
        let item = svc::Item { kind: svc::ItemKind.Thread, row: row, last_row: last,
                               index: id, provider: session().stop_generation,
                               pause: purpose == rpc::Purpose.Pause, .. };
        let name = rpc::string(thread, "name");
        let state = thread_state(id);
        if name.len + state.len + 2 > unix::document_limit() - svc::result.menu.len { break; }
        svc::add_row([name, state], item, source);
        thread .= thread.next;
    }
}

fn current_line(file: const u8[:]) -> i64 {
    if session().detached || session().selected < 0 { return -1; }
    let frame = svc_pool::view(frame_pool, session().frames)[session().selected];
    if field(svc_pool::bytes(session().frame_data), frame.path) != file { return -1; }
    frame.line
}

// helix-view/src/handlers/dap.rs maps from an LF-based Ropey line to
// a Unicode scalar offset. A column can cross line endings. Ropey also
// accepts the position just beyond the last line and maps it to EOF.
fn frame_position(text: const u8[:], row: i64, column: i64, fallback: i64, revision: i64) -> i64 {
    if row < 0 || row > text.len+1 { return fallback; }
    let start = hx::line_pos(text, row, revision);
    if start == text.len && row > hx::line_count(text, revision) { return fallback; }
    let last = hx::prev_char(text, text.len);
    let offset = hx::utf8_offset(text[start..], column);
    if offset < 0 { return last; }
    min(start+offset, last)
}

fn frame_range(frame: Frame, text: const u8[:], revision: i64 = -1) -> hx::Range {
    let a = frame_position(text, frame.line, frame.col, 0, revision);
    let b = frame_position(text, frame.last_line, frame.last_col, a, revision);
    return hx::grapheme_aligned(text, hx::min_width_1(text, hx::range(a, b)));
}

fn select_frame(index: i64) {
    if index < 0 || index >= session().frames.len { return; }
    invalidate();
    session().selected = index;
    let frame = svc_pool::view(frame_pool, session().frames)[index];
    let path = field(svc_pool::bytes(session().frame_data), frame.path);
    event::request_redraw(svc::redraw);
    if path.len == 0 { return; }
    var text: u8[>..] = [];
    svc::jump(path, frame.line, 0);
    svc::result.stack_frame = true;
    var readable = svc::read_target(path, text);
    if !readable && !path::metadata(path).exists {
        // The editor opens a missing file with a single line break.
        text.push('\n');
        readable = true;
    }
    if readable { svc::reveal(frame_range(frame, text)); }
}

fn show_stack(stack: ThreadStack) {
    svc_pool::release(frame_pool, session().frames);
    for i in stack.first..stack.past { svc_pool::push(frame_pool, session().frames, svc_pool::view(frame_pool, session().cached_frames)[i]); }
    if session().frames.len == 0 { return; }
    if active() { select_frame(0); }
    else { session().selected = 0; }
}

fn select_thread(id: i64) {
    invalidate();
    session().thread = id;
    session().has_thread = true;
    session().selected = -1;
    svc_pool::release(frame_pool, session().frames);
    for stack in svc_pool::view(stack_pool, session().stacks) {
        if stack.valid && stack.thread == id { show_stack(stack); return; }
    }
    stack_trace(id);
}

fn frame_offset(item: json::WireNode?, key: const u8[:], fallback: i64 = 0) -> i64 {
    let v, present = json::as_u64(json::member(item, key));
    if !present { return fallback; }
    if v == 0 { return 0; }
    if v > 0x7FFFFFFFFFFFFFFF { return 0x7FFFFFFFFFFFFFFF; }
    return (v as i64) - 1;
}

fn receive_stack(body: json::WireNode?, thread: i64) {
    let first = session().cached_frames.len;
    var item .= rpc::first(json::member(body, "stackFrames"));
    while item {
        let name = store(session().frame_data, rpc::string(item, "name"));
        let src = rpc::string(json::member(item, "source"), "path");
        var file: u8[>..] = [];
        if starts_with(src, "file:") { let _ = lsp::decode_uri(src, file); }
        else if src.len > 0 { path::join(svc_pool::bytes(session().cwd), src, file); }
        let source = store(session().frame_data, file);
        let id, _ = json::as_u64(json::member(item, "id"));
        svc_pool::push(frame_pool, session().cached_frames, Frame {
            id: id, name: name, path: source,
            line: frame_offset(item, "line"), col: frame_offset(item, "column"),
            last_line: frame_offset(item, "endLine", -1), last_col: frame_offset(item, "endColumn")
        });
        item .= item.next;
    }
    let stack = ThreadStack { thread, first, session().cached_frames.len, true };
    svc_pool::push(stack_pool, session().stacks, stack);
    if selected_thread(thread) && session().selected < 0 { show_stack(stack); }
}

fn stack_loaded(thread: i64) -> bool {
    for stack in svc_pool::view(stack_pool, session().stacks) {
        if stack.valid && stack.thread == thread { return true; }
    }
    false
}

fn frame_picker() {
    if !session().has_thread { svc::status("No thread is currently active", event::Severity.Error); return; }
    if !stack_loaded(session().thread) { svc::status("Stack frames are still loading."); return; }
    svc::begin_menu(pick::Table.Frames);
    svc::result.preview = true;
    svc::result.empty_menu = session().frames.len == 0;
    let reason = thread_state(session().thread);
    for frame, i in svc_pool::view(frame_pool, session().frames) {
        let name = field(svc_pool::bytes(session().frame_data), frame.name);
        if name.len + reason.len + 4 > unix::document_limit() - svc::result.menu.len { break; }
        var label: u8[>..] = [];
        format(label, name, " (", reason, ")");
        svc::add_item(label, svc::Item { kind: svc::ItemKind.Frame, row: frame.line,
                                         last_row: frame.last_line, index: i, provider: session().generation, .. },
                      field(svc_pool::bytes(session().frame_data), frame.path));
    }
}

fn request_variables() {
    if session().stage == Stage.Resuming || !session().has_thread {
        svc::status("Cannot access variables while target is running.");
        return;
    }
    if session().selected < 0 && stack_loaded(session().thread) {
        var message: u8[>..] = [];
        format(message, "Failed to get stack frame for thread ", session().thread, " and frame 0.");
        svc::status(message, event::Severity.Error);
        return;
    }
    if session().selected < 0 {
        svc::status("Cannot find current stack frame to access variables.");
        return;
    }
    invalidate_variables();
    var params: u8[>..] = [];
    format(params, "{\"frameId\":", svc_pool::view(frame_pool, session().frames)[session().selected].id, "}");
    let _ = guarded(dap_types::Command.Scopes, params);
}

fn variable_popup() {
    var text: u8[>..] = [];
    for rows, i in svc_pool::view(field_pool, session().scope_rows) {
        if i > 0 { text.push('\n'); }
        format(text, "▸ ", field(svc_pool::bytes(session().vars), svc_pool::view(field_pool, session().scope_names)[i]));
        for j in rows.start..rows.end {
            text.push('\n');
            text.append(field(svc_pool::bytes(session().vars), svc_pool::view(field_pool, session().var_rows)[j]));
        }
    }
    // Helix opens a popup for a frame without scopes as well.
    svc::show(tui::PopupKind.Variables, if text.len > 0 { text[..] } else { " " });
}

fn fetch_variables(reference: u64, scope: i64) -> bool {
    var params: u8[>..] = [];
    format(params, "{\"variablesReference\":", reference, "}");
    guarded(dap_types::Command.Variables, params, scope)
}

// Match helix-dap's buffered(4) window. Hold rows by scope, advancing the
// window past the longest completed prefix so late replies cannot reorder
// the popup or create an unbounded queue of outstanding variables requests.
fn pump_variables() {
    while session().scope_first < session().scopes.len {
        if svc_pool::view(field_pool, session().scope_rows)[session().scope_first].start >= 0 {
            session().scope_first++;
            continue;
        }
        let next = session().scope_sent;
        if next >= session().scopes.len || next >= session().scope_first + 4 { return; }
        session().scope_sent++;
        if !fetch_variables(svc_pool::view(scope_pool, session().scopes)[next], next) { svc_pool::view(field_pool, session().scope_rows)[next] = Field {}; }
    }
    variable_popup();
}

fn receive_scopes(body: json::WireNode?) {
    var item .= rpc::first(json::member(body, "scopes"));
    while item {
        let reference, _ = json::as_u64(json::member(item, "variablesReference"));
        var label: u8[>..] = [];
        svc::write_label(label, rpc::string(item, "name"));
        let key = store(session().vars, label);
        svc_pool::push(scope_pool, session().scopes, reference);
        svc_pool::push(field_pool, session().scope_names, key);
        svc_pool::push(field_pool, session().scope_rows, Field { -1, 0 });
        item .= item.next;
    }
    pump_variables();
}

fn receive_variables(body: json::WireNode?, scope: i64) {
    if scope < 0 || scope >= session().scope_rows.len { return; }
    let from = session().var_rows.len;
    var item .= rpc::first(json::member(body, "variables"));
    while item {
        var label: u8[>..] = [];
        svc::write_label(label, rpc::string(item, "name"));
        let typ, typed = json::as_string(json::member(item, "type"));
        if typed { label.append(": "); svc::write_label(label, typ); }
        label.append(" = ");
        svc::write_label(label, rpc::string(item, "value"));
        let row = store(session().vars, label);
        svc_pool::push(field_pool, session().var_rows, row);
        item .= item.next;
    }
    svc_pool::view(field_pool, session().scope_rows)[scope] = Field { from, session().var_rows.len };
    pump_variables();
}

fn accept(item: svc::Item, payload: const u8[:]) {
    if item.kind == svc::ItemKind.Template { choose_template(payload); return; }
    if item.kind == svc::ItemKind.Thread {
        if item.provider != session().stop_generation { svc::status("The debug context has changed"); return; }
        if item.pause { pause_thread(item.index); }
        else { select_thread(item.index); }
        return;
    }
    if item.provider != session().generation { svc::status("The debug context has changed"); return; }
    if item.kind == svc::ItemKind.Frame { select_frame(item.index); }
}
