// helix-view/src/handlers/dap.rs
namespace dap;

import dap.stack;


// Once a session has ended, only these events have something left to report.
fn outlives_session(event: dap_types::Event) -> bool {
    event == dap_types::Event.Output || event == dap_types::Event.Breakpoint || event == dap_types::Event.Exited
}

fn receive_event(root: json::WireNode?) {
    let event, known = named(dap_types::EVENTS, rpc::string(root, "event"));
    if known { dispatch_event(event, json::member(root, "body")); }
}

fn dispatch_event(event: dap_types::Event, body: json::WireNode?) {
    if session().stage == Stage.Ending || (!running() && !outlives_session(event)) { return; }
    let tag, optional = dap_wire::body_type(event);
    if !dap_wire::decode(tag, body, optional) { return; }
    match event {
        Initialized => {
            activate(current_adapter);
            svc::status("Debugger initialized...");
            configure_breakpoints();
        },
        Stopped => { stopped_event(body); },
        Continued => {
            let thread = rpc::integer(body, "threadId");
            let all, specified = json::as_bool(json::member(body, "allThreadsContinued"));
            remember_thread(thread, RUNNING);
            forget_stack(thread);
            if !specified || all || selected_thread(thread) { resume(); }
        },
        Thread => { thread_event(body); },
        Output => { output_event(body); },
        ProgressStart => { progress_event(event, body); },
        ProgressUpdate => { progress_event(event, body); },
        ProgressEnd => { progress_event(event, body); },
        Capabilities => { capabilities(json::member(body, "capabilities")); },
        Breakpoint => { breakpoint_event(body); },
        Exited => {
            if running() { resume(); }
            let code, _ = json::as_u64(json::member(body, "exitCode"));
            if code == 0 { return; }
            var message: u8[>..] = [];
            format(message, "Debuggee failed to exit successfully (exit code: ", code, ").");
            svc::status(message, event::Severity.Error);
        },
        Terminated => {
            reset_session_requests();
            session().disconnecting = true;
            let data .= json::member(body, "restart");
            let value, boolean = json::as_bool(data);
            session().restart_requested = rpc::nonnull(data) && (!boolean || value);
            let _ = request(wire(), dap_types::Command.Disconnect, if value { "{\"restart\":true}" } else { "{\"restart\":false}" });
        },
        _ => {},
    }
}

fn stopped_event(body: json::WireNode?) {
    let thread, present = json::as_i64(json::member(body, "threadId"));
    let all, _ = json::as_bool(json::member(body, "allThreadsStopped"));
    let reason = rpc::string(body, "reason");
    var message: u8[>..] = [];
    if present { format(message, "Thread ", thread); }
    else { message.append("Target"); }
    format(message, " stopped because of ", reason);
    let description, has_description = json::as_string(json::member(body, "description"));
    let text, has_text = json::as_string(json::member(body, "text"));
    if has_description { format(message, " ", description); }
    if has_text { format(message, " ", text); }
    if all { message.append(" (all threads stopped)"); }
    svc::status(message);
    begin_stop(thread, all, reason, present);
}

fn thread_event(body: json::WireNode?) {
    let thread = rpc::integer(body, "threadId");
    let reason = rpc::string(body, "reason");
    var message: u8[>..] = [];
    format(message, "Thread ", thread, ": ", reason);
    svc::status(message);
    if reason != "exited" { return; }
    forget_stack(thread);
    if selected_thread(thread) { resume(); }
}

fn output_event(body: json::WireNode?) {
    let category, present = json::as_string(json::member(body, "category"));
    if category == "telemetry" { return; }
    var line: u8[>..] = [];
    if present { format(line, "Debug (", category, "): "); }
    else { line.append("Debug: "); }
    line.append(rpc::string(body, "output"));
    svc::status(line);
}

fn progress_event(event: dap_types::Event, body: json::WireNode?) {
    var line: u8[>..] = [];
    update_progress(session().progress, event, body, line, unix::document_limit() - svc::messages.bytes.len);
    svc::status(line);
}

fn current(meta: rpc::Request) -> bool {
    if meta.id == 0 { return false; }
    let leaves = meta.command == dap_types::Command.Disconnect;
    if session().stage == Stage.Ending && !leaves && meta.command != dap_types::Command.Terminate { return false; }
    if session().disconnecting && !leaves { return false; }
    if meta.generation == 0 || meta.command == dap_types::Command.SetBreakpoints { return true; }
    meta.generation == request_generation(meta.command)
}

// Replies that commands::dap::dap_callback decodes. Their errors have no
// prefix, and reach the user also after the target has moved on.
fn callback(meta: rpc::Request) -> bool {
    match meta.command {
        Restart => true, Terminate => true, SetExceptionBreakpoints => true,
        Threads => meta.purpose != rpc::Purpose.Refresh,
        _ => false,
    }
}

// Requests to start or to resume accept any body.
fn decoded(command: dap_types::Command) -> bool {
    match command {
        Launch => false, Attach => false, Pause => false, ConfigurationDone => false, Disconnect => false,
        _ => !resumes(command),
    }
}

fn failure_prefix(meta: rpc::Request) -> const u8[:] {
    match meta.command {
        ConfigurationDone => "Debugger configuration failed: ",
        Launch => "Failed to start debugging session: ",
        Attach => "Failed to start debugging session: ",
        StackTrace => "Failed to get stack frames: ",
        Scopes => "Failed to get scopes: ",
        Threads => if callback(meta) { "" } else { "Failed to get threads: " },
        Pause => "Failed to pause: ",
        Evaluate => "'debug-eval': ",
        Disconnect => "Cannot disconnect debugger upon terminated event receival ",
        _ => if resumes(meta.command) { "Failed to resume debugger: " } else { "" },
    }
}

// The Debug form of helix_dap::Error.
fn debug_error(out: u8[>..]&, meta: rpc::Request, message: const u8[:]) {
    if message == STREAM_CLOSED { out.append("StreamClosed"); }
    else if starts_with(message, "request ") { format(out, "Timeout(", meta.id, ")"); }
    else { format(out, "Other(", message, ")"); }
}

fn dispatch_error(meta: rpc::Request, message: const u8[:]) {
    if !current(meta) && !(callback(meta) && meta.id > 0 && commandable()) { return; }
    var line: u8[>..] = [];
    line.append(failure_prefix(meta));
    match meta.command {
        SetBreakpoints => { receive_breakpoints(meta, null, message); return; },
        Initialize => { fail_startup(message); return; },
        // A failed variables request leaves the scope header in place.
        // Other responses in the same four-request window still contribute.
        Variables => { receive_variables(null, meta.subject); return; },
        ConfigurationDone => { if !active() { return; } line.append(message); },
        Disconnect => {
            if session().manual_termination { reset(); return; }
            debug_error(line, meta, message);
            session().disconnecting = false;
        },
        _ => { line.append(message); },
    }
    svc::status(line, event::Severity.Error);
    if launches(meta.command) {
        answer_parent(false, message);
        reset();
    } else if resumes(meta.command) && session().stage == Stage.Resuming { session().stage = Stage.Paused; }
}

fn dispatch_response(meta: rpc::Request, body: json::WireNode?) {
    if !current(meta) { return; }
    // Decode the entire typed reply before changing state. Stale replies
    // have already been discarded. Breakpoints check their source revision
    // separately.
    if decoded(meta.command) {
        let tag, optional = dap_wire::response_type(meta.command);
        if !dap_wire::decode(tag, body, optional) {
            var error: u8[>..] = [];
            if !callback(meta) { error.append("failed to parse: "); }
            let nothing = json::WireNode { .. };
            let _ = dap_wire::explain(tag, if body { body } else { nothing }, error, optional);
            dispatch_error(meta, error);
            return;
        }
    }
    match meta.command {
        Initialize => { initialized(body); },
        Launch => { answer_parent(true, ""); },
        Attach => { answer_parent(true, ""); },
        SetBreakpoints => { receive_breakpoints(meta, body); },
        ConfigurationDone => { session().configured_notice = true; },
        Threads => { receive_threads(body, meta.purpose); },
        StackTrace => { receive_stack(body, meta.subject); },
        Scopes => { receive_scopes(body); },
        Variables => { receive_variables(body, meta.subject); },
        Evaluate => { if active() { svc::status(rpc::string(body, "result")); } },
        Restart => { svc::status("Debugging session restarted"); },
        Terminate => {
            session().detached = true;
            event::request_redraw(svc::redraw);
        },
        Disconnect => { disconnected(); },
        _ => { if resumes(meta.command) { resume(); } },
    }
}

fn disconnected() {
    // helix-view forgets the launch request before it reads the adapter's
    // restart data, so an adapter cannot relaunch through this event. The
    // session goes on.
    if session().restart_requested && !session().manual_termination {
        svc::status("No starting request found, to be used in restarting the debugging session.", event::Severity.Error);
        session().disconnecting = false;
        return;
    }
    if !session().manual_termination { svc::status("Terminated debugging session and disconnected debugger."); }
    finish_session();
}

// The commands that still wait for an answer learn that none will come, and
// the events that arrived behind the terminated event are handled.
fn finish_session() {
    var lost = false;
    for meta in rpc::pending(wire()) { if callback(meta) { lost = true; } }
    var bytes: u8[>..] = [];
    var rows: Field[>..] = [];
    take_postponed(bytes, rows);
    reset();
    for row in rows { dispatch_late(field(bytes, row)); }
    if lost { svc::status(STREAM_CLOSED, event::Severity.Error); }
}

fn dispatch_late(bytes: const u8[:]) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(bytes, parsed, decoded);
    json::order_objects(parsed);
    if payload(root) == Payload.Event { receive_event(root); }
}

fn dispatch(bytes: const u8[:]) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(bytes, parsed, decoded);
    let kind = if err.len > 0 { Payload.Invalid } else { payload(root) };
    if kind == Payload.Invalid { wire().failed = true; return; }
    // The adapter payload contains serde_json values. In a body with
    // repeated keys, the last value is the one the typed decoder sees.
    json::order_objects(parsed);
    if session().disconnecting && kind != Payload.Response {
        let row = store(session().postponed, bytes);
        svc_pool::push(field_pool, session().postponed_rows, row);
        return;
    }
    match kind {
        Response => {
            let meta = rpc::take_request(wire(), rpc::integer(root, "request_seq"));
            if rpc::boolean(root, "success") { dispatch_response(meta, json::member(root, "body")); }
            else {
                var error: u8[>..] = [];
                failure_text(json::member(root, "body"), error);
                dispatch_error(meta, error);
            }
        },
        Event => { receive_event(root); },
        Request => {
            let command, known = named(dap_types::COMMANDS, rpc::string(root, "command"));
            if known && command == dap_types::Command.StartDebugging { start_child(root); }
            else if known && command == dap_types::Command.RunInTerminal { run_terminal(wire(), root); }
            else { let _ = reply(wire(), root, false, "Unhandled"); }
        },
        Invalid => {},
    }
}

fn take_postponed(bytes: u8[>..]&, rows: Field[>..]&) {
    bytes.append(svc_pool::bytes(session().postponed));
    rows.append(svc_pool::view(field_pool, session().postponed_rows));
    svc_pool::release(svc_pool::byte_pool, session().postponed);
    svc_pool::release(field_pool, session().postponed_rows);
}

fn replay_postponed() {
    if session().disconnecting || session().postponed_rows.len == 0 { return; }
    var bytes: u8[>..] = [];
    var rows: Field[>..] = [];
    take_postponed(bytes, rows);
    for row in rows { if running() { dispatch(field(bytes, row)); } }
}

fn fail_pending(reason: const u8[:]) {
    while running() && wire().pending.len > 0 {
        let lost = rpc::take_request(wire(), rpc::pending(wire())[0].id);
        dispatch_error(lost, reason);
    }
}

// The fork doesn't notice that an adapter ends. The session stays as it is,
// and its requests fail. An ending session and one that the editor no longer
// shows have nothing left to do.
fn lose_adapter() {
    if session().stage == Stage.Initializing { fail_startup(STREAM_CLOSED); return; }
    fail_pending(STREAM_CLOSED);
    if !running() { return; }
    replay_postponed();
    if !running() { return; }
    if !active() || session().parent >= 0 || session().manual_termination { reset(); return; }
    rpc::abandon(wire());
}

fn poll() {
    poll_terminals();
    // A reverse startDebugging request can grow the adapter list.
    for i in adapters.len {
        if adapters[i].state.stage == Stage.Offline { continue; }
        bind_adapter(i);
        poll_adapter();
    }
    bind_adapter(active_adapter);
}

fn watch_adapters(w: unix::Wakeups&) {
    for &adapter in adapters { rpc::watch(adapter.transport, !svc::busy(), w); }
}

fn poll_adapter() {
    if !running() { return; }
    if session().launcher > 0 {
        var log: u8[>..] = [];
        let launcher = session().launcher;
        let _ = proc::receive(launcher, log);
        // A launcher can redirect output before listening, or exit while
        // another process still holds a copy of the output descriptor.
        if proc::alive(launcher) {
            let code = unix::hx_wait(proc::children[launcher - 1].pid, unix::WAIT_SIGNAL);
            if code >= 0 || code == -10 {
                proc::release(launcher);
                session().launcher = 0;
                if session().stage == Stage.Connecting {
                    var error: u8[>..] = [];
                    error.append("Debug adapter exited before accepting a connection");
                    if code >= 0 { error.append(": "); exit_status(error, code); }
                    fail_startup(error);
                    return;
                }
            }
        }
    }
    if session().stage == Stage.Connecting { try_connect(); return; }
    if wire().gone {
        if active() { fail_pending(CHANNEL_CLOSED); } else { reset(); }
        return;
    }
    replay_postponed();
    if !running() { return; }
    let expired = rpc::expire(wire(), rpc::now(), false);
    if expired.id > 0 {
        var message: u8[>..] = [];
        format(message, "request ", expired.id, " timed out");
        dispatch_error(expired, message);
        if !running() { return; }
    }
    let _ = rpc::flush(wire());
    var body: u8[>..] = [];
    for _ in 32 {
        if !running() || svc::busy() || !rpc::receive(wire(), body) { break; }
        dispatch(body);
    }
    if !running() { return; }
    if session().configured_notice {
        session().configured_notice = false;
        if active() && session().stage != Stage.Ending { svc::status("Debugged application started"); }
    }
    if wire().failed || wire().eof { lose_adapter(); }
    else if rpc::queued(wire()) { let _ = rpc::flush(wire()); }
}
