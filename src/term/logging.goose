// helix-term/src/logging.rs. A session owns one append-only log. The
// terminal, file and service layers all run on the editor event loop.
namespace hxlog;
import os;
import core.increment.date_time;
import platform.linux;
import stdx.path;

const ERROR = 0;
const WARN = 1;
const INFO = 2;
const DEBUG = 3;
const TRACE = 4;
let LEVELS: const u8[:][5] = ["ERROR", "WARN", "INFO", "DEBUG", "TRACE"];
var sink: i64 = -1;
var threshold: i64 = WARN;

fn format_timestamp(seconds: i64, millis: i64, out: u8[>..]&) {
    var t = increment::DateTime {};
    increment::date_from_days(seconds/86400, t);
    t.hour = (seconds/3600)%24;
    t.minute = (seconds/60)%60;
    t.second = seconds%60;
    increment::format_date("Y-m-dTH:M:S.", t, out);
    increment::zero_padded(out, millis, 3);
}

fn close() {
    if sink >= 0 { let _ = unix::hx_close(sink); }
    sink = -1;
}

fn init(file: const u8[:], verbosity: i64) -> bool {
    close();
    threshold = WARN+clamp(verbosity, 0, 3);
    if file.len == 0 || !path::mkdir_all(path::parent(file)) { return false; }
    // O_WRONLY | O_APPEND | O_CREAT. Respect the user's existing log.
    sink = unix::hx_open(file, unix::O_WRONLY | unix::O_CREAT | unix::O_APPEND, 384);
    sink >= 0
}

fn enabled(level: i64) -> bool { sink >= 0 && level <= threshold }

fn record(level: i64, target: const u8[:], msg: const u8[:], detail: const u8[:] = "") {
    if !enabled(level) { return; }
    let now = max(0, time_ns());
    var line: u8[>..] = [];
    format_timestamp(now/1000000000, (now/1000000)%1000, line);
    format(line, " ", target, " [", LEVELS[level], "] ");
    let from = line.len;
    line.append(msg);
    line.append(detail);
    // Keep multi-line server errors and control characters out of the
    // terminal when viewing the log with :log-open.
    for i in from..line.len { if line[i] < 32 || line[i] == 127 { line[i] = ' '; } }
    line.push('\n');
    let _ = unix::write_all(sink, line);
}
