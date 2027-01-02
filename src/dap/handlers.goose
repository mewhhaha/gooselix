// helix-view/src/handlers/dap.rs
namespace dap;

import dap.stack;

namespace msg = dap_types;

// Once a session has ended, only these events have something left to report.
fn outlives_session(name: const u8[:]) -> bool {
    name == msg::Output || name == msg::Breakpoint || name == msg::Exited
}

fn dispatch_event(name: const u8[:], body: json::WireNode?) {
    if session().stage == Stage.Ending || (!running() && !outlives_session(name)) { return; }
    let tag, optional = dap_wire::event_type(name);
    if !dap_wire::decode(tag, body, optional) { return; }
    if name == msg::Initialized {
        activate(current_adapter);
        svc::status("Debugger initialized...");
        configure_breakpoints();
    } else if name == msg::Stopped {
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
    } else if name == msg::Continued {
        let thread = rpc::integer(body, "threadId");
        let all, specified = json::as_bool(json::member(body, "allThreadsContinued"));
        remember_thread(thread, RUNNING);
        forget_stack(thread);
        if !specified || all || selected_thread(thread) { resume(); }
    } else if name == msg::Thread {
        let thread = rpc::integer(body, "threadId");
        let reason = rpc::string(body, "reason");
        var message: u8[>..] = [];
        format(message, "Thread ", thread, ": ", reason);
        svc::status(message);
        if reason == "exited" {
            forget_stack(thread);
            if selected_thread(thread) { resume(); }
        }
    } else if name == msg::Output {
        let category, present = json::as_string(json::member(body, "category"));
        if category != "telemetry" {
            var line: u8[>..] = [];
            if present { format(line, "Debug (", category, "): "); }
            else { line.append("Debug: "); }
            line.append(rpc::string(body, "output"));
            svc::status(line);
        }
    } else if name == msg::ProgressStart || name == msg::ProgressUpdate || name == msg::ProgressEnd {
        var line: u8[>..] = [];
        update_progress(session().progress, name, body, line, unix::document_limit()-svc::messages.bytes.len);
        svc::status(line);
    } else if name == msg::Capabilities {
        capabilities(json::member(body, "capabilities"));
    } else if name == msg::Breakpoint {
        breakpoint_event(body);
    } else if name == msg::Exited {
        if running() { resume(); }
        let code, _ = json::as_u64(json::member(body, "exitCode"));
        if code != 0 {
            var message: u8[>..] = [];
            format(message, "Debuggee failed to exit successfully (exit code: ", code, ").");
            svc::status(message, event::Severity.Error);
        }
    } else if name == msg::Terminated {
        reset_session_requests();
        session().disconnecting = true;
        let arg .= json::member(body, "restart");
        let value, boolean = json::as_bool(arg);
        session().restart_requested = rpc::nonnull(arg) && (!boolean || value);
        let _ = request(wire(), msg::Disconnect, if value { "{\"restart\":true}" } else { "{\"restart\":false}" });
    }
}

fn current(meta: rpc::Request) -> bool {
    if meta.id == 0 { return false; }
    if session().stage == Stage.Ending && meta.method != msg::Disconnect && meta.method != msg::Terminate {
        return false;
    }
    if session().disconnecting && meta.method != msg::Disconnect { return false; }
    if meta.generation == 0 || meta.method == msg::SetBreakpoints { return true; }
    meta.generation == request_generation(meta.method)
}

// Replies that commands::dap::dap_callback decodes. Their errors have no
// prefix, and reach the user also after the target has moved on.
fn callback(meta: rpc::Request) -> bool {
    let method = meta.method[..];
    method == msg::Restart || method == msg::Terminate || method == msg::SetExceptionBreakpoints ||
        (method == msg::Threads && meta.context != 3)
}

fn decoded(method: const u8[:]) -> bool {
    !resumes(method) && method != msg::Launch && method != msg::Attach && method != msg::Pause &&
        method != msg::ConfigurationDone && method != msg::Disconnect
}

fn failure_prefix(meta: rpc::Request) -> const u8[:] {
    let method = meta.method[..];
    if method == msg::ConfigurationDone { return "Debugger configuration failed: "; }
    if method == msg::Launch || method == msg::Attach { return "Failed to start debugging session: "; }
    if method == msg::StackTrace { return "Failed to get stack frames: "; }
    if method == msg::Scopes { return "Failed to get scopes: "; }
    if callback(meta) { return ""; }
    if method == msg::Threads { return "Failed to get threads: "; }
    if method == msg::Pause { return "Failed to pause: "; }
    if method == msg::Evaluate { return "'debug-eval': "; }
    if method == msg::Disconnect { return "Cannot disconnect debugger upon terminated event receival "; }
    if resumes(method) { return "Failed to resume debugger: "; }
    ""
}

// The Debug form of helix_dap::Error.
fn debug_error(out: u8[>..]&, meta: rpc::Request, message: const u8[:]) {
    if message == STREAM_CLOSED { out.append("StreamClosed"); }
    else if starts_with(message, "request ") { format(out, "Timeout(", meta.id, ")"); }
    else { format(out, "Other(", message, ")"); }
}

fn dispatch_error(meta: rpc::Request, message: const u8[:]) {
    if !current(meta) && !(callback(meta) && meta.id > 0 && commandable()) { return; }
    if meta.method == msg::SetBreakpoints { receive_breakpoints(meta, null, message); return; }
    if meta.method == msg::Initialize { fail_startup(message); return; }
    // A failed variables request leaves the scope header in place.
    // Other responses in the same four-request window still contribute.
    if meta.method == msg::Variables && meta.context >= 0 {
        receive_variables(null, meta.context);
        return;
    }
    if meta.method == msg::ConfigurationDone && !active() { return; }
    if meta.method == msg::Disconnect && session().manual_termination { reset(); return; }
    var line: u8[>..] = [];
    line.append(failure_prefix(meta));
    if meta.method == msg::Disconnect { debug_error(line, meta, message); } else { line.append(message); }
    svc::status(line, event::Severity.Error);
    if meta.method == msg::Launch || meta.method == msg::Attach {
        answer_parent(false, message);
        reset();
    } else if meta.method == msg::Disconnect { session().disconnecting = false; }
    else if resumes(meta.method) && session().stage == Stage.Resuming { session().stage = Stage.Paused; }
}

fn dispatch_response(meta: rpc::Request, body: json::WireNode?) {
    if !current(meta) { return; }
    let method = meta.method;
    // Decode the entire typed reply before changing state. Stale replies
    // have already been discarded. Breakpoints check their source revision
    // separately, and requests to start or to resume accept any body.
    if decoded(method) {
        let tag, optional = dap_wire::response_type(method);
        if !dap_wire::decode(tag, body, optional) {
            var error: u8[>..] = [];
            if !callback(meta) { error.append("failed to parse: "); }
            let nothing = json::WireNode { .. };
            let _ = dap_wire::explain(tag, if body { body } else { nothing }, error, optional);
            dispatch_error(meta, error);
            return;
        }
    }
    if method == msg::Initialize { initialized(body); }
    else if method == msg::Launch || method == msg::Attach { answer_parent(true, ""); }
    else if method == msg::SetBreakpoints { receive_breakpoints(meta, body); }
    else if method == msg::ConfigurationDone { session().configured_notice = true; }
    else if method == msg::Threads { receive_threads(body, meta.context); }
    else if method == msg::StackTrace { receive_stack(body, meta.context); }
    else if method == msg::Scopes { receive_scopes(body); }
    else if method == msg::Variables { receive_variables(body, meta.context); }
    else if method == msg::Evaluate && active() { svc::status(rpc::string(body, "result")); }
    else if resumes(method) { resume(); }
    else if method == msg::Restart { svc::status("Debugging session restarted"); }
    else if method == msg::Terminate {
        session().detached = true;
        event::request_redraw(svc::redraw);
    } else if method == msg::Disconnect {
        // helix-view forgets the launch request before it reads the adapter's
        // restart data, so an adapter cannot relaunch through this event. The
        // session goes on.
        if session().restart_requested && !session().manual_termination {
            svc::status("No starting request found, to be used in restarting the debugging session.",
                        event::Severity.Error);
            session().disconnecting = false;
            return;
        }
        if !session().manual_termination {
            svc::status("Terminated debugging session and disconnected debugger.");
        }
        finish_session();
    }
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
    if rpc::string(root, "type") == "event" {
        dispatch_event(rpc::string(root, "event"), json::member(root, "body"));
    }
}

fn dispatch(bytes: const u8[:]) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(bytes, parsed, decoded);
    if err.len > 0 || !valid_payload(root) { wire().failed = true; return; }
    // The adapter payload contains serde_json values. In a body with
    // repeated keys, the last value is the one the typed decoder sees.
    json::order_objects(parsed);
    let kind = rpc::string(root, "type");
    if session().disconnecting && kind != "response" {
        let row = store(session().postponed, bytes);
        svc_pool::push(field_pool, session().postponed_rows, row);
        return;
    }
    if kind == "response" {
        let meta = rpc::take_request(wire(), rpc::integer(root, "request_seq"));
        if rpc::boolean(root, "success") { dispatch_response(meta, json::member(root, "body")); }
        else {
            var error: u8[>..] = [];
            failure_text(json::member(root, "body"), error);
            dispatch_error(meta, error);
        }
    } else if kind == "event" {
        dispatch_event(rpc::string(root, "event"), json::member(root, "body"));
    } else if kind == "request" {
        if rpc::string(root, "command") == msg::StartDebugging { start_child(root); }
        else if rpc::string(root, "command") == msg::RunInTerminal { run_terminal(wire(), root); }
        else { let _ = reply(wire(), root, false, "Unhandled"); }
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
