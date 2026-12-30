// helix-dap/src/client.rs. Request generations invalidate stale stop, frame
// and variable lookups as soon as the target resumes or selection changes.
namespace dap;

import dap.config;
import dap.terminal;
import lsp.state;
import lsp_types.progress;

namespace msg = dap_types;

enum Stage { Offline, Connecting, Initializing, Launching, Configuring, Running, Paused, Resuming, Ending }

struct Field { start: i64 = 0, end: i64 = 0 }
struct Frame { id: i64, name: Field, path: Field, line: i64, col: i64, last_line: i64 = -1, last_col: i64 = 0 }
struct ThreadState { thread: i64, reason: u8[..256] = [] }
struct ThreadStack { thread: i64, first: i64, past: i64 }
let MAX_ADAPTERS = 5;
struct Sync { generation: i64 = 0, requested_revision: i64 = 0, pending: bool = false, queued: bool = false }
struct Source { path: Field, revision: i64 = 0, sync: Sync[MAX_ADAPTERS] = [Sync {}; MAX_ADAPTERS] }
struct Breakpoint {
    source: i64, line: i64,
    id: i64 = -1, verified: bool = false, column: i64 = -1, message: Field = Field {},
    condition: Field = Field {}, log: Field = Field {},
}

root struct Session {
    stage: Stage = Stage.Offline,
    parent: i64 = -1, reverse_seq: i64 = -1,
    name: u8[>..] = [], cwd: u8[>..] = [],
    host: u8[>..] = [], port: i64 = 0,
    launcher: i64 = 0, deadline: i64 = 0, retry: i64 = 0,
    request: u8[>..] = [], params: u8[>..] = [],
    can_terminate: bool = false, can_restart: bool = false, can_configure: bool = false,
    can_condition: bool = false, can_log: bool = false, can_exceptions: bool = false,
    exceptions: u8[>..] = [],
    generation: i64 = 1, stop_generation: i64 = 1, thread: i64 = -1, selected: i64 = -1,
    thread_states: ThreadState[>..] = [], stop_reason: u8[..256] = [],
    stacks: ThreadStack[>..] = [], cached_frames: Frame[>..] = [],
    frames: Frame[>..] = [], frame_data: u8[>..] = [],
    progress: rpc::Progress[>..] = [],
    vars: u8[>..] = [], var_rows: Field[>..] = [],
    scopes: i64[>..] = [], scope_names: Field[>..] = [],
    scope_rows: Field[>..] = [], scope_first: i64 = 0, scope_sent: i64 = 0,
    pending_configuration: i64 = 0,
    configured_notice: bool = false, manual_termination: bool = false,
    relaunch: u8[>..] = [],
    before_terminate: Stage = Stage.Offline,
}

root struct Breakpoints {
    data: u8[>..] = [],
    sources: Source[>..] = [],
    entries: Breakpoint[>..] = [],
}

// Helix registers independent child adapters for a reverse startDebugging
// request. Bind a client and its transport together while polling a message.
// The slot shown to the editor can change on an initialized or stopped event.
struct AdapterSlot { state: Session&, transport: rpc::Transport& }
var state1 = Session {};
var state2 = Session {};
var state3 = Session {};
var state4 = Session {};
var state5 = Session {};
var wire1 = rpc::Transport {};
var wire2 = rpc::Transport {};
var wire3 = rpc::Transport {};
var wire4 = rpc::Transport {};
var wire5 = rpc::Transport {};
var adapters = [
    AdapterSlot { state1, wire1 }, AdapterSlot { state2, wire2 },
    AdapterSlot { state3, wire3 }, AdapterSlot { state4, wire4 },
    AdapterSlot { state5, wire5 },
];
var current_adapter = 0;
var active_adapter = 0;
var next_generation = 2;
fn session() -> Session& { return adapters[current_adapter].state; }
fn wire() -> rpc::Transport& { return adapters[current_adapter].transport; }
var points = Breakpoints {};

fn bind_adapter(index: i64) {
    current_adapter = index;
}

fn active() -> bool { current_adapter == active_adapter }

fn starting(stage: Stage) -> bool { stage == Stage.Connecting || stage == Stage.Initializing }

fn ready(stage: Stage) -> bool { stage != Stage.Offline && !starting(stage) && stage != Stage.Ending }

// A selection belongs to a particular adapter. Returning to the original
// session may reuse its stack, but must never revive a pending variables
// popup, evaluation or frame picker from a previous selection.
fn activate(index: i64) {
    if index == active_adapter { return; }
    let previous = current_adapter;
    bind_adapter(active_adapter);
    invalidate();
    bind_adapter(previous);
    active_adapter = index;
    event::request_redraw(svc::redraw);
}

fn answer_parent(success: bool, reason: const u8[:]) {
    if session().parent < 0 || session().reverse_seq < 0 { return; }
    let slot = adapters[session().parent];
    if slot.state.stage != Stage.Offline {
        let _ = reply_to(slot.transport, session().reverse_seq, msg::StartDebugging, success, reason);
    }
    session().reverse_seq = -1;
}

fn start_child(incoming: json::Node?) {
    if session().host.len == 0 || session().port <= 0 {
        let _ = reply(wire(), incoming, false, "Child debugger requires a TCP parent");
        return;
    }
    let args .= json::member(incoming, "arguments");
    let command = rpc::string(args, "request");
    let config .= json::member(args, "configuration");
    if (command != msg::Launch && command != msg::Attach) || !rpc::object(config) {
        let _ = reply(wire(), incoming, false, "Invalid startDebugging arguments");
        return;
    }
    for slot in adapters {
        let child .= slot.state;
        if child.stage != Stage.Offline { continue; }
        child.parent = current_adapter;
        child.reverse_seq = rpc::integer(incoming, "seq");
        child.name.append(session().name);
        child.cwd.append(session().cwd);
        // Only use the existing parent endpoint. The adapter does not get
        // to redirect the client or name a new executable.
        child.host.append(session().host);
        child.port = session().port;
        child.request.append(command);
        rpc::value(child.params, config);
        child.stage = Stage.Connecting;
        child.retry = 0;
        child.deadline = rpc::now() + 5000;
        return;
    }
    let _ = reply(wire(), incoming, false, "Too many debug sessions");
}

fn field(data: const u8[:], at: Field) -> const u8[:] { data[at.start..at.end] }

fn store(data: u8[>..]&, value: const u8[:]) -> Field {
    let a = data.len;
    data.append(value);
    Field { a, data.len }
}

fn running() -> bool { session().stage != Stage.Offline }
fn stopped() -> bool { session().stage == Stage.Paused }

fn invalidate() {
    session().generation = next_generation;
    next_generation++;
    session().vars.clear();
    session().var_rows.clear();
    session().scopes.clear();
    session().scope_names.clear();
    session().scope_rows.clear();
    session().scope_first = 0;
    session().scope_sent = 0;
}

// Stop-scoped requests (thread and frame lists) survive selection changes.
// Other requests, such as scopes and variables, require the same selection.
fn invalidate_stop() {
    session().stop_generation = next_generation;
    next_generation++;
    invalidate();
}

fn thread_state(thread: i64) -> const u8[:] {
    for &entry in session().thread_states {
        if entry.thread == thread { return entry.reason[..]; }
    }
    "unknown"
}

fn remember_thread(thread: i64, reason: const u8[:]) {
    if thread < 0 { return; }
    var state = ThreadState { thread: thread, .. };
    state.reason.append(reason[..hx::floor_char(reason, min(256, reason.len))]);
    for i in session().thread_states.len {
        if session().thread_states[i].thread == thread {
            session().thread_states[i] = state;
            return;
        }
    }
    session().thread_states.push(state);
}

fn forget_stack(thread: i64) {
    for i in session().stacks.len {
        if session().stacks[i].thread == thread { session().stacks[i].thread = -1; }
    }
    var index = 0;
    while index < wire().pending.len {
        let r = wire().pending[index];
        if r.method == msg::StackTrace && r.context == thread { let _ = rpc::cancel(wire(), r.id, false); }
        else { index++; }
    }
}

fn clear_stack() {
    invalidate_stop();
    session().stacks.clear();
    session().cached_frames.clear();
    session().frames.clear();
    session().frame_data.clear();
    session().selected = -1;
    event::request_redraw(svc::redraw);
}

fn reset() {
    answer_parent(false, "Child debugger disconnected");
    for slot in adapters {
        if slot.state.parent != current_adapter { continue; }
        if slot.state.reverse_seq >= 0 {
            slot.state.reverse_seq = -1;
            slot.state.stage = Stage.Ending;
            slot.transport.failed = true;
        }
        slot.state.parent = -1;
    }
    let cleared = active();
    if cleared {
        var next = session().parent;
        // A child can return control to its parent. An unrelated older
        // session must not become the target of later editor commands.
        if next < 0 || !ready(adapters[next].state.stage) { next = current_adapter; }
        activate(next);
    }
    session().parent = -1;
    session().reverse_seq = -1;
    rpc::disconnect(wire());
    if session().launcher > 0 { proc::close(session().launcher); }
    session().launcher = 0;
    session().stage = Stage.Offline;
    session().name.clear();
    session().cwd.clear();
    session().host.clear();
    session().port = 0;
    session().request.clear();
    session().params.clear();
    session().can_condition = false;
    session().can_log = false;
    session().can_exceptions = false;
    session().can_configure = false;
    session().can_terminate = false;
    session().can_restart = false;
    session().exceptions.clear();
    session().thread = -1;
    session().thread_states.clear();
    session().stop_reason.clear();
    session().progress.clear();
    session().pending_configuration = 0;
    session().configured_notice = false;
    session().manual_termination = false;
    session().before_terminate = Stage.Offline;
    session().relaunch.clear();
    clear_stack();
    for &src in points.sources { src.sync[current_adapter] = Sync {}; }
    if cleared {
        for &entry in points.entries { entry.verified = false; entry.id = -1; entry.message = Field {}; }
    }
}

fn shutdown() {
    release_terminals();
    for index in adapters.len {
        bind_adapter(adapters.len - index - 1);
        shutdown_session();
    }
    active_adapter = 0;
    bind_adapter(0);
}

fn shutdown_session() {
    if !running() { return; }
    if wire().handle > 0 && !wire().failed && !wire().eof && session().stage != Stage.Ending {
        let _ = request(wire(), msg::Disconnect, if session().request == msg::Launch {
            "{\"terminateDebuggee\":true}"
        } else { "{\"terminateDebuggee\":false}" });
        let until = rpc::now() + 80;
        var body: u8[>..] = [];
        while rpc::now() < until && !wire().failed && !wire().eof {
            let _ = rpc::flush(wire());
            if rpc::receive(wire(), body) { break; }
            sleep_ms(1);
        }
    }
    reset();
}

fn initialize() -> bool {
    session().stage = Stage.Initializing;
    var params: u8[>..] = [];
    params.append("{\"clientID\":\"hx\",\"clientName\":\"gooselix\",\"adapterID\":");
    json::format_string(params, session().name);
    params.append(",\"locale\":\"en-us\",\"linesStartAt1\":true,\"columnsStartAt1\":true,");
    params.append("\"pathFormat\":\"path\",\"supportsVariableType\":true,\"supportsVariablePaging\":false,");
    params.append("\"supportsRunInTerminalRequest\":");
    json::format_bool(params, terminal_available());
    params.append(",\"supportsMemoryReferences\":false,");
    params.append("\"supportsStartDebuggingRequest\":");
    json::format_bool(params, session().port > 0);
    params.append(",\"supportsProgressReporting\":true,\"supportsInvalidatedEvent\":false}");
    return request(wire(), msg::Initialize, params) > 0 && rpc::flush(wire());
}

fn connect(config: const Config&, directory: const u8[:]) -> bool {
    var cwd: u8[>..] = [];
    cwd.append(directory);
    reset();
    session().name.append(config.name);
    session().cwd.append(cwd);
    session().request.append(config.request);
    session().params.append(config.params);
    if !config.tcp {
        if !rpc::start(wire(), config.program, config.arguments, cwd) { return false; }
        return initialize();
    }
    if config.host.len > 0 {
        session().host.append(config.host);
        session().port = config.port;
    } else {
        if config.port_arg.len == 0 { return false; }
        let port = proc::free_port();
        if port <= 0 { return false; }
        session().host.append("127.0.0.1");
        session().port = port;
        var args: u8[>..] = [];
        tcp_args(config, port, args);
        session().launcher = proc::spawn(config.program, args, cwd);
        if session().launcher <= 0 { return false; }
    }
    session().stage = Stage.Connecting;
    session().retry = 0;
    session().deadline = rpc::now() + 5000;
    true
}

// Like helix-dap::Registry::cancel_startup, discard only reservations.
// A new typed :debug-start may run while an existing target is stopped.
// Keep that client active until the replacement finishes initializing.
fn cancel_startup() -> bool {
    var canceled = false;
    for slot, i in adapters {
        if !starting(slot.state.stage) { continue; }
        bind_adapter(i);
        reset();
        canceled = true;
    }
    bind_adapter(active_adapter);
    canceled
}

fn start_adapter(config: const Config&, directory: const u8[:]) {
    var cwd: u8[>..] = [];
    cwd.append(directory);
    let _ = cancel_startup();
    for slot, i in adapters {
        if slot.state.stage != Stage.Offline { continue; }
        bind_adapter(i);
        svc::status("Starting debug adapter...");
        if !connect(config, cwd) {
            var message: u8[>..] = [];
            format(message, "Failed to start debug adapter ", config.program);
            svc::status(message, event::Severity.Error);
            reset();
        }
        bind_adapter(active_adapter);
        return;
    }
    svc::status("Too many debug sessions", event::Severity.Error);
}

fn try_connect() {
    let time = rpc::now();
    if session().retry > time { return; }
    wire().handle = proc::tcp(session().host, session().port);
    if wire().handle > 0 {
        if !initialize() { wire().failed = true; }
    } else if time >= session().deadline {
        answer_parent(false, "Could not connect to debug adapter");
        svc::status("Could not connect to debug adapter", event::Severity.Error);
        reset();
    } else { session().retry = time + 50; }
}

fn capabilities(body: json::Node?) {
    session().can_condition = rpc::boolean(body, "supportsConditionalBreakpoints", session().can_condition);
    session().can_log = rpc::boolean(body, "supportsLogPoints", session().can_log);
    session().can_configure = rpc::boolean(body, "supportsConfigurationDoneRequest", session().can_configure);
    session().can_terminate = rpc::boolean(body, "supportsTerminateRequest", session().can_terminate);
    session().can_restart = rpc::boolean(body, "supportsRestartRequest", session().can_restart);
    let list .= json::member(body, "exceptionBreakpointFilters");
    if rpc::array(list) {
        session().can_exceptions = true;
        session().exceptions.clear();
        var entry .= rpc::first(list);
        while entry {
            if session().exceptions.len > 0 { session().exceptions.push(','); }
            json::format_string(session().exceptions, rpc::string(entry, "filter"));
            entry .= entry.next;
        }
    }
}

fn initialized(body: json::Node?) {
    capabilities(body);
    if session().parent < 0 { activate(current_adapter); }
    session().stage = Stage.Launching;
    let command = if session().request == msg::Attach { msg::Attach } else { msg::Launch };
    let _ = request(wire(), command, session().params);
}

fn resume() {
    // A response and a continued event can describe the same transition.
    // The second one must not invalidate requests issued after the first.
    if session().stage == Stage.Running { return; }
    session().stage = Stage.Running;
    remember_thread(session().thread, "running");
    session().thread = -1;
    clear_stack();
}

fn resumes(command: const u8[:]) -> bool {
    command == msg::StepIn || command == msg::StepOut || command == msg::Next ||
    command == msg::Continue || command == msg::Restart
}

fn stop_scoped(command: const u8[:]) -> bool {
    command == msg::StackTrace || command == msg::Threads || resumes(command)
}

fn guarded(command: const u8[:], args: const u8[:], context: i64 = 0) -> bool {
    let generation = if stop_scoped(command) {
        session().stop_generation
    } else { session().generation };
    let meta = rpc::Request { context: context, generation: generation, .. };
    return request(wire(), command, args, meta) > 0;
}

fn threads(picker: bool) {
    let _ = guarded(msg::Threads, "", if picker { 1 } else { 0 });
}

fn stack_trace(thread: i64) {
    for pending in wire().pending {
        if pending.method == msg::StackTrace && pending.context == thread &&
           pending.generation == session().stop_generation { return; }
    }
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", thread, ",\"startFrame\":0}");
    let _ = guarded(msg::StackTrace, params, thread);
}

fn begin_stop(thread: i64, all_stopped: bool = false, reason: const u8[:] = "unknown") {
    // When a breakpoint stops a second thread, keep the current selection.
    // A new stop during resume takes precedence over the pending response.
    let selected = if session().thread >= 0 && (session().stage != Stage.Resuming || thread < 0) {
        session().thread
    } else { thread };
    clear_stack();
    session().stage = Stage.Paused;
    session().thread = selected;
    session().stop_reason.clear();
    session().stop_reason.append(reason[..hx::floor_char(reason, min(256, reason.len))]);
    remember_thread(thread, reason);
    if selected >= 0 { stack_trace(selected); }
    if all_stopped { let _ = guarded(msg::Threads, "", 3); }
    else if selected < 0 { threads(false); }
}

fn pause_thread(thread: i64) {
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", thread, "}");
    let _ = guarded(msg::Pause, params);
}

fn step(command: const u8[:]) {
    if command != msg::Pause && (!stopped() || session().thread < 0) {
        svc::status("Currently active thread is not stopped. Switch the thread.", event::Severity.Error);
        return;
    }
    if command == msg::Pause {
        let _ = guarded(msg::Threads, "", 2);
        return;
    }
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", session().thread, "}");
    invalidate_stop();
    if guarded(command, params) { session().stage = Stage.Resuming; }
}

// helix-dap/src/client.rs restart reuses the fully resolved launch or
// attach arguments. A prior configuration round cannot acknowledge or
// overwrite breakpoints in the restarted target.
fn restart() {
    if !session().can_restart {
        svc::status("Debugger does not support session restarts", event::Severity.Error);
        return;
    }
    if session().params.len == 0 || session().stage == Stage.Initializing || session().stage == Stage.Connecting {
        svc::status("No arguments found with which to restart the sessions", event::Severity.Error);
        return;
    }
    var i = 0;
    while i < wire().pending.len {
        let r = wire().pending[i];
        if r.method == msg::SetBreakpoints || r.method == msg::ConfigurationDone {
            let _ = rpc::cancel(wire(), r.id, false);
        } else { i++; }
    }
    for &source in points.sources { source.sync[current_adapter] = Sync {}; }
    session().pending_configuration = 0;
    invalidate_stop();
    var args: u8[>..] = [];
    args.append(session().params);
    if guarded(msg::Restart, args) && stopped() { session().stage = Stage.Resuming; }
}

fn set_exceptions(enabled: bool) {
    if enabled && !session().can_exceptions { return; }
    var params: u8[>..] = [];
    params.append("{\"filters\":[");
    if enabled { params.append(session().exceptions); }
    params.append("]}");
    let _ = request(wire(), msg::SetExceptionBreakpoints, params);
}

fn evaluate(expression: const u8[:]) {
    if expression.len == 0 { svc::status("Expected an expression", event::Severity.Error); return; }
    if !stopped() || session().thread < 0 || session().selected < 0 {
        svc::status("'debug-eval': Cannot find current stack frame to access variables", event::Severity.Error);
        return;
    }
    var params: u8[>..] = [];
    params.append("{\"context\":\"repl\",\"expression\":");
    json::format_string(params, expression);
    format(params, ",\"frameId\":", session().frames[session().selected].id);
    params.push('}');
    let _ = guarded(msg::Evaluate, params);
}

fn terminate() {
    if cancel_startup() {
        svc::status("Canceled debugger startup");
        return;
    }
    svc::status("Terminating debug session...");
    if !ready(session().stage) { return; }
    session().manual_termination = true;
    session().before_terminate = session().stage;
    session().stage = Stage.Ending;
    invalidate_stop();
    if session().can_terminate {
        let _ = request(wire(), msg::Terminate, "{\"restart\":false}");
    }
    else {
        let _ = request(wire(), msg::Disconnect, if session().request == msg::Launch {
            "{\"terminateDebuggee\":true}"
        } else { "{\"terminateDebuggee\":false}" });
    }
}
