// helix-term/tests/test/commands/queued_save_paths.rs. Delay collecting
// each reply so editing and switching buffers straddle the saved revision.
import os;
import core.history;
import core.position;
import view.document;
import view.editor;
import view.register;
import view.files;
import view.writes;
import term.application;
import term.application.handlers;
import term.settings;
import stdx.path;
import stdx.write_job;

fn content(file: const u8[:], expected: const u8[:]) {
    var bytes: u8[>..] = [];
    assert(read_file(file, bytes) && bytes == expected);
}

fn main() {
    var workspace: u8[>..] = [];
    assert(env("GOOSE_HELIX_WRITER_TEST", workspace) && workspace.len > 0);
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    path::join(workspace, "first.txt", first);
    path::join(workspace, "second.txt", second);
    assert(!path::metadata(first).exists && !path::metadata(second).exists);
    var cfg = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: cfg, history: history, registers: registers, .. };
    e.headless = true;
    e.async_writes = true;
    editor::init(e);
    editor::switch(e, editor::new_scratch(e));
    assert(editor::run_keys(e, "ifirst<esc>"));
    assert(editor::save(e, first, false, false, false, true));
    assert(e.writes.len == 1 && e.docs[0].path.len == 0);
    assert(editor::run_keys(e, "A later<esc>"));
    editor::switch(e, editor::new_scratch(e));
    assert(editor::run_keys(e, "isecond<esc>"));
    assert(editor::save(e, second, false, false, false, true));
    assert(e.writes.len == 2);
    assert(editor::collect_writes(e, true));
    assert(e.doc == 1 && !editor::dirty(e) && e.docs[1].path == second);
    editor::switch(e, 0);
    assert(editor::dirty(e) && e.docs[0].path == first && editor::active_text(e) == "first later\n");
    content(first, "first\n");
    content(second, "second\n");
    assert(editor::run_keys(e, "u"));
    assert(!editor::dirty(e) && editor::active_text(e) == "first\n");
    assert(editor::run_keys(e, "U:w<ret>A again<esc>:w<ret>"));
    assert(e.writes.len == 1);
    // End the last write through the nonblocking event path.
    for _ in 5000 {
        if editor::write_tick(e) { break; }
        sleep_ms(1);
    }
    assert(e.writes.len == 0 && !editor::dirty(e));
    content(first, "first later again\n");
    // Make a conflicting edit between two saves. The writer must refuse
    // the stale baseline and leave the in-memory revision dirty.
    assert(write_file(first, "outside\n"));
    assert(editor::run_keys(e, "ggIX<esc>:w<ret>"));
    assert(!editor::collect_writes(e, true));
    assert(editor::dirty(e) && e.error);
    content(first, "outside\n");
    assert(editor::run_keys(e, ":w!<ret>:qa<ret>"));
    assert(e.quit && e.writes.len == 0 && !editor::dirty(e));
    content(first, "Xfirst later again\n");
    if e.service_active { let _ = editor::service_tick(e); }
    editor::stop(e);
    print("Background saves, revision tracking, save-as paths and conflicts passed");
}
