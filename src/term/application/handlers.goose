// helix-term/src/application/handlers/ -- exchange immutable snapshots
// with language, debug and repository services between input events.
namespace editor;
import term.logging;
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
import lsp.progress;
import lsp.connections;
import lsp.result;
import lsp.requests;
import lsp.edits;
import lsp.state;
import lsp.commands;
import lsp.completion;
import view.document;
import view.editor;
import view.files;
import view.sync;
import view.register;
import stdx.path;
import term.commands.typed;
import term.commands.repeat;
import term.commands.goto_file;
import term.commands.movement;
import term.handlers.shell;
import term.layers;
import term.picker;
import term.prompt;
import term.ui.line;
import term.ui.text_decorations.diagnostics;

// helix-term/src/handlers/prompt.rs closes a prompt when a document or a
// split takes the focus.
fn close_prompt(e: Editor&) {
    if prompting(e) { finish_prompt(e,false); }
}

let PARAMETER: Prompt = Prompt.Answer { svc::Command.Debug { dap::Command.Parameter } };

fn service_jump(e: Editor&, file: const u8[:], row: i64, col: i64) -> bool {
    let split = e.picker_split;
    e.picker_split = tui::Split.Replace;
    if load_document(e,file) < 0 {
        var reason: u8[>..] = [];
        if svc::result.stack_frame {
            format(reason,"Unable to jump to stack frame: ",e.status);
            fail(e,reason);
            return false;
        }
        let meta = path::metadata(file);
        if meta.exists && !path::regular(meta) { reason.append("IrregularFile"); }
        else { reason.append(e.status); }
        var msg: u8[>..] = [];
        format(msg,"failed to open path: \"",file,"\": ",reason);
        fail(e,msg);
        return false;
    }
    close_prompt(e);
    if file == e.docs[e.doc].path { push_jump(e); }
    if !open_resolved(e,file,hx::Position {},split) { return false; }
    if row < 0 { return true; }
    let start = hx::line_pos(active_text(e),max(0,row),e.docs[e.doc].revision);
    let pos = clamp(start+col,start,hx::line_end(active_text(e),start));
    select(e,hx::point(hx::floor_grapheme(active_text(e),pos)));
    return true;
}

// helix-term/src/application.rs::handle_show_document. A local
// showDocument request may arrive while the user is typing into a
// picker or prompt. Load in the background unless takeFocus overrides
// the overlay, and keep the server selection for a later activation.
fn show_document(e: Editor&) -> bool {
    if svc::result.external {
        if e.headless { return false; }
        // The server never learns whether a program could open the URL.
        if !shell::open_external(svc::result.url) { fail(e,"Opening URL in external program failed"); }
        return true;
    }
    let meta = path::metadata(svc::result.path);
    if meta.exists && !path::regular(meta) { return false; }
    let id = load_document(e,svc::result.path);
    if id < 0 { return false; }
    let overlay = e.ask_trust || e.service_dialog || svc::questions.len > 0 || picking(e) ||
                  e.popup.len > 0 || prompting(e) || e.completion;
    let replace = svc::result.take_focus || !overlay;
    if replace {
        close_prompt(e);
        // Showing the current document again still leaves a jump behind.
        switch(e,id);
    }
    if svc::result.selections.len == 0 { return true; }
    let r = svc::result.selections[0];
    if id == e.doc {
        select(e,r);
        if replace { center_jump(e); }
    } else {
        let view = e.tree.focus;
        var index = state_index(e,view,id);
        if index < 0 {
            index = e.views.len;
            e.views.push(ViewState { view:view, doc:id, .. });
        }
        var ranges: hx::Range[>..] = [];
        ranges.push(r);
        var primary = 0;
        hx::ensure_invariants(stored_text(e.docs[id]),ranges,primary);
        store_selection(e.views[index],ranges,primary);
    }
    return true;
}

fn service_result(e: Editor&, late: bool = false) {
    defer { svc::clear_result(); }
    if svc::result.clear_status { clear_status(e); }
    if svc::result.status.len > 0 {
        if svc::result.error { fail(e,svc::result.status); }
        else { message(e,svc::result.status); }
    }
    if svc::result.show_document {
        let success = show_document(e);
        // The server learns about a newly opened file before the answer.
        sync_services(e);
        svc::document_shown(success);
        return;
    }
    if svc::result.url.len > 0 {
        open_url(e,svc::result.url,svc::result.split);
        if e.pending_directories.len > 0 { next_directory(e); }
    }
    if svc::result.path.len > 0 {
        if svc::result.split != tui::Split.Replace { e.picker_split = svc::result.split; }
        var file: u8[>..] = [];
        file.append(svc::result.path);
        if !service_jump(e,file,svc::result.row,svc::result.col) {
            // Returned byte ranges are relative to the target document.
            if svc::has_workspace_edits() { svc::edits_applied(false); }
            return;
        }
    }
    if svc::has_workspace_edits() || svc::result.selections.len > 0 {
        if svc::result.push_jump { push_jump(e); }
        let selecting = late && !svc::has_workspace_edits() && e.mode != Mode.Insert;
        let ok = service_edits(e);
        svc::edits_applied(ok);
        if !ok { return; }
        // Selected references replace the selection when the answer
        // arrives. The view follows them on the next key.
        if selecting { e.follow = false; }
    }
    // Every goto, picker and stack frame lands in the middle of the view.
    if svc::result.center { center_jump(e); }
    if svc::result.show_diagnostic && (svc::result.path.len > 0 || svc::result.selections.len > 0) {
        let view = e.tree.focus;
        let at = cursor(e);
        let row = hx::line_number(active_text(e),at,e.docs[e.doc].revision);
        tui::show_diagnostic_now(e.tree.nodes[view].vp,(view << 32) | e.doc,row,at);
    }
    if svc::diagnostic_yank.items.len > 0 {
        let name = svc::result.yank_register;
        var msg: u8[>..] = [];
        if reg::write(e.registers,name,svc::diagnostic_yank) {
            let count = svc::diagnostic_yank.items.len;
            format(msg,"Yanked ",count,if count == 1 { " diagnostic" } else { " diagnostics" }," to register ");
            push_utf8(msg,name);
            message(e,msg);
        } else { command_error(e,"yank-diagnostic",e.registers.error); }
    }
    if svc::result.ask != svc::Ask.Nothing {
        let prompt = match svc::result.ask { Value q => Prompt.Answer { q.command }, _ => Prompt.Command };
        cover_picker(e);
        cover_prompt(e);
        start_prompt(e,prompt);
        if prompt == PARAMETER {
            e.prompt_label.clear();
            e.prompt_label.append(svc::result.title);
            // Completions first appear after an edit. An empty answer
            // stands for the parameter's default.
            e.prompt_dirty = false;
        }
        e.prompt.append(svc::result.prompt);
        e.prompt_pos = e.prompt.len;
    }
    if svc::result.dismiss_signature && e.popup_kind == tui::PopupKind.Signature { e.popup.clear(); }
    // The output of a shell command or a debugger stays until it is closed.
    let covered = e.popup.len > 0 && persistent_popup(e) && svc::result.popup_kind == tui::PopupKind.Signature;
    if svc::result.popup.len > 0 && !covered { show_popup(e,svc::result.popup_kind,svc::result.popup); }
    if svc::menu_ready() || svc::result.empty_menu {
        if svc::result.completion {
            if svc::result.empty_menu { dismiss_completion(e); return; }
            if e.mode != Mode.Insert || picking(e) || prompting(e) { svc::dismiss(); return; }
            if svc::result.completion_row >= 0 {
                if !e.completion { return; }
                let at = hx::line_pos(e.completion_items,svc::result.completion_row);
                let end = hx::line_end(e.completion_items,at);
                var pos = at;
                line::replace(e.completion_items,pos,at,end,svc::result.menu);
                return;
            }
            let refresh = e.completion && svc::result.refresh_menu;
            e.completion_due = -1;
            e.completion = true;
            e.completion_items.clear();
            e.completion_items.append(svc::result.menu);
            e.completion_selected = if refresh {
                min(e.completion_selected, svc::menu_count() - 1)
            } else { -1 };
        } else {
            if svc::result.refresh_menu {
                // A workspace-symbol reply replaces its rows while preserving
                // the user's query, cursor and preview visibility.
                if e.picker != Picker.Service || e.table != svc::result.table { return; }
                e.choices.clear();
                e.targets.clear();
                e.choice_data.clear();
                e.preview.clear();
                e.preview_name.clear();
                e.preview_index = -1;
            } else {
                // A second code action menu replaces the one that is open.
                if !e.service_dialog || !svc::result.dialog { cover_picker(e); }
                picker_begin(e,Picker.Service,svc::result.table);
            }
            e.dynamic_symbols = svc::result.dynamic_symbols;
            e.service_dialog = svc::result.dialog;
            e.service_preview = svc::result.preview;
            e.choices.append(svc::result.menu);
            refilter(e);
        }
    }
}

fn invoke_service(e: Editor&, command: svc::Command, arg: const u8[:]) {
    let auto = command == (svc::Command.Complete { auto: true });
    let completes = auto || command == (svc::Command.Complete { .. });
    if completes && !auto && repeating_insert(e) { return; }
    sync_services(e);
    svc::selections(e.ranges,e.primary,e.mode == Mode.Select,e.request_count);
    let primary = e.ranges[e.primary];
    place_cursors(e);
    svc::completion_context(e.mode == Mode.Insert && !picking(e) && !prompting(e));
    if hxlog::enabled(hxlog::DEBUG) {
        hxlog::record(hxlog::DEBUG,"helix_term::application","Service request ",
                      keys::command_name(keys::Command.Ask { command }));
    }
    // A provider can reply after more typing. Keep the undo checkpoint
    // at its request, before any keys that filtered the pending results.
    if e.mode == Mode.Insert && completes {
        e.completion_due = -1;
        completion_point(e);
    }
    svc::command(command,arg,cursor(e),hx::lo(primary),hx::hi(primary));
    svc::prompt_active(prompting(e));
    svc::menu_open(e.picker == Picker.Service);
    let immediate = svc::busy();
    if svc::poll() { service_result(e,!immediate); }
}

fn completion_wait(e: const Editor&, timeout: i64) -> i64 {
    if e.completion_due < 0 { return timeout; }
    clamp((e.completion_due-clock_ns()+999999)/1000000,0,timeout)
}

fn service_tick(e: Editor&) -> bool {
    if e.doc >= 0 && e.ranges.len > 0 {
        place_cursors(e);
        svc::completion_context(e.mode == Mode.Insert && !picking(e) && !prompting(e));
        let enabled = e.mode == Mode.Insert && e.config.auto_signature_help && !prompting(e) && !picking(e);
        let visible = e.popup.len > 0 && e.popup_kind == tui::PopupKind.Signature;
        svc::signature_context(cursor(e),enabled,e.config.display_signature_docs,visible);
    }
    if e.completion_due >= 0 && clock_ns() >= e.completion_due {
        e.completion_due = -1;
        if trigger_ready(e) {
            invoke_service(e,svc::Command.Complete { auto: true },"");
            svc::completion_origin(e.completion_pos);
            return true;
        }
    }
    svc::prompt_active(prompting(e));
    svc::menu_open(e.picker == Picker.Service);
    let changed = svc::poll();
    if changed { service_result(e,true); sync_services(e); }
    if save_tick(e) { sync_services(e); return true; }
    return changed;
}

fn dismiss_completion(e: Editor&) {
    svc::cancel_completion();
    e.completion = false;
    e.completion_due = -1;
    e.completion_items.clear();
    e.completion_selected = -1;
    svc::dismiss();
}

// The fork edits the document for a preview and edits it back when C-c
// cancels it. A replacement leaves both in the history: the document stays
// modified and the next undo has nothing visible to revert. A pure insertion
// and its removal cancel out.
fn record_cancelled_preview(e: Editor&) {
    var edits: svc::Edit[>..] = [];
    var replacement: u8[>..] = [];
    if svc::completion_preview(e.completion_selected,replacement,edits) < 0 { return; }
    let text = active_text(e);
    var t = hx::Transaction {};
    for edit in edits {
        if edit.end > edit.start { hx::change(t,edit.start,edit.end,text[edit.start..edit.end]); }
    }
    if hx::prepare(t,text.len) { hx::record(e.history,e.docs[e.doc].branch,text,e.ranges,e.primary,t); }
}

// Helix previews an item on the text from when the menu opened, so text
// deleted ahead of the cursor since then comes back.
fn restore_ahead(e: Editor&) {
    if e.completion_ahead.len == 0 { return; }
    let at = cursor(e);
    var t = hx::Transaction {};
    hx::change(t,at,at,e.completion_ahead);
    e.completion_ahead.clear();
    let range = e.ranges[e.primary];
    if !apply(e,t) { return; }
    e.ranges.clear();
    e.ranges.push(range);
    sync_services(e);
    svc::selections(e.ranges,e.primary,false,1);
    let _ = svc::hold_completion(at);
}

fn select_item(e: Editor&, item: i64) {
    restore_ahead(e);
    e.completion_selected = item;
    svc::select_completion(item);
}

// Keys that the open menu consumes before the editor sees them.
fn completion_move(e: Editor&, key: const u8[:]) -> bool {
    // Navigation uses the full set of actions, including off-screen rows.
    let n = svc::menu_count();
    if n < 1 { dismiss_completion(e); return false; }
    if key == "C-n" || key == "down" || (key == "tab" && !(e.config.tab_smart && e.config.tab_supersede)) {
        select_preview(e,(e.completion_selected+1)%n);
        return true;
    }
    if key == "C-p" || key == "up" || key == "S-tab" {
        select_preview(e,if e.completion_selected <= 0 { n-1 } else { e.completion_selected-1 });
        return true;
    }
    if key == "pageup" || key == "C-u" || key == "pagedown" || key == "C-d" {
        let half = max(1,min(n,e.completion_height)/2);
        let prev = key == "pageup" || key == "C-u";
        let base = max(0,e.completion_selected);
        select_preview(e,if prev { (base+n-half)%n } else if e.completion_selected < 0 { 0 } else { (base+half)%n });
        return true;
    }
    if key == "C-c" {
        record_cancelled_preview(e);
        dismiss_completion(e);
        // Restoring the original selection retriggers any open signature
        // session, even when the completion had displaced its popup.
        svc::retrigger_signature();
        return true;
    }
    false
}

// Helix previews an item in the document, which sets the selection.
fn select_preview(e: Editor&, index: i64) {
    select_item(e,index);
    if e.config.preview_completion { svc::refresh_signature(); }
}

// Any other key accepts the selected item or closes the menu.
fn commit_completion(e: Editor&) {
    svc::accept(e.completion_selected,completion_budget(e));
    svc::cancel_completion();
    remember_completion(e);
    e.completion = false;
    e.completion_items.clear();
    service_result(e);
    sync_services(e);
}

fn completion_input(e: Editor&, key: const u8[:]) -> bool {
    var binding = keys::Bound {};
    let bound = input_binding(e,key,binding);
    let idle = !bound && e.prefix.len == 0 && keys::printable(key) < 0;
    // A selected item is committed before the next key is processed. Escape
    // also leaves Insert mode. A preview never reaches the language server.
    if e.completion_selected >= 0 {
        commit_completion(e);
        trigger_completion(e,true);
        return key == "ret" || idle;
    }
    // Only a command or a typed character closes the menu, except that
    // asking again keeps the one that is already open.
    if idle || key_command(e,key) == (keys::Command.Ask { svc::Command.Complete { .. } }) { return true; }
    if bound && binding.action == keys::Action.Prefix { return false; }
    dismiss_completion(e);
    return false;
}
