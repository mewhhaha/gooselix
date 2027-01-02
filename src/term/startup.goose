// helix-term/src/application.rs -- initial documents and view placement.
namespace editor;
import os;
import core.position;
import core.transaction;
import core.selection;
import core.syntax;
import platform.linux;
import stdx.debug;
import stdx.path;
import stdx.fs;
import view.document;
import view.editor;
import view.encoding;
import view.files;
import term.args;
import term.commands.typed_files;
import term.commands.movement;
import term.picker;
import term.terminal;

fn placements(text: const u8[:], revision: i64, opts: const cli::Args&, first: i64, ranges: hx::Range[>..]&) {
    ranges.clear();
    var index = first;
    while index >= 0 {
        let item = opts.positions[index];
        ranges.push(hx::point(hx::pos_at_coords(text, item.pos, true, revision)));
        index = item.next;
    }
}

fn place(e: Editor&, id: i64, opts: const cli::Args&, start: i64, split: tui::Split, first: bool) {
    if first || split != tui::Split.Replace { switch(e, id, split); }
    if id == e.doc {
        placements(active_text(e), e.docs[id].revision, opts, start, e.ranges);
        e.primary = 0;
        normalize(e);
        return;
    }
    let view = e.tree.focus;
    var state = state_index(e, view, id);
    if state < 0 {
        state = e.views.len;
        e.views.push(ViewState { view:view, doc:id, .. });
    }
    let text = stored_text(e.docs[id]);
    var ranges: hx::Range[>..] = [];
    placements(text, -1, opts, start, ranges);
    var primary = 0;
    hx::ensure_invariants(text, ranges, primary);
    store_selection(e.views[state], ranges, primary);
}

fn startup(e: Editor&, opts: const cli::Args&) -> bool {
    if opts.tutor {
        var reason: u8[>..] = [];
        return open_tutor(e, reason);
    }
    let directory = opts.files.len > 0 && path::directory(opts.files[0].path);
    var n = 0;
    for file, i in opts.files {
        if i == 0 && directory { continue; }
        if path::directory(file.path) {
            var problem: u8[>..] = [];
            problem.append("expected a path to file, but found a directory: ");
            debug::quoted(problem, file.path);
            problem.append(". (to open a directory pass it as first argument)");
            fail(e, problem);
            return false;
        }
        let meta = path::metadata(file.path);
        if meta.exists && !path::regular(meta) { continue; }
        let size = e.docs.len;
        let id = load_document(e, file.path);
        if id < 0 { return false; }
        place(e, id, opts, file.first, if id == size { opts.split } else { tui::Split.Replace }, n == 0);
        if id == size { n += 1; }
    }
    if e.doc < 0 {
        var data: u8[>..] = [];
        var from_input = opts.files.len == 0 && !is_terminal(0);
        if from_input {
            let result = disk::read_remaining(0, data);
            if result == disk::TOO_LARGE {
                fail(e, "Could not read stdin within the document size limit");
                return false;
            }
            // Input that cannot be read, such as a directory, starts a scratch.
            if result < 0 { from_input = false; data.clear(); }
        }
        var name: u8[>..] = [];
        var bom = false;
        if !encoding::decode_in_place(data, "", name, bom) { fail(e, "Could not decode stdin"); return false; }
        let id = if from_input { new_buffer(e, "", "") } else { new_scratch(e) };
        switch(e, id);
        if from_input && data.len > 0 {
            // As in Editor::new_file_from_stdin, the incoming stream is one
            // undoable edit and must not disappear as an unused scratch.
            var t = hx::Transaction {};
            hx::change(t, 0, 0, data);
            t.selection.push(hx::point(0));
            if !apply(e, t) { return false; }
            checkpoint(e);
            detect(e.docs[id], active_text(e));
        }
        e.docs[id].bom = bom;
        e.docs[id].encoding.clear();
        e.docs[id].encoding.append(name);
    }
    if n > 0 && cursor(e) > 0 {
        if e.headless { center_jump(e); }
        else { e.center_startup = true; }
    }
    if n > 0 && !e.headless {
        var loaded: u8[>..] = [];
        format(loaded, "Loaded ", n, if n == 1 { " file." } else { " files." });
        message(e, loaded);
    }
    if directory { file_picker(e, opts.files[0].path); }
    return true;
}
