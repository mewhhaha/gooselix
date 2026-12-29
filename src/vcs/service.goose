// Editor integration for helix-vcs and the change motions in commands.rs.
namespace svc;

import vcs.lib;
import lsp.state;
import view.encoding;

var git_diff = vcs::DiffWorker {};
var git_head: u8[>..] = [];

fn head() -> const u8[:] { git_head[..] }

fn refresh_git() {
    git_head.clear();
    vcs::reset(git_diff);
    var baseline: u8[>..] = [];
    if vcs::prepare_vcs(buffer.path, baseline, git_head, trusted) {
        var utf8: u8[>..] = [];
        var name: u8[>..] = [];
        var bom = false;
        if encoding::decode(baseline, "", utf8, name, bom) {
            vcs::update_diff_base(git_diff, utf8, rpc::now());
        }
    }
    event::request_redraw(redraw);
}

fn poll_git(flush: bool) {
    if vcs::poll(git_diff, buffer.text, rpc::now(), flush) {
        event::request_redraw(redraw);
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
    var root: u8[>..] = [];
    if !vcs::get_root(buffer.cwd, root) { status("No Git repository found"); return; }
    begin_menu("Changed files");
    let ok = vcs::for_each_changed_file(root) { change =>
        var name: u8[>..] = [];
        path::join(root, change.path, name);
        var label: u8[>..] = [];
        let staged = vcs::label(change.staged);
        let unstaged = vcs::label(change.unstaged);
        format(label, if staged.len > 0 { staged } else { "-" }, "  ",
               if unstaged.len > 0 { unstaged } else { "-" }, "  ");
        if change.from.len > 0 { format(label, change.from, " → "); }
        label.append(change.path);
        add_item(label, Item {}, name);
        true
    };
    if !ok { status("Unable to read Git status"); }
    else if menu.items.len == 0 { status("No changed files"); }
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
