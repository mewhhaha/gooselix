// helix-term/src/ui/picker.rs -- model and interaction. Keep original
// indices across filtering so duplicate labels open the intended object.
namespace editor;
import os;
import binary;
import core.history;
import core.line_ending;
import core.position;
import core.selection;
import view.document;
import view.editor;
import view.encoding;
import view.files;
import view.graphics;
import view.register;
import loader.walk;
import stdx.path;
import stdx.fs;
import term.keymap;
import term.layers;
import term.keymap.default;
import term.commands.static;
import term.commands.registry;
import term.commands.global_search;
import term.commands.movement;
import term.ui.picker_query;
import term.commands.typed;
import term.ui.line;
import term.ui.picker_match;
import term.ui.preview;
import lsp.commands;
import lsp.last_menu;
import lsp.symbols;

// Compositor::push measures the page for PageUp and PageDown. A terminal
// that is resized later does not change it.
fn measure_page(e: Editor&) {
    if e.headless { return; }
    let screen = tui::rect(0, 0, e.tree.area.width, tui::bottom(e.tree.area)+1);
    e.picker_page = tui::picker_page(tui::overlaid(screen), e.table);
}

fn picker_begin(e: Editor&, picker: Picker, table: pick::Table) {
    if !scan_waits() { cancel_scan(); }
    pick::cancel_preview();
    pick::cancel_filter();
    e.service_dialog = false;
    e.service_preview = false;
    e.dynamic_symbols = false;
    e.picker_preview = true;
    e.picker_busy = false;
    e.picker_due = -1;
    e.picker_accept = Accept.Wait;
    e.picker_register = false;
    e.picker_published = 0;
    e.picker_refresh = 0;
    e.picker_pattern.clear();
    e.picker_fields.clear();
    e.picker_path.clear();
    e.picker = picker;
    e.table = table;
    e.popup_over = false;
    svc::cover_questions(true, false);
    measure_page(e);
    e.picker_reg = e.register;
    if table == pick::Table.SyntaxWorkspaceSymbols {
        e.picker_reg = if e.request_reg >= 0 { e.request_reg } else { '/' };
        e.registers.last_search = e.picker_reg;
    }
    e.picker_count = e.count;
    e.picker_opened += 1;
    e.picker_pos = 0;
    e.picker_total = 0;
    e.picker_split = tui::Split.Replace;
    e.picker_default = tui::Split.Replace;
    e.picker_unmatched = false;
    e.picker_root.clear();
    e.choices.clear();
    e.query.clear();
    e.filtered.clear();
    e.picker_anchor_row = -1;
    e.picker_anchor_byte = -1;
    e.candidates.clear();
    e.choice_data.clear();
    e.raw_paths.clear();
    e.file_rows = 0;
    e.picker_ranges.clear();
    e.targets.clear();
    e.choice = 0;
    e.preview_index = -1;
    e.preview_doc = -1;
    e.preview_revision = -1;
    e.preview_name.clear();
    e.preview.clear();
    e.preview_line = -1;
    e.preview_last_line = -1;
    e.completion = false;
}

fn lists_files(e: const Editor&) -> bool { e.picker == Picker.Files || e.picker == Picker.Explorer }

// Empty filters accept each streamed row in order. As in render_picker,
// retain the cursor's rank when a fresh snapshot changes which item is
// at that rank. A changed query returns the cursor to the first row.
fn publish_rows(e: Editor&, reset: bool, deadline_ns: i64 = -1) {
    let files = lists_files(e);
    let streaming = files || e.picker == Picker.Search;
    let update = reset && e.picker_published > 0;
    if files && reset {
        var path: u8[>..] = [];
        pick::file_query(e.query, path);
        if path == e.picker_path && (e.picker_published == e.choices.len || pick::filter_pending()) { return; }
        e.picker_path.clear();
        e.picker_path.append(path);
    }
    if reset {
        reset_published(e);
        if !streaming { e.picker_busy = false; }
        if e.choices.len == 0 || e.picker_path.len == 0 { pick::cancel_filter(); }
    }
    if e.picker_published == e.choices.len { return; }
    let query = if streaming { e.picker_path[..] } else { e.query[..] };
    let has_query = query.len > 0;
    let from = e.picker_published;
    // Appending unfiltered rows preserves existing coordinates. Ranking a
    // filtered stream can move a different item into the selected row.
    if from == 0 || has_query {
        e.picker_anchor_row = -1;
        e.picker_anchor_byte = -1;
    }
    let deadline = if !has_query || e.headless || e.replaying.len > 0 { 0 }
                   else if deadline_ns < 0 { clock_ns()+4000000 } else { deadline_ns };
    if has_query && streaming {
        let start = !update && (reset || (from == 0 && !pick::filter_pending()));
        if pick::filter_step(e.choices, query, e.candidates, e.filtered, start, true, deadline, e.choice) {
            if from == 0 && e.candidates.len > 0 { e.picker_total = pick::scored_rows(); }
            e.picker_busy = true;
            return;
        }
        e.picker_total = pick::scored_rows();
    } else {
        if !pick::filter_pending() {
            if from == 0 { e.picker_total = 1; }
            e.picker_total += hx::count_newlines(e.choices[from..], e.choices.len-from);
        }
        if query.len == 0 {
            e.filtered.append(e.choices[from..]);
            for i in e.candidates.len..e.picker_total { e.candidates.push(i); }
        } else if e.picker == Picker.Commands {
            // This small registry dispatches the selected command back
            // through the current key event, including while replaying.
            pick::filter_columns(e.table, e.choices, query, e.candidates, e.filtered);
        } else if e.picker == Picker.Buffers || e.picker == Picker.Jumps || pick::service_columns(e.table) {
            e.picker_busy = pick::filter_columns_step(e.table, e.choices, e.query, e.candidates, e.filtered,
                                                      reset, deadline, e.choice);
            if e.picker_busy { return; }
        } else { pick::filter(e.choices, query, e.candidates, e.filtered); }
    }
    e.picker_published = e.choices.len;
    e.choice = clamp(e.choice, 0, max(0, e.candidates.len-1));
}

fn refilter(e: Editor&, paste: bool = false) {
    e.picker_accept = Accept.Wait;
    if e.dynamic_symbols && e.picker == Picker.Service {
        var name: u8[>..] = [];
        pick::service_query(e.table, e.query, name);
        if e.picker_pattern != name {
            e.picker_pattern.clear();
            e.picker_pattern.append(name);
            svc::workspace_query(name, paste);
        }
    }
    if e.picker == Picker.Search {
        var pattern: u8[>..] = [];
        var path: u8[>..] = [];
        let _ = pick::global_query(e.query, pattern, path, e.picker_pos);
        if pattern == e.picker_pattern && path == e.picker_path { return; }
        e.picker_path.clear();
        e.picker_path.append(path);
        if pattern != e.picker_pattern {
            cancel_scan();
            e.picker_pattern.clear();
            e.picker_pattern.append(pattern);
            e.picker_busy = pattern.len > 0;
            e.picker_due = clock_ns()+(if paste { 0 } else { 275000000 });
            e.picker_refresh = 0;
            e.choices.clear();
            e.targets.clear();
            e.choice_data.clear();
            clear_status(e);
        }
    }
    publish_rows(e, true);
}

// Picker::handle_prompt_change keeps the selected row unless an edit
// changes the parsed fields.
fn query_edited(e: Editor&, paste: bool = false) {
    var fields: u8[>..] = [];
    pick::query_fields(e.table, e.query, fields);
    if fields == e.picker_fields { return; }
    e.picker_fields.clear();
    e.picker_fields.append(fields);
    e.choice = 0;
    refilter(e, paste);
}

fn file_rows(e: Editor&, deadline: i64) -> bool {
    var names: u8[>..] = [];
    let pending = walk::next_files(names, deadline);
    for name in split(names, 0) {
        if name.len == 0 { continue; }
        if e.choices.len > 0 { e.choices.push('\n'); }
        let label = e.choices.len;
        if encoding::path_label(name, e.choices) {
            // Directory entries are a single styled span. The explorer's
            // plain file names split into lines, with the first one visible.
            let line = find(name, "\n");
            if line >= 0 && e.picker == Picker.Explorer && !ends_with(name, "/") {
                var decoded: u8[>..] = [];
                encoding::append_lossy(name[..line], decoded);
                e.choices[label+decoded.len] = '\r';
            }
            let from = e.choice_data.len;
            e.choice_data.append(name);
            e.raw_paths.push(RawPath { index: e.file_rows, first: from, past: e.choice_data.len });
        }
        e.file_rows += 1;
    }
    pending
}

fn raw_path(e: const Editor&, index: i64) -> const u8[:] {
    var first = 0;
    var past = e.raw_paths.len;
    while first < past {
        let middle = (first+past)/2;
        let item = e.raw_paths[middle];
        if item.index == index { return e.choice_data[item.first..item.past]; }
        if item.index < index { first = middle+1; } else { past = middle; }
    }
    ""
}

fn advance_picker(e: Editor&, drain: bool) -> bool {
    if !e.picker_busy { return false; }
    let now = clock_ns();
    if !drain && now < e.picker_due { return false; }
    let deadline = if drain { 0 } else { now+4000000 };
    if pick::filter_pending() && e.picker == Picker.Search {
        let previous = e.choices.len;
        refresh_search_source(e, scan);
        if e.choices.len != previous {
            // A prefix from a partially published replacement can also
            // reference rows which the revision change just discarded.
            pick::cancel_filter();
            reset_published(e);
            e.picker_refresh = 0;
            e.redraw = true;
        }
    }
    // Complete the current ranking before appending more labels. Input
    // events can replace the query between these passes.
    if pick::filter_pending() {
        let empty = e.candidates.len == 0;
        publish_rows(e, false, deadline);
        if pick::filter_pending() { return empty && e.candidates.len > 0; }
        e.picker_refresh = now+50000000;
        if !drain { return true; }
    }
    if lists_files(e) {
        e.picker_busy = file_rows(e, if drain { -1 } else { now+4000000 });
    } else if e.picker == Picker.Search {
        if e.picker_due >= 0 && !start_scan(e) { e.picker_busy = false; return true; }
        e.picker_due = -1;
        e.picker_busy = scan_files(e, deadline);
    }
    if e.picker_busy && (now < e.picker_refresh || e.picker_published == e.choices.len) { return false; }
    publish_rows(e, false, deadline);
    e.picker_refresh = now+50000000;
    return true;
}

fn picker_index(e: const Editor&) -> i64 {
    if e.choice < 0 || e.choice >= e.candidates.len { return -1; }
    return e.candidates[e.choice];
}

fn locate_choice(e: Editor&) {
    if e.choice < 0 || e.choice >= e.candidates.len {
        e.picker_anchor_row = -1;
        e.picker_anchor_byte = -1;
        return;
    }
    e.picker_anchor_byte = line::row_start(e.filtered, e.choice, e.candidates.len,
                                           e.picker_anchor_row, e.picker_anchor_byte);
    e.picker_anchor_row = e.choice;
}

fn picker_file(e: const Editor&, index: i64, out: u8[>..]&) {
    if index < 0 { return; }
    if index < e.targets.len {
        let c = e.targets[index];
        if c.doc >= 0 { out.append(e.docs[c.doc].path); }
        else { out.append(e.choice_data[c.a..c.b]); }
    } else if lists_files(e) {
        let original = raw_path(e, index);
        if original.len > 0 { path::join(e.picker_root, original, out); return; }
        // The visible rank is usually near the beginning, even if a
        // fuzzy match came from the end of a large directory walk.
        if index == picker_index(e) {
            path::join(e.picker_root, line::nth(e.filtered, e.choice, e.picker_anchor_row, e.picker_anchor_byte), out);
        }
        else { path::join(e.picker_root, line::nth(e.choices, index), out); }
    }
}

fn picker_document(e: const Editor&, id: i64) -> const u8[:] {
    if id == e.doc { return active_text(e)[..]; }
    return stored_text(e.docs[id]);
}

// Keep only the identity and revision across frames. Switching buffers
// can move a document between the active editor and the storage pool.
fn picker_preview_doc(e: const Editor&) -> i64 {
    let id = e.preview_doc;
    if e.preview_index < 0 || id < 0 || id >= e.docs.len || !e.docs[id].active ||
       e.docs[id].revision != e.preview_revision { return -1; }
    return id;
}

fn picker_preview_text(e: const Editor&) -> const u8[:] {
    let id = picker_preview_doc(e);
    if id < 0 { return e.preview[..]; }
    return picker_document(e, id);
}

// A file that no buffer holds shows its diagnostics as well.
fn preview_path(e: const Editor&, out: u8[>..]&) {
    let id = picker_preview_doc(e);
    if id >= 0 { out.append(e.docs[id].path); }
    else if e.preview.len > 0 && e.preview_index >= 0 {
        if e.picker == Picker.Service { let _, _ = svc::picker_target(e.preview_index, out); }
        else { picker_file(e, e.preview_index, out); }
    }
}

fn picker_preview_options(e: const Editor&) -> tui::Options {
    let id = picker_preview_doc(e);
    if id < 0 {
        var opts = e.config.view;
        opts.text_width = e.config.text_width;
        opts.revision = -1;
        return opts;
    }
    return display_options(e.config, e.docs[id]);
}

fn picker_preview(e: Editor&) {
    let index = picker_index(e);
    if index >= 0 && index == e.preview_index && e.picker_preview &&
       (e.preview_doc < 0 || picker_preview_doc(e) >= 0) { return; }
    e.preview.clear();
    e.preview_name.clear();
    e.preview_line = -1;
    e.preview_last_line = -1;
    e.preview_index = -1;
    e.preview_doc = -1;
    e.preview_revision = -1;
    if index < 0 || e.picker == Picker.Commands || !e.picker_preview { pick::cancel_preview(); return; }
    e.preview_index = index;
    var file: u8[>..] = [];
    picker_file(e, index, file);
    var id = -1;
    if e.picker == Picker.Service {
        if !e.service_preview { pick::cancel_preview(); return; }
        let row, last = svc::picker_target(index, file);
        if row < 0 { pick::cancel_preview(); return; }
        e.preview_line = row;
        e.preview_last_line = last;
        if file.len == 0 { id = e.doc; }
    } else if index < e.targets.len {
        refresh_picker_jump(e, index);
        let c = e.targets[index];
        e.preview_line = c.row;
        e.preview_last_line = c.last_row;
        id = c.doc;
    }
    if id < 0 && file.len > 0 && !e.picker_unmatched { id = document_id(e, file); }
    if id < 0 && file.len == 0 { pick::cancel_preview(); return; }
    if id >= 0 {
        pick::cancel_preview();
        if !e.docs[id].active { return; }
        e.preview_doc = id;
        e.preview_revision = e.docs[id].revision;
        if e.picker == Picker.Buffers {
            e.preview_line = buffer_line(e, id);
            e.preview_last_line = e.preview_line;
        }
    } else {
        let kind = if e.headless { pick::load_preview(file, e.preview, e.preview_line, e.config) }
                   else { pick::request_preview(file, e.preview, e.preview_line, e.config) };
        if kind < -1 { e.preview_line = kind; }
    }
    if file.len == 0 { e.preview_name.append("[scratch]"); }
    else { var short: u8[>..] = []; e.preview_name.append(path::display(file, e.cwd, short)); }
}

fn file_picker(e: Editor&, directory: const u8[:], picker: Picker = Picker.Files) {
    var root: u8[>..] = [];
    if !path::canonicalize(directory, root) { fail(e, "Invalid directory"); return; }
    picker_begin(e, picker, pick::Table.Files);
    e.picker_root.append(root);
    var err: u8[>..] = [];
    if !walk::begin_files(root, e.config, err, false, picker == Picker.Explorer) {
        e.picker = Picker.None;
        fail(e, err);
        return;
    }
    e.picker_busy = true;
    let _ = advance_picker(e, e.headless);
}

// Helix compares paths without normalizing them. The rows of a picker on a
// relative directory therefore never show the text of an open document.
fn queue_directory(e: Editor&, directory: const u8[:], split: tui::Split, relative: bool) {
    let absolute = !relative && starts_with(directory, "/") &&
                   find(directory, "/../") < 0 && !ends_with(directory, "/..");
    e.pending_directories.push(0);
    e.pending_directories.push(if absolute { '=' } else { '~' });
    e.pending_directories.append(directory);
    e.directory_split = split;
}

fn next_directory(e: Editor&) {
    while !picking(e) && e.pending_directories.len > 0 {
        let start = path::last_separator(e.pending_directories, 0);
        var directory: u8[>..] = [];
        let unmatched = e.pending_directories[start+1] == '~';
        directory.append(e.pending_directories[start+2..]);
        e.pending_directories.pop_n(e.pending_directories.len-start);
        file_picker(e, directory);
        e.picker_default = e.directory_split;
        e.picker_unmatched = unmatched;
    }
}

struct BufferItem { id: i64, accessed: i64 }

fn buffer_line(e: const Editor&, id: i64) -> i64 {
    if id == e.doc { return hx::line_number(active_text(e), cursor(e), e.docs[id].revision); }
    for view in e.views {
        if view.view >= 0 && view.doc == id && view.end > view.start {
            let text = stored_text(e.docs[id]);
            return hx::line_number(text, hx::cursor(text, stored_ranges(view)[view.primary]));
        }
    }
    return -1;
}

// Use the placeholder from encoding::path_label for control characters,
// so they cannot split the row into further columns or lines.
fn picker_field(out: u8[>..]&, text: const u8[:]) {
    for ch in text { out.push(if ch >= 32 && ch != 127 { ch } else { 1 }); }
}

// PathStyleConfig::stylize writes a slash after the name of the directory,
// also if that is the root.
fn picker_path(out: u8[>..]&, e: const Editor&, name: const u8[:]) {
    var short: u8[>..] = [];
    let shown = path::display(name, e.cwd, short);
    if starts_with(shown, "/") && find(shown[1..], "/") < 0 { out.push('/'); }
    picker_field(out, shown);
}

// A cell shows its first line and matches against all of them. The
// carriage return separates that line from the hidden remainder.
fn picker_lines(out: u8[>..]&, text: const u8[:], first: bool&) {
    for ch, i in text {
        // As in str::lines, a carriage return belongs to its line break.
        if ch == '\r' && i+1 < text.len && text[i+1] == '\n' { continue; }
        if ch == '\n' { out.push(if first { '\r' } else { ' ' }); first = false; }
        else { out.push(if ch >= 32 && ch != 127 { ch } else { 1 }); }
    }
}

fn picker_buffers(e: Editor&) {
    picker_begin(e, Picker.Buffers, pick::Table.Buffers);
    var items: BufferItem[>..] = [];
    for d, i in e.docs {
        if d.active { items.push(BufferItem { id: i, accessed: d.last_access }); }
    }
    sort(items) { a, b => a.accessed > b.accessed || (a.accessed == b.accessed && a.id < b.id) };
    for item in items {
        let i = item.id;
        let d = e.docs[i];
        if e.choices.len > 0 { e.choices.push('\n'); }
        format(e.choices, i+1, "\t");
        if hx::modified(d.branch) { e.choices.push('+'); }
        if i == e.doc { e.choices.push('*'); }
        e.choices.push('\t');
        if d.path.len == 0 { e.choices.append("[scratch]"); }
        else { picker_path(e.choices, e, d.path); }
        e.targets.push(Choice { doc: i, .. });
    }
    refilter(e);
    if e.config.buffer_previous && e.candidates.len > 1 { e.choice = 1; }
}

// Jumplist rows snapshot scalar offsets in Helix. Keep their byte offsets
// for the current revision, then resolve the saved scalar offsets again
// if last_picker opens a changed buffer. A view's selections are sorted,
// so one cursor per selection suffices to merge all their endpoints.
struct JumpCursor {
    doc: i64, target: i64, index: i64, offset: i64,
    second: bool = false,
}

struct JumpPosition { byte: i64 = 0, scalar: i64 = 0, row: i64 = 0 }

fn jump_before(a: JumpCursor, b: JumpCursor) -> bool {
    a.doc < b.doc || (a.doc == b.doc && a.offset < b.offset)
}

fn advance_jump_position(text: const u8[:], p: JumpPosition&, offset: i64, initial: bool) {
    // All document text is decoded UTF-8. Count non-continuation bytes
    // and newlines in the same pass, even across word boundaries.
    let stop = if initial { min(text.len, offset) } else { text.len };
    while p.byte+8 <= stop {
        let word = binary::u64le(text, p.byte);
        let continuation = word & ~(word << 1) & 0x8080808080808080;
        let n = 8-popcount(continuation);
        if !initial && p.scalar+n > offset { break; }
        p.scalar += n;
        p.row += popcount(hx::newline_mask(word));
        p.byte += 8;
    }
    while p.byte < stop {
        let ch = text[p.byte];
        if (ch & 192) != 128 {
            if !initial && p.scalar == offset { break; }
            p.scalar += 1;
        }
        if ch == '\n' { p.row += 1; }
        p.byte += 1;
    }
}

// Replace the earliest endpoint with its successor and restore the heap.
// The scratch allocation depends on the jump count, not the cursor count.
fn next_jump_endpoint(queue: JumpCursor[>..]&, c: JumpCursor, done: bool) {
    var next = c;
    if done {
        next = queue[queue.len-1];
        queue.pop_n(1);
        if queue.len == 0 { return; }
    }
    var i = 0;
    while i*2+1 < queue.len {
        var child = i*2+1;
        if child+1 < queue.len && jump_before(queue[child+1], queue[child]) { child += 1; }
        if !jump_before(queue[child], next) { break; }
        queue[i] = queue[child];
        i = child;
    }
    queue[i] = next;
}

fn jump_positions(e: Editor&, initial: bool) {
    var queue: JumpCursor[>..] = [];
    for row, i in e.targets {
        if row.jump < 0 || !e.docs[row.doc].active { continue; }
        let r = e.picker_ranges[row.a];
        if !initial && r.revision == e.docs[row.doc].revision { continue; }
        let offset = if initial { hx::lo(r.bytes) } else { min(r.anchor, r.head) };
        queue.push(JumpCursor { doc: row.doc, target: i, index: row.a, offset: offset, .. });
    }
    sort(queue) { a, b => jump_before(a, b) };
    var doc = -1;
    var pos = JumpPosition {};
    while queue.len > 0 {
        var c = queue[0];
        if c.doc != doc { doc = c.doc; pos = JumpPosition {}; }
        let text = picker_document(e, doc);
        advance_jump_position(text, pos, c.offset, initial);
        let saved .= e.picker_ranges[c.index];
        let reverse = if initial { saved.bytes.anchor > saved.bytes.head } else { saved.anchor > saved.head };
        let row .= e.targets[c.target];
        if reverse != c.second {
            if initial { saved.head = pos.scalar; }
            else { saved.bytes.head = pos.byte; }
            if c.index == row.a+row.jump {
                // A forward selection's cursor is on the grapheme ending
                // at head. That crosses a row boundary only at LF or CRLF.
                let newline = !reverse && pos.byte > saved.bytes.anchor && text[pos.byte-1] == '\n';
                row.row = if newline { pos.row-1 } else { pos.row };
                row.last_row = row.row;
            }
        } else {
            if initial { saved.anchor = pos.scalar; }
            else { saved.bytes.anchor = pos.byte; }
        }
        saved.revision = e.docs[doc].revision;
        if c.second { c.index += 1; }
        c.second = !c.second;
        if c.index < row.b {
            let at = e.picker_ranges[c.index];
            let a = if initial { at.bytes.anchor } else { at.anchor };
            let b = if initial { at.bytes.head } else { at.head };
            c.offset = if c.second { max(a, b) } else { min(a, b) };
        }
        next_jump_endpoint(queue, c, c.index == row.b);
    }
}

fn refresh_picker_jump(e: Editor&, index: i64) {
    let row = e.targets[index];
    if row.jump >= 0 && e.picker_ranges[row.a].revision != e.docs[row.doc].revision {
        jump_positions(e, false);
    }
}

// The picker owns a selection snapshot, because a jump can be evicted
// or a pane closed while the picker is retained for last_picker.
fn picker_jumps(e: Editor&) {
    checkpoint(e);
    picker_begin(e, Picker.Jumps, pick::Table.Jumps);
    var current: bool[>..] = [];
    for node, view in e.tree.nodes {
        if !node.view || view >= e.jumps.len { continue; }
        let list .= e.jumps[view];
        for back in list.entries.len {
            let j = list.entries[list.entries.len-1-back];
            if j.view != view || !e.docs[j.doc].active { continue; }
            let a = e.picker_ranges.len;
            for r in stored_ranges(j) { e.picker_ranges.push(PickerRange { bytes: r, .. }); }
            e.targets.push(Choice { doc: j.doc, jump: j.primary, a: a, b: e.picker_ranges.len, .. });
            current.push(node.doc == j.doc);
        }
    }
    jump_positions(e, true);
    for row, i in e.targets {
        let doc .= e.docs[row.doc];
        let data = picker_document(e, row.doc);
        if e.choices.len > 0 { e.choices.push('\n'); }
        format(e.choices, row.doc+1, "\t");
        if doc.path.len == 0 { e.choices.append("[scratch]"); } else { picker_path(e.choices, e, doc.path); }
        format(e.choices, ":", row.row+1, "\t", if current[i] { " (*)" } else { "" }, "\t");
        var first = true;
        for saved, k in e.picker_ranges[row.a..row.b] {
            if k > 0 { e.choices.push(' '); }
            picker_lines(e.choices, hx::fragment(data, saved.bytes), first);
        }
        // The last line break does not start another line.
        if ends_with(hx::fragment(data, e.picker_ranges[row.b-1].bytes), "\n") { e.choices.pop_n(1); }
    }
    refilter(e);
}

// The directory that a file picker starts in, or the reason that it cannot.
fn picker_directory(e: Editor&, root: keys::Root, picker: Picker) -> const u8[:], bool {
    match root {
        Workspace => {
            if path::directory(e.root) { return e.root[..], true; }
            fail(e, "Workspace directory does not exist");
        },
        WorkingDirectory => {
            if path::directory(e.cwd) { return e.cwd[..], true; }
            fail(e, "Current working directory does not exist");
        },
        Buffer => {
            let file = e.docs[e.doc].path[..];
            if file.len > 0 { return path::parent(file), true; }
            if path::directory(e.cwd) {
                fail(e, if picker == Picker.Explorer {
                    "Current buffer has no parent, opening file explorer in current working directory"
                } else { "Current buffer has no parent, opening file picker in current working directory" });
                return e.cwd[..], true;
            }
            fail(e, "Current buffer has no parent and current working directory does not exist");
        },
    }
    return "", false;
}

fn pick_file(e: Editor&, root: keys::Root, picker: Picker) {
    let directory, ok = picker_directory(e, root, picker);
    if ok { file_picker(e, directory, picker); }
}

fn open_picker(e: Editor&, picker: keys::Picker) {
    match picker {
        Files p => { pick_file(e, p.root, Picker.Files); },
        Explorer p => { pick_file(e, p.root, Picker.Explorer); },
        Search => {
            picker_begin(e, Picker.Search, pick::Table.Search);
            e.picker_reg = selected_register(e, '/');
            e.registers.last_search = e.picker_reg;
            e.picker_root.append(e.cwd);
        },
        Buffers => { picker_buffers(e); },
        Jumps => { picker_jumps(e); },
        Commands => {
            picker_begin(e, Picker.Commands, pick::Table.Palette);
            pick::command_rows(e.mode, e.config, e.choices);
            refilter(e);
        },
        Last => { reopen_picker(e); },
    }
}

fn reopen_picker(e: Editor&) {
    if e.last_picker == Picker.None || (e.last_picker == Picker.Service && !svc::reopen_menu()) {
        fail(e, "no last picker");
        return;
    }
    e.picker = e.last_picker;
    e.table = e.last_table;
    measure_page(e);
    e.preview_index = -1;
    if e.picker_published < e.choices.len { publish_rows(e, true); }
}

fn hide_picker(e: Editor&) {
    let dialog = e.service_dialog;
    e.service_dialog = false;
    e.last_picker = Picker.None;
    if !scan_waits() { cancel_scan(); }
    pick::cancel_preview();
    pick::cancel_filter();
    e.picker_busy = false;
    e.picker_accept = Accept.Wait;
    if !dialog && e.picker_total <= 1000000 {
        if e.picker == Picker.Service { svc::keep_menu(); }
        e.last_picker = e.picker;
        e.last_table = e.table;
    }
    e.picker = Picker.None;
    e.preview_index = -1;
    e.preview_doc = -1;
    e.preview_revision = -1;
    e.preview.clear();
    e.preview_name.clear();
}

fn dismiss_picker(e: Editor&) {
    if e.picker == Picker.Service { request(e, Request.Dismiss); }
    hide_picker(e);
}

fn has_picker_history(e: const Editor&) -> bool {
    e.picker == Picker.Search || (e.picker == Picker.Service && e.table == pick::Table.SyntaxWorkspaceSymbols)
}

fn open_row(e: Editor&, index: i64, layout: tui::Split) {
    let row = e.targets[index];
    if row.doc >= 0 {
        switch(e, row.doc, layout);
        if row.jump < 0 { return; }
        e.ranges.clear();
        refresh_picker_jump(e, index);
        for saved in e.picker_ranges[row.a..row.b] { e.ranges.push(saved.bytes); }
        e.primary = row.jump;
        normalize(e);
        let opts = display_options(e.config, e.docs[e.doc]);
        var line = SearchLine {};
        center_search_hit(e, opts, line);
        e.follow = false;
        return;
    }
    var file: u8[>..] = [];
    var reason: u8[>..] = [];
    picker_file(e, index, file);
    if !open_path(e, file, layout, reason) {
        if reason.len == 0 { return; }
        var msg: u8[>..] = [];
        format(msg, "Failed to open file '", file, "': ", reason);
        fail(e, msg);
        return;
    }
    let rev = e.docs[e.doc].revision;
    if row.row >= hx::line_count(active_text(e), rev) {
        fail(e, "The line you jumped to does not exist anymore because the file has changed.");
        return;
    }
    let start = hx::line_pos(active_text(e), row.row, rev);
    let end = hx::line_pos(active_text(e), row.last_row+1, rev);
    select(e, hx::range(start, end));
    center_jump(e);
}

// The palette only fills in the command, which runs once its key is done.
fn choose_command(index: i64, chosen: keys::Bound&) {
    if index < keys::COMMANDS.len {
        chosen.steps.push(keys::Step.Command { keys::COMMANDS[index].command });
        return;
    }
    chosen.text.append(keys::TYPABLE[index-keys::COMMANDS.len].name);
    chosen.steps.push(keys::Step.Typed { first: 0, end: chosen.text.len });
}

fn accept_choice(e: Editor&, accept: Accept, chosen: keys::Bound&) {
    let index = picker_index(e);
    if accept == Accept.Here && has_picker_history(e) {
        var err: u8[>..] = [];
        if !reg::push(e.registers, e.picker_reg, e.picker_pattern, err) { fail(e, err); }
    }
    let stays = accept == Accept.Background;
    if index < 0 {
        if !stays { dismiss_picker(e); }
        return;
    }
    let layout = match accept { Split a => a.split, _ => e.picker_default };
    if e.picker == Picker.Commands {
        e.count = e.picker_count;
        e.register = e.picker_reg;
        choose_command(index, chosen);
    } else if e.picker == Picker.Service {
        e.picker_split = layout;
        request(e, Request.Accept { item: index });
    } else if index < e.targets.len {
        let doc = e.targets[index].doc;
        if doc >= 0 && !e.docs[doc].active { fail(e, "Buffer was closed"); return; }
        open_row(e, index, layout);
    } else {
        var file: u8[>..] = [];
        var reason: u8[>..] = [];
        picker_file(e, index, file);
        if e.picker == Picker.Explorer && ends_with(file, "/") { file_picker(e, file, Picker.Explorer); return; }
        if file.len > 0 && !open_path(e, file, layout, reason) && reason.len > 0 {
            var msg: u8[>..] = [];
            format(msg, "unable to open \"", file, "\"");
            fail(e, msg);
        }
    }
    if !stays { hide_picker(e); }
}

// How long the terminal can wait for input. A search that other processes
// do wakes it up, and its first rows wait until the next refresh.
fn picker_timeout(e: const Editor&, timeout: i64) -> i64 {
    if !e.picker_busy { return timeout; }
    let waiting = waits_for_leader(e);
    if waiting && e.picker_published == e.choices.len { return timeout; }
    let due = if waiting { e.picker_refresh } else { e.picker_due };
    clamp((due-clock_ns()+999999)/1000000, 0, timeout)
}

fn picker_tick(e: Editor&) -> bool {
    if !advance_picker(e, false) { return false; }
    if e.picker_accept != Accept.Wait && (!e.picker_busy || e.candidates.len > 0) {
        let accept = e.picker_accept;
        e.picker_accept = Accept.Wait;
        // The palette has all of its rows from the start.
        var unused = keys::Bound {};
        accept_choice(e, accept, unused);
        next_directory(e);
    }
    return true;
}

fn picker_history(e: Editor&) -> bool {
    if !has_picker_history(e) || e.query.len > 0 { return false; }
    var values = reg::Values {};
    read_register(e, e.picker_reg, values, 1);
    if values.items.len == 0 { return false; }
    let value = reg::get(values, 0);
    for ch in value {
        if ch == '%' { e.query.push(92); }
        e.query.push(ch);
    }
    e.picker_pos = e.query.len;
    query_edited(e, true);
    return true;
}

enum PickerAction {
    Close,
    Ignore,
    Accept { accept: Accept },
    Next,
    Previous,
    PageDown,
    PageUp,
    First,
    Last,
    TogglePreview,
    InsertRegister,
}

struct PickerKey { key: const u8[:], action: PickerAction }

let PICKER_KEYS: PickerKey[21] = [
    PickerKey { "esc", PickerAction.Close },
    PickerKey { "C-c", PickerAction.Close },
    PickerKey { "C-q", PickerAction.Ignore },
    PickerKey { "ret", PickerAction.Accept { Accept.Here } },
    PickerKey { "C-s", PickerAction.Accept { Accept.Split { tui::Split.Horizontal } } },
    PickerKey { "C-v", PickerAction.Accept { Accept.Split { tui::Split.Vertical } } },
    PickerKey { "A-ret", PickerAction.Accept { Accept.Background } },
    PickerKey { "down", PickerAction.Next },
    PickerKey { "C-n", PickerAction.Next },
    PickerKey { "tab", PickerAction.Next },
    PickerKey { "up", PickerAction.Previous },
    PickerKey { "C-p", PickerAction.Previous },
    PickerKey { "S-tab", PickerAction.Previous },
    PickerKey { "pagedown", PickerAction.PageDown },
    PickerKey { "C-d", PickerAction.PageDown },
    PickerKey { "pageup", PickerAction.PageUp },
    PickerKey { "C-u", PickerAction.PageUp },
    PickerKey { "home", PickerAction.First },
    PickerKey { "end", PickerAction.Last },
    PickerKey { "C-t", PickerAction.TogglePreview },
    PickerKey { "C-r", PickerAction.InsertRegister },
];

// Returns a chosen command of the palette in `chosen`.
fn picker_key(e: Editor&, key: const u8[:], chosen: keys::Bound&) {
    for bound in PICKER_KEYS {
        if bound.key == key { picker_action(e, bound.action, chosen); return; }
    }
    edit_query(e, key);
}

fn picker_action(e: Editor&, action: PickerAction, chosen: keys::Bound&) {
    match action {
        Close => { dismiss_picker(e); return; },
        Ignore => { return; },
        InsertRegister => { e.picker_register = true; return; },
        TogglePreview => {
            e.picker_preview = !e.picker_preview;
            if !e.picker_preview { pick::cancel_preview(); }
            e.preview_index = -1;
            return;
        },
        Accept a => { if a.accept == Accept.Here && picker_history(e) { return; } },
        Next, Previous, PageDown, PageUp, First, Last => {},
    }
    // The other keys depend on the rows. Wait for them if nobody can watch.
    if e.headless || e.replaying.len > 0 { let _ = advance_picker(e, true); }
    let count = e.candidates.len;
    match action {
        Accept a => {
            if count == 0 && e.picker_busy {
                e.picker_accept = a.accept;
                if e.picker_due >= 0 { e.picker_due = 0; }
                let _ = picker_tick(e);
            } else { accept_choice(e, a.accept, chosen); }
        },
        First => { e.choice = 0; },
        Last => { e.choice = max(0, count-1); },
        Next => { if count > 0 { e.choice = (e.choice+1)%count; } },
        Previous => { if count > 0 { e.choice = (e.choice+count-1)%count; } },
        PageDown => { if count > 0 { e.choice = (e.choice+e.picker_page)%count; } },
        PageUp => { if count > 0 { e.choice = max(0, e.choice+count-e.picker_page)%count; } },
        Close, Ignore, InsertRegister, TogglePreview => {},
    }
}

// Cursor motion and empty deletions leave the selected row intact.
// line::edit only inserts or removes text, never overwrites it.
fn edit_query(e: Editor&, key: const u8[:]) {
    let previous = e.query.len;
    if !line::edit(e.query, e.picker_pos, key, !e.picker_register) {
        // Prompt::insert_char consumes the register handler only
        // after picker actions and bound prompt movements have run.
        let ch = keys::printable(key);
        if !e.picker_register || ch < 0 { return; }
        e.picker_register = false;
        var values = reg::Values {};
        read_register(e, ch, values, 1);
        line::replace(e.query, e.picker_pos, e.picker_pos, e.picker_pos, reg::get(values, 0));
    }
    if e.query.len != previous { query_edited(e); }
}
