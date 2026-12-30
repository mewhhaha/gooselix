import term.logging;
import term.terminal;
import term.render;
import tui.buffer;
import term.application;
import term.application.handlers;
import term.configuration;
import term.input;
import term.picker;
import term.ui.picker_match;
import term.commands;
import term.prompt;
import term.commands.typed;
import term.commands.transform;
import term.commands.typed_files;
import term.commands.windows;
import view.files;
import stdx.fs;
import view.encoding;
import term.commands.search;
import term.commands.syntax;
import term.commands.shell;
import term.config;
import term.keymap;
import loader.toml;
import term.commands.edit;
import term.commands.insert;
import term.commands.movement;
import view.editor;
import view.graphics;
import view.sync;
import term.settings;
import view.register;
import term.args;
import core.syntax;
import core.history;
import os;

fn picker_rescore_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config:config,history:history,registers:registers, .. };
    assert(editor::picker_command(e,"last_picker"));
    assert(e.error && e.status == "no last picker");
    editor::clear_status(e);
    editor::picker_begin(e,"file_picker","Files");
    for i in 4096 {
        if i > 0 { e.choices.push('\n'); }
        format(e.choices,if i%2 == 0 { "src/" } else { "tests/" },"file",i,".goose");
    }
    e.query.append("src");
    editor::publish_rows(e,true,1);
    assert(e.picker_busy && pick::filter_pending() && e.candidates.len == 0);
    e.query.clear();
    e.query.append("tests");
    editor::publish_rows(e,true,1);
    assert(pick::scored_rows() == 64 && e.picker_published == 0);
    var action: u8[>..] = [];
    editor::picker_key(e,"esc",action);
    assert(!e.picker_busy && !pick::filter_pending() && e.picker.len == 0);
    assert(editor::picker_command(e,"last_picker"));
    let _ = editor::advance_picker(e,true);
    assert(!e.picker_busy && e.candidates.len == 2048 && e.picker_total == 4096);
    assert(e.candidates[0] == 1 && e.candidates[2047] == 4095);
    e.choice = 100;
    let selected = editor::picker_index(e);
    for i in 200 { format(e.choices,"\ntests/a",i); }
    editor::publish_rows(e,false,1);
    assert(e.picker_busy && editor::picker_index(e) == selected);
    while e.picker_busy { let _ = editor::picker_tick(e); }
    // Rust's render_picker clamps the cursor rank when the new result
    // snapshot places a better match above a previously selected file.
    assert(e.choice == 100 && editor::picker_index(e) != selected && e.candidates.len == 2248);
    e.picker_root.append("/repo");
    var file: u8[>..] = [];
    editor::picker_file(e,editor::picker_index(e),file);
    assert(file == "/repo/tests/a100");
    e.query.append(" ");
    editor::refilter(e);
    assert(e.choice == 100);
    e.query.append("a");
    editor::publish_rows(e,true,1);
    assert(e.choice == 0 && pick::filter_pending());
    let _ = editor::advance_picker(e,true);
    assert(e.candidates.len == 200);
    for i in 200 { format(e.choices,"\ntests/b",i,"a"); }
    editor::publish_rows(e,false,1);
    assert(pick::filter_pending());
    editor::hide_picker(e);
    assert(editor::picker_command(e,"last_picker"));
    let _ = editor::advance_picker(e,true);
    assert(e.candidates.len == 400 && !pick::filter_pending());
    editor::picker_key(e,"C-t",action);
    assert(!e.picker_preview);
    editor::hide_picker(e);
    assert(editor::picker_command(e,"last_picker"));
    assert(!e.picker_preview);
    editor::hide_picker(e);

    editor::picker_begin(e,"file_explorer","Explorer");
    assert(e.picker_preview);
    e.choices.append("../");
    for i in 2048 { format(e.choices,"\nsrc",i,"/"); }
    for i in 2048 { format(e.choices,"\nfile",i); }
    e.query.append("src");
    editor::publish_rows(e,true,1);
    assert(e.picker_busy && pick::filter_pending() && e.candidates.len == 0);
    let _ = editor::advance_picker(e,true);
    assert(!e.picker_busy && e.candidates.len == 2048 && e.picker_total == 4097);
    assert(e.candidates[0] == 1 && e.candidates[2047] == 2048);
    editor::hide_picker(e);

    editor::picker_begin(e,"global_search","Search");
    for i in 1024 {
        if i > 0 { e.choices.push('\n'); }
        format(e.choices,"src/file.rs:",i+1);
    }
    e.picker_path.append("file");
    editor::publish_rows(e,true,1);
    assert(pick::filter_pending());
    e.headless = true;
    editor::picker_key(e,"end",action);
    assert(!e.picker_busy && !pick::filter_pending() && editor::picker_index(e) == 1023);
    editor::hide_picker(e);
}

fn picker_start_tests() {
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config:config,history:history,registers:registers, .. };
    editor::init(e);
    editor::switch(e,editor::new_buffer(e,"",""));
    e.config.max_depth = 0;
    e.headless = true;
    assert(editor::picker_command(e,"file_picker_in_current_buffer_directory"));
    assert(e.error && e.status == "Current buffer has no parent, opening file picker in current working directory");
    assert(e.picker == "file_picker" && e.picker_root == e.cwd && !e.picker_busy);
    editor::hide_picker(e);
    assert(editor::picker_command(e,"file_explorer_in_current_buffer_directory"));
    assert(e.error && e.status == "Current buffer has no parent, opening file explorer in current working directory");
    assert(e.picker == "file_explorer" && e.picker_root == e.cwd && !e.picker_busy);
    assert(e.filtered == e.choices && e.candidates.len == e.picker_total);
    editor::hide_picker(e);
    e.cwd.clear();
    e.cwd.append("/dev/null/nonexistent");
    e.root.clear();
    e.root.append(e.cwd);
    for cmd in ["file_picker","file_explorer"] {
        assert(editor::picker_command(e,cmd));
        assert(e.error && e.status == "Workspace directory does not exist" && e.picker.len == 0);
    }
    for cmd in ["file_picker_in_current_directory","file_explorer_in_current_directory"] {
        assert(editor::picker_command(e,cmd));
        assert(e.error && e.status == "Current working directory does not exist" && e.picker.len == 0);
    }
    for cmd in ["file_picker_in_current_buffer_directory","file_explorer_in_current_buffer_directory"] {
        assert(editor::picker_command(e,cmd));
        assert(e.error && e.status == "Current buffer has no parent and current working directory does not exist");
        assert(e.picker.len == 0);
    }
    assert(editor::picker_command(e,"global_search"));
    e.query.append("abc");
    editor::refilter(e,true);
    assert(editor::advance_picker(e,true));
    assert(e.error && e.status == "Current working directory does not exist" && !e.picker_busy);
    editor::hide_picker(e);
    editor::release(e);
}

fn picker_prompt_tests(e: editor::Editor&) {
    var action: u8[>..] = [];
    assert(reg::set(e.registers,'x',"src/"));
    editor::picker_begin(e,"file_picker","Files");
    e.choices.append("main.rs\nsrc/main.rs\nsrc/main.rs.txt");
    editor::refilter(e);
    for key in ["m","a","i","n","C-r","down","C-a","C-q"] {
        editor::picker_key(e,key,action);
    }
    assert(e.picker_register && e.choice == 1 && e.query == "main" && e.picker_pos == 0);
    editor::picker_key(e,"A-x",action);
    assert(!e.picker_register && e.query == "src/main" && e.picker_pos == 4);
    assert(e.choice == 0 && e.candidates == [1,2]);
    editor::picker_key(e,"C-j",action);
    editor::picker_key(e,"C-m",action);
    assert(e.query == "src/jmmain" && e.picker.len > 0);
    editor::hide_picker(e);

    assert(reg::set(e.registers,'/',"100% charged"));
    assert(editor::picker_command(e,"global_search"));
    var frame = tui::Frame {};
    var screen: u8[>..] = [];
    let before = e.config.view.cursor_insert;
    e.config.view.cursor_insert = tui::UNDERLINE;
    editor::render(e,frame,96,24,screen);
    screen.clear();
    tui::snapshot(frame,frame.bounds,screen);
    assert(find(screen,"100% charged") >= 0 && frame.cursor.kind == tui::UNDERLINE);
    e.config.view.cursor_insert = before;
    editor::picker_key(e,"ret",action);
    assert(e.query == "100\\% charged" && e.picker_pattern == "100% charged");
    assert(e.picker_pos == e.query.len && e.picker_busy);
    editor::hide_picker(e);
    assert(reg::set(e.registers,'/',""));
    assert(editor::picker_command(e,"global_search"));
    editor::picker_key(e,"ret",action);
    assert(e.picker == "global_search" && e.query.len == 0);
    editor::hide_picker(e);
}

fn main() {
    picker_rescore_tests();
    picker_start_tests();
    // Timestamp vectors from helix-term/src/logging.rs.
    var stamp: u8[>..] = [];
    hxlog::format_timestamp(0,0,stamp);
    assert(stamp=="1970-01-01T00:00:00.000");
    stamp.clear();
    hxlog::format_timestamp(90061,7,stamp);
    assert(stamp=="1970-01-02T01:01:01.007");
    stamp.clear();
    hxlog::format_timestamp(1709209845,123,stamp);
    assert(stamp=="2024-02-29T12:30:45.123");
    stamp.clear();
    hxlog::format_timestamp(951868800,0,stamp);
    assert(stamp=="2000-03-01T00:00:00.000");
    var a = cli::Args {};
    let av = args();
    let tty_test = av.len > 1;
    assert(cli::parse(a,av));
    assert(syntax::detect("/tmp/test.rs","")==0);
    var r = reg::Registers {};
    var values = reg::Values {};
    assert(reg::set(r,'a',"x"));
    assert(reg::prepend(r,'a',"y"));
    reg::saved(r,'a',values);
    assert(reg::get(values,0)=="y" && reg::get(values,2)=="x");
    reg::clear(r,-1);
    var cfg = editor::Config {};
    var err:u8[>..] = [];
    assert(config::load(cfg,"[editor]\ncursorline=true\n[keys.normal]\nspace={ a = \"no_op\" }\n",err));
    assert(cfg.view.cursorline && cfg.bindings.len==2);
    var h = hx::History {};
    var e = editor::Editor { config:cfg, history:h, registers:r, .. };
    editor::init(e);
    editor::switch(e,editor::new_buffer(e,"test.rs","hello"));
    editor::switch(e,editor::new_buffer(e,"foo.py","world"));
    editor::switch(e,0);
    assert(e.text=="hello");
    picker_prompt_tests(e);
    assert(editor::run_keys(e,"iabc<esc>") && e.text == "abchello");
    e.config.lsp = false;
    editor::sync_services(e);
    let _ = editor::service_tick(e);
    let _ = editor::invoke_service(e,"goto_next_tabstop","");
    var frame = tui::Frame {};
    var screen: u8[>..] = [];
    editor::render(e,frame,80,24,screen);
    assert(screen.len > 0);
    if tty_test { let _ = editor::interactive(e); }
    editor::stop(e);
    print("editor tests passed");
}
