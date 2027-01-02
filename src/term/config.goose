// helix-term/src/config.rs and helix-view/src/editor.rs. The editor uses
// the same option handlers at startup and for :set, :toggle and :get.
namespace config;
import os;
import stdx.string_list;
import core.chars;
import term.settings;
import term.config.validation;
import stdx.path;
import stdx.named;
import view.graphics;
import view.settings;
import view.setting_names;
import view.clipboard;

// Rust stores sizes and millisecond delays in unsigned 64-bit fields.
// Preserve the exact value for serialization. No document can reach
// 2^31 cells, and a timer must fit in the signed nanosecond clock even
// after adding the current time. Clamp only the operational value.
const MAX_SIZE: i64 = 2147483647;
const MAX_DELAY_MS: i64 = 4611686018427;

// A setting that can be null holds -1 then.
fn unsigned(c: editor::Config&, setting: tui::Setting, target: i64&, access: tui::Access, value: const u8[:], out: u8[>..]&, limit: i64) -> bool {
    let large .= c.large_numbers;
    var slot = -1;
    for &entry, i in large { if entry.setting == setting { slot = i; break; } }
    match access {
        Get => {
            if slot >= 0 { format_uint(out, large[slot].number); }
            else if target < 0 { out.append("null"); }
            else { format(out, target); }
        },
        Set => {
            let missing = setting == tui::Setting.FilePickerMaxDepth && value == "null";
            let n, ok = parse_uint(value);
            if !missing && !ok { return false; }
            if slot >= 0 {
                large[slot] = large[large.len-1];
                large.pop_n(1);
            }
            if missing { target = -1; }
            else if n > (limit as u64) {
                large.push(editor::LargeNumber { setting: setting, number: n });
                target = limit;
            } else { target = n as i64; }
        },
    }
    true
}

fn text_field(target: u8[>..]&, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(target); },
        Set => { target.clear(); target.append(value); },
    }
    true
}

fn arguments(target: u8[>..]&, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { string_list::write(target, out); },
        Set => {
            var args: u8[>..] = [];
            if !string_list::read(value, args) { return false; }
            target.clear();
            target.append(args);
        },
    }
    true
}

fn register(target: i64&, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { push_utf8(out, target); },
        Set => {
            if value.len == 0 || hx::next_char(value, 0) != value.len { return false; }
            target = hx::char_at(value, 0);
        },
    }
    true
}

fn shell(c: editor::Config&, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    var words: u8[>..] = [];
    if access == tui::Access.Get {
        if c.shell_present { words.append(c.shell); words.push(0); }
        words.append(c.shell_args);
        return arguments(words, access, value, out);
    }
    if !arguments(words, access, value, out) { return false; }
    c.shell_present = words.len > 0;
    let program, rest, _ = split_once(words, 0);
    c.shell.clear(); c.shell.append(program);
    c.shell_args.clear(); c.shell_args.append(rest);
    true
}

let LINE_ENDINGS: Named<editor::LineEnding>[3] = [
    Named { "native", editor::LineEnding.Native }, Named { "lf", editor::LineEnding.Lf },
    Named { "crlf", editor::LineEnding.Crlf },
];
let TRUST_LEVELS: Named<editor::TrustLevel>[3] = [
    Named { "none", editor::TrustLevel.None }, Named { "servers", editor::TrustLevel.Servers },
    Named { "insecure", editor::TrustLevel.Insecure },
];
let START_POSITIONS: Named<bool>[2] = [Named { "current", false }, Named { "previous", true }];

fn hint_limit(c: editor::Config&, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { if c.hint_limit == 0 { out.append("null"); return true; } },
        Set => { if value == "null" { c.hint_limit = 0; return true; } },
    }
    tui::integer(c.hint_limit, access, value, out, 1, 255)
}

// A missing optional value differs from an explicit value equal to its
// fallback. Rendering always operates on concrete values.
fn wrap_bit(setting: tui::Setting) -> i64 {
    match setting {
        SoftWrapMaxWrap => 1,
        SoftWrapMaxIndentRetain => 2,
        SoftWrapWrapAtTextWidth => 4,
        SoftWrapWrapIndicator => 8,
        SoftWrapEnable => 16,
        _ => 0,
    }
}

fn wrap_is_set(c: const editor::Config&, setting: tui::Setting) -> bool { c.wrap_set&wrap_bit(setting) != 0 }

// Returns false for a setting that cannot be null.
fn reset_wrap(c: editor::Config&, setting: tui::Setting) -> bool {
    let v = tui::Options {};
    match setting {
        SoftWrapMaxWrap => { c.view.max_wrap = v.max_wrap; },
        SoftWrapMaxIndentRetain => { c.view.max_indent_retain = v.max_indent_retain; },
        SoftWrapWrapAtTextWidth => { c.view.wrap_at_text_width = v.wrap_at_text_width; },
        SoftWrapWrapIndicator => {
            c.view.wrap_indicator = v.wrap_indicator;
            tui::replace_layout(c.view.layout, c.layout_bytes, tui::LAYOUT_MARKER, "");
        },
        SoftWrapEnable => { c.view.soft_wrap = v.soft_wrap; },
        _ => { return false; },
    }
    c.wrap_set &= ~wrap_bit(setting);
    true
}

fn get(c: editor::Config&, setting: tui::Setting, out: u8[>..]&) -> bool {
    if wrap_bit(setting) != 0 && !wrap_is_set(c, setting) { out.append("null"); return true; }
    option(c, setting, tui::Access.Get, "", out)
}

fn set(c: editor::Config&, setting: tui::Setting, value: const u8[:]) -> bool {
    var ignored: u8[>..] = [];
    if !option(c, setting, tui::Access.Set, value, ignored) { return false; }
    c.wrap_set |= wrap_bit(setting);
    match setting {
        TerminalCommand, TerminalArgs => { c.has_terminal = true; },
        SmartTabEnable, SmartTabSupersedeMenu => { c.has_smart_tab = true; },
        WhitespaceRender => { c.whitespace_specific = false; c.whitespace_default = false; },
        WhitespaceRenderDefault => { c.whitespace_specific = true; c.whitespace_default = true; },
        WhitespaceRenderOne => {
            if !c.whitespace_specific { c.view.whitespace = false; }
            c.whitespace_specific = true;
        },
        _ => {},
    }
    true
}

fn option(c: editor::Config&, setting: tui::Setting, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    let v .= c.view;
    match setting {
        AtomicSave => tui::flag(c.atomic_save, access, value, out),
        AutoCompletion => tui::flag(c.auto_completion, access, value, out),
        AutoFormat => tui::flag(c.auto_format, access, value, out),
        AutoInfo => tui::flag(c.auto_info, access, value, out),
        AutoPairs => tui::flag(c.auto_pairs, access, value, out),
        AutoSaveAfterDelayEnable => tui::flag(c.save_after_delay, access, value, out),
        AutoSaveAfterDelayTimeout => unsigned(c, setting, c.save_timeout, access, value, out, MAX_DELAY_MS),
        AutoSaveFocusLost => tui::flag(c.auto_save, access, value, out),
        BufferPickerStartPosition => tui::choice(c.buffer_previous, START_POSITIONS, access, value, out),
        ClipboardArgs of => clipboard::arguments_option(c.clipboard, c.clipboard_data, of.at, access, value, out),
        ClipboardCommand of => clipboard::command_option(c.clipboard, c.clipboard_data, of.at, access, value, out),
        ClipboardProvider => clipboard::provider_option(c.clipboard, access, value, out),
        CompletionReplace => tui::flag(c.completion_replace, access, value, out),
        CompletionTimeout => unsigned(c, setting, c.completion_timeout, access, value, out, MAX_DELAY_MS),
        CompletionTriggerLen => tui::integer(c.trigger_len, access, value, out, 0, 255),
        ContinueComments => tui::flag(c.continue_comments, access, value, out),
        CursorSmearDuration => unsigned(c, setting, v.smear_duration, access, value, out, MAX_SIZE),
        DefaultLineEnding => tui::choice(c.line_ending, LINE_ENDINGS, access, value, out),
        DefaultYankRegister => register(c.yank_register, access, value, out),
        EditorConfig => tui::flag(c.editor_config, access, value, out),
        FileExplorerFlattenDirs => tui::flag(c.explorer_flatten_dirs, access, value, out),
        FileExplorerFollowSymlinks => tui::flag(c.explorer_follow_symlinks, access, value, out),
        FileExplorerGitExclude => tui::flag(c.explorer_git_exclude, access, value, out),
        FileExplorerGitGlobal => tui::flag(c.explorer_git_global, access, value, out),
        FileExplorerGitIgnore => tui::flag(c.explorer_git_ignore, access, value, out),
        FileExplorerHidden => tui::flag(c.explorer_hidden, access, value, out),
        FileExplorerIgnore => tui::flag(c.explorer_ignore, access, value, out),
        FileExplorerParents => tui::flag(c.explorer_parents, access, value, out),
        FilePickerDeduplicateLinks => tui::flag(c.deduplicate_links, access, value, out),
        FilePickerFollowSymlinks => tui::flag(c.follow_symlinks, access, value, out),
        FilePickerGitExclude => tui::flag(c.git_exclude, access, value, out),
        FilePickerGitGlobal => tui::flag(c.git_global, access, value, out),
        FilePickerGitIgnore => tui::flag(c.git_ignore, access, value, out),
        FilePickerHidden => tui::flag(c.hidden, access, value, out),
        FilePickerIgnore => tui::flag(c.ignore, access, value, out),
        FilePickerMaxDepth => unsigned(c, setting, c.max_depth, access, value, out, MAX_SIZE),
        FilePickerParents => tui::flag(c.parents, access, value, out),
        GuttersLineNumbersMinWidth => unsigned(c, setting, v.min_line_width, access, value, out, MAX_SIZE),
        IdleTimeout => unsigned(c, setting, c.idle_timeout, access, value, out, MAX_DELAY_MS),
        IndentHeuristic => {
            match access {
                Get => { out.append(c.indent_heuristic); },
                Set => {
                    if !contains(["hybrid", "tree-sitter", "simple"], value) { return false; }
                    c.indent_heuristic.clear();
                    c.indent_heuristic.append(value);
                },
            }
            return true;
        },
        InlineDiagnosticsMaxDiagnostics => unsigned(c, setting, v.diagnostics.max_diagnostics, access, value, out,
                                                    MAX_SIZE),
        InsertFinalNewline => tui::flag(c.insert_final_newline, access, value, out),
        JumpLabelAlphabet => {
            match access {
                Get => { out.append(c.labels); },
                Set => {
                    if !unique_alphabet(value) { return false; }
                    c.labels.clear();
                    c.labels.append(value);
                },
            }
            return true;
        },
        LspAutoDocumentHighlight => tui::flag(c.auto_highlight, access, value, out),
        LspAutoSignatureHelp => tui::flag(c.auto_signature_help, access, value, out),
        LspDisplayInlayHints => tui::flag(c.display_hints, access, value, out),
        LspDisplayMessages => tui::flag(c.display_messages, access, value, out),
        LspDisplayProgressMessages => tui::flag(c.display_progress, access, value, out),
        LspDisplaySignatureHelpDocs => tui::flag(c.display_signature_docs, access, value, out),
        LspEnable => tui::flag(c.lsp, access, value, out),
        LspGotoReferenceIncludeDeclaration => tui::flag(c.include_declaration, access, value, out),
        LspInlayHintsLengthLimit => hint_limit(c, access, value, out),
        LspSnippets => tui::flag(c.snippets, access, value, out),
        MiddleClickPaste => tui::flag(c.middle_click_paste, access, value, out),
        Mouse => tui::flag(c.mouse, access, value, out),
        MouseYankRegister => register(c.mouse_yank, access, value, out),
        PathCompletion => tui::flag(c.path_completion, access, value, out),
        PreviewCompletionInsert => tui::flag(c.preview_completion, access, value, out),
        ScrollLines => tui::integer(c.scroll_lines, access, value, out, -9223372036854775807-1, 9223372036854775807),
        Scrolloff => unsigned(c, setting, v.scrolloff, access, value, out, MAX_SIZE),
        SearchSmartCase => tui::flag(c.smart_case, access, value, out),
        SearchWrapAround => tui::flag(c.wrap_search, access, value, out),
        Shell => shell(c, access, value, out),
        SmartTabEnable => tui::flag(c.tab_smart, access, value, out),
        SmartTabSupersedeMenu => tui::flag(c.tab_supersede, access, value, out),
        TerminalArgs => arguments(c.terminal_args, access, value, out),
        TerminalCommand => text_field(c.terminal_command, access, value, out),
        TextWidth => unsigned(c, setting, c.text_width, access, value, out, MAX_SIZE),
        TrimFinalNewlines => tui::flag(c.trim_final, access, value, out),
        TrimTrailingWhitespace => tui::flag(c.trim_trailing, access, value, out),
        WordCompletionEnable => tui::flag(c.word_completion, access, value, out),
        WordCompletionTriggerLength => tui::integer(c.word_trigger, access, value, out, 1, 255),
        WorkspaceLspRoots => arguments(c.workspace_roots, access, value, out),
        WorkspaceTrustLevel => tui::choice(c.trust_level, TRUST_LEVELS, access, value, out),
        WorkspaceTrustPrompt => tui::flag(c.trust_prompt, access, value, out),
        WorkspaceTrustTrusted => arguments(c.trusted, access, value, out),
        _ => tui::view_option(v, c.layout_bytes, setting, access, value, out),
    }
}

// Replacing a whole JSON object restores omitted fields to the defaults
// of that object. Editing one leaf leaves all its siblings untouched.
fn reset_group(c: editor::Config&, name: const u8[:]) -> bool {
    if name == "terminal" {
        c.has_terminal = true;
        c.terminal_command.clear();
        c.terminal_args.clear();
        return true;
    }
    if name == "whitespace.render" {
        c.whitespace_specific = true;
        c.whitespace_default = false;
        c.view.whitespace = false;
        for &setting in c.view.render_whitespace { setting = -1; }
        return true;
    }
    var defaults = editor::Config {};
    var raw: u8[>..] = [];
    var found = false;
    for row in tui::SETTINGS {
        let key = row.name;
        if key.len <= name.len || key[name.len] != '.' || !starts_with(key, name) { continue; }
        found = true;
        if reset_wrap(c, row.setting) { continue; }
        raw.clear();
        if !get(defaults, row.setting, raw) || !set(c, row.setting, raw) { return false; }
    }
    return found;
}

fn user_dir(out: u8[>..]&) {
    let _ = path::config_base(out);
    out.append("/helix");
}

fn paths(c: editor::Config&, config: const u8[:], log: const u8[:], config_given: bool, log_given: bool) {
    if config_given { c.config_file.append(config); }
    else { user_dir(c.config_file); c.config_file.append("/config.toml"); }
    if log_given { c.log_file.append(log); }
    else {
        let _ = path::base_dir("XDG_CACHE_HOME", ".cache", c.log_file);
        c.log_file.append("/helix/gooselix.log");
    }
}

fn copy_paths(c: editor::Config&, src: const editor::Config&) {
    c.config_file.clear(); c.config_file.append(src.config_file);
    c.log_file.clear(); c.log_file.append(src.log_file);
}

// Publish a validated configuration only after both config files parsed.
// Root structures own their arrays, so copy the variable-length fields.
fn install(c: editor::Config&, src: const editor::Config&) {
    copy_settings(c, src);
    clipboard::install(c.clipboard, c.clipboard_data);
}

fn copy_settings(c: editor::Config&, src: const editor::Config&) {
    c.view = src.view;
    c.layout_bytes.clear(); c.layout_bytes.append(src.layout_bytes);
    c.theme.clear(); c.theme.append(src.theme);
    copy_paths(c, src);
    c.bindings.clear(); c.bindings.append(src.bindings);
    c.steps.clear(); c.steps.append(src.steps);
    c.commands.clear(); c.commands.append(src.commands);
    c.pairs.clear(); c.pairs.append(src.pairs);
    c.auto_pairs = src.auto_pairs;
    c.has_smart_tab = src.has_smart_tab;
    c.tab_smart = src.tab_smart;
    c.tab_supersede = src.tab_supersede;
    c.continue_comments = src.continue_comments;
    c.indent_heuristic = src.indent_heuristic;
    c.wrap_search = src.wrap_search;
    c.smart_case = src.smart_case;
    c.clipboard = src.clipboard;
    c.clipboard_data.clear();
    c.clipboard_data.append(src.clipboard_data);
    c.mouse = src.mouse;
    c.mouse_yank = src.mouse_yank;
    c.idle_timeout = src.idle_timeout;
    c.workspace_roots.clear(); c.workspace_roots.append(src.workspace_roots);
    c.wrap_set = src.wrap_set;
    c.whitespace_specific = src.whitespace_specific;
    c.whitespace_default = src.whitespace_default;
    c.preview_completion = src.preview_completion;
    c.completion_replace = src.completion_replace;
    c.middle_click_paste = src.middle_click_paste;
    c.scroll_lines = src.scroll_lines;
    c.yank_register = src.yank_register;
    c.text_width = src.text_width;
    c.auto_save = src.auto_save;
    c.save_after_delay = src.save_after_delay;
    c.save_timeout = src.save_timeout;
    c.auto_format = src.auto_format;
    c.atomic_save = src.atomic_save;
    c.line_ending = src.line_ending;
    c.insert_final_newline = src.insert_final_newline;
    c.trim_trailing = src.trim_trailing;
    c.trim_final = src.trim_final;
    c.editor_config = src.editor_config;
    c.buffer_previous = src.buffer_previous;
    c.explorer_hidden = src.explorer_hidden;
    c.explorer_follow_symlinks = src.explorer_follow_symlinks;
    c.explorer_parents = src.explorer_parents;
    c.explorer_ignore = src.explorer_ignore;
    c.explorer_git_ignore = src.explorer_git_ignore;
    c.explorer_git_global = src.explorer_git_global;
    c.explorer_git_exclude = src.explorer_git_exclude;
    c.explorer_flatten_dirs = src.explorer_flatten_dirs;
    c.hidden = src.hidden;
    c.git_ignore = src.git_ignore;
    c.follow_symlinks = src.follow_symlinks;
    c.deduplicate_links = src.deduplicate_links;
    c.parents = src.parents;
    c.ignore = src.ignore;
    c.git_global = src.git_global;
    c.git_exclude = src.git_exclude;
    c.max_depth = src.max_depth;
    c.auto_info = src.auto_info;
    c.trust_level = src.trust_level;
    c.trust_prompt = src.trust_prompt;
    c.trusted.clear(); c.trusted.append(src.trusted);
    c.display_hints = src.display_hints;
    c.snippets = src.snippets;
    c.include_declaration = src.include_declaration;
    c.auto_highlight = src.auto_highlight;
    c.display_messages = src.display_messages;
    c.display_progress = src.display_progress;
    c.hint_limit = src.hint_limit;
    c.auto_signature_help = src.auto_signature_help;
    c.display_signature_docs = src.display_signature_docs;
    c.has_terminal = src.has_terminal;
    c.terminal_command.clear(); c.terminal_command.append(src.terminal_command);
    c.terminal_args.clear(); c.terminal_args.append(src.terminal_args);
    c.lsp = src.lsp;
    c.auto_completion = src.auto_completion;
    c.path_completion = src.path_completion;
    c.completion_timeout = src.completion_timeout;
    c.trigger_len = src.trigger_len;
    c.word_completion = src.word_completion;
    c.word_trigger = src.word_trigger;
    c.shell_present = src.shell_present;
    c.shell.clear(); c.shell.append(src.shell);
    c.shell_args.clear(); c.shell_args.append(src.shell_args);
    c.labels.clear(); c.labels.append(src.labels);
    c.large_numbers.clear(); c.large_numbers.append(src.large_numbers);
}
