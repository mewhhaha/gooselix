// helix-term/src/commands.rs::goto_file_impl. Collect all paths before
// switching buffers, since an open can move or retire the source text.
namespace editor;
import os;
import core.chars;
import core.position;
import core.selection;
import lsp.links;
import stdx.env;
import stdx.fs;
import stdx.path;
import stdx.path_pattern;
import stdx.uri;
import term.handlers.shell;
import term.picker;
import term.ui.preview;
import view.editor;
import view.files;
import view.register;

fn selection_path(text: const u8[:], r: hx::Range, single: bool) -> const u8[:] {
    var a = hx::lo(r);
    var b = hx::hi(r);
    if single && a < b && hx::next_char(text, a) == b {
        let pos = hx::cursor(text, r);
        let lower = hx::floor_char(text, max(0, pos-1000));
        var upper = min(text.len, pos+1000);
        while upper < text.len && (text[upper]&192) == 128 { upper += 1; }
        var start = pos;
        while start > lower && text[start-1] != '\n' { start -= 1; }
        var end = pos;
        while end < upper {
            end += 1;
            if text[end-1] == '\n' { break; }
        }
        let found = path::path_at_cursor(text[start..end], pos-start);
        if found.len != 0 { return found; }
        return text[a..b];
    }
    while a < b && hx::char_is_space(hx::char_at(text, a)) { a = hx::next_char(text, a); }
    while b > a && hx::char_is_space(hx::char_before(text, b)) { b = hx::prev_char(text, b); }
    return text[a..b];
}

fn goto_path(e: Editor&, file: const u8[:], layout: tui::Split, relative: bool = false) {
    if path::directory(file) {
        queue_directory(e, file, tui::Split.Replace, relative);
    } else {
        var reason: u8[>..] = [];
        if !open_path(e, file, layout, reason) && reason.len > 0 { open_failed(e, file, reason); }
    }
}

// The fork prints the debug representation of its DocumentOpenError.
fn open_failed(e: Editor&, file: const u8[:], reason: const u8[:]) {
    var msg: u8[>..] = [];
    msg.append("Open file failed: ");
    let status = disk::open_error(file);
    if reason == IRREGULAR_FILE { msg.append("IrregularFile"); }
    else if status == 0 { msg.append(reason); }
    else { msg.append("IoError("); path::debug_os_error(msg, status); msg.push(')'); }
    fail(e, msg);
}

fn open_url(e: Editor&, url: const u8[:], layout: tui::Split) {
    // A server can send a target without a scheme, which goes to the opener.
    var file: u8[>..] = [];
    if uri::to_file_path(url, file) {
        var prefix: u8[>..] = [];
        if !path::regular(path::metadata(file)) || !disk::prefix(file, 1024, prefix) || !pick::is_binary(prefix) {
            goto_path(e, file, layout);
            return;
        }
    }
    // A noninteractive command stream has no desktop session to target.
    if e.headless { message(e, url); return; }
    if !shell::open_external(url) { fail(e, "Opening URL in external program failed"); }
}

fn open_selection(e: Editor&, layout: tui::Split) {
    var base: u8[>..] = [];
    let original = e.docs[e.doc].path;
    let relative = path::relative(original, e.cwd).len < original.len || original.len == 0;
    if original.len > 0 { base.append(path::parent(original)); }
    else { base.append(e.cwd); }
    var urls: u8[>..] = [];
    var matched: bool[>..] = [];
    if e.service_active { svc::document_links(e.ranges, layout, matched, urls); }
    var fallback: hx::Range[>..] = [];
    for r, i in e.ranges {
        if i >= matched.len || !matched[i] { fallback.push(r); }
    }
    var paths = reg::Values {};
    for r in fallback {
        let value = selection_path(active_text(e), r, fallback.len == 1);
        if value.len > 0 { reg::add(paths, value); }
    }
    for url in split(urls, 0) { if url.len > 0 { open_url(e, url, layout); } }
    var expanded: u8[>..] = [];
    var file: u8[>..] = [];
    for _, i in paths.items {
        let src = reg::get(paths, i);
        if uri::scheme(src).len > 0 { open_url(e, src, layout); continue; }
        if contains(src, 0) { fail(e, "Invalid path"); continue; }
        expanded.clear();
        file.clear();
        path::expand(src, expanded);
        path::join(base, expanded, file);
        // Helix asks the relative path, and an empty one is no directory.
        if expanded.len == 0 && base == e.cwd { fail(e, "Open file failed: IrregularFile"); continue; }
        goto_path(e, file, layout, relative && !starts_with(expanded, "/"));
    }
}
