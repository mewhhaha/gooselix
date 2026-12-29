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

fn set_breakpoints(source: i64) {
    var params: u8[>..] = [];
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
    points.sources[source].generation++;
    let meta = rpc::Request { context: source, generation: points.sources[source].generation, .. };
    if request(wire, msg::SetBreakpoints, params, meta) > 0 && session.stage == Stage.Configuring {
        session.pending_configuration++;
    }
}

fn configured() {
    if session.stage != Stage.Configuring || session.pending_configuration > 0 { return; }
    session.stage = Stage.Running;
    if session.can_configure { let _ = request(wire, msg::ConfigurationDone, ""); }
    svc::status("Debug session started");
}

fn configure_breakpoints() {
    session.stage = Stage.Configuring;
    session.pending_configuration = 0;
    for i in points.sources.len {
        for entry in points.entries {
            if entry.source == i { set_breakpoints(i); break; }
        }
    }
    configured();
}

fn apply_breakpoint(index: i64, body: json::Node?) {
    let line = rpc::integer(body, "line");
    if line > 0 { points.entries[index].line = line - 1; }
    points.entries[index].id = rpc::integer(body, "id", -1);
    points.entries[index].verified = rpc::boolean(body, "verified");
    if !points.entries[index].verified { svc::status(rpc::string(body, "message"), event::Severity.Warning); }
    event::request_redraw(svc::redraw);
}

fn receive_breakpoints(meta: rpc::Request, body: json::Node?) {
    if session.pending_configuration > 0 { session.pending_configuration--; }
    let source = meta.context;
    if source >= 0 && source < points.sources.len && points.sources[source].generation == meta.generation {
        var item .= rpc::first(json::member(body, "breakpoints"));
        for i in points.entries.len {
            if points.entries[i].source != source { continue; }
            if item {
                apply_breakpoint(i, item);
                item .= item.next;
            } else { points.entries[i].verified = false; }
        }
    }
    configured();
}

fn remove_point(index: i64) {
    for i in index + 1..points.entries.len { points.entries[i - 1] = points.entries[i]; }
    points.entries.pop_n(1);
    event::request_redraw(svc::redraw);
}

fn breakpoint_event(body: json::Node?) {
    let value .= json::member(body, "breakpoint");
    let id = rpc::integer(value, "id", -1);
    let reason = rpc::string(body, "reason");
    let source = find_source(rpc::string(json::member(value, "source"), "path"));
    let line = rpc::integer(value, "line") - 1;
    var index = -1;
    if id >= 0 {
        for point, i in points.entries {
            if point.id == id { index = i; break; }
        }
    }
    if index < 0 && source >= 0 && line >= 0 { index = find_point(source, line); }
    if index < 0 && reason == "new" && source >= 0 && line >= 0 {
        index = points.entries.len;
        points.entries.push(Breakpoint { source: source, line: line, .. });
    }
    if index < 0 { return; }
    if reason == "removed" { remove_point(index); }
    else { apply_breakpoint(index, value); }
}

fn edit_breakpoint(name: const u8[:], arg: const u8[:], cursor: i64) {
    if svc::buffer.path.len == 0 { svc::status("Cannot set breakpoints in a scratch buffer"); return; }
    let line = hx::line_number(svc::buffer.text, cursor);
    var source = find_source(svc::buffer.path);
    if source < 0 {
        source = points.sources.len;
        let file = store(points.data, svc::buffer.path);
        points.sources.push(Source { path: file, .. });
    }
    let index = find_point(source, line);
    if name == "dap_toggle_breakpoint" {
        if index < 0 { points.entries.push(Breakpoint { source: source, line: line, .. }); }
        else { remove_point(index); }
    } else {
        if index < 0 { svc::status("No breakpoint on this line"); return; }
        let text = store(points.data, arg);
        if name == "dap_edit_condition" { points.entries[index].condition = text; }
        else { points.entries[index].log = text; }
    }
    event::request_redraw(svc::redraw);
    if session.stage == Stage.Configuring || session.stage == Stage.Running ||
       session.stage == Stage.Paused || session.stage == Stage.Resuming {
        set_breakpoints(source);
    }
}

fn breakpoint_value(condition: bool, cursor: i64) -> const u8[:] {
    let source = find_source(svc::buffer.path);
    let line = hx::line_number(svc::buffer.text, cursor);
    let index = find_point(source, line);
    if index < 0 { return ""; }
    let entry = points.entries[index];
    return field(points.data, if condition { entry.condition } else { entry.log });
}
