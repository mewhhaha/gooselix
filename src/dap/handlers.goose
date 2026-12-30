// helix-view/src/handlers/dap.rs
namespace dap;

import dap.stack;

namespace msg = dap_types;

fn dispatch_event(name: const u8[:], body: json::WireNode?) {
    if session().stage == Stage.Ending { return; }
    let tag,optional = dap_wire::event_type(name);
    if !dap_wire::decode(tag,body,optional) { return; }
    if name == msg::Initialized {
        activate(current_adapter);
        svc::status("Debugger initialized...");
        configure_breakpoints();
    } else if name == msg::Stopped {
        let thread,present = json::as_i64(json::member(body,"threadId"));
        let all,_ = json::as_bool(json::member(body,"allThreadsStopped"));
        let reason = rpc::string(body,"reason");
        var message: u8[>..] = [];
        if present { format(message, "Thread ", thread); }
        else { message.append("Target"); }
        format(message, " stopped because of ", reason);
        let description,has_description = json::as_string(json::member(body,"description"));
        let text,has_text = json::as_string(json::member(body,"text"));
        if has_description { format(message," ",description); }
        if has_text { format(message," ",text); }
        if all { message.append(" (all threads stopped)"); }
        svc::status(message);
        begin_stop(thread,all,reason,present);
    } else if name == msg::Continued {
        let thread = rpc::integer(body,"threadId");
        let all,specified = json::as_bool(json::member(body,"allThreadsContinued"));
        remember_thread(thread,RUNNING);
        forget_stack(thread);
        if !specified || all || selected_thread(thread) { resume(); }
    } else if name == msg::Thread {
        let thread = rpc::integer(body,"threadId");
        let reason = rpc::string(body,"reason");
        var message: u8[>..] = [];
        format(message, "Thread ", thread, ": ", reason);
        svc::status(message);
        if reason == "exited" {
            forget_stack(thread);
            if selected_thread(thread) { resume(); }
        }
    } else if name == msg::Output {
        let category,present = json::as_string(json::member(body,"category"));
        if category != "telemetry" {
            var line: u8[>..] = [];
            if present { format(line, "Debug (", category, "): "); }
            else { line.append("Debug: "); }
            line.append(rpc::string(body,"output"));
            svc::status(line);
        }
    } else if name == msg::ProgressStart || name == msg::ProgressUpdate || name == msg::ProgressEnd {
        var line: u8[>..] = [];
        update_progress(session().progress,name,body,line,unix::document_limit()-svc::messages.bytes.len);
        svc::status(line);
    } else if name == msg::Capabilities {
        capabilities(json::member(body, "capabilities"));
    } else if name == msg::Breakpoint && active() {
        breakpoint_event(body);
    } else if name == msg::Exited {
        resume();
        let code,_ = json::as_u64(json::member(body,"exitCode"));
        if code != 0 {
            var message: u8[>..] = [];
            format(message, "Debuggee failed to exit successfully (exit code: ", code, ").");
            svc::status(message, event::Severity.Error);
        }
    } else if name == msg::Terminated {
        session().stage = Stage.Ending;
        session().configured_notice = false;
        invalidate_stop();
        let arg .= json::member(body, "restart");
        let value, boolean = json::as_bool(arg);
        if rpc::nonnull(arg) && (!boolean || value) {
            var params: u8[>..] = [];
            rpc::value(params, arg);
            svc_pool::set(session().relaunch, params);
        }
        let _ = request(wire(), msg::Disconnect, if value { "{\"restart\":true}" } else { "{\"restart\":false}" });
    }
}

fn current(meta: rpc::Request) -> bool {
    if meta.id == 0 { return false; }
    if session().stage == Stage.Ending && meta.method != msg::Disconnect && meta.method != msg::Terminate {
        return false;
    }
    if meta.generation == 0 || meta.method == msg::SetBreakpoints { return true; }
    meta.generation == request_generation(meta.method)
}

fn dispatch_error(meta: rpc::Request, message: const u8[:]) {
    if !current(meta) { return; }
    if meta.method == msg::SetBreakpoints { receive_breakpoints(meta, null, message); return; }
    if meta.method == msg::Initialize { fail_startup(message); return; }
    // A failed variables request leaves the scope header in place.
    // Other responses in the same four-request window still contribute.
    if meta.method == msg::Variables && meta.context >= 0 {
        receive_variables(null,meta.context);
        return;
    }
    var line: u8[>..] = [];
    if meta.method == msg::ConfigurationDone {
        if !active() { return; }
        format(line, "Debugger configuration failed: ", message);
    } else if meta.method == msg::Launch || meta.method == msg::Attach {
        format(line, "Failed to start debugging session: ", message);
    } else if meta.method == msg::StackTrace { format(line, "Failed to get stack frames: ", message); }
    else if meta.method == msg::Scopes { format(line, "Failed to get scopes: ", message); }
    else if meta.method == msg::Threads { format(line, "Failed to get threads: ", message); }
    else if meta.method == msg::Pause { format(line, "Failed to pause: ", message); }
    else if resumes(meta.method) && meta.method != msg::Restart {
        format(line, "Failed to resume debugger: ", message);
    } else { format(line, "Debug adapter ", meta.method, ": ", message); }
    svc::status(line, event::Severity.Error);
    if meta.method == msg::Launch || meta.method == msg::Attach || meta.method == msg::Disconnect {
        answer_parent(false, message);
        reset();
    } else if meta.method == msg::Terminate {
        session().stage = session().before_terminate;
        session().manual_termination = false;
    } else if resumes(meta.method) && session().stage == Stage.Resuming { session().stage = Stage.Paused; }
}

fn dispatch_response(meta: rpc::Request, body: json::WireNode?) {
    if !current(meta) { return; }
    let method = meta.method;
    // Decode the entire typed reply before changing state. Stale replies
    // have already been discarded. Breakpoints check their source revision
    // separately, and resume requests accept arbitrary successful bodies.
    if method == msg::Initialize || method == msg::StackTrace || method == msg::Threads ||
       method == msg::Scopes || method == msg::Variables || method == msg::Evaluate {
        let tag,optional = dap_wire::response_type(method);
        if !dap_wire::decode(tag,body,optional) { dispatch_error(meta,"invalid response"); return; }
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
    else if resumes(method) {
        resume();
        if method == msg::Restart { svc::status("Debugging session restarted"); }
    } else if method == msg::Terminate {
        let _ = request(wire(), msg::Disconnect, "");
    } else if method == msg::Disconnect {
        if session().relaunch.len > 0 {
            clear_stack();
            session().has_thread = false;
            reset_threads(current_adapter,session().thread_states);
            session().pending_configuration = 0;
            svc_pool::release(sync_pool, session().sync);
            svc_pool::release(svc_pool::byte_pool, session().params);
            svc_pool::add(session().params, svc_pool::bytes(session().relaunch));
            svc_pool::release(svc_pool::byte_pool, session().relaunch);
            session().stage = Stage.Launching;
            let command = if svc_pool::bytes(session().request) == msg::Attach { msg::Attach } else { msg::Launch };
            let _ = request(wire(), command, svc_pool::bytes(session().params));
        } else {
            if !session().manual_termination { svc::status("Terminated debugging session and disconnected debugger."); }
            reset();
        }
    }
}

fn dispatch(bytes: const u8[:]) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(bytes, parsed, decoded);
    if err.len > 0 { svc::status("Invalid debug adapter message", event::Severity.Warning); return; }
    // The adapter payload contains serde_json values. In a body with
    // repeated keys, the last value is the one the typed decoder sees.
    json::order_objects(parsed);
    let kind = rpc::string(root, "type");
    if kind == "response" {
        let meta = rpc::take_request(wire(), rpc::integer(root, "request_seq"));
        if rpc::boolean(root, "success") { dispatch_response(meta, json::member(root, "body")); }
        else {
            let error = rpc::string(root, "message");
            dispatch_error(meta, if error.len > 0 { error } else { "DAP request failed" });
        }
    } else if kind == "event" {
        dispatch_event(rpc::string(root, "event"), json::member(root, "body"));
    } else if kind == "request" {
        if rpc::string(root, "command") == msg::StartDebugging { start_child(root); }
        else if rpc::string(root, "command") == msg::RunInTerminal { run_terminal(wire(), root, svc_pool::bytes(session().cwd)); }
        else { let _ = reply(wire(), root, false, "Unsupported client request"); }
    }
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
            let code = unix::hx_wait(proc::children[launcher - 1].pid, 0);
            if code >= 0 || code == -10 {
                proc::release(launcher);
                session().launcher = 0;
                if session().stage == Stage.Connecting {
                    var error: u8[>..] = [];
                    error.append("Debug adapter exited before accepting a connection");
                    if code >= 0 { format(error, ": exit status: ", code); }
                    fail_startup(error);
                    return;
                }
            }
        }
    }
    if session().stage == Stage.Connecting { try_connect(); return; }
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
    if wire().failed || wire().eof {
        if session().stage == Stage.Initializing {
            fail_startup("server closed the stream");
            return;
        }
        if !session().manual_termination {
            svc::status(if session().stage == Stage.Ending { "Terminated debugging session and disconnected debugger." }
                        else { "Debug adapter disconnected" });
        }
        reset();
    } else if rpc::queued(wire()) { let _ = rpc::flush(wire()); }
}
