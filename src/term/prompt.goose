// helix-term/src/ui/prompt.rs. Live search always starts at the saved
// selection. Cancelling restores it without an undo entry.
namespace editor;
import os;
import core.chars;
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

fn label(kind: const u8[:]) -> const u8[:] {
    if kind == "command_mode" { return ":"; }
    if kind == "select_regex" { return "select:"; }
    if kind == "split_selection" { return "split:"; }
    if kind == "keep_selections" { return "keep:"; }
    if kind == "remove_selections" { return "remove:"; }
    if kind == "search" || kind == "rsearch" { return "search:"; }
    if kind == "global_search" { return "global-search:"; }
    if kind == "shell_insert_output" { return "insert-output:"; }
    if kind == "shell_append_output" { return "append-output:"; }
    if kind == "shell_pipe" { return "pipe:"; }
    if kind == "shell_pipe_to" { return "pipe-to:"; }
    if kind == "shell_keep_pipe" { return "keep-pipe:"; }
    if kind == "rename_symbol" { return "rename-to:"; }
    if kind == "dap_edit_condition" { return "condition:"; }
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
    e.prompt_saved.clear();
    e.prompt_options.clear();
    e.prompt_complete = -1;
    e.prompt_history = -1;
    e.prompt_register = false;
    e.prompt_ranges.clear();
    e.prompt_ranges.append(e.ranges);
    e.prompt_primary = e.primary;
    return true;
}

fn prompt_register_id(e: const Editor&) -> i64 {
    if e.prompt_kind == "command_mode" { return ':'; }
    if starts_with(e.prompt_kind,"shell_") { return '|'; }
    return selected_register(e,'/');
}

fn prompt_history(e: Editor&, direction: i64) {
    var values = reg::Values {};
    read_register(e,prompt_register_id(e),values);
    if values.items.len == 0 { return; }
    if e.prompt_history == -1 {
        e.prompt_saved.clear();
        e.prompt_saved.append(e.prompt);
    }
    e.prompt_history = clamp(e.prompt_history+direction,-1,values.items.len-1);
    e.prompt.clear();
    if e.prompt_history == -1 { e.prompt.append(e.prompt_saved); }
    else { e.prompt.append(reg::get(values,e.prompt_history)); }
    e.prompt_pos = e.prompt.len;
}

fn option_labels(e: Editor&) {
    e.prompt_options.clear();
    e.prompt_base = 0;
    let input = e.prompt[..e.prompt_pos];
    let command,tail,has = split_once(input,' ');
    if !has {
        for entry in keys::TYPABLE {
            if starts_with(entry.name,command) { line::add(e.prompt_options,entry.name); }
        }
        return;
    }
    let id = keys::typed(command);
    if id < 0 { return; }
    let cmd = keys::TYPABLE[id].name;
    e.prompt_base = command.len+1;
    if cmd == "theme" {
        var themes: u8[>..] = [];
        tui::theme_names(themes);
        for name in split(themes,'\n') { if starts_with(name,tail) { line::add(e.prompt_options,name); } }
    } else if cmd == "set-language" {
        for id in syntax::language_count() {
            let item = syntax::language(id);
            if starts_with(item.name,tail) { line::add(e.prompt_options,item.name); }
        }
    } else if cmd == "open" || cmd == "vsplit" || cmd == "hsplit" || starts_with(cmd,"write") ||
              cmd == "move" || cmd == "read" || cmd == "change-current-directory" || cmd == "push-directory" {
        let start = path::last_separator(tail,' ')+1;
        let part = tail[start..];
        let slash = path::last_separator(part,'/')+1;
        e.prompt_base += start+slash;
        var dir: u8[>..] = [];
        if slash == 0 { dir.append(e.cwd); } else { path::expand_tilde(part[..slash],dir); }
        var entries: u8[>..] = [];
        if !list_dir(dir,entries) { return; }
        var full: u8[>..] = [];
        var match_name: u8[>..] = [];
        for name in split(entries,'\n') {
            if name.len == 0 || !starts_with(name,part[slash..]) { continue; }
            if e.config.hidden && name[0] == '.' && slash == part.len { continue; }
            full.clear();
            path::join(dir,name,full);
            let directory = is_dir(full);
            if ends_with(cmd,"directory") && !directory { continue; }
            match_name.clear();
            format_replaced(match_name,name," ","\\ ");
            if directory { match_name.push('/'); }
            line::add(e.prompt_options,match_name);
        }
    }
}

fn complete_prompt(e: Editor&, direction: i64) {
    if e.prompt_kind != "command_mode" { return; }
    if e.prompt_complete == -1 { option_labels(e); }
    let n = line::count(e.prompt_options);
    if n == 0 { return; }
    if e.prompt_complete == -1 && direction < 0 { e.prompt_complete = 0; }
    e.prompt_complete = (e.prompt_complete+direction+n)%n;
    var replacement: u8[>..] = [];
    replacement.append(line::nth(e.prompt_options,e.prompt_complete));
    line::replace(e.prompt,e.prompt_pos,e.prompt_base,e.prompt_pos,replacement);
    if n == 1 { e.prompt_complete = -1; e.prompt_options.clear(); }
}

fn finish_prompt(e: Editor&, commit: bool) {
    var kind: u8[>..] = [];
    kind.append(e.prompt_kind);
    let name = prompt_register_id(e);
    var input: u8[>..] = [];
    input.append(e.prompt);
    let regex = is_regex_prompt(kind);
    if regex { restore_prompt_ranges(e); }
    e.prompt_kind.clear();
    e.prompt_label.clear();
    e.prompt.clear();
    e.prompt_ranges.clear();
    e.prompt_options.clear();
    if !commit { return; }
    if input.len == 0 && (regex || starts_with(kind,"shell_")) {
        var previous = reg::Values {};
        read_register(e,name,previous);
        input.append(reg::get(previous,0));
    }
    if regex { query_regex(e,kind,input,true); }
    else if kind == "command_mode" {
        if input.len > 0 && input[0] != ' ' { let _ = reg::prepend(e.registers,':',input); }
        typed(e,input);
    } else if starts_with(kind,"shell_") {
        if input.len == 0 { return; }
        let _ = reg::prepend(e.registers,'|',input);
        var expanded: u8[>..] = [];
        var err: u8[>..] = [];
        if !cmdline::expand(e,input,expanded,err) { fail(e,err); return; }
        shell_selections(e,expanded,kind);
    } else { request(e,kind,input); }
}

fn update_prompt(e: Editor&) {
    if is_regex_prompt(e.prompt_kind) {
        restore_prompt_ranges(e);
        query_regex(e,e.prompt_kind,e.prompt,false);
        e.follow = true;
    }
}

fn prompt_key(e: Editor&, key: const u8[:]) {
    if key == "esc" || key == "C-c" { finish_prompt(e,false); return; }
    if e.prompt_register {
        e.prompt_register = false;
        let ch = keys::character(key);
        if ch < 0 { return; }
        var values = reg::Values {};
        read_register(e,ch,values);
        let text = reg::get(values,0);
        line::replace(e.prompt,e.prompt_pos,e.prompt_pos,e.prompt_pos,text);
        update_prompt(e);
        return;
    }
    if key == "ret" || key == "C-j" || key == "C-m" { finish_prompt(e,true); return; }
    if key == "C-r" { e.prompt_register = true; return; }
    if key == "tab" || key == "S-tab" {
        complete_prompt(e,if key == "tab" { 1 } else { -1 });
        return;
    }
    e.prompt_options.clear();
    e.prompt_complete = -1;
    if key == "up" || key == "C-p" { prompt_history(e,1); }
    else if key == "down" || key == "C-n" { prompt_history(e,-1); }
    else {
        if (key == "backspace" || key == "C-h") && e.prompt.len == 0 { finish_prompt(e,false); return; }
        let _ = line::edit(e.prompt,e.prompt_pos,key);
    }
    update_prompt(e);
}
