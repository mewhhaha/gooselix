// helix-term/src/commands/syntax.rs::syntax_workspace_symbol_picker.
// One isolated worker lasts for the picker session. It inherits the open
// document snapshots on first query, and processes later queries in place.
namespace svc;

import lsp.tags.cache;
import platform.worker;

var tag_walk = walk::Walker {};
var tag_patterns = glob::Set {};
var tag_rules: walk::Rule[>..] = [];

struct RetiringScan { pid: i64, deadline: i64 }
var retiring_scans: RetiringScan[>..] = [];

fn reset_tag_scan() {
    scan.running = false;
    scan.rows.clear();
    scan.data.clear();
    scan.files.clear();
    scan.document = -1;
    scan.pos = 0;
    scan.done = false;
    scan.publish_at = 0;
    scan.published = -1;
    scan.truncated = false;
    tag_channel.partial.clear();
    tag_walk.stack.clear();
    tag_walk.names.clear();
    tag_walk.full.clear();
    tag_walk.base.clear();
    tag_walk.original.clear();
    tag_walk.logical.clear();
    tag_walk.files_only.clear();
    tag_walk.listing.clear();
    tag_walk.seen.clear();
    tag_walk.flattening = false;
    tag_walk.parent_pending = false;
    tag_rules.clear();
    glob::restore(tag_patterns, glob::Mark { code: 0, intervals: 0, bytes: 0 });
}

fn begin_tag_walk(err: u8[>..]&) {
    var rules = walk::Rules { patterns: tag_patterns, list: tag_rules, options: syntax_options };
    scan.done = scan.workspace == buffer.path || !walk::begin(tag_walk, rules, scan.workspace, err);
    scan.running = true;
}

fn advance_tag_walk(until: i64) -> bool {
    while clock_ns() < until {
        if ts::cancelled() || scan.truncated { return true; }
        if scan.document == -1 {
            if !scan_tags(buffer.path, snapshot_text(), buffer.language, true) { return true; }
            scan.document++;
        } else if scan.document < documents.len {
            let i = scan.document;
            scan.document++;
            if i == foreground || documents[i].version < 0 { continue; }
            let doc = documents[i];
            if !scan_tags(stored(doc.file), stored(doc.text), stored(doc.language), true) { return true; }
        } else if scan.pos < scan.files.len {
            var end = scan.pos;
            while end < scan.files.len && scan.files[end] != 0 { end++; }
            if !scan_tag_file(scan.files[scan.pos..end]) { return true; }
            scan.pos = end + 1;
        } else if scan.done { return true; }
        else {
            scan.files.clear();
            scan.pos = 0;
            var rules = walk::Rules { patterns: tag_patterns, list: tag_rules, options: syntax_options };
            scan.done = !walk::advance(tag_walk, rules, scan.files, min(until, clock_ns() + 1000000));
        }
    }
    false
}

fn worker_query(pattern: const u8[:]) {
    reset_tag_scan();
    if pattern.len < 3 || ts::cancelled() { return; }
    // A replacement query may have canceled a read from a parser.
    // Retry that parser immediately for the next immutable snapshot.
    ts::parser_failures.clear();
    if !compile_tags(pattern) {
        start_tag_packet('E');
        tag_channel.packet.append("Failed to compile regex");
        let _ = flush_tag_packet();
        return;
    }
    var err: u8[>..] = [];
    begin_tag_walk(err);
    start_tag_packet('R');
    while !ts::cancelled() {
        let done = advance_tag_walk(clock_ns() + 20000000);
        if tag_channel.packet.len > 5 && !flush_tag_packet() { return; }
        if done {
            start_tag_packet(if err.len == 0 { 'D' } else { 'E' });
            tag_channel.packet.append(err[..min(err.len, TAG_PACKET - 5)]);
            let _ = flush_tag_packet();
            return;
        }
    }
}

fn tag_worker_main(fd: i64, pattern: const u8[:]) {
    let _ = unix::hx_reader_isolate(fd);
    // The parent owns every inherited parser. Forget those handles before
    // opening private ones. EOF on the editor socket cancels parser reads.
    proc::children.clear();
    ts::parsers.clear();
    ts::invalidate();
    ts::cancel_fd = fd;
    ts::interactive = false;
    tag_channel.worker = true;
    tag_channel.fd = fd;
    worker_query(pattern);
    var command: u8[32768] = [0;32768];
    while true {
        let n = unix::hx_receive(command[..], fd);
        if n == -4 { continue; }
        if n == -11 {
            let ready = unix::hx_poll(fd, -1, 1, 1000);
            if ready < 0 && ready != -4 { break; }
            continue;
        }
        if n < 4 { break; }
        tag_channel.token = path::number(command[..], 0, 4);
        worker_query(command[4..n]);
    }
    ts::shutdown();
    unix::hx_writer_exit(0);
    abort("syntax search worker did not exit");
}

// Closing the socket lets the worker release and reap its own parser
// children. Normal keyboard input never waits for this cleanup.
fn reap_tags(wait: bool) {
    var keep = 0;
    for job in retiring_scans {
        while unix::wait_child(job.pid, false) == -11 {
            if clock_ns() >= job.deadline {
                let _ = unix::hx_stop(job.pid, 1);
                let _ = unix::wait_child(job.pid, true);
                break;
            }
            if !wait {
                retiring_scans[keep] = job;
                keep++;
                break;
            }
            sleep_ms(2);
        }
    }
    retiring_scans.pop_n(retiring_scans.len - keep);
}

fn release_tag_worker() {
    if tag_channel.fd >= 0 { let _ = unix::hx_close(tag_channel.fd); }
    if tag_channel.pid > 0 {
        retiring_scans.push(RetiringScan { tag_channel.pid, clock_ns() + 8000000000 });
    }
    tag_channel.pid = -1;
    tag_channel.fd = -1;
    tag_channel.partial.clear();
    reap_tags(false);
}

fn tag_command(pattern: const u8[:]) -> bool {
    tag_channel.token = (tag_channel.token + 1) & 4294967295;
    if tag_channel.fd < 0 { return false; }
    if pattern.len <= TAG_PACKET - 4 {
        tag_channel.packet.clear();
        ts::put_u32(tag_channel.packet, tag_channel.token);
        tag_channel.packet.append(pattern);
        if unix::hx_send(tag_channel.packet, tag_channel.fd) == tag_channel.packet.len { return true; }
    }
    // A large pasted pattern can instead be inherited by a new worker.
    release_tag_worker();
    false
}

fn launch_tag_worker(pattern: const u8[:]) -> bool {
    if tag_command(pattern) { return true; }
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid < 0 { return false; }
    if pid == 0 { tag_worker_main(fd[0], pattern); }
    tag_channel.pid = pid;
    tag_channel.fd = fd[0];
    true
}

fn cancel_tag_query() {
    if scan.running { let _ = tag_command(""); }
    reset_tag_scan();
}

fn stop_tags() {
    release_tag_worker();
    reset_tag_scan();
    scan.workspace.clear();
    clear_tag_cache();
}

fn poll_tag_worker() -> bool {
    var bytes: u8[32768] = [0;32768];
    var failed = false;
    for i in 8 {
        let n = unix::hx_receive(bytes[..], tag_channel.fd);
        if n == -4 { continue; }
        if n == -11 { return false; }
        if n < 5 { failed = true; break; }
        if path::number(bytes[..], 0, 4) != tag_channel.token { continue; }
        if bytes[4] == 'E' { status(bytes[5..n], event::Severity.Error); return true; }
        if bytes[4] == 'D' && tag_channel.partial.len == 0 { return true; }
        if bytes[4] != 'R' || !receive_tag_rows(bytes[5..n]) { failed = true; break; }
    }
    if !failed { return false; }
    release_tag_worker();
    if !scan.truncated { status("Syntax workspace symbol search failed", event::Severity.Error); }
    true
}
