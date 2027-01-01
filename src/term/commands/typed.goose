// helix-term/src/commands/typed.rs. Signatures, aliases and completions
// come from the same registry as the command palette.
namespace editor;
import term.logging;
import os;
import core.chars;
import core.command_line;
import core.history;
import core.syntax;
import core.line_ending;
import core.selection;
import core.transaction;
import view.editor;
import view.jump;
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
import term.commands.signature;
import term.input;
import term.commands.options;
import term.commands.edit;
import term.commands.movement;
import term.commands.shell;
import term.handlers.shell;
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
    e.popup_title.clear();
    e.popup_title.append(title);
    e.popup.clear();
    e.popup.append(body);
    e.popup_offset = 0;
    e.popup_fresh = persistent_popup(e);
    e.popup_over = e.picker.len > 0 || e.prompt_kind.len > 0;
    svc::cover_questions(false,true);
}

fn set_theme(e: Editor&, name: const u8[:], specified: bool, preview: bool) {
    if !specified {
        if preview { e.prompt_theme.clear(); }
        else {
            var current: u8[>..] = [];
            current.append(tui::active_theme(e.config.theme));
            message(e,current);
        }
        return;
    }
    var theme = tui::Theme {};
    var err: u8[>..] = [];
    if !tui::load_theme(theme,name,err) {
        // A preview ignores only names that do not load.
        if !preview || starts_with(err,"Invalid theme") { command_error(e,"theme",err); }
        return;
    }
    if !e.config.view.true_color && !tui::is_16_color(theme) {
        if !tui::protocol.active { tui::detect_capabilities(); }
        if !tui::protocol.rgb {
            command_error(e,"theme","Unsupported theme: theme requires true color support");
            return;
        }
    }
    tui::refresh_views(e.tree);
    if preview {
        e.prompt_theme.clear();
        e.prompt_theme.append(name);
    } else {
        e.config.theme.clear();
        e.config.theme.append(name);
        tui::constant_theme(e.config.view);
        tui::protocol.reread = true;
        e.redraw = true;
    }
}

// The first :goto since the last one that succeeded or was canceled keeps
// the selection, even if its argument turns out to be invalid.
fn remember_goto(e: Editor&) {
    if e.goto_ranges.len > 0 { return; }
    append_characters(active_text(e),e.ranges,e.goto_ranges);
    e.goto_primary = e.primary;
}

fn cancel_goto(e: Editor&) {
    if e.goto_ranges.len == 0 { return; }
    if character_bytes(active_text(e),e.goto_ranges) {
        e.ranges.clear();
        e.ranges.append(e.goto_ranges);
        e.primary = e.goto_primary;
        normalize(e);
        // The previewed line can have scrolled the view. Unlike a canceled
        // search, it scrolls only as far as the old cursor needs.
        e.follow = true;
    }
    e.goto_ranges.clear();
}

// Update moves the cursor without changing the jump list. Validation stores
// the selection from before the first update, even after several digits.
fn command_goto(e: Editor&, number: i64, preview: bool) {
    if !preview {
        if character_bytes(active_text(e),e.goto_ranges) {
            checkpoint(e);
            let view = e.tree.focus;
            let _ = remember(e.jumps[view],view,e.doc,e.goto_ranges,e.goto_primary);
        }
        e.goto_ranges.clear();
    }
    if number == 0 { return; }
    // The view follows every digit, not only the final line number.
    let pos = hx::line_pos(active_text(e),min(number-1,last_row(e)),e.docs[e.doc].revision);
    for &r in e.ranges { r = hx::put_cursor(active_text(e),r,pos,e.mode == Mode.Select); }
    normalize(e);
    e.follow = true;
    ensure_cursor(e);
}

fn set_buffer_language(e: Editor&, name: const u8[:], supplied: bool) {
    if !supplied { message(e,syntax::language_name(e.docs[e.doc].language)); return; }
    let id = if name == "text" { -1 } else { syntax::language_id(name) };
    if id < 0 && name != "text" {
        var error: u8[>..] = [];
        format(error,"invalid language id: ",name);
        command_error(e,"set-language",error);
        return;
    }
    set_language(e.docs[e.doc],id);
    detect_indent_and_line_ending(e.docs[e.doc],active_text(e));
    refresh_pairs(e);
    refresh(e);
    hx::index_lines(active_text(e),e.docs[e.doc].revision);
}

fn typed_register(e: Editor&, cmd: const u8[:], arg: const u8[:], value: const u8[:], n: i64) {
    var msg: u8[>..] = [];
    if cmd == "clear-register" && n == 0 {
        clipboard::clear(false);
        clipboard::clear(true);
        reg::clear(e.registers,-1);
        message(e,"All registers cleared");
        return;
    }
    let ch,p = hx::decode_char(arg,0);
    if ch < 0 || p != arg.len {
        format(msg,"Invalid register ",arg);
        command_error(e,cmd,msg);
        return;
    }
    if cmd == "clear-register" {
        var found = ch == '*' || ch == '+';
        if found { clipboard::clear(ch == '*'); }
        else {
            for entry in e.registers.list {
                if entry.name == ch && entry.items.end > entry.items.start { found = true; break; }
            }
        }
        reg::clear(e.registers,ch);
        format(msg,"Register ",arg,if found { " cleared" } else { " not found" });
        if found { message(e,msg); } else { fail(e,msg); }
        return;
    }
    if !reg::set(e.registers,ch,value) { command_error(e,cmd,e.registers.error); }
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
        yank_to_register(e,name,!joined,joined,sep);
    }
}

fn shell_result(e: Editor&, output: const u8[:], errors: const u8[:]) {
    if errors.len > 0 { fail(e,errors); return; }
    var end = output.len;
    while end > 0 {
        let p = hx::prev_char(output,end);
        if !hx::char_is_space(hx::char_at(output,p)) { break; }
        end = p;
    }
    if end > 0 { show_popup(e,"shell",output[..end]); }
    message(e,"Command run");
}

fn shell_tick(e: Editor&) -> bool {
    if !shell::pending() { return false; }
    var output: u8[>..] = [];
    var errors: u8[>..] = [];
    let display = !e.ask_trust && !e.service_dialog && svc::questions.len == 0 && e.picker.len == 0 && e.prompt_kind.len == 0;
    if !shell::poll(output,errors,display) { return false; }
    shell_result(e,output,errors);
    return true;
}

fn typed_shell(e: Editor&, cmd: const u8[:], line: const u8[:]) {
    if cmd == "run-shell-command" {
        var errors: u8[>..] = [];
        if !e.headless {
            if !shell::start(e,line,errors) { fail(e,errors); }
            return;
        }
        var output: u8[>..] = [];
        let _ = run_shell(e,line,"",output,errors);
        shell_result(e,output,errors);
    } else if cmd == "insert-output" { shell_selections(e,line,"shell_insert_output"); }
    else if cmd == "append-output" { shell_selections(e,line,"shell_append_output"); }
    else if cmd == "pipe-to" { shell_selections(e,line,"shell_pipe_to"); }
    else { shell_selections(e,line,"shell_pipe"); }
}

fn typed(e: Editor&, line: const u8[:]) {
    let command,tail,_ = cmdline::split_command(line);
    if command.len == 0 { return; }
    let number,invalid = cmdline::unsigned_number(command);
    if invalid.len == 0 && trim(tail).len == 0 { command_goto(e,number,false); return; }
    let index = keys::typed(command);
    var err: u8[>..] = [];
    if index < 0 { format(err,"no such command: '",command,"'"); fail(e,err); return; }
    let spec = keys::TYPABLE[index];
    // Keep an owned name across service callbacks during file commands.
    var cmd: u8[>..] = [];
    cmd.append(spec.name);
    hxlog::record(hxlog::TRACE,"helix_term::commands::typed",cmd);
    var args = reg::Values {};
    var flags = 0;
    if !command_args(e,spec,tail,args,flags,err) { command_error(e,cmd,err); return; }
    let n = args.items.len;
    let auto = !has_flag(flags,"no-format");
    let actions = !has_flag(flags,"no-code-actions");
    let skip_visible = has_flag(flags,"skip-visible");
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
    } else if cmd == "indent-style" { indent_style(e,arg,n > 0); }
    else if cmd == "line-ending" { line_ending(e,arg,n > 0); }
    else if cmd == "set-language" { set_buffer_language(e,arg,n > 0); }
    else if cmd == "set-register" || cmd == "clear-register" { typed_register(e,cmd,arg,value,n); }
    else if cmd == "yank-diagnostic" && n > 0 && arg.len == 0 { command_error(e,cmd,"Invalid register "); }
    else if cmd == "theme" { set_theme(e,arg,n > 0,false); }
    else if cmd == "sort" { sort_selections(e,has_flag(flags,"insensitive"),has_flag(flags,"reverse")); }
    else if cmd == "reflow" { reflow(e,arg,n > 0); }
    else if cmd == "character-info" { character_info(e); }
    else if cmd == "get-option" || cmd == "set-option" || cmd == "toggle-option" {
        command_option(e,cmd,arg,value);
    } else if cmd == "earlier" || cmd == "later" {
        let steps,time,ok = hx::parse_undo_kind(arg,err);
        if !ok { command_error(e,cmd,err); return; }
        if steps == 0 {
            message(e,if cmd == "earlier" { "Already at oldest change" } else { "Already at newest change" });
        } else { travel(e,if cmd == "earlier" { -steps } else { steps },true,time); }
    } else if cmd == "goto" {
        remember_goto(e);
        let num,problem = cmdline::unsigned_number(arg);
        if problem.len > 0 { command_error(e,cmd,problem); return; }
        command_goto(e,num,false);
    } else if find(cmd,"clipboard") >= 0 || cmd == "yank-join" {
        typed_clipboard(e,cmd,arg,n > 0);
    } else if cmd == "run-shell-command" || cmd == "pipe" || cmd == "pipe-to" ||
               cmd == "insert-output" || cmd == "append-output" {
        var shell: u8[>..] = [];
        reg::join(args," ",shell);
        typed_shell(e,cmd,shell);
    } else if cmd == "redraw" { e.redraw = true; }
    else if cmd == "format" && format_document(e) { return; }
    else {
        var arguments: u8[>..] = [];
        if cmd == "debug-start" || cmd == "debug-remote" || cmd == "lsp-stop" || cmd == "lsp-restart" {
            // Preserve token boundaries through service startup and deferral.
            for _,i in args.items { cmdline::push_quoted(arguments,reg::get(args,i)); }
        } else if cmd == "lsp-workspace-command" {
            if n > 0 { cmdline::push_quoted(arguments,arg); }
            // Only the command name is tokenized. The rest is a JSON stream.
            if n > 1 { arguments.push(' '); arguments.append(value); }
        } else { reg::join(args," ",arguments); }
        request(e,cmd,arguments);
    }
}
