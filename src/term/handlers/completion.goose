// When Insert mode asks for completions, from helix-term/src/handlers/completion.rs
// and completion/request.rs. The terminal poll loop owns the deadline.
namespace editor;
import os;
import core.chars;
import lsp.commands;
import lsp.completion;
import term.input;
import term.keymap;
import view.document;
import view.editor;

// Entering Insert mode counts as typing. A word waits for completion-timeout
// after its last letter, a trigger character hardly at all.
// An accepted item may itself end in a trigger character.
fn trigger_completion(e: Editor&, only_character: bool = false) {
    if e.headless || !e.config.auto_completion || e.completion { return; }
    let at = cursor(e);
    if svc::completion_character(at) {
        svc::cancel_completion();
        e.completion_pos = at;
        e.completion_view = e.tree.focus;
        e.completion_due = clock_ns()+5000000;
        e.completion_fast = true;
        return;
    }
    if only_character { return; }
    let text, base = text_around(e, hx::point(at));
    if !svc::typed_letters(text, at-base, e.config.trigger_len) { return; }
    if e.completion_due < 0 {
        if svc::awaiting_completion() || svc::awaiting_local_completion() { return; }
        // Of several letters, the first that makes the word long enough counts.
        var first = at-e.typed_ahead.len;
        while first < at && !svc::typed_letters(text, first-base, e.config.trigger_len) { first += 1; }
        e.completion_pos = first;
        e.completion_view = e.tree.focus;
        e.completion_fast = false;
    }
    delay_completion(e);
}

// Only the mouse moves the cursor without canceling the trigger.
fn trigger_ready(e: const Editor&) -> bool {
    e.mode == Mode.Insert && !e.completion && !prompting(e) && !picking(e) &&
    e.tree.focus == e.completion_view && cursor(e) >= e.completion_pos
}

fn delay_completion(e: Editor&) {
    e.completion_due = clock_ns()+(if e.completion_fast { 5 } else { e.config.completion_timeout })*1000000;
}

// Deleting a part of the word keeps the pending trigger alive, unless the
// text that caused it is gone.
fn text_deleted(e: Editor&) {
    if e.completion_due < 0 { return; }
    if cursor(e) < e.completion_pos { e.completion_due = -1; }
    else { delay_completion(e); }
}

// Keys that narrow or widen the open menu instead of closing it.
fn filters(e: const Editor&, key: const u8[:]) -> bool {
    var binding = keys::Bound {};
    if !input_binding(e, key, binding) { return keys::printable(key) >= 0; }
    key_command(e, key) == (keys::Command.Insert { keys::Insert.Backspace }) || deletes_forward(e, key)
}

fn deletes_forward(e: const Editor&, key: const u8[:]) -> bool {
    match key_command(e, key) {
        Insert c => c.insert == (keys::Insert.Delete { keys::Deletion.NextChar }) ||
                    c.insert == (keys::Insert.Delete { keys::Deletion.NextWord }),
        _ => false,
    }
}
