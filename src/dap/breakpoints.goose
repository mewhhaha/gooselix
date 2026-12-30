// helix-dap/src/client.rs and helix-view/src/editor.rs. The editor owns
// breakpoints across sessions. DAP IDs are local to the current adapter.
namespace dap;

import dap.client;

namespace msg = dap_types;

fn source_path(source: i64) -> const u8[:] {
    return field(points.data, points.sources[source].path);
}

fn find_source(file: const u8[:]) -> i64 {
    for i in points.sources.len { if source_path(i) == file { return i; } }
    -1
}

fn find_point(source: i64, line: i64) -> i64 {
    for entry, i in points.entries {
        if entry.source == source && entry.line == line { return i; }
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
    source: i64 = -1, line: i64 = -1, id: i64 = -1, condition: bool = false,
}
var editing = BreakpointPrompt {};

fn prepare_breakpoint(condition: bool, cursor: i64) {
    editing = BreakpointPrompt {};
    let source = find_source(svc::buffer.path);
    let line = hx::line_number(svc::snapshot_text(), cursor);
    let index = find_point(source, line);
    if index < 0 { return; }
    let point = points.entries[index];
    editing = BreakpointPrompt { source, line, point.id, condition };
    svc::result.prompt_kind.append(if condition { "dap_edit_condition" } else { "dap_edit_log" });
    svc::result.prompt.append(field(points.data, if condition { point.condition } else { point.log }));
    event::request_redraw(svc::redraw);
}

fn supported(condition: bool, log: bool) -> bool {
    if condition && !session().can_condition {
        svc::status("Can't edit breakpoint: debugger does not support conditional breakpoints", event::Severity.Error);
        return false;
    }
    if log && !session().can_log {
        svc::status("Can't edit breakpoint: debugger does not support logpoints", event::Severity.Error);
        return false;
    }
    true
}

fn breakpoint_params(source: i64, params: u8[>..]&) {
    params.append("{\"source\":{\"name\":");
    json::format_string(params, path::basename(source_path(source)));
    params.append(",\"path\":");
    json::format_string(params, source_path(source));
    params.append("},\"sourceModified\":false,\"breakpoints\":[");
    var first = true;
    for entry in points.entries {
        if entry.source != source { continue; }
        if !first { params.push(','); }
        first = false;
        format(params, "{\"line\":", entry.line + 1);
        if entry.column >= 0 { format(params, ",\"column\":", entry.column); }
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
    let meta = rpc::Request { context: source, generation: source_sync(source).generation, .. };
    source_sync(source).queued = false;
    if request(wire(), msg::SetBreakpoints, params, meta) > 0 {
        source_sync(source).requested_revision = points.sources[source].revision;
        source_sync(source).pending = true;
        if session().stage == Stage.Configuring { session().pending_configuration++; }
    }
}

fn set_breakpoints(source: i64) {
    for entry in points.entries {
        if entry.source == source && !supported(entry.condition.start < entry.condition.end,
                                                entry.log.start < entry.log.end) { return; }
    }
    source_sync(source).generation++;
    if source_sync(source).pending { source_sync(source).queued = true; }
    else { send_breakpoints(source); }
}

fn configured() {
    if session().stage != Stage.Configuring || session().pending_configuration > 0 { return; }
    session().stage = Stage.Running;
    if session().can_configure { let _ = request(wire(), msg::ConfigurationDone, "{}"); }
    else { session().configured_notice = true; }
}

fn configure_breakpoints() {
    session().stage = Stage.Configuring;
    session().pending_configuration = 0;
    for i in points.sources.len {
        if source_sync(i).pending { session().pending_configuration++; continue; }
        for entry in points.entries {
            if entry.source == i { set_breakpoints(i); break; }
        }
    }
    configured();
}

fn apply_breakpoint(index: i64, body: json::WireNode?, changed: bool = false) {
    let line = rpc::integer(body, "line", -1);
    if line >= 0 { points.entries[index].line = max(0, line - 1); }
    points.entries[index].id = rpc::integer(body, "id", -1);
    points.entries[index].verified = rpc::boolean(body, "verified");
    if !changed || json::member(body, "column") { points.entries[index].column = rpc::integer(body, "column", -1); }
    let message = rpc::string(body, "message");
    if !changed || message.len > 0 {
        let span = store(points.data, message);
        points.entries[index].message = span;
    }
    event::request_redraw(svc::redraw);
}

fn receive_breakpoints(meta: rpc::Request, body: json::WireNode?, error: const u8[:] = "") {
    let source = meta.context;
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
        }
        var item .= rpc::first(json::member(body, "breakpoints"));
        for i in points.entries.len {
            if points.entries[i].source != source { continue; }
            if item {
                let previous = points.entries[i];
                apply_breakpoint(i, item);
                if previous.line != points.entries[i].line || previous.column != points.entries[i].column {
                    points.sources[source].revision++;
                }
                item .= item.next;
            } else { break; }
        }
    }
    configured();
}

fn remove_point(index: i64) {
    for i in index + 1..points.entries.len { points.entries[i - 1] = points.entries[i]; }
    points.entries.pop_n(1);
    event::request_redraw(svc::redraw);
}

fn breakpoint_event(body: json::WireNode?) {
    let value .= json::member(body, "breakpoint");
    let id = rpc::integer(value, "id", -1);
    let reason = rpc::string(body, "reason");
    let path = rpc::string(json::member(value, "source"), "path");
    let row = rpc::integer(value, "line", -1);
    let line = if row >= 0 { max(0, row - 1) } else { -1 };
    var index = -1;
    if id >= 0 {
        for point, i in points.entries {
            if point.id == id { index = i; break; }
        }
    }
    if index < 0 && reason == "new" && path.len > 0 && line >= 0 {
        let source = ensure_source(path);
        index = points.entries.len;
        points.entries.push(Breakpoint { source: source, line: line, .. });
    }
    if index < 0 { return; }
    let point = points.entries[index];
    if reason == "removed" { remove_point(index); }
    else if reason == "new" || reason == "changed" {
        apply_breakpoint(index, value, reason == "changed");
        let text = rpc::string(value, "message");
        if text.len > 0 {
            var message: u8[>..] = [];
            format(message, "Breakpoint: ", text);
            svc::status(message);
        }
        // A verified flag alone is not part of the requested breakpoint list.
        let current = points.entries[index];
        if reason == "changed" && point.line == current.line && point.column == current.column { return; }
    } else { return; }
    points.sources[point.source].revision++;
    source_sync(point.source).generation++;
}

fn edit_breakpoint(name: const u8[:], arg: const u8[:], cursor: i64) {
    let toggle = name == "dap_toggle_breakpoint";
    let condition = name == "dap_edit_condition";
    let target = editing;
    editing = BreakpointPrompt {};
    let prepared = !toggle && target.source >= 0 && target.condition == condition;
    if !prepared && svc::buffer.path.len == 0 {
        svc::status("Can't set breakpoint: document has no path", event::Severity.Error);
        return;
    }
    let line = if prepared { target.line } else { hx::line_number(svc::snapshot_text(), cursor) };
    let source = if prepared { target.source } else { ensure_source(svc::buffer.path) };
    let online = session().stage == Stage.Configuring || session().stage == Stage.Running ||
                 session().stage == Stage.Paused || session().stage == Stage.Resuming;
    var index = -1;
    if prepared && target.id >= 0 {
        // The adapter may relocate or remove the breakpoint while the
        // prompt is open. Never edit a new point at the old coordinates.
        for point, i in points.entries {
            if point.source == source && point.id == target.id { index = i; break; }
        }
    } else { index = find_point(source, line); }
    if toggle {
        if index < 0 { points.entries.push(Breakpoint { source: source, line: line, .. }); }
        else { remove_point(index); }
    } else {
        if index < 0 {
            if prepared { svc::status("Breakpoint was removed while editing", event::Severity.Error); }
            return;
        }
        if online && arg.len > 0 && !supported(condition, !condition) { return; }
        let text = store(points.data, arg);
        if condition { points.entries[index].condition = text; }
        else { points.entries[index].log = text; }
    }
    points.sources[source].revision++;
    event::request_redraw(svc::redraw);
    if online { set_breakpoints(source); }
}

fn breakpoint_value(condition: bool, cursor: i64) -> const u8[:] {
    let source = find_source(svc::buffer.path);
    let line = hx::line_number(svc::snapshot_text(), cursor);
    let index = find_point(source, line);
    if index < 0 { return ""; }
    let entry = points.entries[index];
    return field(points.data, if condition { entry.condition } else { entry.log });
}
