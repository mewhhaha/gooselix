// helix-view/src/document.rs::format. Keep the formatter's stdin and
// both output streams moving while the terminal handles other input.
namespace formatter;
import os;
import core.syntax;
import core.syntax.config;
import platform.linux;
import platform.process;
import stdx.path;
import stdx.string_list;
import view.document;
import view.editor;
import view.encoding;
import view.expansion;

root struct Session {
    taken: bool = false,
    handle: i64 = 0,
    revision: i64 = -1,
    input: u8[>..] = [],
    output: u8[>..] = [],
    errors: u8[>..] = [],
    message: u8[>..] = [],
    offset: i64 = 0,
    sent: bool = false,
    done: bool = false,
    err_done: bool = false,
}

// Each save has at most one external formatter in flight. Its immutable
// input and result belong to the same revision. The functions below work on
// the selected session. A later save waits while all of them are taken.
const SESSIONS = 4;
var first = Session {};
var second = Session {};
var third = Session {};
var fourth = Session {};
var selected = 0;

fn current() -> Session& {
    if selected == 0 { return first; }
    if selected == 1 { return second; }
    if selected == 2 { return third; }
    fourth
}

fn available(language: i64) -> bool {
    if language < 0 { return false; }
    var name: u8[>..] = [];
    proc::which(syntax::language(language).formatter, name)
}

// Return the session to select before each poll, or -1 if all are taken.
fn take() -> i64 {
    for i in SESSIONS {
        select(i);
        if current().taken { continue; }
        current().taken = true;
        return i;
    }
    -1
}

fn select(index: i64) { selected = index; }

fn release() {
    cancel();
    current().taken = false;
}

fn stop() {
    for i in SESSIONS { select(i); cancel(); }
}

fn cancel() {
    if current().handle > 0 { proc::cancel_group(current().handle); }
    current().handle = 0;
    current().revision = -1;
    current().input.clear();
    current().output.clear();
    current().errors.clear();
    current().message.clear();
    current().sent = false;
    current().done = false;
    current().err_done = false;
    current().offset = 0;
}

fn start(e: const editor::Editor&, id: i64) {
    cancel();
    let doc = e.docs[id];
    current().revision = doc.revision;
    let lang = syntax::language(doc.language);
    var command: u8[>..] = [];
    if !proc::which(lang.formatter, command) {
        current().message.append("A formatter isn't available, and no language server provides formatting capabilities");
        return;
    }
    var exe: u8[>..] = [];
    if !path::canonicalize(command, exe) { current().message.append("Invalid formatter path"); return; }
    var argv: u8[>..] = [];
    if !string_list::usable(lang.arguments) { current().message.append("Invalid formatter argument"); return; }
    var start = 0;
    for c, i in lang.arguments {
        if c != 0 { continue; }
        let at = argv.len;
        if !cmdline::expand(e, lang.arguments[start..i], argv, current().message) { return; }
        if contains(argv[at..], 0) { current().message.append("Invalid formatter argument"); return; }
        argv.push(0);
        start = i+1;
    }
    let dir = if doc.path.len == 0 { e.cwd[..] } else { path::parent(doc.path) };
    current().handle = proc::spawn(exe, argv, dir, true);
    if current().handle <= 0 {
        format(current().message, "Failed to spawn formatter ", exe);
        return;
    }
    if id == e.doc { current().input.append(editor::active_text(e)); }
    else { current().input.append(editor::stored_text(doc)); }
}

fn finish(status: i64) {
    proc::release(current().handle);
    current().handle = 0;
    if status < 0 { current().message.append("Waiting for formatter output failed"); }
    else if status != 0 {
        if current().errors.len > 0 {
            current().message.append("Formatter error: ");
            encoding::append_lossy(current().errors, current().message);
        } else { current().message.append("Formatter exited with non zero exit status"); }
    } else if !encoding::valid_utf8(current().output) {
        current().message.append("Invalid UTF-8 formatter output");
    }
}

// Read into a bounded temporary block before growing a result array.
// Output can expand far beyond the document even with a small input.
fn drain(fd: i64, data: u8[>..]&, done: bool&, limit: i64) -> bool {
    if done { return false; }
    var tmp: u8[32768] = [0;32768];
    let n = unix::hx_receive(tmp[..], fd);
    if n == unix::EAGAIN || n == unix::EINTR { return false; }
    if n <= 0 { done = true; return true; }
    if n > min(limit, unix::document_limit())-data.len {
        current().message.append("Formatter output exceeds size limit");
        return false;
    }
    data.append(tmp[..n]);
    true
}

// Whether a formatter only has to answer. Otherwise it has more to read.
fn watch(session: i64, w: unix::Wakeups&) -> bool {
    select(session);
    let s .= current();
    if s.handle <= 0 || !s.sent || (s.done && s.err_done) { return false; }
    let child = proc::children[s.handle-1];
    if !s.done { unix::watch(w, child.io); }
    if !s.err_done { unix::watch(w, child.err); }
    true
}

fn poll(wait: bool) -> bool {
    if current().handle <= 0 { return true; }
    let child = proc::children[current().handle-1];
    var batch = 0;
    while true {
        var progress = false;
        if !current().sent && current().offset == current().input.len {
            let _ = unix::hx_eof(child.io);
            current().sent = true;
        }
        if !current().sent {
            let n = proc::try_send(current().handle, current().input[current().offset..]);
            if n > 0 { current().offset += n; progress = true; }
            else if n < 0 && n != unix::EINTR { current().sent = true; }
        }
        if drain(child.io, current().output, current().done, 268435456) { progress = true; }
        if drain(child.err, current().errors, current().err_done, 16777216) { progress = true; }
        if current().message.len > 0 {
            proc::cancel_group(current().handle);
            current().handle = 0;
            return true;
        }
        if current().done && current().err_done {
            let rc = unix::hx_wait(child.pid, if wait { 1 } else { 0 });
            if rc == unix::EAGAIN { return false; }
            if rc == unix::EINTR { continue; }
            finish(rc);
            return true;
        }
        batch += 1;
        if !wait && (!progress || batch == 8) { return false; }
        if !progress {
            let _ = unix::hx_poll(if current().done { -1 } else { child.io },
                                  if current().err_done { -1 } else { child.err },
                                  if current().sent { 1 } else { 5 }, 25);
        }
    }
    true
}
