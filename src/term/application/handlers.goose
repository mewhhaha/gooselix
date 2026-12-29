// helix-term/src/application/handlers/ -- exchange immutable snapshots
// with language, debug and repository services between input events.
namespace editor;
import os;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.position;
import core.selection;
import core.snippets.active;
import core.syntax;
import core.transaction;
import dap.terminal;
import lsp.services;
import lsp.connections;
import lsp.result;
import lsp.state;
import lsp.commands;
import lsp.completion;
import view.document;
import view.editor;
import view.files;
import view.register;
import stdx.path;
import term.commands.typed;
import term.picker;
import term.prompt;
import term.ui.line;

fn sync_services(e: Editor&) {
    if e.doc < 0 { return; }
    for event in e.file_events {
        let old = e.event_paths[event.first..event.middle];
        let new = e.event_paths[event.middle..event.end];
        if old.len == 0 { svc::did_create(new); }
        else {
            if new.len > 0 { svc::did_move(old,new); }
            svc::closed(old);
        }
    }
    e.file_events.clear();
    e.event_paths.clear();
    let doc = e.docs[e.doc];
    let hidden = e.hidden_changed || e.config_changed;
    if e.synced_doc != e.doc || e.synced_revision != doc.revision || hidden || e.saved_docs.len > 0 {
        if e.synced_doc != e.doc || e.config_changed || e.saved_docs.len > 0 {
            var root: u8[>..] = [];
            if doc.path.len > 0 { path::workspace(path::parent(doc.path),root); }
            svc::trust(e.local_trust && root == e.root);
            svc::lsp_options(e.config.snippets,e.config.include_declaration,e.config.auto_highlight,
                             e.config.display_messages,e.config.display_progress,e.config.hint_limit);
            svc::set_enabled(e.config.lsp && e.server_trust,e.config.display_hints);
            svc::set_completion(e.config.word_completion,e.config.path_completion,e.config.word_trigger);
            if e.config_changed { dap::terminal(e.config.terminal_command,e.config.terminal_args); }
            e.config_changed = false;
        }
        var language: u8[>..] = [];
        language.append(syntax::language_name(doc.language));
        svc::sync(doc.path,e.text,language,e.cwd);
        e.synced_doc = e.doc;
        e.synced_revision = doc.revision;
        var snapshot: u8[>..] = [];
        if hidden {
            for &d,id in e.docs {
                if id == e.doc || !d.active || d.path.len == 0 { continue; }
                language.clear();
                language.append(syntax::language_name(d.language));
                snapshot.clear();
                snapshot.append(stored_text(d));
                svc::sync_hidden(d.path,snapshot,language,e.cwd);
            }
            e.hidden_changed = false;
        }
        for id in e.saved_docs {
            if id == e.doc { svc::saved(); }
            else if e.docs[id].active {
                let d .= e.docs[id];
                language.clear();
                language.append(syntax::language_name(d.language));
                snapshot.clear();
                snapshot.append(stored_text(d));
                svc::saved_hidden(d.path,snapshot,language,e.cwd);
            }
        }
        e.saved_docs.clear();
        e.service_active = true;
    }
}

fn service_jump(e: Editor&, file: const u8[:], row: i64, col: i64) {
    let split = e.picker_split;
    e.picker_split = 0;
    if file == e.docs[e.doc].path { push_jump(e); }
    if !open_path(e,file,hx::Position {},split) { return; }
    let start = hx::line_pos(e.text,max(0,row),e.docs[e.doc].revision);
    let pos = clamp(start+col,start,hx::line_end(e.text,start));
    select(e,hx::point(hx::floor_grapheme(e.text,pos)));
}

// Validate the server's base text before changing any buffer. Keep all
// edits undoable and unsaved just as if the user had typed them.
fn service_edits(e: Editor&) -> bool {
    var ids: i64[>..] = [];
    let original = e.doc;
    let mode = e.mode;
    for file in svc::result.files {
        let path = svc::result.data[file.path_a..file.path_b];
        let id = load_document(e,path);
        if id < 0 { return false; }
        let old = svc::result.data[file.old_a..file.old_b];
        let valid = if id == original { e.text == old } else { stored_text(e.docs[id]) == old };
        if !valid { fail(e,"Workspace edit cancelled: a file changed"); return false; }
        ids.push(id);
    }
    var t = hx::Transaction {};
    for edit in svc::result.edits {
        hx::change(t,edit.start,edit.end,svc::result.data[edit.a..edit.b]);
    }
    if t.edits.len > 0 && !apply(e,t) { return false; }
    if svc::result.selections.len > 0 {
        e.ranges.clear();
        e.ranges.append(svc::result.selections);
        e.primary = svc::result.primary;
        normalize(e);
        e.follow = true;
    }
    if e.mode != Mode.Insert { checkpoint(e); }
    for file,i in svc::result.files {
        switch(e,ids[i]);
        let _ = replace_document(e,svc::result.data[file.new_a..file.new_b]);
        checkpoint(e);
    }
    if e.doc != original { switch(e,original); e.mode = mode; e.hidden_changed = true; }
    return true;
}

fn service_result(e: Editor&) {
    defer { svc::clear_result(); }
    if svc::result.status.len > 0 {
        if svc::result.error { fail(e,svc::result.status); }
        else { message(e,svc::result.status); }
    }
    if svc::result.path.len > 0 {
        if svc::result.split > 0 { e.picker_split = svc::result.split; }
        service_jump(e,svc::result.path,svc::result.row,svc::result.col);
    }
    if svc::result.edits.len > 0 || svc::result.files.len > 0 || svc::result.selections.len > 0 {
        if svc::result.push_jump { push_jump(e); }
        if !service_edits(e) { return; }
    }
    if svc::result.yank.len > 0 {
        var name = if e.request_reg >= 0 { e.request_reg } else { e.config.yank_register };
        if e.request_arg.len > 0 { name = hx::char_at(e.request_arg,0); }
        if !reg::set(e.registers,name,svc::result.yank) { fail(e,"Cannot write diagnostic to register"); }
    }
    if svc::result.prompt_kind.len > 0 || svc::result.prompt.len > 0 {
        let kind = if svc::result.prompt_kind.len > 0 { svc::result.prompt_kind[..] } else { "command_mode" };
        if !start_prompt(e,kind) { fail(e,"Invalid prompt"); return; }
        e.prompt.append(svc::result.prompt);
        e.prompt_pos = e.prompt.len;
    }
    if svc::result.popup.len > 0 { show_popup(e,svc::result.title,svc::result.popup); }
    if svc::result.menu.len > 0 {
        if svc::result.completion {
            if e.mode != Mode.Insert || e.picker.len > 0 || e.prompt_kind.len > 0 { svc::dismiss(); return; }
            e.completion = true;
            e.completion_start = cursor(e);
            e.completion_items.clear();
            e.completion_items.append(svc::result.menu);
            e.completion_selected = -1;
        } else {
            picker_begin(e,"service",svc::result.title);
            e.choices.append(svc::result.menu);
            refilter(e);
        }
    }
}

fn invoke_service(e: Editor&, cmd: const u8[:], arg: const u8[:]) -> bool {
    sync_services(e);
    svc::selections(e.ranges,e.primary,e.mode == Mode.Select,e.request_count);
    let primary = e.ranges[e.primary];
    let handled = svc::command(cmd,arg,cursor(e),hx::lo(primary),hx::hi(primary));
    if svc::poll() { service_result(e); }
    return handled;
}

fn service_tick(e: Editor&) -> bool {
    if e.doc >= 0 && e.ranges.len > 0 {
        let r = e.ranges[e.primary];
        svc::focus(cursor(e),hx::lo(r),hx::hi(r));
        let enabled = e.mode == Mode.Insert && e.config.auto_signature_help && e.prompt_kind.len == 0 &&
                       e.picker.len == 0 && (e.popup.len == 0 || e.title == "Signature help");
        svc::signature_context(cursor(e),enabled,e.config.display_signature_docs);
    }
    if e.completion_due >= 0 && clock_ns() >= e.completion_due {
        e.completion_due = -1;
        if e.mode == Mode.Insert && e.prompt_kind.len == 0 && e.picker.len == 0 &&
           svc::completion_trigger(cursor(e),e.config.trigger_len) {
            let _ = invoke_service(e,"auto_completion","");
            return true;
        }
    }
    if !svc::poll() { return false; }
    service_result(e);
    sync_services(e);
    return true;
}

fn dismiss_completion(e: Editor&) {
    e.completion = false;
    e.completion_due = -1;
    e.completion_items.clear();
    e.completion_selected = -1;
    svc::dismiss();
}

fn completion_input(e: Editor&, key: const u8[:]) -> bool {
    let n = line::count(e.completion_items);
    if n < 1 { dismiss_completion(e); return false; }
    if key == "C-n" || key == "down" || (key == "tab" && !e.config.tab_supersede) {
        e.completion_selected = (e.completion_selected+1)%n;
        return true;
    }
    if key == "C-p" || key == "up" || key == "S-tab" {
        e.completion_selected = if e.completion_selected <= 0 { n-1 } else { e.completion_selected-1 };
        return true;
    }
    if (key == "ret" || key == "C-y") && (e.completion_selected >= 0 || key == "C-y") {
        svc::accept(max(0,e.completion_selected));
        e.completion = false;
        e.completion_items.clear();
        service_result(e);
        return true;
    }
    dismiss_completion(e);
    return key == "C-e";
}
