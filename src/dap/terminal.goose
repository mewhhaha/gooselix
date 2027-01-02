// helix-view/src/handlers/dap.rs. An external terminal is optional. Only
// launch the user's configured executable, never a shell from an adapter.
namespace dap;

import dap.transport;
import stdx.string_list;
import platform.process;
import platform.linux;

root struct TerminalCommand {
    command: u8[>..] = [],
    args: u8[>..] = [],
}
var terminal = TerminalCommand {};
var terminals: i64[>..] = [];

fn terminal(command: const u8[:], arguments: const u8[:]) {
    terminal.command.clear();
    terminal.command.append(command);
    terminal.args.clear();
    terminal.args.append(arguments);
    if arguments.len > 0 && arguments[arguments.len - 1] != 0 { terminal.args.push(0); }
}

fn terminal_available() -> bool { terminal.command.len > 0 }

fn refuse_terminal(t: rpc::Transport&, message: json::WireNode?, reason: const u8[:]) {
    svc::status(reason, event::Severity.Error);
    let _ = reply(t, message, false, reason);
}

fn refuse_arguments(t: rpc::Transport&, message: json::WireNode?, tag: dap_wire::Tag) {
    var reason: u8[>..] = [];
    reason.append("failed to parse: ");
    let args .= json::member(message, "arguments");
    if args { let _ = dap_wire::explain(tag, args, reason); }
    else {
        // Absent arguments parse like null.
        let nothing = json::WireNode { .. };
        let _ = dap_wire::explain(tag, nothing, reason);
    }
    let _ = reply(t, message, false, reason);
}

// The terminal inherits the editor's directory and environment. Like the
// fork, ignore the directory and the variables that the adapter asks for.
fn run_terminal(t: rpc::Transport&, message: json::WireNode?) {
    let input .= json::member(message, "arguments");
    if !dap_wire::decode(dap_wire::Tag.RunInTerminalArguments, input) {
        refuse_arguments(t, message, dap_wire::Tag.RunInTerminalArguments);
        return;
    }
    if !terminal_available() {
        refuse_terminal(t, message, "No external terminal defined");
        return;
    }
    var arguments: u8[>..] = [];
    arguments.append(terminal.args);
    var valid = string_list::usable(terminal.args);
    var item .= rpc::first(json::member(input, "args"));
    while item {
        let value = rpc::text(item);
        if contains(value, 0) { valid = false; }
        arguments.append(value);
        arguments.push(0);
        item .= item.next;
    }
    let handle = if valid { proc::spawn(terminal.command, arguments, svc::buffer.cwd) } else { -22 };
    var result: u8[>..] = [];
    if handle <= 0 {
        result.append("Error starting external terminal: ");
        if valid { format(result, system_error(handle), " (os error ", -handle, ")"); }
        else { result.append("nul byte found in provided data"); }
        refuse_terminal(t, message, result);
        return;
    }
    terminals.push(handle);
    format(result, "{\"processId\":", proc::children[handle - 1].pid, "}");
    let _ = reply(t, message, true, result);
}

// External terminal output is independent of the DAP transport. Pump and
// reap it without blocking editor input or ending the active debug session.
fn poll_terminals() {
    var count = 0;
    for handle in terminals {
        if !proc::alive(handle) { continue; }
        var output: u8[>..] = [];
        let _ = proc::receive(handle, output);
        if unix::hx_wait(proc::children[handle - 1].pid, 0) != -11 {
            proc::release(handle);
        } else {
            terminals[count] = handle;
            count++;
        }
    }
    terminals.pop_n(terminals.len - count);
}

fn release_terminals() {
    poll_terminals();
    for handle in terminals { if proc::alive(handle) { proc::release(handle); } }
    terminals.clear();
}
