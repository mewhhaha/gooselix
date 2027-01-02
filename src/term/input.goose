// helix-term/src/ui/editor.rs -- one keymap for terminal input, recorded
// macros, command-line keys and the upstream integration-test driver.
namespace editor;
import std;
import core.syntax;
import core.syntax.tree_sitter;
import term.keymap;
import term.keymap.default;
import term.commands;
import term.commands.insert;
import term.commands.macros;
import term.commands.repeat;
import term.commands.word;
import term.ui.info;
import term.prompt;
import term.picker;
import view.document;
import view.editor;

fn finish_action(e: Editor&) {
    // A next-key callback is a separate event, even when the first
    // command starts in Insert. Commit before the next key can edit.
    if e.mode != Mode.Insert && finishing_repeat(e) { checkpoint(e); }
    if e.pending != keys::Waiting.None { e.register = -1; return; }
    if prompting(e) { return; }
    e.count = 0;
    e.register = -1;
}

fn input_binding(e: const Editor&, key: const u8[:], out: keys::Bound&) -> bool {
    keys::find_binding(e.config, if e.sticky.len > 0 { e.sticky_mode } else { e.mode }, e.prefix, key, out)
}

// The command of a key that runs just that one.
fn key_command(e: const Editor&, key: const u8[:]) -> keys::Command {
    var binding = keys::Bound {};
    if !input_binding(e, key, binding) || binding.action != keys::Action.Single { return keys::Command.NoOp; }
    match binding.steps[0] { Command s => s.command, _ => keys::Command.NoOp }
}

// Keymaps::contains_key looks up the pending keys from the root of the
// keymap. A digit bound only in a sticky node such as Z starts a count.
fn root_binding(e: const Editor&, key: const u8[:]) -> bool {
    let start = if e.sticky.len == 0 { 0 } else { min(e.sticky.len+1, e.prefix.len) };
    keys::bound(e.config, e.mode, e.prefix[start..], key)
}

fn repeat_entry(e: Editor&) {
    let selected = e.register;
    e.register = -1;
    defer { e.register = selected; }
    execute(e, e.insert_command);
    finish_action(e);
}

// A failed insert chord types its printable keys. A non-printable key
// such as Return or Backspace still invokes its ordinary insert binding.
// Esc cancels the chord and is not included in the replayed prefix.
fn cancelled_insert(e: Editor&, key: const u8[:]) {
    var pending: u8[>..] = [];
    let start = if e.sticky.len == 0 { 0 } else { e.sticky.len+1 };
    pending.append(e.prefix[start..]);
    if key != "esc" { pending.push(' '); pending.append(key); }
    reset_prefix(e);
    for part in split(pending, ' ') {
        let c = keys::printable(part);
        if c >= 0 { insert_char(e, c); } else { replay_binding(e, part); }
        if e.quit { break; }
    }
}

// A replayed key goes through Keymaps::get again, so a key that starts a
// chord leaves it pending. Only a single command runs, never a sequence.
fn replay_binding(e: Editor&, key: const u8[:]) {
    if key == "esc" {
        if e.prefix.len > e.sticky.len { reset_prefix(e); return; }
        e.sticky.clear();
        e.prefix.clear();
    }
    var binding = keys::Bound {};
    let found = input_binding(e, key, binding);
    if found && binding.action == keys::Action.Prefix { extend_prefix(e, key); return; }
    reset_prefix(e);
    if found && binding.action == keys::Action.Single { execute(e, binding, binding.steps[0]); }
}

// A sticky node stays active after the keys that followed it.
fn reset_prefix(e: Editor&) {
    e.prefix.clear();
    e.prefix.append(e.sticky);
}

fn extend_prefix(e: Editor&, key: const u8[:]) {
    if e.prefix.len > 0 { e.prefix.push(' '); }
    e.prefix.append(key);
}

// EditorView::handle_non_key_input sends a null key. It cancels a partial
// binding but leaves a sticky parent such as Z, the count and the register.
fn cancel_pending(e: Editor&) {
    clear_status(e);
    var count = e.count;
    var register = e.register;
    if e.pending != keys::Waiting.None {
        // The command that waits for a character already took both.
        count = 0;
        register = -1;
        let _ = character_callback(e, "esc");
    }
    reset_prefix(e);
    e.pending_keys.clear();
    clear_labels(e);
    e.count = count;
    e.register = register;
}

// helix-term/src/ui/popup.rs forwards normal keys to the editor. Only
// auto-closing popups dismiss themselves in response to an unrelated key.
fn persistent_popup(e: const Editor&) -> bool {
    e.popup_kind == tui::PopupKind.Shell || e.popup_kind == tui::PopupKind.Variables
}

// A popup opened by a late answer covers an open picker or prompt and gets
// each key first. One that was there before lies beneath them.
fn popup_on_top(e: const Editor&) -> bool {
    e.popup.len > 0 && (e.popup_over || (!picking(e) && !prompting(e)))
}

fn popup_input(e: Editor&, key: const u8[:]) -> bool {
    if key == "C-d" || key == "pagedown" { e.popup_offset += 1; return true; }
    if key == "C-u" || key == "pageup" { e.popup_offset = max(0, e.popup_offset-1); return true; }
    // A signature remains visible while an updated response is pending.
    // Esc reaches the editor, including a custom insert-mode binding.
    let signature = e.popup_kind == tui::PopupKind.Signature;
    if key == "C-c" || (key == "esc" && !signature) { e.popup.clear(); return true; }
    if !signature && !persistent_popup(e) { e.popup.clear(); }
    false
}

// One command of the binding of a key that came in the given mode.
fn run_step(e: Editor&, binding: const keys::Bound&, step: keys::Step, key: const u8[:], mode: Mode) {
    let previous = e.mode;
    let labeled = e.labels.len > 0;
    execute(e, binding, step);
    // Only the last callback waits for the next key.
    if e.pending != keys::Waiting.None && e.labels.len > 0 {
        if labeled { clear_labels(e); } else { e.pending = keys::Waiting.None; }
    }
    if e.quit || e.mode != Mode.Insert || previous == Mode.Insert { return; }
    e.insert_command = match step { Command s => s.command, _ => keys::Command.NoOp };
    e.last_insert.clear();
    // Insert-mode input is recorded after dispatch in Helix. A sequence can
    // leave Insert and re-enter on the same key.
    if mode == Mode.Insert && !repeating_insert(e) { keys::encode(key, e.last_insert); }
    e.insert_changes.clear();
    e.insert_text.clear();
}

// A next-key callback consumes an event before Insert sees it.
fn callback_key(e: Editor&, key: const u8[:]) {
    // Register, surround, and text-object callbacks drop their help
    // on completion. The next keymap lookup restores a sticky panel.
    if e.sticky.len > 0 && tui::has_callback_info(e.pending) { e.sticky_help_hidden = true; }
    if e.labels.len > 0 { label_key(e, key); }
    else if !character_callback(e, key) { finish_action(e); }
    if e.pending != keys::Waiting.None || e.labels.len > 0 { e.pending_keys.push(' '); e.pending_keys.append(key); }
    else { e.pending_keys.clear(); }
}

// Counts and dot are not in the keymap. True if the key was one of them.
fn count_or_dot(e: Editor&, key: const u8[:]) -> bool {
    let ch = keys::character(key);
    if ch >= '0' && ch <= '9' && (e.count > 0 || (ch != '0' && !root_binding(e, key))) {
        let n = 10*e.count+ch-'0';
        if n <= 100000000 { e.count = n; }
        return true;
    }
    if key != "." || e.prefix.len != e.sticky.len { return false; }
    let n = count(e);
    e.count = 0;
    if repeat_plain(e, n) { return true; }
    var repeat: u8[>..] = [];
    repeat.append(e.last_insert);
    queue_macro(e, ReplaySource.Dot, repeat, n);
    true
}

fn handle_key(e: Editor&, key: const u8[:]) {
    if key.len == 0 || e.quit || e.doc < 0 { return; }
    ts::activate(syntax::language_name(e.docs[e.doc].language));
    // Dot hands its events straight to Insert, below any prompt they open.
    let layers = !repeating_insert(e);
    if layers && popup_on_top(e) && popup_input(e, key) { return; }
    e.follow = true;
    if layers && picking(e) {
        var chosen = keys::Bound {};
        picker_key(e, key, chosen);
        for step in chosen.steps { execute(e, chosen, step); finish_action(e); }
        return;
    }
    if layers && prompting(e) {
        prompt_key(e, key);
        finish_action(e);
        return;
    }
    // The whole of dot is one key press, so a message from an event that
    // it replays stays visible.
    if layers { clear_status(e); }
    let mode = e.mode;
    // EditorView takes the selected register only for ordinary Normal
    // and Select commands. Insert events, next-key callbacks and dot
    // run with a fresh command context, leaving it for the next command.
    let preserve = mode == Mode.Insert || e.pending != keys::Waiting.None || !layers;
    let selected = e.register;
    if preserve { e.register = -1; }
    defer {
        if preserve && e.register < 0 { e.register = selected; }
        if mode == Mode.Insert && e.mode != Mode.Insert && e.popup_kind == tui::PopupKind.Signature {
            e.popup.clear();
        }
    }
    // Dot replays only the recorded Insert events, leaving callbacks
    // created during replay for the next externally dispatched key.
    if layers && (e.labels.len > 0 || e.pending != keys::Waiting.None) { callback_key(e, key); return; }
    // Looking up another replayed key hides the help of the callback, which
    // still waits for the next key typed after the dot.
    if e.pending != keys::Waiting.None { e.callback_help_hidden = true; }
    if mode == Mode.Insert && !repeating_insert(e) { keys::encode(key, e.last_insert); }
    if key == "esc" && e.prefix.len > 0 {
        if e.prefix.len > e.sticky.len {
            if mode == Mode.Insert { cancelled_insert(e, key); } else { reset_prefix(e); }
            finish_action(e);
            return;
        }
        // Esc exits the sticky node and runs the root Esc binding.
        e.prefix.clear();
        e.sticky.clear();
    }
    var binding = keys::Bound {};
    let found = input_binding(e, key, binding);
    if mode != Mode.Insert && count_or_dot(e, key) { return; }
    e.sticky_help_hidden = false;
    if found && binding.action == keys::Action.Prefix {
        extend_prefix(e, key);
        if binding.sticky {
            e.sticky_mode = mode;
            e.sticky.clear();
            e.sticky.append(e.prefix);
            finish_action(e);
        }
        return;
    }
    if found {
        for step in binding.steps {
            run_step(e, binding, step, key, mode);
            if e.quit { break; }
        }
    } else if mode == Mode.Insert {
        if e.prefix.len > e.sticky.len {
            cancelled_insert(e, key);
            finish_action(e);
            return;
        }
        let code = keys::printable(key);
        if code >= 0 { insert_typed(e, code); }
    }
    if e.pending != keys::Waiting.None || e.labels.len > 0 {
        e.pending_keys.clear();
        if e.prefix.len > 0 { e.pending_keys.append(e.prefix); e.pending_keys.push(' '); }
        e.pending_keys.append(if repeating_insert(e) { "." } else { key });
    }
    reset_prefix(e);
    finish_action(e);
}
