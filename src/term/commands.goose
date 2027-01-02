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

fn is_find(cmd: const u8[:]) -> bool {
    return starts_with(cmd,"find_") || cmd == "extend_next_char" || cmd == "extend_prev_char" ||
        cmd == "till_prev_char" || cmd == "extend_till_char" || cmd == "extend_till_prev_char";
}

fn needs_char(cmd: const u8[:]) -> bool {
    return is_find(cmd) || cmd == "replace" || starts_with(cmd,"surround_") ||
        starts_with(cmd,"select_textobject_") || cmd == "select_register" || cmd == "insert_register" ||
        cmd == "copy_between_registers" || cmd == "insert_char_interactive" || cmd == "append_char_interactive";
}

fn remember(e: Editor&, cmd: const u8[:], ch: i64) {
    e.last_motion.clear();
    e.last_motion.append(cmd);
    e.last_char = ch;
    e.last_count = count(e);
}

fn is_service_motion(cmd: const u8[:]) -> bool {
    cmd == "goto_next_diag" || cmd == "goto_prev_diag" ||
    cmd == "goto_next_change" || cmd == "goto_prev_change" || cmd == "select_change"
}

// Editor::apply_motion captures the count of the original motion. A
// count on Alt-. repeats that whole operation on the current selection.
fn repeat_motion(e: Editor&) {
    if e.last_motion.len == 0 { return; }
    var cmd: u8[>..] = [];
    cmd.append(e.last_motion);
    if is_service_motion(cmd) {
        request(e,"repeat_service_motion",cmd);
        return;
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
        if is_find(cmd) { find_motion(e,cmd,e.last_char,e.last_count); }
        else if starts_with(cmd,"select_textobject_") {
            select_object(e,e.last_char,ends_with(cmd,"around"),e.last_count);
        } else if cmd == "goto_next_paragraph" || cmd == "goto_prev_paragraph" {
            let _ = motion(e,cmd);
        } else { let _ = syntax_command(e,cmd); }
        remaining -= 1;
        if remaining == 0 { break; }
        span += 1;
        if e.primary == primary && e.syntax_stack.len == depth && before[..] == e.ranges[..] {
            if span == 1 { break; }
            // Syntax jumps remember every distinct step. Keep enough
            // complete final steps to replace the bounded jump list.
            var tail = 0;
            if starts_with(cmd,"goto_") && !ends_with(cmd,"_paragraph") {
                tail = min(remaining,e.jumps[e.tree.focus].entries.cap);
            }
            remaining = tail+(remaining-tail)%span;
        }
        if span == power { span = 0; power *= 2; }
    }
}

fn character_callback(e: Editor&, key: const u8[:]) -> bool {
    var cmd: u8[>..] = [];
    cmd.append(e.pending);
    e.pending.clear();
    if cmd == "insert_char_interactive" || cmd == "append_char_interactive" {
        let n = count(e);
        if key == "ret" {
            if n != 1 {
                fail(e,"inserting multiple newlines not yet supported");
                return false;
            }
            let _ = insert_command(e,"insert_newline");
        } else if key == "tab" { let _ = insert_command(e,"insert_tab",n); }
        else {
            let code = keys::printable(key);
            if code >= 0 { insert_char(e,code,n); }
        }
        // Restoring the previous mode is distinct from leaving append
        // via Escape, which also moves the end of each selection back.
        e.mode = e.pending_mode;
        return false;
    }
    let ch = if cmd == "surround_add" && keys::code(key) == "ret" { '\n' }
             else if cmd == "select_register" || cmd == "copy_between_registers" || cmd == "insert_register" ||
                starts_with(cmd,"surround_") || starts_with(cmd,"select_textobject_") {
        keys::printable(key)
    } else { keys::character(keys::code(key)) };
    if ch < 0 {
        if cmd == "surround_replace" && e.pending_ch >= 0 { let _ = restore_surround(e); }
        e.pending_ch = -1;
        e.copy_items.clear();
        e.copy_data.clear();
        return false;
    }
    if cmd == "select_register" { e.count = 0; e.register = ch; return true; }
    if cmd == "insert_register" { paste_register(e,ch,Paste.Cursor); }
    else if is_find(cmd) {
        find_motion(e,cmd,ch,count(e));
        remember(e,cmd,ch);
    } else if cmd == "replace" { replace_char(e,ch); }
    else if cmd == "copy_between_registers" || cmd == "surround_replace" {
        if e.pending_ch < 0 {
            if cmd == "surround_replace" && !prepare_surround(e,ch,true) { return false; }
            if cmd == "copy_between_registers" {
                if !reg::exists(e.registers,ch) {
                    var msg: u8[>..] = [];
                    msg.append("register ");
                    push_utf8(msg,ch);
                    msg.append(" is empty");
                    fail(e,msg);
                    return false;
                }
                var values = reg::Values {};
                read_register(e,ch,values);
                // Clipboard contents can change before the destination key.
                e.copy_data.clear();
                e.copy_data.append(values.data);
                e.copy_items.clear();
                e.copy_items.append(values.items);
            }
            e.pending_ch = ch;
            e.pending.append(cmd);
            return true;
        }
        let source = e.pending_ch;
        e.pending_ch = -1;
        if cmd == "surround_replace" { replace_surround(e, ch); }
        else {
            var values = reg::Values {};
            values.data.append(e.copy_data);
            values.items.append(e.copy_items);
            e.copy_data.clear();
            e.copy_items.clear();
            if write_register(e,ch,values) {
                var msg: u8[>..] = [];
                format(msg,"yanked ",values.items.len,if values.items.len == 1 { " value" } else { " values" }," from register ");
                push_utf8(msg,source);
                msg.append(" to ");
                push_utf8(msg,ch);
                message(e,msg);
            }
        }
    } else if cmd == "surround_add" { add_surround(e, ch); }
    else if cmd == "surround_delete" { delete_surround(e, ch); }
    else if starts_with(cmd,"select_textobject_") {
        if ch == 'g' { remember(e,"select_change",ch); request(e,"select_change",""); }
        else { select_object(e,ch,ends_with(cmd,"around"),count(e)); remember(e,cmd,ch); }
    }
    return false;
}

fn execute(e: Editor&, cmd: const u8[:]) {
    if e.mode == Mode.Insert { e.insert_commands++; }
    // Stay attached to plain Insert text and deletions until the
    // triggering prefix is removed. Other commands invalidate the request.
    if e.mode == Mode.Insert && cmd != "completion" && cmd != "insert_mode" && cmd != "append_mode" &&
       cmd != "delete_char_backward" && cmd != "delete_word_forward" && cmd != "delete_char_forward" {
        svc::cancel_completion();
        e.completion_due = -1;
        if e.request == "completion" { e.request.clear(); }
    }
    if cmd.len == 0 || cmd == "no_op" { return; }
    if cmd[0] == ':' { typed(e,cmd[1..]); return; }
    if cmd[0] == '@' { queue_macro(e,-2,cmd[1..],1); return; }
    hxlog::record(hxlog::TRACE,"helix_term::commands",cmd);
    if needs_char(cmd) {
        e.pending.clear();
        e.pending.append(cmd);
        e.pending_ch = -1;
        e.callback_help_hidden = false;
        if cmd == "insert_char_interactive" || cmd == "append_char_interactive" {
            e.pending_mode = e.mode;
            insert_mode(e,cmd == "append_char_interactive");
        }
        return;
    }
    if cmd == "goto_word" || cmd == "extend_to_word" { word_jump(e,cmd == "extend_to_word"); return; }
    if cmd == "record_macro" { record_macro(e); return; }
    if cmd == "replay_macro" { replay_macro(e); return; }
    if cmd == "repeat_last_motion" { repeat_motion(e); return; }
    if cmd == "increment" || cmd == "decrement" { increment(e,if cmd == "increment" { 1 } else { -1 }); return; }
    // No shell could resume the leader of a session.
    if cmd == "suspend" {
        if unix::hx_session_leader() != 0 { return; }
        let _ = wait_for_saves(e);
        e.suspended = true;
        return;
    }
    if cmd == "rename_symbol" { e.rename_register = e.register; request(e,"prepare_rename",""); return; }
    if cmd == "dap_edit_condition" { request(e,"prepare_condition",""); return; }
    if cmd == "dap_edit_log" { request(e,"prepare_log",""); return; }
    if picker_command(e,cmd) || start_prompt(e,cmd) { return; }
    // Resolve the key binding first. A snippet only changes the branch
    // of smart_tab that would otherwise move to the parent syntax node.
    if cmd == "smart_tab" && snippet::running(svc::active) && tab_jumps(e) {
        request(e,"goto_next_tabstop","");
        return;
    }
    if syntax_command(e,cmd) {
        if cmd == "smart_tab" { remember(e,"move_parent_node_end",-1); }
        else if cmd != "match_brackets" { remember(e,cmd,-1); }
        return;
    }
    if motion(e,cmd) {
        if e.mode == Mode.Insert { svc::refresh_signature(); }
        if cmd == "goto_next_paragraph" || cmd == "goto_prev_paragraph" { remember(e,cmd,-1); }
        return;
    }
    // These set the selection even when they delete nothing.
    if e.mode == Mode.Insert && (cmd == "delete_char_backward" || cmd == "delete_char_forward" ||
                                 cmd == "delete_word_forward" || cmd == "kill_to_line_end") { svc::refresh_signature(); }
    if insert_command(e,cmd) || scroll(e,cmd) || selection_command(e,cmd) ||
       edit_command(e,cmd) || search_command(e,cmd) || windows(e,cmd) { return; }
    if is_service_motion(cmd) {
        remember(e,cmd,-1);
        request(e,cmd,"");
        // Helix moves to the nearest diagnostic regardless of a count
        // on ]d or [d. A count on Alt-. still repeats that single move.
        if ends_with(cmd,"_diag") { e.request_count = 1; e.last_count = 1; }
    } else if keys::static_id(cmd) >= 0 { request(e,cmd,""); }
    else { fail(e,"Unknown command"); }
}
