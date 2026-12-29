// helix-term/src/commands.rs -- the dynamic workspace search. A single
// foreground picker owns the scan. Reading, walking and matching resume
// between terminal events, and replacing the query abandons all three.
namespace editor;
import os;
import core.chars;
import core.line_ending;
import core.search.compiler;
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
    row: i64 = 0,
    pos: i64 = 0,
    ref_start: i64 = -1,
    it: hxre::Iter = hxre::Iter {},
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
    var err: u8[>..] = [];
    if !hxre::compile(workspace_regex,e.picker_pattern,e.config.smart_case,false,err) {
        fail(e,"Failed to compile regex");
        return false;
    }
    clear_status(e);
    // grep-searcher merges adjacent line ranges when the expression can
    // consume a line terminator. Ordinary searches produce one row per line.
    scan.multiline = false;
    for op in workspace_regex.ops {
        if hxre::consumes(workspace_regex,op,'\n') { scan.multiline = true; break; }
    }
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
    s.row = 0;
    s.pos = 0;
    s.it = hxre::Iter {};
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

fn record_match(e: Editor&, s: WorkspaceScan&, hit: hxre::Hit) {
    let data = s.text[..];
    if hit.start == data.len && (data.len == 0 || data[data.len-1] == '\n') { return; }
    s.row += hx::count_newlines(data[s.pos..],hit.start-s.pos);
    s.pos = hit.start;
    let extent = if hit.end > hit.start { hit.end-1-hit.start } else { 0 };
    let last = s.row+hx::count_newlines(data[hit.start..],extent);
    if !s.multiline {
        s.it.at = max(s.it.at,hit.start+hx::nth_newline(data[hit.start..],1));
        if s.it.at == data.len { s.it.at += 1; }
    }
    if s.ref_start < 0 {
        s.ref_start = e.choice_data.len;
        e.choice_data.append(s.file);
    } else {
        let previous .= e.targets[e.targets.len-1];
        if s.row <= previous.last_row+(if s.multiline { 1 } else { 0 }) {
            previous.last_row = max(previous.last_row,last);
            if e.preview_index == e.targets.len-1 { e.preview_last_line = previous.last_row; }
            return;
        }
    }
    if e.choices.len > 0 { e.choices.push('\n'); }
    format(e.choices,s.name,":",s.row+1);
    e.targets.push(Choice { a:s.ref_start, b:e.choice_data.len, row:s.row, last_row:last, .. });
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
            let hit = hxre::resume_match(workspace_regex,workspace_machine,scan.text,scan.it,deadline);
            if hit.start == -2 { return true; }
            if hit.start < 0 { end_search_file(scan); }
            else { record_match(e,scan,hit); }
        }
    }
    return true;
}
