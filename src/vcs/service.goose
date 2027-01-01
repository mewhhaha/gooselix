// Editor integration for helix-vcs and the change motions in commands.rs.
namespace svc;

import vcs.baseline;
import vcs.diff.worker;
import vcs.status_task;
import platform.linux;
import lsp.state;
import lsp.lib;
import view.encoding;

import lsp.documents;

// Two independently pumped lookups let a slow filter or large object make
// progress in a hidden split while the foreground buffer starts immediately.
// Replies are tied to the open document's ticket, never to the current view.
struct Lookup { job: vcs::BaseJob& }
var base_job = vcs::BaseJob {};
var background_job = vcs::BaseJob {};
var lookups = [ Lookup { base_job }, Lookup { background_job } ];
var next_ticket: i64 = 1;
var git_diff = vcs::DiffWorker {};
var git_async = true;
var status_task = vcs::StatusTask {};

// A hunk command waits this long for a baseline that is still on its way,
// which covers everything but a slow filter command.
let LOOKUP_PATIENCE_NS = 250000000;

fn set_git_async(enabled: bool) { git_async = enabled; }

fn git_pending() -> bool {
    if status_task.pid > 0 || vcs::running_diffs > 0 || vcs::retiring.len > 0 { return true; }
    for lookup in lookups { if lookup.job.ticket != 0 { return true; } }
    for &doc in documents { if doc.git.queued >= 0 || doc.git.diff.pending.deadline >= 0 { return true; } }
    false
}

fn head() -> const u8[:] {
    if foreground < 0 { return ""; }
    vcs::bytes(documents[foreground].git.branch)
}

fn head(file: const u8[:]) -> const u8[:] {
    let i = document_index(file);
    if i < 0 { return ""; }
    vcs::bytes(documents[i].git.branch)
}

fn active_diff() -> vcs::DiffWorker& {
    if foreground < 0 { return git_diff; }
    return documents[foreground].git.diff;
}

fn git_hunks(file: const u8[:]) -> const vcs::Hunk[:] {
    let index = document_index(file);
    if index < 0 { return vcs::hunks(git_diff); }
    vcs::hunks(documents[index].git.diff)
}

fn suspend_git() {
    vcs::cancel_status(status_task);
    let now = rpc::now();
    vcs::suspend_diff(git_diff, now);
    for &doc in documents { vcs::suspend_diff(doc.git.diff, now); }
    vcs::reap_jobs(true);
}

fn stop_git() {
    for lookup in lookups { vcs::cancel_base(lookup.job); }
    vcs::cancel_status(status_task);
    vcs::reset(git_diff);
    for &doc in documents { vcs::release_cache(doc.git); }
    vcs::reap_jobs(true);
}

fn looking_up(index: i64) -> bool {
    for lookup in lookups { if lookup.job.ticket != 0 && lookup.job.document == index { return true; } }
    false
}

fn ensure_git(index: i64, encoding_name: const u8[:], allow: bool, force: bool = false) {
    if index < 0 || documents[index].version < 0 { return; }
    let old = documents[index].git;
    // A new encoding matters to a lookup that is still running. Otherwise
    // the baseline keeps the decoding of the text until both are read again.
    let current = vcs::bytes(old.encoding) == encoding_name || (old.queued < 0 && !looking_up(index));
    if !force && old.ticket > 0 && old.trusted == allow && current { return; }
    for lookup in lookups {
        if lookup.job.document == index { vcs::cancel_base(lookup.job); }
    }
    vcs::queue_cache(documents[index].git, encoding_name, allow, next_ticket, rpc::now());
    next_ticket++;
    event::request_redraw(redraw);
}

fn matches_lookup(job: const vcs::BaseJob&) -> bool {
    let i = job.document;
    return i >= 0 && i < documents.len && job.ticket != 0 && job.ticket == documents[i].git.ticket;
}

fn start_lookup(job: vcs::BaseJob&, index: i64) {
    let doc .= documents[index];
    vcs::start_base(job, stored(doc.file), doc.git.trusted);
    job.document = index;
    job.ticket = doc.git.ticket;
    doc.git.queued = -1;
}

fn dispatch_lookups(now: i64, flush: bool) {
    for lookup in lookups {
        if lookup.job.ticket != 0 && !matches_lookup(lookup.job) { vcs::cancel_base(lookup.job); }
    }
    if foreground >= 0 {
        let due = documents[foreground].git.queued;
        if due >= 0 && (flush || due <= now) {
            for lookup in lookups {
                if lookup.job.ticket == 0 { start_lookup(lookup.job, foreground); break; }
            }
            // Both slots can be busy after rapid switching. An explicit
            // motion waits only for its own file, requeueing displaced work.
            if flush && documents[foreground].git.queued >= 0 {
                documents[background_job.document].git.queued = now;
                start_lookup(background_job, foreground);
            }
        }
    }
    if flush || !git_async { return; }
    for lookup in lookups {
        if lookup.job.ticket != 0 { continue; }
        for &doc, i in documents {
            if doc.git.queued >= 0 && doc.git.queued <= now {
                start_lookup(lookup.job, i);
                break;
            }
        }
    }
}

fn load_base(cache: vcs::Cache&, bytes: const u8[:]) {
    var utf8: u8[>..] = [];
    if vcs::decode_base(bytes, vcs::bytes(cache.encoding), utf8) {
        vcs::update_diff_base(cache.diff, utf8, rpc::now());
    }
}

fn finish_lookup(job: vcs::BaseJob&) {
    if !matches_lookup(job) { vcs::cancel_base(job); return; }
    let cache .= documents[job.document].git;
    vcs::set_branch(cache, job.branch);
    if job.success { load_base(cache, job.data); }
    vcs::cancel_base(job);
    event::request_redraw(redraw);
}

fn poll_git(flush: bool) {
    vcs::reap_jobs();
    dispatch_lookups(rpc::now(), flush);
    let until = if git_async { clock_ns() + LOOKUP_PATIENCE_NS } else { -1 };
    for lookup in lookups {
        let job .= lookup.job;
        if job.ticket == 0 { continue; }
        if vcs::pump_base(job, flush && job.document == foreground, until) {
            finish_lookup(job);
        }
    }
    let now = rpc::now();
    let text = if vcs::needs_document(active_diff(), now, flush) { snapshot_text() } else { "" };
    if vcs::poll(active_diff(), text, now, flush, git_async) { event::request_redraw(redraw); }
    // Diff at most one hidden document per turn. Its snapshot includes
    // unsaved edits from any source, including workspace/applyEdit.
    if !flush {
        for &doc, i in documents {
            if i != foreground && vcs::poll(doc.git.diff, stored(doc.text), now, false, git_async) {
                event::request_redraw(redraw);
                break;
            }
        }
    }
    if status_task.pid <= 0 && !status_task.complete { return; }
    if git_async && !menu.changed_files {
        vcs::cancel_status(status_task);
    } else if vcs::collect_status(status_task,!git_async) && !busy() {
        show_changed_files();
        vcs::cancel_status(status_task);
    }
}

// Reuse the active line index when applying large sets of hunks. LSP also
// treats standalone CR as a line ending. Materialize absolute offsets
// only when we need to filter CRs or apply a shared offset adjustment.
var git_lines_version: i64 = -1;
var git_lines: i64[>..] = [];

fn git_line_starts() -> const i64[:] {
    if git_lines_version != buffer.version {
        git_lines_version = buffer.version;
        git_lines.clear();
        let text = snapshot_text();
        let starts = snapshot_rows();
        if starts.len > 0 && starts[0] < 0 {
            // A sampled LSP index can have many standalone CRs but few
            // Git lines. Valid diffs always fit in the full LF-only index.
            let bound = unix::document_limit() / 8;
            git_lines.push(0);
            for c, i in text {
                if c == '\n' && git_lines.len < bound { git_lines.push(i + 1); }
            }
            return git_lines[..];
        }
        let bias = lsp::row_shift(starts);
        if bias != 0 { git_lines.push(0); }
        for i in 1..starts.len {
            let p = starts[i]+bias;
            if p > 0 && text[p - 1] != '\n' {
                if git_lines.len == 0 { git_lines.append(starts[..i]); }
            } else if git_lines.len > 0 { git_lines.push(p); }
        }
    }
    if git_lines.len > 0 { return git_lines[..]; }
    snapshot_rows()
}

fn git_line_pos(row: i64) -> i64 {
    let offsets = git_line_starts();
    if row < 0 { return 0; }
    if row >= offsets.len { return buffer.length; }
    offsets[row]
}

fn git_line_index(pos: i64) -> i64 {
    let offsets = git_line_starts();
    var a = 0;
    var b = offsets.len;
    while a + 1 < b {
        let mid = (a + b) / 2;
        if offsets[mid] <= pos { a = mid; }
        else { b = mid; }
    }
    a
}

fn git_line_range(r: hx::Range) -> vcs::LineRange {
    let start = hx::lo(r);
    vcs::LineRange { git_line_index(start), git_line_index(max(start, hx::hi(r) - 1)) }
}

fn hunk_selection(h: vcs::Hunk) -> hx::Range {
    let a = git_line_pos(h.after_start);
    let b = if h.after_start == h.after_end { hx::next_grapheme(snapshot_text(), a) }
            else { git_line_pos(h.after_end) };
    hx::range(a, b)
}

fn move_change(range: hx::Range, forward: bool) -> hx::Range {
    let line = git_line_index(hx::cursor(snapshot_text(), range));
    let i = if forward { vcs::next_hunk(vcs::hunks(active_diff()), line) } else { vcs::prev_hunk(vcs::hunks(active_diff()), line) };
    if i < 0 { return range; }
    let count = min(buffer.count - 1, vcs::hunks(active_diff()).len);
    let index = if forward { min(i + count, vcs::hunks(active_diff()).len - 1) } else { max(i - count, 0) };
    let h = hunk_selection(vcs::hunks(active_diff())[index]);
    if buffer.selecting {
        return hx::range(range.anchor, if h.head < range.anchor { h.anchor } else { h.head });
    }
    hx::with_direction(h, forward)
}

fn select_change(r: hx::Range) -> hx::Range {
    let line = git_line_index(hx::cursor(snapshot_text(), r));
    let idx = vcs::hunk_at(vcs::hunks(active_diff()), line, false);
    if idx < 0 { return r; }
    hx::with_direction(hunk_selection(vcs::hunks(active_diff())[idx]), r.anchor <= r.head)
}

fn reset_change(start: i64, end: i64) {
    var lines: vcs::LineRange[>..] = [];
    for r in buffer.ranges {
        lines.push(git_line_range(r));
    }
    if lines.len == 0 {
        lines.push(git_line_range(hx::range(start, end)));
    }
    var hits: i64[>..] = [];
    vcs::hunks_intersecting_line_ranges(vcs::hunks(active_diff()), lines, hits);
    for idx in hits {
        let h = vcs::hunks(active_diff())[idx];
        let a = vcs::offsets(active_diff())[h.before_start];
        let b = vcs::offsets(active_diff())[h.before_end];
        edit(git_line_pos(h.after_start), git_line_pos(h.after_end),
             vcs::bytes(active_diff().base)[a..b]);
    }
    if hits.len == 0 { status("'reset-diff-change': There are no changes under any selection", event::Severity.Error); }
    else {
        var message: u8[>..] = [];
        format(message, "Reset ", hits.len, if hits.len == 1 { " change" } else { " changes" });
        status(message);
    }
}

fn changed_file_picker() {
    if !path::directory(buffer.cwd) {
        status("Current working directory does not exist",event::Severity.Error);
        return;
    }
    if git_async {
        begin_menu("Changed files", buffer.version);
        menu.changed_files = true;
        result.empty_menu = true;
        result.preview = true;
        // Say so before the next key can close the picker.
        var git_dir: u8[>..] = [];
        if !git::discover_git_dir(buffer.cwd,git_dir) {
            status(vcs::NO_PROVIDER,event::Severity.Error);
            return;
        }
    }
    vcs::start_status(status_task,buffer.cwd,workspace_trusted);
}

fn changed_file_row(change: vcs::FileChange) -> bool {
    var label: u8[>..] = [];
    var name: u8[>..] = [];
    for source in [change.from,change.via] {
        if source.len == 0 { continue; }
        name.clear();
        path::join(status_task.root,source,name);
        format(label,path::relative(name,buffer.cwd)," -> ");
    }
    name.clear();
    path::join(status_task.root,change.path,name);
    label.append(path::relative(name,buffer.cwd));
    let staged = vcs::label(change.staged);
    let unstaged = vcs::label(change.unstaged);
    let limit = unix::document_limit();
    if menu.items.len >= limit / 128 || name.len > limit - menu.data.len ||
       staged.len + unstaged.len + label.len + 3 > limit - result.menu.len {
        status("Git file list exceeds the size limit for this build", event::Severity.Warning);
        return false;
    }
    add_row([staged, unstaged, label[..]], Item {}, name);
    true
}

fn show_changed_files() {
    begin_menu("Changed files", buffer.version);
    result.refresh_menu = git_async;
    result.preview = true;
    vcs::status_rows(status_task.rows) { change => changed_file_row(change) };
    result.empty_menu = menu.items.len == 0;
    if !status_task.valid { status("Unable to read Git status",event::Severity.Error); }
    else if status_task.failure.len > 0 { status(status_task.failure,event::Severity.Error); }
}

fn git_command(name: const u8[:], cursor: i64, start: i64, end: i64) -> bool {
    if name == "changed_file_picker" { changed_file_picker(); return true; }
    let reset = name == "reset-diff-change" || name == "diffget" || name == "diffg";
    if !reset && name != "select_change" && name != "goto_next_change" && name != "goto_prev_change" &&
       name != "goto_first_change" && name != "goto_last_change" { return false; }
    poll_git(true);
    if !active_diff().valid {
        if reset { status("'reset-diff-change': Diff is not available in the current buffer", event::Severity.Error); }
        else if name != "goto_first_change" && name != "goto_last_change" {
            status("Diff is not available in current buffer");
        }
        return true;
    }
    if reset { reset_change(start, end); return true; }
    if name == "select_change" {
        if buffer.ranges.len == 0 { select(select_change(hx::range(start, end))); }
        for r in buffer.ranges { select(select_change(r)); }
        result.primary = buffer.primary;
        return true;
    }
    let bounds = name == "goto_first_change" || name == "goto_last_change";
    if bounds && vcs::hunks(active_diff()).len == 0 { return true; }
    result.push_jump = true;
    if bounds {
        let idx = if name == "goto_first_change" { 0 } else { vcs::hunks(active_diff()).len - 1 };
        select(hunk_selection(vcs::hunks(active_diff())[idx]));
    } else {
        let forward = name == "goto_next_change";
        if buffer.ranges.len == 0 { select(move_change(hx::point(cursor), forward)); }
        for r in buffer.ranges { select(move_change(r, forward)); }
        result.primary = buffer.primary;
    }
    true
}
