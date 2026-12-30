// helix-term/src/ui/prompt.rs. Live search always starts at the saved
// selection. Cancelling restores it without an undo entry.
namespace editor;
import os;
import core.chars;
import core.command_line;
import core.textobject;
import term.commands.complete;
import core.line_ending;
import core.selection;
import core.syntax;
import stdx.path;
import view.document;
import view.editor;
import view.expansion;
import view.register;
import view.theme;
import term.keymap;
import term.commands.registry;
import term.commands.movement;
import term.commands.search;
import term.commands.shell;
import term.commands.typed;
import term.ui.line;
import dap.parameters;

fn label(kind: const u8[:]) -> const u8[:] {
    if kind == "command_mode" { return ":"; }
    if kind == "select_regex" { return "select:"; }
    if kind == "split_selection" { return "split:"; }
    if kind == "keep_selections" { return "keep:"; }
    if kind == "remove_selections" { return "remove:"; }
    if kind == "search" || kind == "rsearch" { return "search:"; }
    if kind == "shell_insert_output" { return "insert-output:"; }
    if kind == "shell_append_output" { return "append-output:"; }
    if kind == "shell_pipe" { return "pipe:"; }
    if kind == "shell_pipe_to" { return "pipe-to:"; }
    if kind == "shell_keep_pipe" { return "keep-pipe:"; }
    if kind == "rename_symbol" { return "rename-to:"; }
    if kind == "dap_edit_condition" { return "condition:"; }
    if kind == "dap_parameter" { return "Argument: "; }
    if kind == "dap_edit_log" { return "log-message:"; }

    return "";
}

fn start_prompt(e: Editor&, kind: const u8[:]) -> bool {
    let title = label(kind);
    if title.len == 0 { return false; }
    e.prompt_kind.clear();
    e.prompt_kind.append(kind);
    e.prompt_label.clear();
    e.prompt_label.append(title);
    e.prompt_pos = 0;
    e.prompt.clear();
    e.prompt_original.clear();
    e.prompt_offsets.clear();
    e.prompt_matches.clear();
    if kind == "search" || kind == "rsearch" { snapshot_search(e); }
    e.prompt_dirty = true;
    e.prompt_goto = false;
    e.prompt_theme.clear();
    e.prompt_options.clear();
    e.prompt_complete = -1;
    e.prompt_history = -1;
    e.prompt_register = false;
    e.prompt_ranges.clear();
    e.prompt_ranges.append(e.ranges);
    e.prompt_primary = e.primary;
    let vp .= e.tree.nodes[e.tree.focus].vp;
    e.prompt_top = vp.top;
    e.prompt_left = vp.left;
    e.prompt_wrap = vp.wrap_offset;
    return true;
}

fn prompt_register_id(e: const Editor&) -> i64 {
    if e.prompt_kind == "command_mode" { return ':'; }
    if starts_with(e.prompt_kind,"shell_") { return '|'; }
    if is_regex_prompt(e.prompt_kind) { return selected_register(e,'/'); }
    return -1;
}

fn prompt_history(e: Editor&, direction: i64) -> bool {
    let id = prompt_register_id(e);
    if id < 0 { return false; }
    // Changing history first aborts the current preview. An empty history
    // returns immediately and must not reapply the line as an update.
    if is_regex_prompt(e.prompt_kind) {
        restore_prompt_ranges(e);
        restore_prompt_view(e);
    }
    let entry = reg::stored(e.registers,id);
    var values = reg::Values {};
    var length = entry.items.end-entry.items.start;
    if id == '#' || id == '.' { length = e.ranges.len; }
    else if id == '%' || id == '*' || id == '+' {
        read_register(e,id,values);
        length = values.items.len;
    }
    if length == 0 { return false; }
    if e.prompt_history < 0 {
        e.prompt_history = if direction > 0 { 0 } else { length-1 };
    } else { e.prompt_history = clamp(e.prompt_history+direction,0,length-1); }
    e.prompt.clear();
    if id == '#' { format(e.prompt,e.prompt_history+1); }
    else if id == '.' { e.prompt.append(hx::fragment(e.text,e.ranges[e.prompt_history])); }
    else if values.items.len > 0 { e.prompt.append(reg::get(values,e.prompt_history)); }
    else { e.prompt.append(reg::stored_value(entry,e.prompt_history)); }
    e.prompt_pos = e.prompt.len;
    return true;
}

fn finish_prompt(e: Editor&, commit: bool) {
    var kind: u8[>..] = [];
    kind.append(e.prompt_kind);
    let name = prompt_register_id(e);
    var input: u8[>..] = [];
    input.append(e.prompt);
    let regex = is_regex_prompt(kind);
    if (!commit && regex) || e.prompt_goto {
        restore_prompt_ranges(e);
        restore_prompt_view(e);
    }
    e.prompt_goto = false;
    e.prompt_theme.clear();
    e.prompt_kind.clear();
    e.prompt_label.clear();
    e.prompt.clear();
    if !regex || !commit { e.prompt_ranges.clear(); }
    e.prompt_options.clear();
    if !commit {
        if kind == "dap_parameter" { dap::cancel_parameters(); }
        return;
    }
    var previous = reg::Values {};
    if name >= 0 {
        read_register(e,name,previous,1);
        if input.len == 0 { input.append(reg::get(previous,0)); }
    }
    if regex {
        if input.len > 0 && input != reg::get(previous,0) { let _ = push_pattern(e,name,input); }
        query_regex(e,kind,input,true);
        e.prompt_ranges.clear();
    } else if kind == "command_mode" {
        if input.len > 0 && input != reg::get(previous,0) { let _ = reg::prepend(e.registers,':',input); }
        typed(e,input);
    } else if starts_with(kind,"shell_") {
        if input.len == 0 { return; }
        if input != reg::get(previous,0) { let _ = reg::prepend(e.registers,'|',input); }
        var expanded: u8[>..] = [];
        var err: u8[>..] = [];
        if !cmdline::expand(e,input,expanded,err) { fail(e,err); return; }
        shell_selections(e,expanded,kind);
    } else { request(e,kind,input); }
}

fn preview_command(e: Editor&) {
    if e.prompt_goto { restore_prompt_ranges(e); e.prompt_goto = false; }
    e.prompt_theme.clear();
    let command,tail,_ = cmdline::split_command(e.prompt);
    if command.len == 0 { return; }
    let id = keys::typed(command);
    let name = if id >= 0 { keys::TYPABLE[id].name } else { "" };
    if name == "theme" {
        let theme = trim(tail);
        if theme.len > 0 && tui::theme_index(theme) >= 0 { e.prompt_theme.append(theme); }
        return;
    }
    let num,ok = parse_int(if name == "goto" { trim(tail) } else { command });
    if ok && num >= 0 && (name == "goto" || trim(tail).len == 0) {
        let pos = hx::line_pos(e.text,clamp(num-1,0,last_row(e)),e.docs[e.doc].revision);
        for &r in e.ranges { r = hx::put_cursor(e.text,r,pos,e.mode == Mode.Select); }
        normalize(e);
        e.follow = true;
        e.prompt_goto = true;
    }
}

fn update_prompt(e: Editor&) {
    e.prompt_dirty = true;
    e.prompt_complete = -1;
    if e.prompt_kind == "command_mode" { preview_command(e); }
    else if is_regex_prompt(e.prompt_kind) {
        query_regex(e,e.prompt_kind,e.prompt,false);
    }
}

fn prompt_key(e: Editor&, key: const u8[:]) {
    if key == "esc" || key == "C-c" { finish_prompt(e,false); return; }
    if key == "ret" {
        if e.prompt_complete >= 0 && ends_with(e.prompt,"/") && !e.prompt_dirty {
            e.prompt_dirty = true;
            e.prompt_complete = -1;
        } else { finish_prompt(e,true); }
        return;
    }
    if key == "C-r" {
        e.prompt_register = true;
        update_prompt(e);
        register_labels(e);
        return;
    }
    if key == "C-s" {
        let word = hx::textobject_word(e.text,e.ranges[e.primary],false,false);
        line::replace(e.prompt,e.prompt_pos,e.prompt_pos,e.prompt_pos,hx::fragment(e.text,word));
        update_prompt(e);
        return;
    }
    if key == "C-q" { e.prompt_complete = -1; return; }
    if key == "tab" || key == "S-tab" {
        complete_prompt(e,if key == "tab" { 1 } else { -1 });
        if e.prompt_kind == "command_mode" { preview_command(e); }
        else if is_regex_prompt(e.prompt_kind) { query_regex(e,e.prompt_kind,e.prompt,false); }
        return;
    }
    if key == "up" || key == "C-p" { if !prompt_history(e,1) { return; } }
    else if key == "down" || key == "C-n" { if !prompt_history(e,-1) { return; } }
    else {
        let before = e.prompt.len;
        if !line::edit(e.prompt,e.prompt_pos,key,!e.prompt_register) {
            // Ctrl-r installs a one-shot character handler. Bound actions
            // like Ctrl-b still run without consuming the next character.
            let ch = keys::printable(key);
            if !e.prompt_register || ch < 0 { return; }
            e.prompt_register = false;
            var values = reg::Values {};
            read_register(e,ch,values,1);
            line::replace(e.prompt,e.prompt_pos,e.prompt_pos,e.prompt_pos,reg::get(values,0));
        } else if e.prompt.len == before { return; }
    }
    e.prompt_options.clear();
    e.prompt_complete = -1;
    update_prompt(e);
}
