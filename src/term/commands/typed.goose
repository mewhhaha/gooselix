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

fn request(e: Editor&, request: Request, arg: const u8[:] = "") {
    e.request_count = count(e);
    e.request_reg = e.register;
    e.request = request;
    e.request_arg.clear();
    e.request_arg.append(arg);
}

fn show_popup(e: Editor&, kind: tui::PopupKind, body: const u8[:]) {
    e.popup_kind = kind;
    e.popup.clear();
    e.popup.append(body);
    e.popup_offset = 0;
    e.popup_fresh = persistent_popup(e);
    e.popup_over = picking(e) || prompting(e);
    svc::cover_questions(false, true);
}

fn set_theme(e: Editor&, name: const u8[:], specified: bool, preview: bool) {
    if !specified {
        if preview { e.prompt_theme.clear(); }
        else {
            var current: u8[>..] = [];
            current.append(tui::active_theme(e.config.theme));
            message(e, current);
        }
        return;
    }
    var theme = tui::Theme {};
    var err: u8[>..] = [];
    if !tui::load_theme(theme, name, err) {
        // A preview ignores only names that do not load.
        if !preview || starts_with(err, "Invalid theme") { command_error(e, "theme", err); }
        return;
    }
    if !e.config.view.true_color && !tui::is_16_color(theme) {
        if !tui::protocol.active { tui::detect_capabilities(); }
        if !tui::protocol.rgb {
            command_error(e, "theme", "Unsupported theme: theme requires true color support");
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
        tui::protocol.chosen = true;
        tui::protocol.reread = true;
        e.redraw = true;
    }
}

// The first :goto since the last one that succeeded or was canceled keeps
// the selection, even if its argument turns out to be invalid.
fn remember_goto(e: Editor&) {
    if e.goto_ranges.len > 0 { return; }
    append_characters(active_text(e), e.ranges, e.goto_ranges);
    e.goto_primary = e.primary;
}

fn cancel_goto(e: Editor&) {
    if e.goto_ranges.len == 0 { return; }
    if character_bytes(active_text(e), e.goto_ranges) {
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
        if character_bytes(active_text(e), e.goto_ranges) {
            checkpoint(e);
            let view = e.tree.focus;
            let _ = remember(e.jumps[view], view, e.doc, e.goto_ranges, e.goto_primary);
        }
        e.goto_ranges.clear();
    }
    if number == 0 { return; }
    // The view follows every digit, not only the final line number.
    let pos = hx::line_pos(active_text(e), min(number-1, last_row(e)), e.docs[e.doc].revision);
    for &r in e.ranges { r = hx::put_cursor(active_text(e), r, pos, e.mode == Mode.Select); }
    normalize(e);
    e.follow = true;
    ensure_cursor(e);
}

fn set_buffer_language(e: Editor&, name: const u8[:], supplied: bool) {
    if !supplied { message(e, syntax::language_name(e.docs[e.doc].language)); return; }
    let id = if name == "text" { -1 } else { syntax::language_id(name) };
    if id < 0 && name != "text" {
        var error: u8[>..] = [];
        format(error, "invalid language id: ", name);
        command_error(e, "set-language", error);
        return;
    }
    set_language(e.docs[e.doc], id);
    detect_indent_and_line_ending(e.docs[e.doc], active_text(e));
    refresh_pairs(e);
    refresh(e);
    hx::index_lines(active_text(e), e.docs[e.doc].revision);
}

fn set_register(e: Editor&, name: const u8[:], value: const u8[:]) {
    let ch = register_named(e, "set-register", name);
    if ch >= 0 && !reg::set(e.registers, ch, value) { command_error(e, "set-register", e.registers.error); }
}

fn register_named(e: Editor&, cmd: const u8[:], name: const u8[:]) -> i64 {
    let ch, p = hx::decode_char(name, 0);
    if ch >= 0 && p == name.len { return ch; }
    var msg: u8[>..] = [];
    format(msg, "Invalid register ", name);
    command_error(e, cmd, msg);
    -1
}

fn clear_registers(e: Editor&) {
    clipboard::clear(false);
    clipboard::clear(true);
    reg::clear(e.registers, -1);
    message(e, "All registers cleared");
}

fn clear_register(e: Editor&, name: const u8[:]) {
    let ch = register_named(e, "clear-register", name);
    if ch < 0 { return; }
    let found = reg::stores(e.registers, ch) || ch == '*' || ch == '+';
    if ch == '*' || ch == '+' { clipboard::clear(ch == '*'); }
    reg::clear(e.registers, ch);
    var msg: u8[>..] = [];
    format(msg, "Register ", name, if found { " cleared" } else { " not found" });
    if found { message(e, msg); } else { fail(e, msg); }
}

// A register selected with " does not apply to typed commands.
fn typed_clip(e: const Editor&, clip: keys::Clip) -> i64 {
    if clip == keys::Clip.Register { e.config.yank_register } else { clip_register(e, clip) }
}

fn show_clipboard_provider(e: Editor&) {
    var label: u8[>..] = [];
    clipboard::describe(label);
    message(e, label);
}

fn shell_result(e: Editor&, output: const u8[:], errors: const u8[:]) {
    if errors.len > 0 { fail(e, errors); return; }
    var end = output.len;
    while end > 0 {
        let p = hx::prev_char(output, end);
        if !hx::char_is_space(hx::char_at(output, p)) { break; }
        end = p;
    }
    if end > 0 { show_popup(e, tui::PopupKind.Shell, output[..end]); }
    message(e, "Command run");
}

fn shell_tick(e: Editor&) -> bool {
    if !shell::pending() { return false; }
    var output: u8[>..] = [];
    var errors: u8[>..] = [];
    let display = !e.ask_trust && !e.service_dialog && svc::questions.len == 0 && !picking(e) && !prompting(e);
    if !shell::poll(output, errors, display) { return false; }
    shell_result(e, output, errors);
    return true;
}

fn run_shell_command(e: Editor&, line: const u8[:]) {
    var errors: u8[>..] = [];
    if !e.headless {
        if !shell::start(e, line, errors) { fail(e, errors); }
        return;
    }
    var output: u8[>..] = [];
    let _ = run_shell(e, line, "", output, errors);
    shell_result(e, output, errors);
}

fn echo(e: Editor&, args: const reg::Values&) {
    clear_status(e);
    for _, i in args.items {
        if e.status.len > 0 { e.status.push(' '); }
        e.status.append(reg::get(args, i));
    }
}

fn typed_travel(e: Editor&, cmd: const u8[:], arg: const u8[:], forward: bool) {
    var err: u8[>..] = [];
    let steps, time, ok = hx::parse_undo_kind(arg, err);
    if !ok { command_error(e, cmd, err); return; }
    if steps == 0 { message(e, if forward { "Already at newest change" } else { "Already at oldest change" }); return; }
    travel(e, if forward { steps } else { -steps }, true, time);
}

fn typed_goto(e: Editor&, arg: const u8[:]) {
    remember_goto(e);
    let number, problem = cmdline::unsigned_number(arg);
    if problem.len > 0 { command_error(e, "goto", problem); return; }
    command_goto(e, number, false);
}

// Keep the boundaries of the arguments for a service that starts later.
fn quoted_arguments(args: const reg::Values&, out: u8[>..]&) {
    for _, i in args.items { cmdline::push_quoted(out, reg::get(args, i)); }
}

// Only the command name is tokenized. The rest is a JSON stream.
fn workspace_arguments(args: const reg::Values&, out: u8[>..]&) {
    if args.items.len > 0 { cmdline::push_quoted(out, reg::get(args, 0)); }
    if args.items.len > 1 { out.push(' '); out.append(reg::get(args, 1)); }
}

fn typed(e: Editor&, line: const u8[:]) {
    let command, tail, _ = cmdline::split_command(line);
    if command.len == 0 { return; }
    let number, invalid = cmdline::unsigned_number(command);
    if invalid.len == 0 && trim(tail).len == 0 { command_goto(e, number, false); return; }
    let index = keys::typed(command);
    var err: u8[>..] = [];
    if index < 0 { format(err, "no such command: '", command, "'"); fail(e, err); return; }
    let spec .= keys::TYPABLE[index];
    hxlog::record(hxlog::TRACE, "helix_term::commands::typed", spec.name);
    var args = reg::Values {};
    var flags = 0;
    if !command_args(e, spec, tail, args, flags, err) { command_error(e, spec.name, err); return; }
    run_typed(e, spec.command, spec.name, args, flags);
}

fn run_typed(e: Editor&, command: keys::Typed, name: const u8[:], args: const reg::Values&, flags: i64) {
    let n = args.items.len;
    let given = n > 0;
    let arg = reg::get(args, 0);
    let value = if n > 1 { reg::get(args, 1) } else { "" };
    var text: u8[>..] = []; // what a service gets
    match command {
        NoOp => {},
        Echo => { echo(e, args); },
        Redraw => { e.redraw = true; },
        Open => { open_files(e, name, args, tui::Split.Replace); },
        Split c => { if given { open_files(e, name, args, c.split); } else { split_current(e, c.split); } },
        New c => { switch(e, new_scratch(e), c.split); },
        Read => { read_into_selection(e, arg); },
        Move c => { let _ = move_file(e, arg, c.force); },
        Write c => { let _ = write(e, name, args, c.force, flags, true); },
        Update => { if dirty(e) { let _ = write(e, name, args, false, flags, true); } },
        WriteQuit c => { if write(e, name, args, c.force, flags, false) { close(e, false, c.force, name); } },
        WriteCloseBuffer c => { write_and_close(e, name, args, c.force, flags); },
        Exit c => {
            if !dirty(e) { clear_status(e); }
            else if !write(e, name, args, c.force, flags, false) { return; }
            close(e, false, false, name);
        },
        WriteAll c => { let _ = write_all(e, c.force, flags, true); },
        WriteQuitAll c => { if write_all(e, c.force, flags, false) { close(e, true, c.force, name); } },
        Reload => { if wait_for_saves(e, e.doc) && !reload(e) { explain(e, name); } },
        ReloadAll => { reload_all(e); },
        Quit c => { close(e, false, c.force, name); },
        QuitAll c => { close(e, true, c.force, name); },
        QuitWithCode c => { set_exit_code(e, arg); close(e, true, c.force, name); },
        CloseBuffers c => { close_buffers(e, name, args, c.which, c.force, flags&keys::SKIP_VISIBLE != 0); },
        NextBuffer => { cycle_buffer(e, 1); },
        PreviousBuffer => { cycle_buffer(e, -1); },
        ChangeDirectory => { change_directory(e, name, arg); },
        PushDirectory => { push_directory(e); change_directory(e, name, arg); },
        PopDirectory => { pop_directory(e); },
        ShowDirectory => { show_directory(e); },
        ShowDirectoryStack => { show_directories(e); },
        OpenConfig => { text.append(e.config.config_file); open_named(e, name, text); },
        OpenLog => { text.append(e.config.log_file); open_named(e, name, text); },
        OpenWorkspaceConfig => { path::join(e.root, ".helix/config.toml", text); open_named(e, name, text); },
        Tutor => { if !open_tutor(e, text) && text.len > 0 { command_error(e, name, text); } },
        Encoding => { if !set_encoding(e, arg, given) { command_error(e, name, "unknown encoding"); } },
        Goto => { typed_goto(e, arg); },
        Language => { set_buffer_language(e, arg, given); },
        IndentStyle => { indent_style(e, arg, given); },
        LineEnding => { line_ending(e, arg, given); },
        CharacterInfo => { character_info(e); },
        Earlier => { typed_travel(e, name, arg, false); },
        Later => { typed_travel(e, name, arg, true); },
        Sort => { sort_selections(e, flags&keys::INSENSITIVE != 0, flags&keys::REVERSE != 0); },
        Reflow => { reflow(e, arg, given); },
        Format => { if !format_document(e) { request(e, Request.Ask { svc::Command.Format }); } },
        Yank c => {
            let joined = c.what == keys::Yanked.Joined;
            yank_to_register(e, typed_clip(e, c.to), !joined, joined, if given { arg } else { eol(e.docs[e.doc]) });
        },
        Paste c => { paste_register(e, typed_clip(e, c.from), c.place); },
        ShowClipboardProvider => { show_clipboard_provider(e); },
        SetRegister => { set_register(e, arg, value); },
        ClearRegister => { if given { clear_register(e, arg); } else { clear_registers(e); } },
        Shell c => { reg::join(args, " ", text); shell_selections(e, text, c.action); },
        RunShell => { reg::join(args, " ", text); run_shell_command(e, text); },
        GetOption => { get_option(e, arg); },
        SetOption => { set_option(e, arg, value); },
        ToggleOption => { toggle_option(e, arg, value); },
        Theme => { set_theme(e, arg, given, false); },
        ReloadConfig => { request(e, Request.ReloadConfig); },
        Trust c => { request(e, Request.Trust { c.change }); },
        Inspect c => { request(e, Request.Inspect { c.what }); },
        WorkspaceCommand => {
            workspace_arguments(args, text);
            request(e, Request.Ask { svc::Command.WorkspaceCommand }, text);
        },
        RestartServers => { quoted_arguments(args, text); request(e, Request.Ask { svc::Command.RestartServers },
                                                                  text); },
        StopServers => { quoted_arguments(args, text); request(e, Request.Ask { svc::Command.StopServers }, text); },
        YankDiagnostic => {
            if given && arg.len == 0 { command_error(e, name, "Invalid register "); }
            else { request(e, Request.Ask { svc::Command.YankDiagnostic }, arg); }
        },
        ResetChange => { request(e, Request.Ask { svc::Command.ResetChange }); },
        StartDebugger => { quoted_arguments(args, text); debug(e, dap::Command.Start, text); },
        ConnectDebugger => { quoted_arguments(args, text); debug(e, dap::Command.Connect, text); },
        Evaluate => { reg::join(args, " ", text); debug(e, dap::Command.Evaluate, text); },
    }
}

fn debug(e: Editor&, command: dap::Command, arg: const u8[:]) {
    request(e, Request.Ask { svc::Command.Debug { command } }, arg);
}
