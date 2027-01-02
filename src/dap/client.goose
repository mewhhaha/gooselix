// helix-dap/src/client.rs. Request generations invalidate stale stop, frame
// and variable lookups as soon as the target resumes or selection changes.
namespace dap;

import dap.config;
import dap.terminal;
import lsp.state;
import dap.progress;
import dap.threads;


enum Stage { Offline, Connecting, Initializing, Launching, Configuring, Running, Paused, Resuming, Ending }

struct Field { start: i64 = 0, end: i64 = 0 }
struct Frame { id: u64, name: Field, path: Field, line: i64, col: i64, last_line: i64 = -1, last_col: i64 = 0 }
struct ThreadStack { thread: i64, first: i64, past: i64, valid: bool = true }
struct Sync { generation: i64 = 0, requested_revision: i64 = 0, pending: bool = false, queued: bool = false }
struct Source { path: Field, revision: i64 = 0 }
struct Breakpoint {
    source: i64, line: u64,
    id: u64 = 0, has_id: bool = false, verified: bool = false,
    column: u64 = 0, has_column: bool = false,
    message: Field = Field {}, has_message: bool = false,
    condition: Field = Field {}, log: Field = Field {},
}

var stack_pool = slice_pool<ThreadStack> {};
var frame_pool = slice_pool<Frame> {};
var field_pool = slice_pool<Field> {};
var scope_pool = slice_pool<u64> {};
var sync_pool = slice_pool<Sync> {};

struct Session {
    sync: svc_pool::Span = svc_pool::Span {},
    stage: Stage = Stage.Offline,
    parent: i64 = -1, reverse_seq: i64 = -1,
    name: svc_pool::Span = svc_pool::Span {}, cwd: svc_pool::Span = svc_pool::Span {},
    host: svc_pool::Span = svc_pool::Span {}, port: i64 = 0,
    launcher: i64 = 0, deadline: i64 = 0, retry: i64 = 0, delay: i64 = 10,
    request: dap_types::Command = dap_types::Command.Launch, params: svc_pool::Span = svc_pool::Span {},
    can_terminate: bool = false, can_restart: bool = false, can_configure: bool = false,
    can_condition: bool = false, can_log: bool = false, can_exceptions: bool = false,
    exceptions: svc_pool::Span = svc_pool::Span {},
    generation: i64 = 1, stop_generation: i64 = 1, variables_generation: i64 = 1,
    thread: i64 = 0, has_thread: bool = false, selected: i64 = -1,
    thread_states: svc_pool::Span = svc_pool::Span {}, stop_reason: i64 = UNKNOWN,
    stacks: svc_pool::Span = svc_pool::Span {}, cached_frames: svc_pool::Span = svc_pool::Span {},
    frames: svc_pool::Span = svc_pool::Span {}, frame_data: svc_pool::Span = svc_pool::Span {},
    progress: svc_pool::Span = svc_pool::Span {},
    vars: svc_pool::Span = svc_pool::Span {}, var_rows: svc_pool::Span = svc_pool::Span {},
    scopes: svc_pool::Span = svc_pool::Span {}, scope_names: svc_pool::Span = svc_pool::Span {},
    scope_rows: svc_pool::Span = svc_pool::Span {}, scope_first: i64 = 0, scope_sent: i64 = 0,
    pending_configuration: i64 = 0,
    configured_notice: bool = false, manual_termination: bool = false,
    detached: bool = false, restart_requested: bool = false,
    // The fork waits for the answer to its disconnect request before it
    // handles anything that follows a terminated event.
    disconnecting: bool = false,
    postponed: svc_pool::Span = svc_pool::Span {}, postponed_rows: svc_pool::Span = svc_pool::Span {},
}

root struct Breakpoints {
    data: u8[>..] = [],
    sources: Source[>..] = [],
    entries: Breakpoint[>..] = [],
}

// Helix registers independent child adapters for a reverse startDebugging
// request. Bind a client and its transport together while polling a message.
// The slot shown to the editor can change on an initialized or stopped event.
struct AdapterSlot {
    state: Session = Session {},
    transport: rpc::Transport = rpc::Transport {},
}
var adapters: AdapterSlot[>..] = [AdapterSlot {}];

fn reserve_adapter() -> i64 {
    for &slot, i in adapters { if slot.state.stage == Stage.Offline { return i; } }
    adapters.push(AdapterSlot {});
    adapters.len - 1
}

var current_adapter = 0;
var active_adapter = 0;
var next_generation = 2;
fn session() -> Session& { return adapters[current_adapter].state; }
fn wire() -> rpc::Transport& { return adapters[current_adapter].transport; }
var points = Breakpoints {};

fn bind_adapter(index: i64) {
    current_adapter = index;
}

// An adapter that has acknowledged a terminate request keeps its connection
// until the terminated event, but no longer receives editor commands.
fn active() -> bool { current_adapter == active_adapter && !session().detached }

fn starting(stage: Stage) -> bool { stage == Stage.Connecting || stage == Stage.Initializing }

fn ready(stage: Stage) -> bool { stage != Stage.Offline && !starting(stage) && stage != Stage.Ending }

// A selection belongs to a particular adapter. Returning to the original
// session may reuse its stack, but must never revive a pending variables
// popup, evaluation or frame picker from a previous selection.
fn activate(index: i64) {
    adapters[index].state.detached = false;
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
    let slot .= adapters[session().parent];
    if slot.state.stage != Stage.Offline {
        let command = dap_types::wire_name(dap_types::Command.StartDebugging);
        let _ = reply_to(slot.transport, session().reverse_seq, command, success,
                         if success { "{\"success\":true}" } else { reason });
    }
    session().reverse_seq = -1;
}

fn start_child(incoming: json::WireNode?) {
    let args .= json::member(incoming, "arguments");
    if !dap_wire::decode(dap_wire::Tag.StartDebuggingArguments, args) {
        refuse_arguments(wire(), incoming, dap_wire::Tag.StartDebuggingArguments);
        return;
    }
    if session().host.len == 0 || session().port <= 0 {
        svc::status("Failed to create child debugger: Child debugger requires a TCP parent", event::Severity.Error);
        let _ = reply(wire(), incoming, false, "Child debugger requires a TCP parent");
        return;
    }
    let config .= json::member(args, "configuration");
    let index = reserve_adapter();
    let child .= adapters[index].state;
    child.parent = current_adapter;
    child.reverse_seq = rpc::integer(incoming, "seq");
    svc_pool::add(child.name, svc_pool::bytes(session().name));
    svc_pool::add(child.cwd, svc_pool::bytes(session().cwd));
    // Only use the existing parent endpoint. The adapter does not get
    // to redirect the client or name a new executable.
    svc_pool::add(child.host, svc_pool::bytes(session().host));
    child.port = session().port;
    let attaches = rpc::string(args, "request") == "attach";
    child.request = if attaches { dap_types::Command.Attach } else { dap_types::Command.Launch };
    var params: u8[>..] = [];
    rpc::value(params, config);
    svc_pool::set(child.params, params);
    child.stage = Stage.Connecting;
    child.retry = 0;
    child.delay = 10;
    child.deadline = rpc::now() + 5000;
}

fn source_sync(index: i64) -> Sync& {
    let states .= session().sync;
    while states.len <= index { svc_pool::push(sync_pool, states, Sync {}); }
    return svc_pool::view(sync_pool, states)[index];
}

fn store(data: svc_pool::Span&, value: const u8[:]) -> Field {
    let start = data.len;
    svc_pool::add(data, value);
    Field { start, data.len }
}

fn field(data: const u8[:], at: Field) -> const u8[:] { data[at.start..at.end] }

fn store(data: u8[>..]&, value: const u8[:]) -> Field {
    let a = data.len;
    data.append(value);
    Field { a, data.len }
}

fn running() -> bool { session().stage != Stage.Offline }
fn stopped() -> bool { session().stage == Stage.Paused }
fn commandable() -> bool { ready(session().stage) && !session().detached && !session().disconnecting }

fn invalidate() {
    session().generation = next_generation;
    next_generation++;
    invalidate_variables();
}

// Replacing a variables popup keeps other work on the selected frame live.
fn invalidate_variables() {
    session().variables_generation = next_generation;
    next_generation++;
    svc_pool::release(svc_pool::byte_pool, session().vars);
    svc_pool::release(field_pool, session().var_rows);
    svc_pool::release(scope_pool, session().scopes);
    svc_pool::release(field_pool, session().scope_names);
    svc_pool::release(field_pool, session().scope_rows);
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

fn thread_state(thread: i64) -> const u8[:] { lookup_thread(current_adapter, thread) }

fn remember_thread(thread: i64, reason: i64) {
    record_thread(current_adapter, session().thread_states, thread, reason);
}

fn selected_thread(thread: i64) -> bool { session().has_thread && session().thread == thread }

fn forget_stack(thread: i64) {
    for i in session().stacks.len {
        if svc_pool::view(stack_pool, session().stacks)[i].thread == thread { svc_pool::view(stack_pool, session().stacks)[i].valid = false; }
    }
    var index = 0;
    while index < wire().pending.len {
        let r = rpc::pending(wire())[index];
        if r.command == dap_types::Command.StackTrace && r.subject == thread { let _ = rpc::cancel(wire(), r.id, false); }
        else { index++; }
    }
}

fn clear_stack() {
    invalidate_stop();
    release_reason(session().stop_reason);
    session().stop_reason = UNKNOWN;
    svc_pool::release(stack_pool, session().stacks);
    svc_pool::release(frame_pool, session().cached_frames);
    svc_pool::release(frame_pool, session().frames);
    svc_pool::release(svc_pool::byte_pool, session().frame_data);
    session().selected = -1;
    event::request_redraw(svc::redraw);
}

fn reset() {
    answer_parent(false, STREAM_CLOSED);
    for &slot in adapters {
        if slot.state.parent != current_adapter { continue; }
        if slot.state.reverse_seq >= 0 {
            slot.state.reverse_seq = -1;
            slot.state.stage = Stage.Ending;
            slot.transport.failed = true;
        }
        slot.state.parent = -1;
    }
    let cleared = current_adapter == active_adapter;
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
    release_launcher();
    if session().launcher > 0 { proc::close(session().launcher); }
    session().launcher = 0;
    session().stage = Stage.Offline;
    svc_pool::release(svc_pool::byte_pool, session().name);
    svc_pool::release(svc_pool::byte_pool, session().cwd);
    svc_pool::release(svc_pool::byte_pool, session().host);
    session().port = 0;
    svc_pool::release(svc_pool::byte_pool, session().params);
    session().can_condition = false;
    session().can_log = false;
    session().can_exceptions = false;
    session().can_configure = false;
    session().can_terminate = false;
    session().can_restart = false;
    svc_pool::release(svc_pool::byte_pool, session().exceptions);
    session().has_thread = false;
    reset_threads(current_adapter, session().thread_states);
    reset_progress(session().progress);
    session().pending_configuration = 0;
    session().configured_notice = false;
    session().manual_termination = false;
    session().detached = false;
    session().restart_requested = false;
    session().disconnecting = false;
    svc_pool::release(svc_pool::byte_pool, session().postponed);
    svc_pool::release(field_pool, session().postponed_rows);
    clear_stack();
    svc_pool::release(sync_pool, session().sync);
    if cleared {
        for &entry in points.entries { entry.verified = false; entry.has_id = false; entry.has_message = false; entry.message = Field {}; }
    }
}

// An adapter that the editor launched and reached over TCP ends by itself
// when its client leaves. Only one that still starts is stopped.
fn release_launcher() {
    if session().launcher <= 0 || starting(session().stage) { return; }
    terminals.push(session().launcher);
    session().launcher = 0;
}

// The fork sends nothing when the editor closes. Its adapters see the end
// of their input.
fn begin_shutdown(batch: rpc::Closing[>..]&) {
    for index in adapters.len {
        bind_adapter(adapters.len - index - 1);
        if !running() { continue; }
        release_launcher();
        batch.push(rpc::Closing { wire: wire(), launcher: session().launcher, .. });
        session().launcher = 0;
    }
    release_terminals();
}

fn shutdown() {
    var batch: rpc::Closing[>..] = [];
    begin_shutdown(batch);
    rpc::close_many(batch, 80);
    finish_shutdown();
}

fn finish_shutdown() {
    for index in adapters.len {
        bind_adapter(adapters.len - index - 1);
        if running() { reset(); }
    }
    active_adapter = 0;
    bind_adapter(0);
}

fn initialize() -> bool {
    session().stage = Stage.Initializing;
    var params: u8[>..] = [];
    params.append("{\"clientID\":\"hx\",\"clientName\":\"goose-helix\",\"adapterID\":");
    json::format_string(params, svc_pool::bytes(session().name));
    params.append(",\"locale\":\"en-us\",\"linesStartAt1\":true,\"columnsStartAt1\":true,");
    params.append("\"pathFormat\":\"path\",\"supportsVariableType\":true,\"supportsVariablePaging\":false,");
    params.append("\"supportsRunInTerminalRequest\":");
    json::format_bool(params, terminal_available());
    params.append(",\"supportsMemoryReferences\":false,");
    params.append("\"supportsStartDebuggingRequest\":");
    json::format_bool(params, session().port > 0);
    params.append(",\"supportsProgressReporting\":true,\"supportsInvalidatedEvent\":false}");
    return request(wire(), dap_types::Command.Initialize, params) > 0 && rpc::flush(wire());
}

fn connect(config: const Config&, directory: const u8[:]) -> bool {
    var cwd: u8[>..] = [];
    cwd.append(directory);
    reset();
    svc_pool::add(session().name, config.name);
    svc_pool::add(session().cwd, cwd);
    session().request = config.request;
    svc_pool::add(session().params, config.params);
    if !config.tcp {
        if !rpc::start(wire(), config.program, config.arguments, cwd) { return false; }
        return initialize();
    }
    if config.host.len > 0 {
        svc_pool::add(session().host, config.host);
        session().port = config.port;
    } else {
        if !config.has_port_arg && config.port_arg.len == 0 { return false; }
        let port = proc::free_port();
        if port <= 0 { return false; }
        svc_pool::add(session().host, "127.0.0.1");
        session().port = port;
        var args: u8[>..] = [];
        tcp_args(config, port, args);
        session().launcher = proc::spawn(config.program, args, cwd);
        if session().launcher <= 0 { return false; }
    }
    session().stage = Stage.Connecting;
    session().retry = 0;
    session().delay = 10;
    session().deadline = rpc::now() + 5000;
    true
}

// Like helix-dap::Registry::cancel_startup, discard only reservations.
// A new typed :debug-start may run while an existing target is stopped.
// Keep that client active until the replacement finishes initializing.
fn cancel_startup() -> bool {
    var canceled = false;
    for &slot, i in adapters {
        if !starting(slot.state.stage) { continue; }
        bind_adapter(i);
        reset();
        canceled = true;
    }
    bind_adapter(active_adapter);
    canceled
}

fn spawn_error(config: const Config&, message: u8[>..]&) {
    let code = if config.tcp { session().launcher } else { wire().handle };
    if code >= 0 { message.append("Could not allocate a debug adapter port"); }
    else if !config.tcp && code == -2 {
        format(message, "command '", config.program, "' not found: cannot find binary path");
    } else { format(message, "IO Error: ", system_error(code), " (os error ", -code, ")"); }
}

fn start_adapter(config: const Config&, directory: const u8[:]) {
    var cwd: u8[>..] = [];
    cwd.append(directory);
    let _ = cancel_startup();
    bind_adapter(reserve_adapter());
    svc::status("Starting debug adapter...");
    if !connect(config, cwd) {
        var message: u8[>..] = [];
        spawn_error(config, message);
        fail_startup(message);
    }
    bind_adapter(active_adapter);
}

fn fail_startup(message: const u8[:]) {
    var line: u8[>..] = [];
    format(line, "Failed to start debug adapter: ", message);
    svc::status(line, event::Severity.Error);
    answer_parent(false, message);
    reset();
}

fn system_error(code: i64) -> const u8[:] {
    if code == -2 { return "No such file or directory"; }
    if code == -8 { return "Exec format error"; }
    if code == -20 { return "Not a directory"; }
    if code == -111 { return "Connection refused"; }
    if code == -110 { return "Connection timed out"; }
    if code == -113 { return "No route to host"; }
    if code == -101 { return "Network is unreachable"; }
    if code == -22 { return "Invalid argument"; }
    if code == -13 { return "Permission denied"; }
    "System error"
}

let SIGNALS: const u8[:][16] = [
    "", "SIGHUP", "SIGINT", "SIGQUIT", "SIGILL", "SIGTRAP", "SIGABRT", "SIGBUS", "SIGFPE", "SIGKILL",
    "SIGUSR1", "SIGSEGV", "SIGUSR2", "SIGPIPE", "SIGALRM", "SIGTERM",
];

fn exit_status(out: u8[>..]&, code: i64) {
    if code < 256 { format(out, "exit status: ", code); return; }
    let signal = code - 256;
    format(out, "signal: ", signal);
    if signal < SIGNALS.len { format(out, " (", SIGNALS[signal], ")"); }
}

// helix-dap::Client::tcp_process. Poll the connecting descriptor once per
// editor tick. Only a spawned adapter can still be bringing its listener
// up after a refused connection. Explicit remote addresses fail directly.
fn try_connect() {
    let time = rpc::now();
    if session().retry > time { return; }
    if wire().handle <= 0 {
        wire().handle = proc::tcp_begin(svc_pool::bytes(session().host), session().port);
    }
    let code = if wire().handle > 0 { proc::tcp_status(wire().handle) } else { wire().handle };
    if code == 0 {
        if !initialize() { wire().failed = true; }
        return;
    }
    if code == -115 && time < session().deadline { return; }
    if wire().handle > 0 { proc::close(wire().handle); }
    wire().handle = 0;
    var message: u8[>..] = [];
    if code == -115 || (code == -111 && session().launcher > 0) {
        if time < session().deadline {
            session().retry = min(time + session().delay, session().deadline);
            session().delay = min(session().delay * 2, 100);
            return;
        }
        format(message, "Timed out waiting for debug adapter at ", svc_pool::bytes(session().host), ":", session().port);
    } else { format(message, "IO Error: ", system_error(code), " (os error ", -code, ")"); }
    fail_startup(message);
}

fn capabilities(body: json::WireNode?) {
    session().can_condition = rpc::boolean(body, "supportsConditionalBreakpoints", session().can_condition);
    session().can_log = rpc::boolean(body, "supportsLogPoints", session().can_log);
    session().can_configure = rpc::boolean(body, "supportsConfigurationDoneRequest", session().can_configure);
    session().can_terminate = rpc::boolean(body, "supportsTerminateRequest", session().can_terminate);
    session().can_restart = rpc::boolean(body, "supportsRestartRequest", session().can_restart);
    let list .= json::member(body, "exceptionBreakpointFilters");
    if rpc::array(list) {
        session().can_exceptions = true;
        var filters: u8[>..] = [];
        var entry .= rpc::first(list);
        while entry {
            if filters.len > 0 { filters.push(','); }
            json::format_string(filters, rpc::string(entry, "filter"));
            entry .= entry.next;
        }
        svc_pool::set(session().exceptions, filters);
    }
}

fn initialized(body: json::WireNode?) {
    capabilities(body);
    if session().parent < 0 { activate(current_adapter); }
    session().stage = Stage.Launching;
    let _ = request(wire(), session().request, svc_pool::bytes(session().params));
}

fn resume() {
    // A response and a continued event can describe the same transition.
    // The second one must not invalidate requests issued after the first.
    // Selecting a thread of a running target loads its stack again.
    if session().stage == Stage.Running && !session().has_thread { return; }
    session().stage = Stage.Running;
    if session().has_thread { remember_thread(session().thread, RUNNING); }
    session().has_thread = false;
    clear_stack();
}

fn resumes(command: dap_types::Command) -> bool {
    match command { StepIn => true, StepOut => true, Next => true, Continue => true, _ => false }
}

fn launches(command: dap_types::Command) -> bool {
    command == dap_types::Command.Launch || command == dap_types::Command.Attach
}

fn request_generation(command: dap_types::Command) -> i64 {
    match command {
        StackTrace => session().stop_generation,
        Threads => session().stop_generation,
        Scopes => session().variables_generation,
        Variables => session().variables_generation,
        _ => if resumes(command) { session().stop_generation } else { session().generation },
    }
}

fn guarded(command: dap_types::Command, args: const u8[:], subject: i64 = 0) -> bool {
    let meta = rpc::Request { subject: subject, generation: request_generation(command), .. };
    request(wire(), command, args, meta) > 0
}

fn request_threads(purpose: rpc::Purpose) {
    let meta = rpc::Request { purpose: purpose, generation: session().stop_generation, .. };
    let _ = request(wire(), dap_types::Command.Threads, "{}", meta);
}

fn stack_trace(thread: i64) {
    for pending in rpc::pending(wire()) {
        if pending.command == dap_types::Command.StackTrace && pending.subject == thread &&
           pending.generation == session().stop_generation { return; }
    }
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", thread, "}");
    let _ = guarded(dap_types::Command.StackTrace, params, thread);
}

fn begin_stop(thread: i64, all_stopped: bool = false, reason: const u8[:] = "unknown", present: bool = true) {
    // When a breakpoint stops a second thread, keep the current selection.
    // A new stop during resume takes precedence over the pending response.
    if present && (!session().has_thread || session().stage == Stage.Resuming) {
        session().thread = thread;
        session().has_thread = true;
    }
    clear_stack();
    session().stage = Stage.Paused;
    session().stop_reason = stop_reason(reason);
    if present { remember_thread(thread, session().stop_reason); }
    if session().has_thread { stack_trace(session().thread); }
    if all_stopped { request_threads(rpc::Purpose.Refresh); }
}

fn pause_thread(thread: i64) {
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", thread, "}");
    let _ = guarded(dap_types::Command.Pause, params);
}

fn step(command: dap_types::Command) {
    if !session().has_thread {
        svc::status("Currently active thread is not stopped. Switch the thread.", event::Severity.Error);
        return;
    }
    var params: u8[>..] = [];
    format(params, "{\"threadId\":", session().thread, "}");
    invalidate_stop();
    if guarded(command, params) { session().stage = Stage.Resuming; }
}

// Answers about the previous run no longer matter.
fn reset_session_requests() {
    var i = 0;
    while i < wire().pending.len {
        let r = rpc::pending(wire())[i];
        let launch = launches(r.command);
        if launch { answer_parent(false, STREAM_CLOSED); }
        if launch || r.command == dap_types::Command.SetBreakpoints || r.command == dap_types::Command.ConfigurationDone {
            let _ = rpc::cancel(wire(), r.id, false);
        } else { i++; }
    }
    svc_pool::release(sync_pool, session().sync);
    session().pending_configuration = 0;
    session().configured_notice = false;
    if session().stage == Stage.Configuring { session().stage = Stage.Running; }
    invalidate_stop();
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
    reset_session_requests();
    var args: u8[>..] = [];
    args.append(svc_pool::bytes(session().params));
    let _ = request(wire(), dap_types::Command.Restart, args);
}

fn set_exceptions(enabled: bool) {
    if enabled && !session().can_exceptions { return; }
    var params: u8[>..] = [];
    params.append("{\"filters\":[");
    if enabled { params.append(svc_pool::bytes(session().exceptions)); }
    params.append("]}");
    let _ = request(wire(), dap_types::Command.SetExceptionBreakpoints, params);
}

fn evaluate(expression: const u8[:]) {
    if !session().has_thread || session().selected < 0 {
        svc::status("'debug-eval': Cannot find current stack frame to access variables", event::Severity.Error);
        return;
    }
    var params: u8[>..] = [];
    params.append("{\"expression\":");
    json::format_string(params, expression);
    format(params, ",\"frameId\":", svc_pool::view(frame_pool, session().frames)[session().selected].id);
    params.push('}');
    let _ = guarded(dap_types::Command.Evaluate, params);
}

fn terminate() {
    if cancel_startup() {
        svc::status("Canceled debugger startup");
        return;
    }
    svc::status("Terminating debug session...");
    if !commandable() { return; }
    reset_session_requests();
    if session().can_terminate {
        // The adapter reports the end of the debuggee with a terminated event.
        let _ = request(wire(), dap_types::Command.Terminate, "{\"restart\":false}");
        return;
    }
    // The fork forgets this session and leaves the program running.
    if wire().gone { reset(); return; }
    session().manual_termination = true;
    session().stage = Stage.Ending;
    let _ = request(wire(), dap_types::Command.Disconnect, if session().request == dap_types::Command.Launch {
        "{\"terminateDebuggee\":true}"
    } else { "{\"terminateDebuggee\":false}" });
}
