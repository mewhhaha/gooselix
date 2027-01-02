// helix-dap/src/client.rs and helix-view/src/editor.rs. The editor owns
// breakpoints across sessions. DAP IDs are local to the current adapter.
namespace dap;

import dap.client;


fn source_path(source: i64) -> const u8[:] {
    return field(points.data, points.sources[source].path);
}

fn find_source(file: const u8[:]) -> i64 {
    for i in points.sources.len { if path::same_components(source_path(i), file) { return i; } }
    -1
}

fn find_point(source: i64, line: i64) -> i64 {
    for entry, i in points.entries {
        if entry.source == source && entry.line == (line as u64) { return i; }
    }
    -1
}

fn ensure_source(file: const u8[:]) -> i64 {
    let source = find_source(file);
    if source >= 0 { return source; }
    let path = store(points.data, file);
    points.sources.push(Source { path: path, .. });
    points.sources.len - 1
}

struct BreakpointPrompt {
    source: i64 = -1, line: i64 = -1, id: u64 = 0, has_id: bool = false, text: BreakpointText = BreakpointText.Condition,
}
var editing = BreakpointPrompt {};

fn prepare_breakpoint(text: BreakpointText, cursor: i64) {
    editing = BreakpointPrompt {};
    let source = find_source(svc::buffer.path);
    let line = hx::line_number(svc::snapshot_text(), cursor);
    let index = find_point(source, line);
    if index < 0 { return; }
    let point = points.entries[index];
    editing = BreakpointPrompt { source, line, point.id, point.has_id, text };
    svc::result.ask = svc::Ask.Value { svc::Command.Debug { Command.EditBreakpoint { text } } };
    svc::result.prompt.append(field(points.data, breakpoint_text(point, text)));
    event::request_redraw(svc::redraw);
}

// Report why the adapter cannot accept a source's list. Edits name the
// failed operation. Configuration shows the reason alone.
fn unsupported(source: i64, prefix: const u8[:]) -> bool {
    var condition = false;
    var log = false;
    for entry in points.entries {
        if entry.source != source { continue; }
        if entry.condition.start < entry.condition.end && !session().can_condition { condition = true; }
        if entry.log.start < entry.log.end && !session().can_log { log = true; }
    }
    if !condition && !log { return false; }
    var message: u8[>..] = [];
    format(message, prefix, "Can't edit breakpoint: debugger does not support ",
           if condition { "conditional breakpoints" } else { "logpoints" });
    svc::status(message, event::Severity.Error);
    true
}

fn breakpoint_params(source: i64, params: u8[>..]&) {
    params.append("{\"source\":{\"path\":");
    json::format_string(params, source_path(source));
    params.append("},\"sourceModified\":false,\"breakpoints\":[");
    var first = true;
    for entry in points.entries {
        if entry.source != source { continue; }
        if !first { params.push(','); }
        first = false;
        format(params, "{\"line\":", entry.line + 1);
        if entry.has_column { format(params, ",\"column\":", entry.column); }
        if entry.condition.start < entry.condition.end {
            params.append(",\"condition\":");
            json::format_string(params, field(points.data, entry.condition));
        }
        if entry.log.start < entry.log.end {
            params.append(",\"logMessage\":");
            json::format_string(params, field(points.data, entry.log));
        }
        params.push('}');
    }
    params.append("]}");
}

// Each source has at most one outstanding request. An edit during the round
// trip replaces the queued revision, including when the last point is removed.
fn send_breakpoints(source: i64) {
    var params: u8[>..] = [];
    breakpoint_params(source, params);
    let meta = rpc::Request { subject: source, generation: source_sync(source).generation, .. };
    source_sync(source).queued = false;
    if request(wire(), dap_types::Command.SetBreakpoints, params, meta) > 0 {
        source_sync(source).requested_revision = points.sources[source].revision;
        source_sync(source).pending = true;
        if session().stage == Stage.Configuring { session().pending_configuration++; }
    }
}

fn set_breakpoints(source: i64, prefix: const u8[:] = "Failed to set breakpoints: ") -> bool {
    if unsupported(source, prefix) { return false; }
    source_sync(source).generation++;
    if source_sync(source).pending { source_sync(source).queued = true; }
    else { send_breakpoints(source); }
    true
}

fn configured() {
    if session().stage != Stage.Configuring || session().pending_configuration > 0 { return; }
    session().stage = Stage.Running;
    if session().can_configure { let _ = request(wire(), dap_types::Command.ConfigurationDone, "{}"); }
    else { session().configured_notice = true; }
}

fn configure_breakpoints() {
    session().stage = Stage.Configuring;
    session().pending_configuration = 0;
    for i in points.sources.len {
        if source_sync(i).pending { session().pending_configuration++; continue; }
        for entry in points.entries {
            if entry.source == i { let _ = set_breakpoints(i, ""); break; }
        }
    }
    configured();
}

// An acknowledgement replaces the ID, column and message. A changed
// event keeps omitted or null fields and accepts an explicit empty message.
fn apply_breakpoint(index: i64, body: json::WireNode?, changed: bool = false) -> bool {
    let line, has_line = json::as_u64(json::member(body, "line"));
    let column, has_column = json::as_u64(json::member(body, "column"));
    let message, has_message = json::as_string(json::member(body, "message"));
    let id, has_id = json::as_u64(json::member(body, "id"));
    let verified, _ = json::as_bool(json::member(body, "verified"));
    let previous = points.entries[index];
    let point .= points.entries[index];
    point.id = id;
    point.has_id = has_id;
    point.verified = verified;
    if has_line { point.line = if line == 0 { 0 } else { line-1 }; }
    if !changed || has_column {
        point.column = column;
        point.has_column = has_column;
    }
    if !changed || has_message {
        point.has_message = has_message;
        if field(points.data, point.message) != message { point.message = store(points.data, message); }
    }
    event::request_redraw(svc::redraw);
    return point.line != previous.line || point.has_column != previous.has_column || point.column != previous.column;
}

fn receive_breakpoints(meta: rpc::Request, body: json::WireNode?, error: const u8[:] = "") {
    let source = meta.subject;
    if source < 0 || source >= points.sources.len || !source_sync(source).pending { return; }
    source_sync(source).pending = false;
    if session().pending_configuration > 0 { session().pending_configuration--; }
    if source_sync(source).queued {
        send_breakpoints(source);
    } else if active() && source_sync(source).generation == meta.generation &&
              source_sync(source).requested_revision == points.sources[source].revision {
        // A superseded or inactive response cannot replace the status
        // of the current list, even when the adapter rejected the old one.
        if error.len > 0 {
            var line: u8[>..] = [];
            format(line, "Failed to set breakpoints: ", error);
            svc::status(line, event::Severity.Error);
        } else {
            var item .= rpc::first(json::member(body, "breakpoints"));
            for i in points.entries.len {
                if points.entries[i].source != source { continue; }
                guard item else { break; }
                if apply_breakpoint(i, item) { points.sources[source].revision++; }
                item .= item.next;
            }
        }
    }
    configured();
}

fn remove_point(index: i64) {
    for i in index + 1..points.entries.len { points.entries[i - 1] = points.entries[i]; }
    points.entries.pop_n(1);
    event::request_redraw(svc::redraw);
}

fn point_list_changed(source: i64) {
    points.sources[source].revision++;
    source_sync(source).generation++;
}

fn breakpoint_event(body: json::WireNode?) {
    let value .= json::member(body, "breakpoint");
    let reason = rpc::string(body, "reason");
    if reason == "new" {
        let src .= json::member(value, "source");
        let file, has_file = json::as_string(json::member(src, "path"));
        if !has_file || !rpc::nonnull(json::member(value, "line")) { return; }
        let source = ensure_source(file);
        points.entries.push(Breakpoint { source: source, line: 0, .. });
        let _ = apply_breakpoint(points.entries.len-1, value);
        point_list_changed(source);
    } else if reason == "changed" || reason == "removed" {
        let id, present = json::as_u64(json::member(value, "id"));
        if !present { return; }
        // The fork visits the first matching ID in each source list.
        // Compact removals in a single pass without changing source order.
        var seen: bool[>..] = [];
        seen.resize(points.sources.len, false);
        var kept = 0;
        for i in points.entries.len {
            let point = points.entries[i];
            if point.has_id && point.id == id && !seen[point.source] {
                seen[point.source] = true;
                if reason == "removed" { point_list_changed(point.source); continue; }
                if apply_breakpoint(i, value, true) { point_list_changed(point.source); }
            }
            if kept != i { points.entries[kept] = points.entries[i]; }
            kept++;
        }
        if kept < points.entries.len {
            points.entries.pop_n(points.entries.len-kept);
            event::request_redraw(svc::redraw);
        }
        if reason == "removed" { return; }
    } else { return; }
    let text, present = json::as_string(json::member(value, "message"));
    if present {
        var message: u8[>..] = [];
        format(message, "Breakpoint: ", text);
        svc::status(message);
    }
}

fn breakpoint_text(point: Breakpoint, kind: BreakpointText) -> Field {
    match kind { Condition => point.condition, LogMessage => point.log }
}

fn replace_text(index: i64, kind: BreakpointText, text: Field) -> Field {
    let entry .= points.entries[index];
    let previous = breakpoint_text(entry, kind);
    match kind {
        Condition => { entry.condition = text; },
        LogMessage => { entry.log = text; },
    }
    previous
}

fn breakpoint_changed(source: i64) {
    points.sources[source].revision++;
    event::request_redraw(svc::redraw);
}

fn has_path() -> bool {
    if svc::buffer.path.len > 0 { return true; }
    svc::status("Can't set breakpoint: document has no path", event::Severity.Error);
    false
}

// The point stays even if the adapter cannot accept the list.
fn toggle_breakpoint(cursor: i64) {
    editing = BreakpointPrompt {};
    if !has_path() { return; }
    let line = hx::line_number(svc::snapshot_text(), cursor);
    let source = ensure_source(svc::buffer.path);
    let index = find_point(source, line);
    if index < 0 { points.entries.push(Breakpoint { source: source, line: line as u64, .. }); }
    else { remove_point(index); }
    breakpoint_changed(source);
    if commandable() { let _ = set_breakpoints(source); }
}

fn edit_breakpoint(kind: BreakpointText, arg: const u8[:], cursor: i64) {
    let target = editing;
    editing = BreakpointPrompt {};
    let prepared = target.source >= 0 && target.text == kind;
    if !prepared && !has_path() { return; }
    let line = if prepared { target.line } else { hx::line_number(svc::snapshot_text(), cursor) };
    let source = if prepared { target.source } else { ensure_source(svc::buffer.path) };
    var index = -1;
    if prepared && target.has_id {
        // The adapter may relocate or remove the breakpoint while the
        // prompt is open. Never edit a new point at the old coordinates.
        for point, i in points.entries {
            if point.source == source && point.has_id && point.id == target.id { index = i; break; }
        }
    } else { index = find_point(source, line); }
    if index < 0 {
        if prepared { svc::status("Breakpoint was removed while editing", event::Severity.Error); }
        return;
    }
    let previous = replace_text(index, kind, store(points.data, arg));
    breakpoint_changed(source);
    if commandable() && !set_breakpoints(source) { let _ = replace_text(index, kind, previous); }
}

fn breakpoint_value(text: BreakpointText, cursor: i64) -> const u8[:] {
    let source = find_source(svc::buffer.path);
    let line = hx::line_number(svc::snapshot_text(), cursor);
    let index = find_point(source, line);
    if index < 0 { return ""; }
    let entry = points.entries[index];
    return field(points.data, if text == BreakpointText.Condition { entry.condition } else { entry.log });
}
