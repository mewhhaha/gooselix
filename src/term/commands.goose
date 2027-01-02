// helix-term/src/commands.rs -- static command dispatch and key callbacks.
namespace editor;
import term.logging;
import std;
import core.chars;
import core.selection;
import core.snippets.active;
import lsp.state;
import lsp.commands;
import core.syntax;
import core.syntax.tree_sitter;
import view.document;
import view.editor;
import view.register;
import term.keymap;
import term.commands.edit;
import term.commands.insert;
import term.commands.macros;
import term.commands.movement;
import term.commands.search;
import term.commands.syntax;
import term.commands.transform;
import term.commands.typed;
import term.commands.windows;
import term.commands.word;
import term.prompt;
import term.picker;

fn remember(e: Editor&, command: keys::Command, ch: i64) {
    e.last_motion = command;
    e.last_char = ch;
    e.last_count = count(e);
}

// These move by what a service knows about the document.
fn is_service_motion(command: svc::Command) -> bool {
    match command {
        GotoDiagnostic m => m.step == svc::Step.Next || m.step == svc::Step.Previous,
        GotoChange m => m.step == svc::Step.Next || m.step == svc::Step.Previous,
        SelectChange => true,
        _ => false,
    }
}

fn move_again(e: Editor&, command: keys::Command) {
    match command {
        Wait c => match c.waiting {
            Find f => { find_motion(e, f.forward, f.till, f.extend, e.last_char, e.last_count); },
            Textobject t => { select_object(e, e.last_char, t.around, e.last_count); },
            _ => {},
        },
        Move c => { move_motion(e, c.motion); },
        Syntax c => { syntax_command(e, c.motion); },
        _ => {},
    }
}

fn is_syntax_jump(command: keys::Command) -> bool {
    match command {
        Syntax c => match c.motion { Object => true, _ => false },
        _ => false,
    }
}

// Editor::apply_motion captures the count of the original motion. A
// count on Alt-. repeats that whole operation on the current selection.
fn repeat_motion(e: Editor&) {
    let motion = e.last_motion;
    match motion {
        NoOp => { return; },
        Ask c => { request(e, Request.Repeat { c.command }); return; },
        _ => {},
    }
    let times = count(e);
    let outer = e.count;
    e.count = e.last_count;
    defer { e.count = outer; }
    // Brent's cycle detection needs one snapshot. A paragraph motion
    // at the start of the buffer can alternate the direction of its first
    // selection even though the cursor no longer moves. Shrink can also
    // consume an expansion stack entry while preserving the same ranges.
    var before: hx::Range[>..] = [];
    var remaining = times;
    var primary = -1;
    var depth = -1;
    var span = 0;
    var power = 1;
    while remaining > 0 {
        if span == 0 && remaining > 1 {
            before.clear();
            before.append(e.ranges);
            primary = e.primary;
            depth = e.syntax_stack.len;
        }
        move_again(e, motion);
        remaining -= 1;
        if remaining == 0 { break; }
        span += 1;
        if e.primary == primary && e.syntax_stack.len == depth && before[..] == e.ranges[..] {
            if span == 1 { break; }
            // Syntax jumps remember every distinct step. Keep enough
            // complete final steps to replace the bounded jump list.
            let tail = if is_syntax_jump(motion) { min(remaining, e.jumps[e.tree.focus].entries.cap) } else { 0 };
            remaining = tail+(remaining-tail)%span;
        }
        if span == power { span = 0; power *= 2; }
    }
}

// insert_char_interactive and append_char_interactive.
fn insert_waited(e: Editor&, key: const u8[:]) {
    let n = count(e);
    if key == "ret" {
        if n != 1 { fail(e, "inserting multiple newlines not yet supported"); return; }
        insert_newline(e);
    } else if key == "tab" { insert_tab(e, n); }
    else {
        let code = keys::printable(key);
        if code >= 0 { insert_char(e, code, n); }
    }
    // Restoring the previous mode is distinct from leaving append
    // via Escape, which also moves the end of each selection back.
    e.mode = e.pending_mode;
}

fn waited_character(waiting: keys::Waiting, key: const u8[:]) -> i64 {
    match waiting {
        Find, Replace => keys::character(keys::code(key)),
        Surround => if keys::code(key) == "ret" { '\n' } else { keys::printable(key) },
        _ => keys::printable(key),
    }
}

// The source of copy_between_registers. Clipboard contents can change
// before the destination key, so take them now.
fn take_register(e: Editor&, name: i64) -> bool {
    if !reg::exists(e.registers, name) {
        var msg: u8[>..] = [];
        msg.append("register ");
        push_utf8(msg, name);
        msg.append(" is empty");
        fail(e, msg);
        return false;
    }
    var values = reg::Values {};
    read_register(e, name, values);
    e.copy_data.clear();
    e.copy_data.append(values.data);
    e.copy_items.clear();
    e.copy_items.append(values.items);
    true
}

fn copy_register(e: Editor&, from: i64, to: i64) {
    var values = reg::Values {};
    values.data.append(e.copy_data);
    values.items.append(e.copy_items);
    e.copy_data.clear();
    e.copy_items.clear();
    if !write_register(e, to, values) { return; }
    var msg: u8[>..] = [];
    format(msg, "yanked ", values.items.len, if values.items.len == 1 { " value" } else { " values" },
           " from register ");
    push_utf8(msg, from);
    msg.append(" to ");
    push_utf8(msg, to);
    message(e, msg);
}

// Returns the first of two characters once the second one arrives.
fn first_character(e: Editor&, waiting: keys::Waiting, ch: i64) -> i64 {
    let first = e.pending_ch;
    e.pending_ch = -1;
    if first < 0 {
        e.pending_ch = ch;
        e.pending = waiting;
    }
    first
}

// Returns true if the register or the command waits for another key.
fn character_callback(e: Editor&, key: const u8[:]) -> bool {
    let waiting = e.pending;
    let command: keys::Command = keys::Command.Wait { waiting };
    e.pending = keys::Waiting.None;
    match waiting {
        InsertChar => { insert_waited(e, key); return false; },
        _ => {},
    }
    let ch = waited_character(waiting, key);
    if ch < 0 {
        if waiting == keys::Waiting.ReplaceSurround && e.pending_ch >= 0 { let _ = restore_surround(e); }
        e.pending_ch = -1;
        e.copy_items.clear();
        e.copy_data.clear();
        return false;
    }
    match waiting {
        None, InsertChar => {},
        Find f => {
            find_motion(e, f.forward, f.till, f.extend, ch, count(e));
            remember(e, command, ch);
        },
        Replace => { replace_char(e, ch); },
        SelectRegister => { e.count = 0; e.register = ch; return true; },
        InsertRegister => { paste_register(e, ch, Paste.Cursor); },
        CopyRegister => {
            if e.pending_ch < 0 && !take_register(e, ch) { return false; }
            let first = first_character(e, waiting, ch);
            if first < 0 { return true; }
            copy_register(e, first, ch);
        },
        Surround => { add_surround(e, ch); },
        ReplaceSurround => {
            if e.pending_ch < 0 && !prepare_surround(e, ch, true) { return false; }
            if first_character(e, waiting, ch) < 0 { return true; }
            replace_surround(e, ch);
        },
        DeleteSurround => { if prepare_surround(e, ch, false) { change_surround(e, "", ""); } },
        Textobject t => {
            if ch == 'g' {
                remember(e, keys::Command.Ask { svc::Command.SelectChange }, ch);
                request(e, Request.Ask { svc::Command.SelectChange });
            } else {
                select_object(e, ch, t.around, count(e));
                remember(e, command, ch);
            }
        },
    }
    false
}

fn wait_for_key(e: Editor&, waiting: keys::Waiting) {
    e.pending = waiting;
    e.pending_ch = -1;
    e.callback_help_hidden = false;
    match waiting {
        InsertChar w => {
            e.pending_mode = e.mode;
            insert_mode(e, w.append);
        },
        _ => {},
    }
}

// Stay attached to plain Insert text and deletions until the triggering
// prefix is removed. Other commands invalidate the request.
fn keeps_completion(command: keys::Command) -> bool {
    match command {
        Ask c => c.command == (svc::Command.Complete { .. }),
        Insert c => match c.insert {
            Before, After, Backspace => true,
            Delete d => d.target == keys::Deletion.NextChar || d.target == keys::Deletion.NextWord,
            _ => false,
        },
        _ => false,
    }
}

fn leave_completion(e: Editor&) {
    svc::cancel_completion();
    e.completion_due = -1;
    if e.request == (Request.Ask { svc::Command.Complete { .. } }) { e.request = Request.None; }
}

// Deleting sets the selection even when it removes nothing.
fn sets_selection(command: keys::Insert) -> bool {
    match command {
        Backspace => true,
        Delete d => deletes_ahead(d.target),
        _ => false,
    }
}

fn ask_service(e: Editor&, command: svc::Command) {
    let repeats = is_service_motion(command);
    if repeats { remember(e, keys::Command.Ask { command }, -1); }
    if command == svc::Command.PrepareRename { e.rename_register = e.register; }
    request(e, Request.Ask { command });
    // Helix moves to the nearest diagnostic regardless of a count
    // on ]d or [d. A count on Alt-. still repeats that single move.
    match command {
        GotoDiagnostic => { if repeats { e.request_count = 1; e.last_count = 1; } },
        _ => {},
    }
}

fn suspend(e: Editor&) {
    // No shell could resume the leader of a session.
    if unix::hx_session_leader() != 0 { return; }
    let _ = wait_for_saves(e);
    e.suspended = true;
}

fn execute(e: Editor&, command: keys::Command) {
    if e.mode == Mode.Insert {
        e.insert_commands++;
        if !keeps_completion(command) { leave_completion(e); }
    }
    if command != keys::Command.NoOp && hxlog::enabled(hxlog::TRACE) {
        hxlog::record(hxlog::TRACE, "helix_term::commands", keys::command_name(command));
    }
    match command {
        NoOp => {},
        Move c => {
            move_motion(e, c.motion);
            if e.mode == Mode.Insert { svc::refresh_signature(); }
            match c.motion { Paragraph => { remember(e, command, -1); }, _ => {} }
        },
        Scroll c => { scroll(e, c.scroll); },
        Select c => { selection_command(e, c.selection); },
        Syntax c => {
            syntax_command(e, c.motion);
            if c.motion != keys::Syntax.MatchBrackets { remember(e, command, -1); }
        },
        Wait c => { wait_for_key(e, c.waiting); },
        Insert c => {
            if e.mode == Mode.Insert && sets_selection(c.insert) { svc::refresh_signature(); }
            insert_command(e, c.insert);
        },
        Edit c => { edit_command(e, c.edit); },
        Search c => { search_command(e, c.search); },
        Prompt c => { start_prompt(e, c.prompt); },
        Pick c => { open_picker(e, c.picker); },
        Window c => { window_command(e, c.window); },
        Ask c => { ask_service(e, c.command); },
        JumpToWord c => { word_jump(e, c.extend); },
        RepeatLastMotion => { repeat_motion(e); },
        RecordMacro => { record_macro(e); },
        ReplayMacro => { replay_macro(e); },
        Suspend => { suspend(e); },
    }
}

fn execute(e: Editor&, binding: const keys::Bound&, step: keys::Step) {
    match step {
        Command s => { execute(e, s.command); return; },
        _ => {},
    }
    if e.mode == Mode.Insert { e.insert_commands++; leave_completion(e); }
    match step {
        Typed s => { typed(e, binding.text[s.first..s.end]); },
        Macro s => { queue_macro(e, -2, binding.text[s.first..s.end], 1); },
        Command => {},
    }
}
