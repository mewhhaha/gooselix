// Editor integration for helix-vcs and the change motions in commands.rs.
namespace svc;

import vcs.lib;
import vcs.jobs;
import lsp.state;
import view.encoding;

var git_diff = vcs::DiffWorker {};
var git_head: u8[>..] = [];
var git_async = true;
var base_job = vcs::GitJob {};
var status_job = vcs::GitJob {};
var status_version: i64 = -1;

fn set_git_async(enabled: bool) { git_async = enabled; }

fn git_pending() -> bool {
    base_job.handle > 0 || status_job.handle > 0
}

fn head() -> const u8[:] { git_head[..] }

fn stop_git() {
    vcs::cancel_job(base_job);
    vcs::cancel_job(status_job);
    vcs::reap_jobs(true);
    vcs::reset(git_diff);
    git_head.clear();
}

fn refresh_git() {
    git_head.clear();
    vcs::reset(git_diff);
    vcs::start_base(base_job, buffer.path, trusted);
    event::request_redraw(redraw);
}

fn load_base(bytes: const u8[:]) {
    var utf8: u8[>..] = [];
    var name: u8[>..] = [];
    var bom = false;
    if encoding::decode(bytes, "", utf8, name, bom) {
        vcs::update_diff_base(git_diff, utf8, rpc::now());
    }
}

fn poll_git(flush: bool) {
    vcs::reap_jobs();
    if vcs::pump_job(base_job, flush) {
        git_head.clear();
        git_head.append(base_job.branch);
        if base_job.success {
            if base_job.crlf {
                var converted: u8[>..] = [];
                vcs::convert_lines(base_job.data, true, converted);
                load_base(converted);
            } else { load_base(base_job.data); }
        }
        vcs::cancel_job(base_job);
        event::request_redraw(redraw);
    }
    if vcs::poll(git_diff, buffer.text, rpc::now(), flush) {
        event::request_redraw(redraw);
    }
    if status_job.step == vcs::Step.Idle { return; }
    if status_version != buffer.version { vcs::cancel_job(status_job); }
    else if vcs::pump_job(status_job, !git_async) && !busy() {
        show_changed_files();
        vcs::cancel_job(status_job);
    }
}

fn hunk_selection(h: vcs::Hunk) -> hx::Range {
    let a = hx::line_pos(buffer.text, h.after_start);
    let b = if h.after_start == h.after_end { hx::next_grapheme(buffer.text, a) }
            else { hx::line_pos(buffer.text, h.after_end) };
    hx::range(a, b)
}

fn move_change(range: hx::Range, forward: bool) -> hx::Range {
    let line = hx::line_number(buffer.text, hx::cursor(buffer.text, range));
    let i = if forward { vcs::next_hunk(git_diff.hunks, line) } else { vcs::prev_hunk(git_diff.hunks, line) };
    if i < 0 { return range; }
    let count = min(buffer.count - 1, git_diff.hunks.len);
    let index = if forward { min(i + count, git_diff.hunks.len - 1) } else { max(i - count, 0) };
    let h = hunk_selection(git_diff.hunks[index]);
    if buffer.selecting {
        return hx::range(range.anchor, if h.head < range.anchor { h.anchor } else { h.head });
    }
    hx::with_direction(h, forward)
}

fn select_change(r: hx::Range) -> hx::Range {
    let line = hx::line_number(buffer.text, hx::cursor(buffer.text, r));
    let idx = vcs::hunk_at(git_diff.hunks, line, false);
    if idx < 0 { return r; }
    hx::with_direction(hunk_selection(git_diff.hunks[idx]), r.anchor <= r.head)
}

fn reset_change(start: i64, end: i64) {
    var lines: vcs::LineRange[>..] = [];
    for r in buffer.ranges {
        let a, b = hx::line_range(buffer.text, r);
        lines.push(vcs::LineRange { a, b });
    }
    if lines.len == 0 {
        let a, b = hx::line_range(buffer.text, hx::range(start, end));
        lines.push(vcs::LineRange { a, b });
    }
    var hits: i64[>..] = [];
    vcs::hunks_intersecting_line_ranges(git_diff.hunks, lines, hits);
    for idx in hits {
        let h = git_diff.hunks[idx];
        let a = git_diff.offsets[h.before_start];
        let b = git_diff.offsets[h.before_end];
        edit(hx::line_pos(buffer.text, h.after_start), hx::line_pos(buffer.text, h.after_end),
             git_diff.base[a..b]);
    }
    if hits.len == 0 { status("There are no changes under any selection", event::Severity.Error); }
    else {
        var message: u8[>..] = [];
        format(message, "Reset ", hits.len, if hits.len == 1 { " change" } else { " changes" });
        status(message);
    }
}

fn changed_file_picker() {
    status_version = buffer.version;
    vcs::start_status(status_job, buffer.cwd);
}

fn show_changed_files() {
    if !status_job.success {
        if status_job.cwd.len == 0 { status("No Git repository found"); }
        else { status("Unable to read Git status", event::Severity.Error); }
        return;
    }
    begin_menu("Changed files");
    let ok = vcs::parse_status(status_job.output) { change =>
        var name: u8[>..] = [];
        path::join(status_job.cwd, change.path, name);
        var label: u8[>..] = [];
        let staged = vcs::label(change.staged);
        let unstaged = vcs::label(change.unstaged);
        if change.from.len > 0 {
            var original: u8[>..] = [];
            path::join(status_job.cwd, change.from, original);
            format(label, path::relative(original, buffer.cwd), " -> ");
        }
        label.append(path::relative(name, buffer.cwd));
        add_row([staged, unstaged, label[..]], Item {}, name);
        true
    };
    if !ok { status("Unable to read Git status"); }
    else if menu.items.len == 0 { result.empty_menu = true; result.preview = true; }
}

fn git_command(name: const u8[:], cursor: i64, start: i64, end: i64) -> bool {
    if name == "changed_file_picker" { changed_file_picker(); return true; }
    let reset = name == "reset-diff-change" || name == "diffget" || name == "diffg";
    if !reset && name != "select_change" && name != "goto_next_change" && name != "goto_prev_change" &&
       name != "goto_first_change" && name != "goto_last_change" { return false; }
    poll_git(true);
    if !git_diff.valid {
        if reset { status("Diff is not available in the current buffer", event::Severity.Error); }
        else { status("Diff is not available in current buffer"); }
        return true;
    }
    if reset { reset_change(start, end); return true; }
    if name == "select_change" {
        if buffer.ranges.len == 0 { select(select_change(hx::range(start, end))); }
        for r in buffer.ranges { select(select_change(r)); }
        result.primary = buffer.primary;
        return true;
    }
    if git_diff.hunks.len == 0 { return true; }
    result.push_jump = true;
    if name == "goto_first_change" || name == "goto_last_change" {
        let idx = if name == "goto_first_change" { 0 } else { git_diff.hunks.len - 1 };
        select(hunk_selection(git_diff.hunks[idx]));
    } else {
        let forward = name == "goto_next_change";
        if buffer.ranges.len == 0 { select(move_change(hx::point(cursor), forward)); }
        for r in buffer.ranges { select(move_change(r, forward)); }
        result.primary = buffer.primary;
    }
    true
}
