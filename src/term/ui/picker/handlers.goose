// PreviewLoadHandler and its latest-only queue from ui/picker/handlers.rs.
// An interactive editor re-enters its own Goose binary through a local
// socket. The worker opens the file and performs decoding and syntax work.
// It owns no terminal descriptor or document state.
namespace pick;
import os;
import platform.linux;
import platform.process;
import stdx.path;
import loader.ignore;
import loader.grammar;
import core.syntax;
import core.syntax.highlighter;
import core.syntax.languages;
import core.syntax.query;
import core.syntax.transport;
import core.line_ending;
import core.chars;
import term.logging;

const PREVIEW_HEADER = 64;
const PREVIEW_DELAY = 75000000;
const PREVIEW_MARK_LIMIT = 1048576;
const MAX_PREVIEW_REPLY = 33554432+PREVIEW_HEADER;

struct PreviewRequest {
    file: u8[..4096] = "",
    line: i64 = -1,
    language: i64 = -1,
    options: walk::Options = walk::Options {},
    syntax: bool = false,
    rainbow: bool = false,
    generation: i64 = -1,
}

struct PreviewSyntax {
    generation: i64 = -1,
    enabled: bool = false,
    rainbow: bool = false,
    parsed: bool = false,
    first: i64 = 0, past: i64 = 0,
    from_line: i64 = 0, through_line: i64 = 0,
}

struct PreviewJob {
    enabled: bool = false,
    due: i64 = -1,
    child: i64 = 0,
    cancelled: bool = false,
    expires: i64 = 0,
    request: PreviewRequest = PreviewRequest {},
    reply: u8[>..] = [],
}

var preview_job = PreviewJob {};
var active_preview = -1;

fn enable_preview_worker() {
    // When cross-running via QEMU, /proc/self/exe can be the emulator.
    // Test harnesses and other embedders don't opt in automatically.
    var name: u8[4096] = [0;4096];
    let n = unix::hx_readlink("/proc/self/exe", name[..]);
    // QEMU may report the guest's path in readlink but expose the host
    // emulator's inode to execve. Verify the identity before spawning.
    preview_job.enabled = n > 0 && n < name.len && !starts_with(path::basename(name[..n]), "qemu-") &&
        path::same_file(path::metadata("/proc/self/exe"), path::metadata(name[..n]));
}

fn preview_timeout() -> i64 {
    if preview_job.child > 0 { return 3; }
    if preview_job.due < 0 { return -1; }
    max(0, (preview_job.due-clock_ns()+999999)/1000000)
}

fn terminate_preview() {
    let child = preview_job.child;
    preview_job.child = 0;
    if proc::alive(child) {
        // This job and its optional parser helpers have a private group.
        let _ = unix::hx_stop_group(proc::children[child-1].pid, 1);
        proc::close(child);
    }
}

fn cancel_preview(shutdown: bool = false) {
    active_preview = -1;
    preview_job.due = -1;
    preview_job.reply.clear();
    let child = preview_job.child;
    if !proc::alive(child) { return; }
    if !preview_job.cancelled {
        // EOF wakes a worker waiting for its parser and lets it reap the
        // parser itself. At most one job runs and one request can wait.
        preview_job.cancelled = true;
        preview_job.expires = min(preview_job.expires, clock_ns()+500000000);
        let _ = unix::hx_eof(proc::children[child-1].io);
    }
    if shutdown {
        let limit = clock_ns()+125000000;
        while clock_ns() < limit && poll_preview() == 0 { sleep_ms(1); }
        terminate_preview();
        preview_job.reply.clear();
    }
}

fn preview_uint(out: u8[>..]&, value: i64, size: i64 = 4) {
    for i in size { out.push(((value >> (i*8)) & 255) as u8); }
}

fn preview_packet(request: const PreviewRequest&, out: u8[>..]&) {
    out.append("GPQ1");
    preview_uint(out, request.line+1);
    let o = request.options;
    for flag in [o.hidden, o.follow, o.parents, o.ignore, o.git_ignore, o.git_global,
                 o.git_exclude, o.flatten, request.syntax, request.rainbow] {
        out.push(if flag { 1 } else { 0 });
    }
    // Supply trusted language associations from the editor, without
    // opening a project configuration file in a background process.
    let id = request.language;
    let lang = syntax::language(id);
    let include = id >= 0 && ts::query_directory(lang.name) &&
                  (lang.grammar.len == 0 || grammar::identifier(lang.grammar));
    if id >= 0 && !include { out[16] = 0; }
    if include { out.append(lang.name); }
    out.push(0);
    if include { out.append(lang.grammar); }
    out.push(0);
    out.append(request.file);
}

fn worker_input(request: PreviewRequest&, name: u8[>..]&) -> bool {
    var buf: u8[8192] = [0;8192];
    var n = 0;
    for pass in 2 {
        let size = if pass == 0 { 4 } else { path::number(buf, 0, 4) };
        if size > buf.len { return false; }
        n = 0;
        while n < size {
            let amount = unix::hx_read(buf[n..size], 0);
            if amount <= 0 { return false; }
            n += amount;
        }
    }
    if n < 21 || n >= buf.len || buf[..4] != "GPQ1" { return false; }
    let lang, rest, a = split_once(buf[18..n], 0);
    let alias, file, b = split_once(rest, 0);
    if !a || !b || file.len == 0 || file.len > request.file.cap || contains(file, 0) { return false; }
    if lang.len > 0 && !ts::query_directory(lang) { return false; }
    if alias.len > 0 && !grammar::identifier(alias) { return false; }
    if lang.len > 0 && (alias.len > 0 || syntax::language_id(lang) < 0) {
        var overrides = syntax::Profiles {};
        let idx = syntax::profile_index(overrides, lang);
        overrides.rows[idx].grammar = syntax::store_field(overrides.bytes, alias);
        syntax::install_profiles(overrides);
    }
    name.append(lang);
    request.file.append(file);
    request.line = path::number(buf, 4, 4)-1;
    request.options = walk::Options {
        hidden: buf[8] != 0, follow: buf[9] != 0, parents: buf[10] != 0, ignore: buf[11] != 0,
        git_ignore: buf[12] != 0, git_global: buf[13] != 0, git_exclude: buf[14] != 0,
        depth: 1, explorer: true, flatten: buf[15] != 0, ..
    };
    request.syntax = buf[16] != 0;
    request.rainbow = buf[17] != 0;
    true
}

fn start_preview() -> bool {
    var data: u8[>..] = [];
    preview_packet(preview_job.request, data);
    let child = proc::spawn("/proc/self/exe", "--allow-files\0/\0--allow-env\0*\0--\0--gooselix-preview-worker", "", true);
    if child <= 0 { return false; }
    preview_job.child = child;
    preview_job.cancelled = false;
    preview_job.due = -1;
    preview_job.expires = clock_ns()+15000000000;
    var size: u8[>..] = [];
    preview_uint(size, data.len);
    proc::try_send(child, size) == 4 && proc::try_send(child, data) == data.len
}

// Read only a bounded burst per tick, then yield to pending keystrokes.
// Zero means more data to come, one is a complete reply, -1 is failure.
fn poll_preview() -> i64 {
    let child = preview_job.child;
    if clock_ns() >= preview_job.expires { return -1; }
    for _ in 16 {
        let n = proc::receive(child, preview_job.reply);
        if n == -27 || preview_job.reply.len > MAX_PREVIEW_REPLY { return -1; }
        if n == 0 { return 0; }
        if n < 0 {
            let code = unix::hx_wait(proc::children[child-1].pid, 0);
            if code == -11 { return 0; }
            proc::release(child);
            preview_job.child = 0;
            return if code == 0 { 1 } else { -1 };
        }
    }
    0
}

// Query a window around the selected line, using the whole document for
// parse context. Scope names cross the socket, never theme-dependent colors.
fn worker_highlights(request: const PreviewRequest&, text: const u8[:], name: const u8[:],
                     out: u8[>..]&) -> PreviewSyntax {
    let line = max(0, request.line);
    let target = hx::line_pos(text, line);
    if target >= text.len { return PreviewSyntax {}; }
    let from = max(0, line-128);
    let first = max(hx::line_pos(text, from), hx::floor_char(text, max(0, target-32768)));
    let past = min(target+hx::line_pos(text[target..], 129), hx::floor_char(text, min(text.len, target+65536)));
    let lang = if name.len > 0 { name } else { syntax::language_name(syntax::detect(request.file, text)) };
    if lang.len == 0 || lang == "text" { return PreviewSyntax {}; }
    var marks: ts::Mark[>..] = [];
    let colors = if request.rainbow { 65536 } else { 0 };
    if !ts::highlights(lang, text, first, past, ts::PREVIEW_REVISION_BASE, colors, marks) { return PreviewSyntax {}; }
    for &m in marks {
        if m.start >= past || m.end <= first { continue; }
        if out.len+9+m.name.len > PREVIEW_MARK_LIMIT {
            out.clear();
            return PreviewSyntax {};
        }
        preview_uint(out, m.start);
        preview_uint(out, m.end);
        out.push(m.name.len as u8);
        out.append(m.name);
    }
    // Reserve room on either side of the cursor for redraws as a user
    // steps through neighboring search results in the same file.
    return PreviewSyntax { parsed: true, first: first, past: past,
                           from_line: max(0, line-64), through_line: line+64, .. };
}

// DynamicQueryHandler::finish_debounce. An invalid pattern or a missing
// directory leaves the list empty, and only the log tells why.
fn query_failed(err: const u8[:]) {
    hxlog::record(hxlog::INFO, "helix_term::ui::picker::handlers", "Dynamic request failed: ", err);
}
