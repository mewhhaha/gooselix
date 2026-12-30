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
import view.editor;
import view.encoding;
import view.files;

root struct WorkspaceScan {
    names: u8[>..] = [],
    next: i64 = 0,
    walking: bool = false,
    file: u8[>..] = [],
    name: u8[>..] = [],
    text: u8[>..] = [],
    fd: i64 = -1,
    checked: i64 = 0,
    multiline: bool = false,
    ref_start: i64 = -1,
    cursor: hgrep::Scan = hgrep::Scan {},
}

var scan = WorkspaceScan {};
var workspace_regex = hxre::Program {};
var workspace_machine = hxre::Machine {};

fn end_search_file(s: WorkspaceScan&) {
    if s.fd >= 0 { let _ = unix::hx_close(s.fd); s.fd = -1; }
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
        fail(e,"Failed to compile regex");
        return false;
    }
    clear_status(e);
    scan.multiline = hgrep::multiline(workspace_regex);
    var err: u8[>..] = [];
    if !walk::begin_files(e.picker_root,e.config,err) { fail(e,err); return false; }
    scan.walking = true;
    return true;
}

fn open_search_file(e: const Editor&, s: WorkspaceScan&) {
    let a = s.next;
    while s.next < s.names.len && s.names[s.next] != '\n' { s.next += 1; }
    s.name.append(s.names[a..s.next]);
    s.next += 1;
    path::join(e.picker_root,s.name,s.file);
    s.ref_start = -1;
    s.checked = 0;
    s.cursor = hgrep::Scan {};
    let id = document_id(e,s.file);
    if id == e.doc { s.text.append(e.text); }
    else if id >= 0 { s.text.append(stored_text(e.docs[id])); }
    else {
        // O_NONBLOCK also handles a file replaced by a FIFO after the walk.
        s.fd = unix::hx_open(s.file,2048,0);
        if s.fd < 0 { end_search_file(s); }
        return;
    }
    if find(s.text,"\0") >= 0 { end_search_file(s); }
}

// Preserve a partial UTF-8 scalar for the next chunk. Binary files are
// rejected as soon as the first NUL is encountered.
fn read_search_chunk(s: WorkspaceScan&) {
    var data: u8[65536] = [0;65536];
    let n = unix::hx_read(data[..],s.fd);
    if n == 0 {
        let _ = unix::hx_close(s.fd);
        s.fd = -1;
        if !encoding::valid_utf8(s.text[s.checked..]) { end_search_file(s); }
        return;
    }
    if n < 0 || find(data[..n],"\0") >= 0 { end_search_file(s); return; }
    s.text.append(data[..n]);
    var end = s.text.len-1;
    while end > s.checked && (s.text[end]&192) == 128 && end+4 > s.text.len { end -= 1; }
    if !encoding::valid_utf8(s.text[s.checked..end]) { end_search_file(s); return; }
    s.checked = end;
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
    format(e.choices,s.name,":",rows.first+1);
    e.targets.push(Choice { a:s.ref_start,b:e.choice_data.len,row:rows.first,last_row:rows.last, .. });
}

// Zero deadline drains a scan for noninteractive key sequences.
fn scan_files(e: Editor&, deadline: i64) -> bool {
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
        } else if scan.fd >= 0 {
            read_search_chunk(scan);
        } else {
            let rows = hgrep::next_rows(workspace_regex,workspace_machine,scan.text,
                                        scan.cursor,scan.multiline,deadline);
            if rows.first == -2 { return true; }
            if rows.first < 0 { end_search_file(scan); }
            else { record_match(e,scan,rows); }
        }
    }
    return true;
}
