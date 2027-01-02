// One file of a workspace search. Its text comes from an open document or
// from the disk in blocks. The rows come in order and a scan can stop
// between any two steps.
namespace editor;
import core.search.machine;
import core.search.matcher;
import core.search.program;
import core.search.workspace;
import platform.linux;
import stdx.path;
import view.document;
import view.editor;

root struct WorkspaceScan {
    // Names from the walk, each followed by a NUL, and the next to search.
    names: u8[>..] = [],
    next: i64 = 0,
    walking: bool = false,
    started: i64 = 0,
    // No other processes help, as it would not work.
    alone: bool = false,
    // The file that is being searched, if any, and its name from the root.
    file: u8[>..] = [],
    name: u8[>..] = [],
    text: u8[>..] = [],
    chunk: u8[>..] = [],
    fd: i64 = -1,
    // The folder of the last file, open once it has a second one.
    folder: u8[>..] = [],
    folder_fd: i64 = -1,
    document: i64 = -1,
    revision: i64 = -1,
    decoder: hgrep::Decoder = hgrep::Decoder {},
    multiline: bool = false,
    cursor: hgrep::Scan = hgrep::Scan {},
    // The picker's rows before this file, to take the file's own ones back.
    ref_start: i64 = -1,
    prior_choices: i64 = 0,
    prior_targets: i64 = 0,
    // The file that the last rows of the leader belong to.
    led_file: u8[>..] = [],
    led_name: u8[>..] = [],
}

var workspace_regex = hxre::Program {};
var workspace_machine = hxre::Machine {};

fn end_search_file(s: WorkspaceScan&) {
    if s.fd >= 0 { let _ = unix::hx_close(s.fd); s.fd = -1; }
    s.document = -1;
    s.file.clear();
    s.name.clear();
    s.text.clear();
}

fn leave_search_folder(s: WorkspaceScan&) {
    if s.folder_fd >= 0 { let _ = unix::hx_close(s.folder_fd); }
    s.folder_fd = -1;
    s.folder.clear();
}

// A name below an open folder saves the kernel the way through the others.
// O_NONBLOCK also handles a file replaced by a FIFO after the walk.
fn open_in_folder(s: WorkspaceScan&) -> i64 {
    let slash = path::last_separator(s.file, '/');
    if s.folder != s.file[..slash] {
        leave_search_folder(s);
        s.folder.append(s.file[..slash]);
    } else if s.folder_fd < 0 { s.folder_fd = unix::hx_opendir_at(s.folder, -100); }
    if s.folder_fd < 0 { return unix::hx_open(s.file, unix::O_NONBLOCK, 0); }
    unix::hx_open_at(s.file[slash+1..], s.folder_fd, 1)
}

fn bind_search_source(e: const Editor&, s: WorkspaceScan&) {
    s.ref_start = -1;
    s.prior_choices = e.choices.len;
    s.prior_targets = e.targets.len;
    hgrep::restart(s.decoder);
    s.cursor = hgrep::Scan {};
    s.document = document_id(e, s.file);
    if s.document >= 0 {
        s.revision = e.docs[s.document].revision;
        return;
    }
    s.fd = open_in_folder(s);
    if s.fd < 0 { end_search_file(s); }
}

fn open_search_file(e: const Editor&, s: WorkspaceScan&, name: const u8[:]) {
    s.name.append(name);
    path::join(e.picker_root, name, s.file);
    bind_search_source(e, s);
}

fn next_search_name(s: WorkspaceScan&) -> const u8[:] {
    let first = s.next;
    while s.next < s.names.len && s.names[s.next] != 0 { s.next += 1; }
    s.next += 1;
    return s.names[first..s.next-1];
}

// Decode at most one block between cancellation checks. NUL detection
// occurs after UTF-16 decoding, as in grep-searcher's reader.
fn read_search_chunk(s: WorkspaceScan&) {
    if s.chunk.len == 0 { s.chunk.resize(hgrep::BLOCK, 0); }
    let n = unix::hx_read(s.chunk[..], s.fd);
    if n < 0 || !hgrep::feed(s.decoder, s.chunk[..n], s.text, s.multiline, n == 0) {
        end_search_file(s);
        return;
    }
    if s.decoder.done {
        let _ = unix::hx_close(s.fd);
        s.fd = -1;
    }
}

// The second result asks for another block of the file.
fn next_search_rows(e: const Editor&, s: WorkspaceScan&, deadline: i64) -> hgrep::Rows, bool {
    if s.document >= 0 {
        let text = if s.document == e.doc { active_text(e)[..] } else { stored_text(e.docs[s.document]) };
        return hgrep::view_rows(workspace_regex, workspace_machine, s.decoder, text, s.cursor, s.multiline, deadline), false;
    }
    return hgrep::scan_block(workspace_regex, workspace_machine, s.decoder, s.text, s.cursor, s.multiline, deadline);
}
