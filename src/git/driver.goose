// External filter drivers of gix-filter 0.32: one command for each file
// or one long-running process that speaks Git's packet protocol. See
// LICENSE-gitoxide.
namespace git;

import std;
import git.config;
import git.glob;
import git.files;
import git.filter;
import git.hash;
import git.store;
import platform.linux;
import platform.process;
import platform.worker;
import stdx.path;

struct Driver { name: Span, clean: Span, smudge: Span, process: Span, required: bool }

// A running process and the operations it accepts.
struct FilterClient { handle: i64, command: Span, clean: bool = false, smudge: bool = false }

// Unread is a failure that gix notices while it reads the output.
enum Applied { Unused, Done, Failed, Unread }

let PACKET_DATA = 65516;

// The settings and programs of one repository.
root struct Filters {
    options: FilterOptions = FilterOptions {},
    id_size: i64 = 20,
    // The names and commands in list.
    text: u8[>..] = [],
    list: Driver[>..] = [],
    clients: FilterClient[>..] = [],
    // GIT_DIR and the other variables that commands expect.
    variables: u8[>..] = [],
    // Unread output of the process in use.
    input: u8[>..] = [],
    at: i64 = 0,
    // The last status that it reported.
    status: u8[>..] = [],
}

let NO_COMMAND: Span = Span { start: 0, end: -1 };

fn driver_value(d: Filters&, c: const Config&, s: ConfigSection, key: const u8[:]) -> Span {
    let value, ok = section_value(c, s, key);
    if !ok { return NO_COMMAND; }
    let start = d.text.len;
    d.text.append(value);
    Span { start: start, end: d.text.len }
}

fn add_variable(d: Filters&, name: const u8[:], value: const u8[:]) {
    if name.len > 0 { format(d.variables, name, "=", value, "\0"); }
}

fn load_drivers(d: Filters&, repo: Repo&, c: const Config&, programs: bool, error: u8[>..]&) -> bool {
    d.text.clear();
    d.list.clear();
    d.variables.clear();
    for s in c.sections {
        if !has_subsection(s) || !trusted_section(s) || !same_name(section_name(c, s), "filter") { continue; }
        let value, ok = section_value(c, s, "required");
        let required, valid = parse_boolean(value);
        if ok && !valid {
            format(error, "Could not interpret 'filter.", subsection_name(c, s), ".required' configuration");
            return false;
        }
        if !programs { continue; }
        let start = d.text.len;
        d.text.append(subsection_name(c, s));
        let name = Span { start: start, end: d.text.len };
        let clean = driver_value(d, c, s, "clean");
        let smudge = driver_value(d, c, s, "smudge");
        let process = driver_value(d, c, s, "process");
        d.list.push(Driver { name: name, clean: clean, smudge: smudge, process: process, required: required });
    }
    if d.list.len == 0 { return true; }
    add_variable(d, "GIT_DIR", repo.git_dir);
    let namespace_name, named = config_string(c, "gitoxide.core.refsNamespace");
    if named { add_variable(d, "GIT_NAMESPACE", namespace_name); }
    let replace = config_bool(c, "core.useReplaceRefs");
    if replace == Setting.On || replace == Setting.Off {
        add_variable(d, "GIT_NO_REPLACE_OBJECTS", if replace == Setting.On { "0" } else { "1" });
    }
    if repo.has_work_dir { add_variable(d, "GIT_WORK_TREE", repo.work_dir); }
    true
}

fn driver_text(d: const Filters&, span: Span) -> const u8[:] { d.text[span.start..span.end] }

// The first section with a name counts, as in gix.
fn find_driver(d: const Filters&, name: const u8[:]) -> i64 {
    for driver, i in d.list { if driver_text(d, driver.name) == name { return i; } }
    -1
}

// %f stands for the quoted path of the file.
fn driver_command(command: const u8[:], file: const u8[:], out: u8[>..]&) {
    var rest = command;
    loop {
        let at = find(rest, "%f");
        if at < 0 { break; }
        out.append(rest[..at]);
        out.push('\'');
        for c in file {
            if c == '\'' || c == '!' { format(out, "'\\", [c], "'"); } else { out.push(c); }
        }
        out.push('\'');
        rest = rest[at+2..];
    }
    out.append(rest);
}

fn shell_script(command: const u8[:]) -> bool {
    for c in command { if index("|&;<>()$`\\\"' \t\n*?[#~=%", c) >= 0 { return true; } }
    hx::valid_bytes(command) < command.len
}

fn quote_text(text: const u8[:], out: u8[>..]&) {
    out.push('"');
    for c in text {
        if c == '"' || c == '\\' { out.push('\\'); }
        if c == '\n' { out.append("\\n"); } else if c == '\t' { out.append("\\t"); } else { out.push(c); }
    }
    out.push('"');
}

// Name a command with its variables, as gix does in its messages.
fn describe_command(d: const Filters&, command: const u8[:], out: u8[>..]&) {
    for variable in split(d.variables, 0) {
        let name, value, ok = split_once(variable, '=');
        if !ok { continue; }
        format(out, name, "=");
        quote_text(value, out);
        out.push(' ');
    }
    if !shell_script(command) { quote_text(command, out); return; }
    out.append("\"/bin/sh\" \"-c\" ");
    quote_text(command, out);
    out.append(" \"sh\"");
}

// Commands start in the directory of the editor. The signal that ends a
// status task ends them as well.
fn start_driver(d: Filters&, command: const u8[:], error: u8[>..]&) -> i64 {
    var arguments: u8[>..] = [];
    if shell_script(command) { format(arguments, "-c\0", command, "\0sh\0"); }
    let program = if arguments.len > 0 { "/bin/sh" } else { command };
    let handle = proc::spawn(program, arguments, "", false, proc::Mode.Filter, d.variables);
    if handle <= 0 {
        error.append("Failed to spawn driver: ");
        describe_command(d, command, error);
    }
    handle
}

fn forget_output(d: Filters&) {
    d.input.clear();
    d.at = 0;
}

// Send all data while reading what the program writes. Diagnostics of the
// program have no place in the editor.
fn send_driver(d: Filters&, handle: i64, data: const u8[:]) -> bool {
    let c = proc::children[handle-1];
    var errors: u8[>..] = [];
    var done = false;
    var at = 0;
    while at < data.len {
        let n = unix::hx_pipe_send(data[at..], c.input);
        if n > 0 { at += n; continue; }
        if n != unix::EAGAIN && n != unix::EINTR { return false; }
        if !done {
            let got = proc::drain(c.io, d.input, unix::document_limit(), true);
            if got == unix::EFBIG { return false; }
            done = got < 0;
        }
        errors.clear();
        let silent = proc::drain(c.err, errors, unix::document_limit(), true) < 0;
        let _ = unix::hx_poll3(c.input, if done { -1 } else { c.io }, if silent { -1 } else { c.err }, 4, 1000);
    }
    true
}

// Wait for more output. Return its size, zero at the end or an error.
fn receive_driver(d: Filters&, handle: i64) -> i64 {
    let c = proc::children[handle-1];
    var errors: u8[>..] = [];
    loop {
        let n = proc::drain(c.io, d.input, unix::document_limit(), true);
        if n != 0 { return if n == -1 { 0 } else { n }; }
        errors.clear();
        let silent = proc::drain(c.err, errors, unix::document_limit(), true) < 0;
        let _ = unix::hx_poll3(c.io, if silent { -1 } else { c.err }, -1, 1, 1000);
    }
}

// What a pipe holds until its reader takes it.
let PIPE_SIZE = 65536;

// One command for one file. Its exit status matters only if the filter is
// required. It has to read input that does not fit the pipe. gix writes
// the rest before the command could have ended.
fn run_command(d: Filters&, command: const u8[:], required: bool, input: const u8[:], out: u8[>..]&, error: u8[>..]&) -> Applied {
    let handle = start_driver(d, command, error);
    if handle <= 0 { return Applied.Failed; }
    let pid = proc::children[handle-1].pid;
    forget_output(d);
    let sent = send_driver(d, handle, input) || input.len <= PIPE_SIZE;
    proc::close_input(handle);
    var status = 1;
    while sent && status > 0 { status = receive_driver(d, handle); }
    proc::release(handle);
    let code = unix::wait_child(pid, true);
    if !sent || status < 0 || (required && code != 0) {
        error.append("Driver process ");
        describe_command(d, command, error);
        error.append(" failed");
        return Applied.Unread;
    }
    if d.input.len > unix::document_limit()-out.len { let _ = too_large(error); return Applied.Failed; }
    out.append(d.input);
    Applied.Done
}

fn push_packet(out: u8[>..]&, a: const u8[:], b: const u8[:] = "") {
    let size = a.len+b.len+4;
    for shift in [12, 8, 4, 0] { out.push("0123456789abcdef"[(size >> shift)&15]); }
    out.append(a);
    out.append(b);
}

enum Packet { Broken, Flush, Data }

// The next packet of a process. Its data stays in d.input until the next call.
fn read_packet(d: Filters&, handle: i64) -> Packet, Span {
    if d.at > 65536 || d.at == d.input.len {
        let rest = d.input.len-d.at;
        d.input[..rest].move_from(d.input[d.at..]);
        d.input.pop_n(d.at);
        d.at = 0;
    }
    var size = 4;
    loop {
        if d.input.len-d.at >= 4 {
            var n = 0;
            for c in d.input[d.at..d.at+4] {
                let digit = ascii::hex_value(c);
                if digit < 0 { return Packet.Broken, Span {}; }
                n = n*16+digit;
            }
            if n == 0 { d.at += 4; return Packet.Flush, Span {}; }
            if n < 5 || n > PACKET_DATA+4 { return Packet.Broken, Span {}; }
            size = n;
            if d.input.len-d.at >= size { break; }
        }
        if receive_driver(d, handle) <= 0 { return Packet.Broken, Span {}; }
    }
    let start = d.at+4;
    d.at += size;
    return Packet.Data, Span { start: start, end: d.at };
}

// Read a line that starts with a name and compare the rest.
fn expect_line(d: Filters&, handle: i64, line: const u8[:]) -> bool {
    let kind, data = read_packet(d, handle);
    kind == Packet.Data && trim_end(d.input[data.start..data.end]) == line
}

fn handshake(d: Filters&, client: FilterClient&) -> bool {
    var hello: u8[>..] = [];
    push_packet(hello, "git-filter-client");
    push_packet(hello, "version=2");
    hello.append("0000");
    let h = client.handle;
    if !send_driver(d, h, hello) || !expect_line(d, h, "git-filter-server") || !expect_line(d, h, "version=2") { return false; }
    let end, _unused = read_packet(d, h);
    if end != Packet.Flush { return false; }
    hello.clear();
    for name in ["clean", "smudge", "delay"] { push_packet(hello, "capability=", name); }
    hello.append("0000");
    if !send_driver(d, h, hello) { return false; }
    loop {
        let kind, data = read_packet(d, h);
        if kind != Packet.Data { return kind == Packet.Flush; }
        let line = d.input[data.start..data.end];
        if !starts_with(line, "capability=") { continue; }
        let name = trim_end(line[11..]);
        if name == "clean" { client.clean = true; }
        else if name == "smudge" { client.smudge = true; }
        else if name != "delay" { return false; }
    }
}

fn forget_client(d: Filters&, i: i64) {
    let pid = proc::children[d.clients[i].handle-1].pid;
    proc::release(d.clients[i].handle);
    let _ = unix::hx_stop(pid, 1);
    let _ = unix::wait_child(pid, true);
    d.clients[i] = d.clients[d.clients.len-1];
    let _ = d.clients.pop();
}

// Closing their input asks the processes to exit. As in gix, nothing waits for that.
fn close_drivers(d: Filters&) {
    for client in d.clients { proc::release(client.handle); }
    d.clients.clear();
}

fn driver_client(d: Filters&, command: Span, error: u8[>..]&) -> i64 {
    for client, i in d.clients { if driver_text(d, client.command) == driver_text(d, command) { return i; } }
    var text: u8[>..] = [];
    text.append(driver_text(d, command));
    var client = FilterClient { handle: start_driver(d, text, error), command: command };
    if client.handle <= 0 { return -1; }
    forget_output(d);
    let ready = handshake(d, client);
    d.clients.push(client);
    if ready { return d.clients.len-1; }
    forget_client(d, d.clients.len-1);
    error.append("Process handshake with command ");
    describe_command(d, text, error);
    error.append(" failed");
    -1
}

enum Status { Broken, Success, Abort, Error, Other }

// The last status line wins and its text stays in d.status. No line at all
// leaves the last status as it was.
fn read_status(d: Filters&, handle: i64) -> Status {
    var status = Status.Success;
    d.status.clear();
    var lines = 0;
    loop {
        let kind, data = read_packet(d, handle);
        if kind == Packet.Broken { return Status.Broken; }
        if kind == Packet.Flush { return status; }
        let line = d.input[data.start..data.end];
        lines++;
        if starts_with(line, "status=") {
            let name = trim_end(line[7..]);
            d.status.clear();
            d.status.append(name);
            status = if name == "success" { Status.Success } else if name == "abort" { Status.Abort }
                     else if name == "error" || name == "delayed" { Status.Error } else { Status.Other };
        } else if lines == 1 { status = Status.Other; }
    }
}

fn send_file(d: Filters&, handle: i64, operation: const u8[:], file: const u8[:], input: const u8[:]) -> bool {
    if file.len > PACKET_DATA-9 { return false; }
    var out: u8[>..] = [];
    push_packet(out, "command=", operation);
    push_packet(out, "pathname=", file);
    out.append("0000");
    var at = 0;
    while at < input.len {
        let end = min(at+PACKET_DATA, input.len);
        push_packet(out, input[at..end]);
        at = end;
        if !send_driver(d, handle, out) { return false; }
        out.clear();
    }
    out.append("0000");
    send_driver(d, handle, out)
}

// Read the content up to the flush packet and the status after it.
fn receive_file(d: Filters&, handle: i64, out: u8[>..]&) -> Status {
    loop {
        let kind, data = read_packet(d, handle);
        if kind == Packet.Broken { return Status.Broken; }
        if kind == Packet.Flush { break; }
        if data.end-data.start > unix::document_limit()-out.len { return Status.Broken; }
        out.append(d.input[data.start..data.end]);
    }
    read_status(d, handle)
}

// Name the status of a process that did not take a file.
fn refusal(d: const Filters&, operation: const u8[:], error: u8[>..]&) {
    if d.status == "delayed" {
        error.append("Filter process delayed an entry even though that was not requested");
        return;
    }
    format(error, "The invoked command '", operation, "' in process indicated an error: ");
    if d.status.len == 0 { error.append("Unset"); return; }
    error.append("Named(");
    quote_text(d.status, error);
    error.push(')');
}

fn run_process(d: Filters&, command: Span, smudge: bool, file: const u8[:], input: const u8[:], out: u8[>..]&, error: u8[>..]&) -> Applied {
    let i = driver_client(d, command, error);
    if i < 0 { return Applied.Failed; }
    if !(if smudge { d.clients[i].smudge } else { d.clients[i].clean }) { return Applied.Unused; }
    let handle = d.clients[i].handle;
    let operation = if smudge { "smudge" } else { "clean" };
    forget_output(d);
    var status = Status.Broken;
    if send_file(d, handle, operation, file, input) { status = read_status(d, handle); }
    if status == Status.Success {
        status = receive_file(d, handle, out);
        if status == Status.Success { return Applied.Done; }
        // gix keeps the process whatever it says after the content.
        if status != Status.Broken { format(error, "Process indicated error after reading: ", d.status); return Applied.Unread; }
        forget_client(d, i);
        error.append("failed to fill whole buffer");
        return Applied.Unread;
    }
    if status == Status.Broken { format(error, "Failed to invoke '", operation, "' command"); } else { refusal(d, operation, error); }
    if status == Status.Abort {
        if smudge { d.clients[i].smudge = false; } else { d.clients[i].clean = false; }
    } else if status != Status.Error { forget_client(d, i); }
    Applied.Failed
}

fn run_driver(d: Filters&, i: i64, smudge: bool, file: const u8[:], input: const u8[:], out: u8[>..]&, error: u8[>..]&) -> Applied {
    let driver = d.list[i];
    if driver.process.end >= 0 { return run_process(d, driver.process, smudge, file, input, out, error); }
    let template = if smudge { driver.smudge } else { driver.clean };
    if template.end < 0 { return Applied.Unused; }
    var command: u8[>..] = [];
    driver_command(driver_text(d, template), file, command);
    run_command(d, command, driver.required, input, out, error)
}
