// helix-term/src/commands.rs -- the dynamic workspace search. A single
// foreground picker owns the scan. Reading, walking and matching resume
// between terminal events, and replacing the query abandons all three.
namespace editor;
import os;
import core.search.program;
import core.search.workspace;
import loader.walk;
import platform.linux;
import stdx.path;
import view.editor;
import view.encoding;
import term.commands.global_search.file;
import term.commands.global_search.worker;
import term.ui.picker.handlers;
import term.ui.picker_match;

var scan = WorkspaceScan {};
// The editor searches alone for this long. Most searches end before.
const SEARCH_ALONE_NS = 4000000;
var scan_started: i64 = 0;
var scan_alone = false;

fn reset_published(e: Editor&) {
    e.picker_total = 0;
    e.picker_published = 0;
    e.choice = 0;
    e.preview_index = -1;
    e.filtered.clear();
    e.candidates.clear();
}

fn cancel_scan() {
    stop_search_leader();
    walk::cancel_files();
    end_search_file(scan);
    leave_search_folder(scan);
    scan.names.clear();
    scan.next = 0;
    scan.walking = false;
}

fn start_scan(e: Editor&) -> bool {
    if !hgrep::compile(workspace_regex, e.picker_pattern, e.config.smart_case) {
        pick::query_failed("Failed to compile regex");
        return false;
    }
    clear_status(e);
    if !path::directory(e.picker_root) {
        pick::query_failed("Current working directory does not exist");
        return false;
    }
    scan.multiline = hgrep::multiline(workspace_regex);
    scan.decoder = hgrep::Decoder {};
    var err: u8[>..] = [];
    if !walk::begin_files(e.picker_root, e.config, err, true) { pick::query_failed(err); return false; }
    scan.walking = true;
    scan_started = clock_ns();
    return true;
}

// A workspace edit can replace an open document between picker frames.
// Undo this file's streamed rows and restart against the new revision.
fn refresh_search_source(e: Editor&, s: WorkspaceScan&) {
    let id = s.document;
    if id < 0 || (id < e.docs.len && e.docs[id].active && e.docs[id].revision == s.revision &&
                  e.docs[id].path == s.file) { return; }
    if s.ref_start >= 0 {
        e.choice_data.pop_n(e.choice_data.len-s.ref_start);
        e.choices.pop_n(e.choices.len-s.prior_choices);
        e.targets.pop_n(e.targets.len-s.prior_targets);
        if e.picker_published > e.choices.len {
            reset_published(e);
            e.picker_refresh = 0;
            e.redraw = true;
        }
    }
    bind_search_source(e, s);
}

fn record_match(e: Editor&, s: WorkspaceScan&, file: const u8[:], name: const u8[:], rows: hgrep::Rows) {
    if rows.extend {
        e.targets[e.targets.len-1].last_row = rows.last;
        if e.preview_index == e.targets.len-1 { e.preview_last_line = rows.last; }
        return;
    }
    if s.ref_start < 0 {
        s.ref_start = e.choice_data.len;
        e.choice_data.append(file);
    }
    if e.choices.len > 0 { e.choices.push('\n'); }
    let _ = encoding::path_label(name, e.choices);
    format(e.choices, ":", rows.first+1);
    e.targets.push(Choice { a:s.ref_start, b:e.choice_data.len, row:rows.first, last_row:rows.last, .. });
}

// The names of the file that the leader's rows belong to.
var reported_name: u8[>..] = [];
var reported_file: u8[>..] = [];

// True if the leader had something. A file that is open now is searched
// here, since its text can differ from the one on the disk.
fn take_reply(e: Editor&, s: WorkspaceScan&) -> bool {
    match next_reply() {
        Empty => { return false; },
        File r => {
            reported_name.clear();
            reported_name.append(r.name);
            reported_file.clear();
            path::join(e.picker_root, r.name, reported_file);
            s.ref_start = -1;
            if document_id(e, reported_file) >= 0 { reported_file.clear(); open_search_file(e, s, r.name); }
        },
        Document r => { open_search_file(e, s, r.name); },
        Rows r => {
            if reported_file.len > 0 { record_match(e, s, reported_file, reported_name, r.rows); }
        },
        End => { stop_search_leader(); },
        Lost => {
            // Start again without help.
            cancel_scan();
            reset_published(e);
            e.choices.clear();
            e.targets.clear();
            e.choice_data.clear();
            scan_alone = true;
            let _ = start_scan(e);
        }
    }
    true
}

// The picker can sleep until the leader sends more.
fn waits_for_leader(e: const Editor&) -> bool {
    leader.fd >= 0 && e.picker == "global_search" && e.picker_due < 0 && scan.file.len == 0 &&
    leader.at == leader.size && !pick::filter_pending()
}

fn search_socket(e: const Editor&) -> i64 {
    if waits_for_leader(e) { leader.fd } else { -1 }
}

// Zero deadline drains a scan for noninteractive key sequences.
fn scan_files(e: Editor&, deadline: i64) -> bool {
    refresh_search_source(e, scan);
    let late = deadline > 0 && !scan_alone && clock_ns()-scan_started >= SEARCH_ALONE_NS;
    // Most files are small. Look at the clock after a few of them.
    const ROUND = 16;
    var steps = 0;
    while deadline == 0 || steps%ROUND != 0 || clock_ns() < deadline {
        steps += 1;
        if scan.file.len > 0 {
            let rows, more = next_search_rows(e, scan, deadline);
            if more { read_search_chunk(scan); }
            else if rows.first == -2 { return true; }
            else if rows.first < 0 { end_search_file(scan); }
            else { record_match(e, scan, scan.file, scan.name, rows); }
        } else if leader.fd >= 0 {
            if take_reply(e, scan) { continue; }
            if deadline > 0 { return true; }
            let _ = unix::hx_poll(leader.fd, -1, 1, -1);
        } else if scan.next < scan.names.len {
            if late { scan_alone = !start_search_leader(e, scan); }
            if leader.fd < 0 { open_search_file(e, scan, next_search_name(scan)); }
        } else if scan.walking {
            scan.names.clear();
            scan.next = 0;
            let until = if deadline == 0 { -1 } else { min(deadline, clock_ns()+1000000) };
            scan.walking = walk::next_files(scan.names, until);
        } else { cancel_scan(); return false; }
    }
    return true;
}
