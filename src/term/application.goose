// helix-term/src/application.rs -- event ordering for the terminal, macro
// playback and noninteractive sessions.
namespace editor;
import os;
import core.chars;
import core.snippets.active;
import core.syntax.transport;
import view.document;
import view.editor;
import view.sync;
import view.files;
import view.encoding;
import term.application.handlers;
import term.commands.edit;
import term.commands.global_search;
import term.commands.inspect;
import term.commands.insert;
import term.commands.macros;
import term.commands.typed;
import term.configuration;
import term.input;
import term.keymap;
import term.picker;
import term.prompt;
import term.ui.line;
import lsp.services;
import lsp.state;
import lsp.result;

fn handle_request(e: Editor&) {
    if e.request.len == 0 { return; }
    var cmd: u8[>..] = [];
    var arg: u8[>..] = [];
    cmd.append(e.request);
    arg.append(e.request_arg);
    e.request.clear();
    if cmd == "accept" {
        let i,ok = parse_int(arg);
        if ok { svc::accept(i); service_result(e); }
    } else if cmd == "dismiss" { svc::dismiss(); }
    else if cmd == "config-reload" {
        if configure(e,false) { message(e,"Configuration reloaded"); }
    } else if starts_with(cmd,"workspace-") { workspace_command(e,cmd); }
    else if starts_with(cmd,"tree-sitter-") { inspect_syntax(e,cmd); }
    else if (starts_with(cmd,"dap_") || starts_with(cmd,"debug-") || cmd == "prepare_condition" ||
               cmd == "prepare_log") && !e.server_trust {
        fail(e,"Debug adapters are disabled in this workspace");
    } else if !invoke_service(e,cmd,arg) {
        if cmd == "goto_next_tabstop" || cmd == "goto_prev_tabstop" { message(e,"No active snippet"); }
        else { command_error(e,cmd,"Unavailable in this buffer"); }
    }
}

fn app_key(e: Editor&, key: const u8[:]) {
    if e.quit || e.doc < 0 { return; }
    if e.ask_trust && !e.headless {
        e.ask_trust = false;
        if key == "y" || key == "t" { workspace_command(e,"workspace-trust"); }
        else if key == "x" { workspace_command(e,"workspace-exclude"); }
        else { message(e,"Workspace settings disabled"); }
        sync_services(e);
        return;
    }
    let before = e.revision;
    e.completion_due = -1;
    if e.completion && completion_input(e,key) {
        if e.revision != before { sync_services(e); }
        return;
    }
    if e.mode == Mode.Insert && (key == "tab" || key == "S-tab") && snippet::running(svc::active) {
        let action = if key == "tab" { "goto_next_tabstop" } else { "goto_prev_tabstop" };
        if invoke_service(e,action,"") { return; }
    }
    if e.mode == Mode.Insert && svc::before_insert(e.ranges,keys::character(key) >= 0) {
        service_result(e);
        sync_services(e);
    }
    handle_key(e,key);
    if e.root_changed {
        e.root_changed = false;
        let _ = configure(e,!e.headless);
    }
    if e.request.len > 0 { handle_request(e); }
    if !e.headless || e.service_active { sync_services(e); }
    if !e.headless && e.mode == Mode.Insert && before != e.revision && e.config.auto_completion &&
       keys::character(key) >= 0 && !e.completion {
        e.completion_due = clock_ns()+e.config.completion_timeout*1000000;
    }
}

fn dispatch(e: Editor&, key: const u8[:]) {
    app_key(e,key);
    var replay: u8[>..] = [];
    while !e.quit && next_replay(e,replay) { app_key(e,replay); }
}

fn run_keys(e: Editor&, keys: const u8[:]) -> bool {
    var p = 0;
    var key: u8[>..] = [];
    while p < keys.len && !e.quit {
        p = keys::parse_macro(keys,p,key);
        if p < 0 { fail(e,"Invalid key sequence"); return false; }
        dispatch(e,key);
    }
    return true;
}

fn pasted(e: Editor&, data: const u8[:]) {
    if !encoding::valid_utf8(data) { fail(e,"Pasted text is not UTF-8"); return; }
    if e.picker.len > 0 {
        line::replace(e.query,e.picker_pos,e.picker_pos,e.picker_pos,data);
        refilter(e,true);
    } else if e.prompt_kind.len > 0 {
        line::replace(e.prompt,e.prompt_pos,e.prompt_pos,e.prompt_pos,data);
        update_prompt(e);
    } else {
        if e.completion { dismiss_completion(e); }
        paste_text(e,data);
        if e.mode != Mode.Insert { checkpoint(e); }
    }
}

fn stop(e: Editor&) {
    cancel_scan();
    if e.service_active { svc::stop(); }
    ts::shutdown();
    release(e);
}
