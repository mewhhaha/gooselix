// helix-dap/src/client.rs. Request generations invalidate stale stop, frame
// and variable lookups as soon as the target resumes or selection changes.
namespace dap;

import dap.config;
import lsp.state;
import lsp_types.progress;

namespace msg = dap_types;

enum Stage { Offline, Connecting, Initializing, Launching, Configuring, Running, Paused, Resuming, Ending }

struct Field { start: i64 = 0, end: i64 = 0 }
struct Frame { id: i64, name: Field, path: Field, line: i64, col: i64 }
struct Source { path: Field, generation: i64 = 0 }
struct Breakpoint {
    source: i64, line: i64,
    id: i64 = -1, verified: bool = false,
    condition: Field = Field {}, log: Field = Field {},
}

root struct Session {
    stage: Stage = Stage.Offline,
    name: u8[>..] = [], cwd: u8[>..] = [],
    host: u8[>..] = [], port: i64 = 0,
    launcher: i64 = 0, deadline: i64 = 0, retry: i64 = 0,
    request: u8[>..] = [], params: u8[>..] = [],
    can_terminate: bool = false, can_restart: bool = false, can_configure: bool = false,
    exceptions: u8[>..] = [],
    generation: i64 = 1, thread: i64 = -1, selected: i64 = -1,
    frames: Frame[>..] = [], frame_data: u8[>..] = [],
    progress: rpc::Progress[>..] = [],
    vars: u8[>..] = [], var_rows: Field[>..] = [], references: i64[>..] = [],
    scopes: i64[>..] = [], scope_names: Field[>..] = [],
    pending_configuration: i64 = 0,
}

root struct Breakpoints {
    data: u8[>..] = [],
    sources: Source[>..] = [],
    entries: Breakpoint[>..] = [],
}

var session = Session {};
var points = Breakpoints {};
var wire = rpc::Transport {};

fn field(data: const u8[:], at: Field) -> const u8[:] { data[at.start..at.end] }

fn store(data: u8[>..]&, value: const u8[:]) -> Field {
    let a = data.len;
    data.append(value);
    Field { a, data.len }
}

fn running() -> bool { session.stage != Stage.Offline }
fn stopped() -> bool { session.stage == Stage.Paused }

fn invalidate() {
    session.generation++;
    session.vars.clear();
    session.var_rows.clear();
    session.references.clear();
    session.scopes.clear();
    session.scope_names.clear();
}

fn clear_stack() {
    invalidate();
    session.frames.clear();
    session.frame_data.clear();
    session.selected = -1;
    event::request_redraw(svc::redraw);
}

fn reset() {
    rpc::disconnect(wire);
    if session.launcher > 0 { proc::close(session.launcher); }
    session.launcher = 0;
    session.stage = Stage.Offline;
    session.name.clear();
    session.cwd.clear();
    session.host.clear();
    session.port = 0;
    session.request.clear();
    session.params.clear();
    session.can_configure = false;
    session.can_terminate = false;
    session.can_restart = false;
    session.exceptions.clear();
    session.thread = -1;
    session.progress.clear();
    session.pending_configuration = 0;
    clear_stack();
    for &entry in points.entries { entry.verified = false; entry.id = -1; }
}

fn shutdown() {
    if !running() { return; }
    if wire.handle > 0 && !wire.failed && !wire.eof && session.stage != Stage.Ending {
        let _ = request(wire, msg::Disconnect, if session.request == msg::Launch {
            "{\"terminateDebuggee\":true}"
        } else { "{\"terminateDebuggee\":false}" });
        let until = rpc::now() + 80;
        var body: u8[>..] = [];
        while rpc::now() < until && !wire.failed && !wire.eof {
            let _ = rpc::flush(wire);
            if rpc::receive(wire, body) { break; }
            sleep_ms(1);
        }
    }
    reset();
}

fn initialize() -> bool {
    session.stage = Stage.Initializing;
    var params: u8[>..] = [];
    params.append("{\"clientID\":\"hx\",\"clientName\":\"gooselix\",\"adapterID\":");
    json::format_string(params, session.name);
    params.append(",\"locale\":\"en-us\",\"linesStartAt1\":true,\"columnsStartAt1\":true,");
    params.append("\"pathFormat\":\"path\",\"supportsVariableType\":true,\"supportsVariablePaging\":false,");
    params.append("\"supportsRunInTerminalRequest\":false,\"supportsMemoryReferences\":false,");
    params.append("\"supportsProgressReporting\":true,\"supportsInvalidatedEvent\":false}");
    return request(wire, msg::Initialize, params) > 0 && rpc::flush(wire);
}

fn connect(config: const Config&, cwd: const u8[:]) -> bool {
    reset();
    session.name.append(config.name);
    session.cwd.append(cwd);
    session.request.append(config.request);
    session.params.append(config.params);
    if !config.tcp {
        if !rpc::start(wire, config.program, config.arguments, cwd) { return false; }
        return initialize();
    }
    if config.host.len > 0 {
        session.host.append(config.host);
        session.port = config.port;
    } else {
        if config.port_arg.len == 0 { return false; }
        let port = proc::free_port();
        if port <= 0 { return false; }
        session.host.append("127.0.0.1");
        session.port = port;
        var args: u8[>..] = [];
        tcp_args(config, port, args);
        session.launcher = proc::spawn(config.program, args, cwd);
        if session.launcher <= 0 { return false; }
    }
    session.stage = Stage.Connecting;
    session.retry = 0;
    session.deadline = rpc::now() + 5000;
    true
}

fn try_connect() {
    let time = rpc::now();
    if session.retry > time { return; }
    wire.handle = proc::tcp(session.host, session.port);
    if wire.handle > 0 {
        if !initialize() { wire.failed = true; }
    } else if time >= session.deadline {
        svc::status("Could not connect to debug adapter", event::Severity.Error);
        reset();
    } else { session.retry = time + 50; }
}

fn capabilities(body: json::Node?) {
    session.can_configure = rpc::boolean(body, "supportsConfigurationDoneRequest", session.can_configure);
    session.can_terminate = rpc::boolean(body, "supportsTerminateRequest", session.can_terminate);
    session.can_restart = rpc::boolean(body, "supportsRestartRequest", session.can_restart);
    let list .= json::member(body, "exceptionBreakpointFilters");
    if rpc::array(list) {
        session.exceptions.clear();
        var entry .= rpc::first(list);
        while entry {
            if session.exceptions.len > 0 { session.exceptions.push(','); }
            json::format_string(session.exceptions, rpc::string(entry, "filter"));
            entry .= entry.next;
        }
    }
}

fn initialized(body: json::Node?) {
    capabilities(body);
    session.stage = Stage.Launching;
    let _ = request(wire, session.request, session.params);
}

fn resume() {
    // A response and a continued event can describe the same transition.
    // The second one must not invalidate requests issued after the first.
    if session.stage == Stage.Running { return; }
    session.stage = Stage.Running;
    session.thread = -1;
    clear_stack();
}

fn guarded(command: const u8[:], args: const u8[:], context: i64 = 0) -> bool {
    let meta = rpc::Request { generation: session.generation, context: context, .. };
    return request(wire, command, args, meta) > 0;
}

fn threads(picker: bool) {
    let _ = guarded(msg::Threads, "", if picker { 1 } else { 0 });
}

fn stack_trace(thread: i64) {
    clear_stack();
    session.thread = thread;
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", thread, ",\"startFrame\":0}");
    let _ = guarded(msg::StackTrace, params, thread);
}

fn begin_stop(thread: i64) {
    session.stage = Stage.Paused;
    if thread >= 0 { stack_trace(thread); }
    else { clear_stack(); threads(false); }
}

fn step(command: const u8[:]) {
    if command != msg::Pause && !stopped() {
        svc::status("Target is not stopped");
        return;
    }
    if command == msg::Pause && session.stage != Stage.Running {
        svc::status("Target is not running");
        return;
    }
    if command == msg::Pause && session.thread < 0 {
        let _ = guarded(msg::Threads, "", 2);
        return;
    }
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", session.thread, "}");
    invalidate();
    if guarded(command, params) && command != msg::Pause { session.stage = Stage.Resuming; }
}

fn set_exceptions(enabled: bool) {
    var params: u8[>..] = [];
    params.append("{\"filters\":[");
    if enabled { params.append(session.exceptions); }
    params.append("]}");
    let _ = request(wire, msg::SetExceptionBreakpoints, params);
}

fn evaluate(expression: const u8[:]) {
    if expression.len == 0 { svc::status("Expected an expression"); return; }
    var params: u8[>..] = [];
    params.append("{\"context\":\"repl\",\"expression\":");
    json::format_string(params, expression);
    if session.selected >= 0 && stopped() {
        format(params, ",\"frameId\":", session.frames[session.selected].id);
    }
    params.push('}');
    let _ = guarded(msg::Evaluate, params);
}

fn terminate() {
    if session.stage == Stage.Connecting { reset(); return; }
    if session.stage == Stage.Ending { return; }
    session.stage = Stage.Ending;
    invalidate();
    if session.can_terminate && session.request == msg::Launch { let _ = request(wire, msg::Terminate, ""); }
    else {
        let _ = request(wire, msg::Disconnect, if session.request == msg::Launch {
            "{\"terminateDebuggee\":true}"
        } else { "{\"terminateDebuggee\":false}" });
    }
}
