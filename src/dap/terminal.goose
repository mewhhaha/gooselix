// helix-view/src/handlers/dap.rs. An external terminal is optional. Only
// launch the user's configured executable, never a shell from an adapter.
namespace dap;

import dap.transport;
import stdx.string_list;
import platform.process;
import platform.linux;

var terminal_command: u8[>..] = [];
var terminal_args: u8[>..] = [];
var terminals: i64[>..] = [];

fn terminal(command: const u8[:], arguments: const u8[:]) {
    terminal_command.clear();
    terminal_args.clear();
    if command.len == 0 || !string_list::usable(arguments) || !proc::which(command, terminal_command) { return; }
    terminal_args.append(arguments);
    if arguments.len > 0 && arguments[arguments.len - 1] != 0 { terminal_args.push(0); }
}

fn terminal_available() -> bool { terminal_command.len > 0 }

fn run_terminal(t: rpc::Transport&, message: json::WireNode?, directory: const u8[:]) {
    if !terminal_available() {
        let _ = reply(t, message, false, "No external terminal defined");
        return;
    }
    let input .= json::member(message, "arguments");
    let args .= json::member(input, "args");
    var item .= rpc::first(args);
    if !rpc::array(args) || item == null || rpc::boolean(input, "argsCanBeInterpretedByShell") {
        let _ = reply(t, message, false, "Expected literal terminal arguments");
        return;
    }
    var arguments: u8[>..] = [];
    arguments.append(terminal_args);
    while item {
        let value, valid = json::as_string(item);
        if !valid || find(value, "\x00") >= 0 {
            let _ = reply(t, message, false, "Invalid terminal argument");
            return;
        }
        arguments.append(value);
        arguments.push(0);
        item .= item.next;
    }
    let requested = rpc::string(input, "cwd");
    let cwd = if starts_with(requested, "/") && find(requested, "\x00") < 0 { requested } else { directory };
    let handle = proc::spawn(terminal_command, arguments, cwd);
    if handle <= 0 {
        let _ = reply(t, message, false, "Error starting external terminal");
        return;
    }
    terminals.push(handle);
    var result: u8[>..] = [];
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
