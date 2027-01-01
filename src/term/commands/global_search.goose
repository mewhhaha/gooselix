// helix-term/src/commands.rs -- the dynamic workspace search. A single
// foreground picker owns the scan. Reading, walking and matching resume
// between terminal events, and replacing the query abandons all three.
namespace editor;
import os;
import core.chars;
import core.line_ending;
import core.search.workspace;
import core.search.matcher;
import core.search.program;
import loader.walk;
import platform.linux;
import stdx.path;
import view.document;
import view.encoding;
import view.editor;

root struct WorkspaceScan {
    names: u8[>..] = [],
    next: i64 = 0,
    walking: bool = false,
    file: u8[>..] = [],
    name: u8[>..] = [],
    text: u8[>..] = [],
    fd: i64 = -1,
    document: i64 = -1,
    revision: i64 = -1,
    prior_choices: i64 = 0,
    prior_targets: i64 = 0,
    decoder: hgrep::Decoder = hgrep::Decoder {},
    multiline: bool = false,
    ref_start: i64 = -1,
    cursor: hgrep::Scan = hgrep::Scan {},
}

var scan = WorkspaceScan {};
var workspace_regex = hxre::Program {};
var workspace_machine = hxre::Machine {};

fn reset_published(e: Editor&) {
    e.picker_total = 0;
    e.picker_published = 0;
    e.choice = 0;
    e.preview_index = -1;
    e.filtered.clear();
    e.candidates.clear();
}

fn end_search_file(s: WorkspaceScan&) {
    if s.fd >= 0 { let _ = unix::hx_close(s.fd); s.fd = -1; }
    s.document = -1;
    s.file.clear();
    s.name.clear();
    s.text.clear();
}

fn cancel_scan() {
    walk::cancel_files();
    end_search_file(scan);
    scan.names.clear();
    scan.next = 0;
    scan.walking = false;
}

fn start_scan(e: Editor&) -> bool {
    if !hgrep::compile(workspace_regex,e.picker_pattern,e.config.smart_case) {
        // A pattern is often invalid while it is typed. Only the log tells.
        hxlog::record(hxlog::INFO,"helix_term::commands","Failed to compile search pattern in global search");
        return false;
    }
    if !path::directory(e.picker_root) {
        fail(e,"Current working directory does not exist");
        return false;
    }
    clear_status(e);
    scan.multiline = hgrep::multiline(workspace_regex);
    scan.decoder = hgrep::Decoder {};
    var err: u8[>..] = [];
    if !walk::begin_files(e.picker_root,e.config,err,true) { fail(e,err); return false; }
    scan.walking = true;
    return true;
}

fn bind_search_source(e: const Editor&, s: WorkspaceScan&) {
    s.ref_start = -1;
    s.prior_choices = e.choices.len;
    s.prior_targets = e.targets.len;
    hgrep::restart(s.decoder);
    s.cursor = hgrep::Scan {};
    s.document = document_id(e,s.file);
    if s.document >= 0 {
        s.revision = e.docs[s.document].revision;
        return;
    }
    // O_NONBLOCK also handles a file replaced by a FIFO after the walk.
    s.fd = unix::hx_open(s.file,2048,0);
    if s.fd < 0 { end_search_file(s); }
}

fn open_search_file(e: const Editor&, s: WorkspaceScan&) {
    let a = s.next;
    while s.next < s.names.len && s.names[s.next] != 0 { s.next += 1; }
    s.name.append(s.names[a..s.next]);
    s.next += 1;
    path::join(e.picker_root,s.name,s.file);
    bind_search_source(e,s);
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
    bind_search_source(e,s);
}

// Decode at most one block between cancellation checks. NUL detection
// occurs after UTF-16 decoding, as in grep-searcher's reader.
fn read_search_chunk(s: WorkspaceScan&) {
    var data: u8[65536] = [0;65536];
    let n = unix::hx_read(data[..],s.fd);
    if n < 0 || !hgrep::feed(s.decoder,data[..n],s.text,s.multiline,n == 0) {
        end_search_file(s);
        return;
    }
    if s.decoder.done {
        let _ = unix::hx_close(s.fd);
        s.fd = -1;
    }
}

fn record_match(e: Editor&, s: WorkspaceScan&, rows: hgrep::Rows) {
    if rows.extend {
        e.targets[e.targets.len-1].last_row = rows.last;
        if e.preview_index == e.targets.len-1 { e.preview_last_line = rows.last; }
        return;
    }
    if s.ref_start < 0 {
        s.ref_start = e.choice_data.len;
        e.choice_data.append(s.file);
    }
    if e.choices.len > 0 { e.choices.push('\n'); }
    let _ = encoding::path_label(s.name,e.choices);
    format(e.choices,":",rows.first+1);
    e.targets.push(Choice { a:s.ref_start,b:e.choice_data.len,row:rows.first,last_row:rows.last, .. });
}

fn next_search_rows(e: const Editor&, s: WorkspaceScan&, deadline: i64) -> hgrep::Rows, bool {
    if s.document >= 0 {
        let text = if s.document == e.doc { active_text(e)[..] } else { stored_text(e.docs[s.document]) };
        return hgrep::view_rows(workspace_regex,workspace_machine,s.decoder,text,s.cursor,s.multiline,deadline),false;
    }
    return hgrep::scan_block(workspace_regex,workspace_machine,s.decoder,s.text,s.cursor,s.multiline,deadline);
}

// Zero deadline drains a scan for noninteractive key sequences.
fn scan_files(e: Editor&, deadline: i64) -> bool {
    refresh_search_source(e,scan);
    while deadline == 0 || clock_ns() < deadline {
        if scan.file.len == 0 {
            if scan.next >= scan.names.len {
                if !scan.walking { cancel_scan(); return false; }
                scan.names.clear();
                scan.next = 0;
                let until = if deadline == 0 { -1 } else { min(deadline,clock_ns()+1000000) };
                scan.walking = walk::next_files(scan.names,until);
                continue;
            }
            open_search_file(e,scan);
        } else {
            let rows,more = next_search_rows(e,scan,deadline);
            if more { read_search_chunk(scan); }
            else if rows.first == -2 { return true; }
            else if rows.first < 0 { end_search_file(scan); }
            else { record_match(e,scan,rows); }
        }
    }
    return true;
}
