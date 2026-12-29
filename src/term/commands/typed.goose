// helix-term/src/commands/typed.rs. Signatures, aliases and completions
// come from the same registry as the command palette.
namespace editor;
import term.logging;
import os;
import core.chars;
import core.history;
import core.syntax;
import core.line_ending;
import core.selection;
import core.transaction;
import view.editor;
import view.document;
import view.files;
import view.clipboard;
import view.expansion;
import view.register;
import view.theme;
import tui.backend.protocol;
import term.config;
import term.keymap;
import term.commands.registry;
import term.commands.edit;
import term.commands.movement;
import term.commands.shell;
import term.commands.transform;
import term.commands.typed_files;

fn request(e: Editor&, command: const u8[:], arg: const u8[:]) {
    e.request_count = count(e);
    e.request_reg = e.register;
    e.request.clear();
    e.request.append(command);
    e.request_arg.clear();
    e.request_arg.append(arg);
}

fn show_popup(e: Editor&, title: const u8[:], body: const u8[:]) {
    e.title.clear();
    e.title.append(title);
    e.popup.clear();
    e.popup.append(body);
    e.popup_offset = 0;
}

fn set_theme(e: Editor&, name: const u8[:]) {
    if name.len == 0 { message(e,tui::active_theme(e.config.theme)); return; }
    var theme = tui::Theme {};
    if !tui::load_theme(theme,name) { fail(e,"Theme not found or invalid"); return; }
    if !e.config.view.true_color && !tui::true_color() && !tui::is_16_color(theme) {
        fail(e,"This theme requires true color. Set editor.true-color = true to enable it.");
        return;
    }
    e.config.theme.clear();
    e.config.theme.append(name);
    e.redraw = true;
}

fn set_buffer_language(e: Editor&, name: const u8[:]) {
    if name.len == 0 { message(e,syntax::language_name(e.docs[e.doc].language)); return; }
    let id = syntax::language_id(name);
    if id < 0 && name != "text" && name != "plaintext" { fail(e,"Unknown language"); return; }
    set_language(e.docs[e.doc],id);
    if name.len <= e.docs[e.doc].manual_language.cap { e.docs[e.doc].manual_language.append(name); }
    refresh_pairs(e);
    changed(e);
    hx::index_lines(e.text,e.docs[e.doc].revision);
}

fn command_error(e: Editor&, cmd: const u8[:], err: const u8[:]) {
    var msg: u8[>..] = [];
    format(msg,"'",cmd,"': ",err);
    fail(e,msg);
}

fn command_option(e: Editor&, cmd: const u8[:], key: const u8[:], value: const u8[:]) {
    let op = if cmd == "get-option" { "get" } else if cmd == "set-option" { "set" } else { "toggle" };
    var out: u8[>..] = [];
    var valid = false;
    if op == "toggle" && value.len > 0 {
        var current: u8[>..] = [];
        if config::option(e.config,key,"get","",current) {
            var next = false;
            var target: u8[>..] = [];
            for part in split(value,' ') {
                if part.len == 0 { continue; }
                if next { target.clear(); target.append(part); break; }
                if target.len == 0 { target.append(part); }
                next = part == current;
            }
            valid = config::option(e.config,key,"set",target,out);
        }
    } else { valid = config::option(e.config,key,op,value,out); }
    if !valid { fail(e,"Unknown option or invalid value"); return; }
    if op == "toggle" { out.clear(); let _ = config::option(e.config,key,"get","",out); }
    if out.len > 0 { message(e,out); }
    if key == "auto-pairs" { refresh_pairs(e); }
    if op != "get" {
        if starts_with(key,"clipboard-provider") { clipboard::install(e.config.clipboard,e.config.clipboard_data); }
        e.config_changed = true;
        if !e.config.save_after_delay { e.save_due = -1; }
    }
    e.redraw = true;
}

fn typed_register(e: Editor&, cmd: const u8[:], arg: const u8[:], value: const u8[:]) {
    if cmd == "clear-register" && arg.len == 0 {
        var ignored: u8[>..] = [];
        let _ = clipboard::transfer(false,true,"",ignored);
        let _ = clipboard::transfer(true,true,"",ignored);
        reg::clear(e.registers,-1);
        return;
    }
    let ch,p = hx::decode_char(arg,0);
    if ch < 0 || p != arg.len { fail(e,"Invalid register"); return; }
    if cmd == "clear-register" {
        if ch == '*' || ch == '+' {
            var ignored: u8[>..] = [];
            let _ = clipboard::transfer(ch == '*',true,"",ignored);
        }
        reg::clear(e.registers,ch);
        return;
    }
    if !reg::set(e.registers,ch,value) { fail(e,"Cannot write to register"); }
}

fn typed_clipboard(e: Editor&, cmd: const u8[:], separator: const u8[:], custom: bool) {
    if cmd == "show-clipboard-provider" {
        var label: u8[>..] = [];
        clipboard::describe(label);
        message(e,label);
        return;
    }
    let name = if cmd == "yank-join" { e.config.yank_register }
        else if starts_with(cmd,"primary-") { '*' } else { '+' };
    if find(cmd,"paste") >= 0 {
        let mode = if ends_with(cmd,"after") { Paste.After } else if ends_with(cmd,"before") { Paste.Before } else { Paste.Replace };
        paste_register(e,name,mode);
    } else {
        let joined = ends_with(cmd,"join");
        let sep = if custom { separator } else { eol(e.docs[e.doc]) };
        let _ = yank(e,name,!joined,joined,sep);
    }
}

fn typed_shell(e: Editor&, cmd: const u8[:], line: const u8[:]) {
    if cmd == "run-shell-command" {
        var output: u8[>..] = [];
        var errors: u8[>..] = [];
        let code = run_shell(e,line,"",output,errors);
        if errors.len > 0 { output.clear(); output.append(errors); }
        if code != 0 && output.len == 0 { fail(e,"Shell command failed"); return; }
        if trim(output).len > 0 { show_popup(e,"shell",trim_end(output)); }
        message(e,"Command run");
    } else if cmd == "insert-output" { shell_selections(e,line,"shell_insert_output"); }
    else if cmd == "append-output" { shell_selections(e,line,"shell_append_output"); }
    else if cmd == "pipe-to" { shell_selections(e,line,"shell_pipe_to"); }
    else { shell_selections(e,line,"shell_pipe"); }
}

fn typed(e: Editor&, line: const u8[:]) {
    let text = trim_start(line);
    if text.len == 0 { return; }
    let command,tail,_ = split_once(text,' ');
    let number,numeric = parse_int(command);
    if numeric && number >= 0 { goto_line(e,number-1,e.mode == Mode.Select); return; }
    let index = keys::typed(command);
    if index < 0 { command_error(e,command,"No such command"); return; }
    let spec = keys::TYPABLE[index];
    let cmd = spec.name;
    hxlog::record(hxlog::TRACE,"helix_term::commands::typed",cmd);
    var params = reg::Values {};
    var args = reg::Values {};
    var err: u8[>..] = [];
    if !cmdline::parse(e,tail,params,err,spec.raw_after) {
        command_error(e,cmd,err);
        return;
    }
    var insensitive = false;
    var reverse = false;
    var auto = true;
    var actions = true;
    var flags = true;
    var skip_visible = false;
    for _,i in params.items {
        let value = reg::get(params,i);
        if flags && value == "--" && spec.raw_after < 0 { flags = false; continue; }
        if flags && cmd == "sort" {
            if value == "--insensitive" || value == "-i" { insensitive = true; continue; }
            if value == "--reverse" || value == "-r" { reverse = true; continue; }
            if value == "-ir" || value == "-ri" { insensitive = true; reverse = true; continue; }
        }
        if flags && starts_with(cmd,"buffer-close-others") && (value == "-s" || value == "--skip-visible") {
            skip_visible = true;
            continue;
        }
        if flags && (starts_with(cmd,"write") || starts_with(cmd,"exit") || cmd == "update") {
            if value == "--no-format" { auto = false; continue; }
            if value == "--no-code-actions" { actions = false; continue; }
        }
        reg::add(args,value);
    }
    let n = args.items.len;
    if n < spec.minimum || (spec.maximum >= 0 && n > spec.maximum) {
        command_error(e,cmd,if n < spec.minimum { "Too few arguments" } else { "Too many arguments" });
        return;
    }
    let arg = reg::get(args,0);
    let value = if n > 1 { reg::get(args,1) } else { "" };
    if typed_files(e,cmd,args,auto,actions,skip_visible) { return; }
    if cmd == "noop" { return; }
    if cmd == "echo" {
        clear_status(e);
        for _,i in args.items {
            if e.status.len > 0 { e.status.push(' '); }
            e.status.append(reg::get(args,i));
        }
    } else if cmd == "indent-style" { indent_style(e,arg); }
    else if cmd == "line-ending" { line_ending(e,arg); }
    else if cmd == "set-language" { set_buffer_language(e,arg); }
    else if cmd == "set-register" || cmd == "clear-register" { typed_register(e,cmd,arg,value); }
    else if cmd == "theme" {
        set_theme(e,arg);
        if arg.len > 0 && !e.error { tui::constant_theme(e.config.view); }
    }
    else if cmd == "sort" { sort_selections(e,insensitive,reverse); }
    else if cmd == "reflow" { reflow(e,arg); }
    else if cmd == "character-info" { character_info(e); }
    else if cmd == "get-option" || cmd == "set-option" || cmd == "toggle-option" {
        command_option(e,cmd,arg,value);
    } else if cmd == "earlier" || cmd == "later" {
        let steps,time,ok = hx::parse_undo_kind(arg);
        if !ok { fail(e,"Invalid change count or duration"); return; }
        travel(e,if cmd == "earlier" { -steps } else { steps },true,time);
    } else if cmd == "goto" {
        let num,ok = parse_int(arg);
        if ok { goto_line(e,num-1,e.mode == Mode.Select); } else { fail(e,"Invalid line number"); }
    } else if find(cmd,"clipboard") >= 0 || cmd == "yank-join" {
        typed_clipboard(e,cmd,arg,n > 0);
    } else if cmd == "run-shell-command" || cmd == "pipe" || cmd == "pipe-to" ||
               cmd == "insert-output" || cmd == "append-output" {
        var shell: u8[>..] = [];
        reg::join(args," ",shell);
        typed_shell(e,cmd,shell);
    } else if cmd == "redraw" { e.redraw = true; }
    else if cmd == "format" && format_document(e,false) { return; }
    else {
        var arguments: u8[>..] = [];
        reg::join(args," ",arguments);
        request(e,cmd,arguments);
    }
}
