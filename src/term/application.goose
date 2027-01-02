// helix-term/src/application.rs -- event ordering for the terminal, macro
// playback and noninteractive sessions.
namespace editor;
import os;
import core.chars;
import core.selection;
import core.syntax.transport;
import view.document;
import view.editor;
import view.sync;
import view.files;
import view.formatter;
import view.encoding;
import term.application.handlers;
import term.handlers.completion;
import term.handlers.shell;
import term.commands.edit;
import term.commands.global_search;
import term.commands.inspect;
import term.commands.insert;
import term.commands.macros;
import term.commands.repeat;
import term.commands.movement;
import term.commands.typed;
import term.configuration;
import term.input;
import term.keymap;
import term.layers;
import term.picker;
import term.ui.preview;
import term.prompt;
import term.ui.line;
import lsp.services;
import lsp.hover;
import lsp.commands;
import lsp.handlers;
import lsp.state;
import lsp.result;

// Each diagnostic or change motion sees the selections produced by the
// previous one and contributes its own jump, as it would when typed
// separately. Do not replay after switching buffers.
fn repeat_service(e: Editor&, command: svc::Command) {
    let times = e.request_count;
    let doc = e.doc;
    let revision = e.docs[doc].revision;
    e.request_count = e.last_count;
    defer { e.request_count = times; }
    var before: hx::Range[>..] = [];
    for i in times {
        let primary = e.primary;
        if i+1 < times { before.clear(); before.append(e.ranges); }
        invoke_service(e, command, "");
        if e.quit || e.doc != doc || e.docs[doc].revision != revision { break; }
        if i+1 < times && primary == e.primary && before[..] == e.ranges[..] { break; }
    }
}

fn handle_request(e: Editor&) {
    let request = e.request;
    e.request = Request.None;
    match request {
        None => {},
        Accept r => { svc::accept(r.item); service_result(e); },
        Dismiss => { svc::dismiss(); },
        ReloadConfig => { refresh_config(e); },
        Trust r => { change_trust(e, r.change); },
        Inspect r => { inspect_syntax(e, r.what); },
        Repeat r => { repeat_service(e, r.command); },
        Ask r => {
            var text: u8[>..] = [];
            text.append(e.request_arg);
            invoke_service(e, r.command, text);
        },
    }
}

enum MenuMove { Next, Previous, PageDown, PageUp }
let MENU_MOVES: Named<MenuMove>[10] = [
    Named { "down", MenuMove.Next }, Named { "C-n", MenuMove.Next }, Named { "tab", MenuMove.Next },
    Named { "up", MenuMove.Previous }, Named { "C-p", MenuMove.Previous }, Named { "S-tab", MenuMove.Previous },
    Named { "pagedown", MenuMove.PageDown }, Named { "C-d", MenuMove.PageDown },
    Named { "pageup", MenuMove.PageUp }, Named { "C-u", MenuMove.PageUp },
];

// helix-term/src/ui/select.rs -- trust and server choices are menus,
// without a filter. An unrelated key closes the menu and reaches the editor.
fn select_move(key: const u8[:], selected: i64&, n: i64, lines: i64, supersede: bool) -> bool {
    if n <= 0 || (supersede && (key == "tab" || key == "S-tab")) { return false; }
    let move, known = MENU_MOVES.named(key);
    if !known { return false; }
    let half = max(1, lines/2);
    let step = match move { Next => 1, Previous => -1, PageDown => half, PageUp => -half };
    selected = (selected+n+step%n)%n;
    true
}

// The compositor records the original event, even when a menu, popup or
// dialog consumes it. Replay sends a stored Shift modifier to the editor
// only for non-character keys, as in EditorView::canonicalize_key.
fn app_key(e: Editor&, key: const u8[:], shifted: bool = false) {
    if e.quit || e.doc < 0 { return; }
    if e.recording >= 0 && e.replaying.len == 0 && key.len > 0 {
        if !record_key(e, key, shifted) { return; }
    }
    if key.len > 2 {
        let i = keys::shift_index(key);
        if i >= 0 {
            var clean: u8[..64] = [];
            clean.append(key[..i]);
            clean.append(key[i+2..]);
            route_key(e, clean);
            uncover(e);
            return;
        }
    }
    route_key(e, key);
    uncover(e);
}

// A server's question waits below anything that opened after it.
fn question_on_top(e: const Editor&) -> bool {
    if svc::questions.len == 0 { return false; }
    let last = svc::questions[svc::questions.len-1];
    (last.above_menu || (!picking(e) && !prompting(e))) && (last.above_popup || e.popup.len == 0)
}

// True if a question consumed the key. Like the trust dialog, each one
// closes on an unrelated key and passes it on.
fn question_key(e: Editor&, key: const u8[:], supersede: bool) -> bool {
    while question_on_top(e) {
        if supersede && (key == "tab" || key == "S-tab") { return false; }
        let last .= svc::questions[svc::questions.len-1];
        if select_move(key, last.choice, last.count, e.question_page, supersede) { return true; }
        svc::answer_question(key == "ret");
        if key == "ret" || key == "esc" || key == "C-c" { return true; }
    }
    false
}

// True if the question whether to trust the workspace consumed the key.
fn trust_key(e: Editor&, key: const u8[:], supersede: bool) -> bool {
    if select_move(key, e.trust_selection, 2, 2, supersede) { return true; }
    e.ask_trust = false;
    if key == "ret" {
        change_trust(e, if e.trust_selection == 0 { trust::Change.Trust } else { trust::Change.Exclude }, true);
        sync_services(e);
        return true;
    }
    key == "esc" || key == "C-c"
}

// True if the menu of code actions consumed the key.
fn dialog_key(e: Editor&, key: const u8[:], supersede: bool) -> bool {
    if popup_on_top(e) && popup_input(e, key) { return true; }
    if select_move(key, e.choice, e.candidates.len, e.picker_page, supersede) { return true; }
    let choice = e.choice;
    hide_picker(e);
    if key == "ret" {
        svc::accept(choice);
        service_result(e);
        return true;
    }
    svc::dismiss();
    if key == "esc" || key == "C-c" { return true; }
    uncover(e);
    false
}

// Show the next signature or the hover text of the next server.
fn turn_popup(e: Editor&, delta: i64) -> bool {
    let turned = match e.popup_kind {
        Signature => svc::move_signature(delta),
        Hover => svc::move_hover(delta),
        _ => false,
    };
    if !turned { return false; }
    let offset = e.popup_offset;
    service_result(e);
    e.popup_offset = offset;
    true
}

fn follow_root(e: Editor&) {
    e.root_changed = false;
    var status: u8[>..] = [];
    status.append(e.status);
    let dropped = e.project_settings || e.project_profiles;
    if change_workspace(e) && (e.status.len == 0 || e.status == status) {
        if dropped { status.append(", settings of the previous project no longer apply"); }
        message(e, status);
    }
}

// The text before a key that filters the completion menu, which may still
// be on its way.
struct Filtering {
    waiting: bool,
    revision: i64,
    size: i64,
}

// Filter the completion menu again after a key, or close it. AHEAD is the
// text after the cursor that the key may have deleted. True if the key is done.
fn filter_completion(e: Editor&, key: const u8[:], before: Filtering, ahead: const u8[:]) -> bool {
    if e.mode == Mode.Insert {
        // At the edge of the text only deleting backward closes the menu.
        if before.revision == e.revision {
            if !deletes_forward(e, key) { dismiss_completion(e); }
            return true;
        }
        svc::selections(e.ranges, e.primary, false, e.request_count);
        if ahead.len > 0 && svc::hold_completion(cursor(e)) {
            e.completion_ahead.append(ahead[..clamp(before.size-hx::live.size, 0, ahead.len)]);
            return true;
        }
        if svc::refilter_completion(cursor(e), before.waiting) {
            if !svc::menu_ready() && e.completion {
                e.completion = false;
                e.completion_items.clear();
                e.completion_selected = -1;
            }
            service_result(e);
            return true;
        }
    }
    dismiss_completion(e);
    false
}

fn route_key(e: Editor&, key: const u8[:]) {
    let waiting = !svc::holding_paths() && svc::awaiting_local_completion() &&
                  (!e.completion || e.completion_selected < 0);
    // Word lookup depends on the query. A path scan only depends on the
    // directory and can survive another edit to the filename.
    svc::cancel_word_request();
    let supersede = e.config.tab_smart && e.config.tab_supersede;
    if e.ask_trust && !e.headless && trust_key(e, key, supersede) { return; }
    if question_key(e, key, supersede) { return; }
    if e.service_dialog && dialog_key(e, key, supersede) { return; }
    // The signature popup is a compositor layer above EditorView's
    // completion menu. A key it consumes never changes the completion.
    let signature = e.popup.len > 0 && e.popup_kind == tui::PopupKind.Signature;
    if e.completion && signature && popup_input(e, key) { return; }
    if e.popup.len > 0 && (key == "A-n" || key == "A-p") && turn_popup(e, if key == "A-n" { 1 } else { -1 }) { return; }
    if !e.completion { e.menu_ranges.clear(); e.completion_ahead.clear(); }
    let before = e.revision;
    let inserting = e.mode == Mode.Insert;
    let commands = e.insert_commands;
    if e.completion {
        clear_status(e);
        e.follow = true;
        if completion_move(e, key) { return; }
    }
    let filter = (waiting || (e.completion && e.completion_selected < 0)) && e.mode == Mode.Insert && filters(e, key);
    // An open menu stays as it is when text after the cursor goes.
    var ahead: u8[>..] = [];
    let size = hx::live.size;
    if filter && !waiting && e.ranges.len == 1 && deletes_forward(e, key) {
        hx::append_range(hx::live, cursor(e), min(size, cursor(e)+4096), ahead);
    }
    if e.completion && !filter && completion_input(e, key) {
        if e.revision != before { sync_services(e); }
        return;
    }
    if e.mode == Mode.Insert && svc::snippet_state.pending {
        // The snippet callback is a fallback. Bound commands run without
        // replacing a placeholder, unbound modified characters still can.
        let replace = keys::printable(key) >= 0 && !keys::bound(e.config, Mode.Insert, e.prefix, key);
        if svc::before_insert(e.ranges, e.primary, replace) {
            service_result(e);
            sync_services(e);
        }
    }
    if key.len == 0 && repeating_insert(e) { repeat_entry(e); }
    else { handle_key(e, key); }
    if !repeating_insert(e) { ensure_cursor(e); }
    refresh_panes(e);
    if e.root_changed { follow_root(e); }
    if before != e.revision && e.mode == Mode.Insert && e.doc >= 0 && e.ranges.len > 0 {
        svc::stage_completion(cursor(e), e.ranges, e.primary, e.tree.focus);
    }
    if e.request != Request.None { handle_request(e); }
    if e.pending_directories.len > 0 { next_directory(e); }
    if !e.headless || e.service_active { sync_services(e); }
    if filter && (waiting || e.completion) &&
       filter_completion(e, key, Filtering { waiting: waiting, revision: before, size: size }, ahead) { return; }
    if e.mode == Mode.Insert && (!inserting || before != e.revision) {
        if !inserting || commands == e.insert_commands { trigger_completion(e); }
        else { text_deleted(e); }
    }
}

fn dispatch(e: Editor&, key: const u8[:], shifted: bool = false) {
    app_key(e, key, shifted);
    var replay: u8[>..] = [];
    var before: hx::Range[>..] = [];
    var check_stable = false;
    // The whole of dot is one key press. The view only follows its result.
    var dot = false;
    while !e.quit && next_replay(e, replay, check_stable) {
        if dot && !repeating_insert(e) { ensure_cursor(e); }
        dot = repeating_insert(e);
        let i = e.replaying.len-1;
        let frame = e.replaying[i];
        let primary = e.primary;
        if check_stable { before.clear(); before.append(e.ranges); }
        app_key(e, replay);
        if check_stable && e.replaying.len == i+1 && e.primary == primary && before[..] == e.ranges[..] {
            e.replaying[i].remaining = 1;
        }
        if frame.source == ReplaySource.Dot { repeat_completion(e, frame.pos-frame.first); }
    }
    if dot { ensure_cursor(e); }
}

fn run_keys(e: Editor&, keys: const u8[:]) -> bool {
    var p = 0;
    var key: u8[>..] = [];
    while p < keys.len && !e.quit {
        p = keys::parse_macro(keys, p, key);
        if p < 0 { fail(e, "Invalid key sequence"); break; }
        dispatch(e, key);
    }
    p >= 0
}

fn pasted(e: Editor&, data: const u8[:]) {
    svc::cancel_local_completion();
    if !encoding::valid_utf8(data) { fail(e, "Pasted text is not UTF-8"); return; }
    if picking(e) && !e.service_dialog {
        line::replace(e.query, e.picker_pos, e.picker_pos, e.picker_pos, data);
        query_edited(e, true);
    } else if prompting(e) {
        line::replace(e.prompt, e.prompt_pos, e.prompt_pos, e.prompt_pos, data);
        update_prompt(e);
    } else {
        // An open menu stays. Text pasted over a preview follows the item.
        if e.completion && e.completion_selected >= 0 { let _ = completion_input(e, "paste"); }
        cancel_pending(e);
        paste_text(e, data);
        e.count = 0;
        if e.completion {
            sync_services(e);
            svc::selections(e.ranges, e.primary, false, 1);
            if !svc::hold_completion(cursor(e)) { dismiss_completion(e); }
        }
        if e.mode != Mode.Insert { checkpoint(e); }
    }
}

fn stop(e: Editor&) {
    formatter::stop();
    pick::cancel_preview(true);
    shell::stop();
    cancel_scan();
    if e.service_active { svc::stop(); }
    ts::shutdown();
    release(e);
}
