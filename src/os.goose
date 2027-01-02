// Takes the place of the os module of Goose. wtime lets a program read the
// environment and change files only as far as its first arguments grant. The
// editor asks the kernel through its host instead, so that it needs none.
import std;
import platform.linux;

extern fn time_ns() -> i64 = "gs_os_time_ns";   // wall clock, since the epoch
extern fn clock_ns() -> i64 = "gs_os_clock_ns"; // monotonic
extern fn sleep_ms(ms: i64) = "gs_os_sleep_ms";

extern fn write_stdout(text: const u8[:]) = "gs_os_write_stdout";
extern fn write_stderr(text: const u8[:]) = "gs_os_write_stderr";
extern fn flush_stdout() = "gs_os_flush_stdout";
extern fn read_line(out: u8[>..]&) -> bool = "gs_os_read_line";
extern fn read_stdin(out: u8[>..]&) = "gs_os_read_stdin";
extern fn read_stdin(out: u8[>..]&, max: i64) -> bool = "gs_os_read_stdin_max";

// Tests and tools run with grants and use these.
extern fn read_file(path: const u8[:], out: u8[>..]&) -> bool = "gs_os_read_file";
extern fn write_file(path: const u8[:], data: const u8[:]) -> bool = "gs_os_write_file";
extern fn write_file_atomic(path: const u8[:], data: const u8[:]) -> bool = "gs_os_write_file_atomic";
extern fn file_exists(path: const u8[:]) -> bool = "gs_os_file_exists";
extern fn list_dir(path: const u8[:], out: u8[>..]&) -> bool = "gs_os_list_dir";

fn delete_file(path: const u8[:]) -> bool { unix::hx_unlink(path) == 0 }

fn is_dir(path: const u8[:]) -> bool {
    var inside: u8[>..] = [];
    inside.append(path);
    inside.append("/.");
    unix::hx_access(inside, 0) == 0
}

// A file of /proc for this process. Its items end with zero bytes.
fn read_own(path: const u8[:], out: u8[>..]&) {
    let fd = unix::hx_open(path, unix::O_RDONLY, 0);
    if fd < 0 { return; }
    var part: u8[16384] = [0;16384];
    loop {
        let n = unix::hx_read(part[..], fd);
        if n <= 0 { break; }
        out.append(part[..n]);
    }
    let _ = unix::hx_close(fd);
}

// Where a variable lies in ENVIRONMENT.
struct Variable { start: i64, equals: i64, end: i64 }
var environment: u8[>..] = [];
var variables: Variable[>..] = [];

// Appends the value of a variable. An empty one counts as set.
fn env(name: const u8[:], out: u8[>..]&) -> bool {
    if environment.len == 0 {
        read_own("/proc/self/environ", environment);
        var start = 0;
        for entry in split(environment, '\0') {
            let variable, _, found = split_once(entry, '=');
            if found { variables.push(Variable { start, start+variable.len, start+entry.len }); }
            start += entry.len+1;
        }
    }
    for variable in variables {
        if environment[variable.start..variable.equals] != name { continue; }
        out.append(environment[variable.equals+1..variable.end]);
        return true;
    }
    false
}

var argument_text: u8[>..] = [];

// All arguments, after the name of the program.
fn args() -> u8[:][>..] {
    var out: u8[:][>..] = [];
    for i in arg_count() {
        let start = argument_text.len;
        arg(i, argument_text);
        out.push(argument_text[start..]);
    }
    out
}

extern fn arg_count() -> i64 = "gs_os_arg_count";
extern fn arg(i: i64, out: u8[>..]&) = "gs_os_arg";

// The same with those that wtime takes for its own, such as a first --.
fn command_line() -> u8[:][>..] {
    read_own("/proc/self/cmdline", argument_text);
    var out: u8[:][>..] = [];
    var start = 0;
    for b, i in argument_text { if b == 0 { out.push(argument_text[start..i]); start = i+1; } }
    out
}
