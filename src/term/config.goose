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
fn unsigned(c: editor::Config&, setting: tui::Setting, target: i64&, access: tui::Access, limit: i64) -> bool {
    let large .= c.large_numbers;
    var slot = -1;
    for &entry, i in large { if entry.setting == setting { slot = i; break; } }
    match access {
        Get to => {
            if slot >= 0 { format_uint(to.out, large[slot].number); }
            else if target < 0 { to.out.append("null"); }
            else { format(to.out, target); }
        },
        Set from => {
            let missing = setting == tui::Setting.FilePickerMaxDepth && from.value == "null";
            let n, ok = parse_uint(from.value);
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

fn text_field(target: u8[>..]&, access: tui::Access) -> bool {
    match access {
        Get to => { to.out.append(target); },
        Set from => { target.clear(); target.append(from.value); },
    }
    true
}

fn arguments(target: u8[>..]&, access: tui::Access) -> bool {
    match access {
        Get to => { string_list::write(target, to.out); },
        Set from => {
            var args: u8[>..] = [];
            if !string_list::read(from.value, args) { return false; }
            target.clear();
            target.append(args);
        },
    }
    true
}

fn register(target: i64&, access: tui::Access) -> bool {
    match access {
        Get to => { push_utf8(to.out, target); },
        Set from => {
            if from.value.len == 0 || hx::next_char(from.value, 0) != from.value.len { return false; }
            target = hx::char_at(from.value, 0);
        },
    }
    true
}

fn shell(c: editor::Config&, access: tui::Access) -> bool {
    var words: u8[>..] = [];
    match access {
        Get to => {
            if c.shell_present { words.append(c.shell); words.push(0); }
            words.append(c.shell_args);
            string_list::write(words, to.out);
        },
        Set from => {
            if !string_list::read(from.value, words) { return false; }
            c.shell_present = words.len > 0;
            let program, rest, _ = split_once(words, 0);
            c.shell.clear(); c.shell.append(program);
            c.shell_args.clear(); c.shell_args.append(rest);
        },
    }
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

fn hint_limit(c: editor::Config&, access: tui::Access) -> bool {
    match access {
        Get to => { if c.hint_limit == 0 { to.out.append("null"); return true; } },
        Set from => { if from.value == "null" { c.hint_limit = 0; return true; } },
    }
    tui::integer(c.hint_limit, access, 1, 255)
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
    option(c, setting, tui::Access.Get { out })
}

fn set(c: editor::Config&, setting: tui::Setting, value: const u8[:]) -> bool {
    if !option(c, setting, tui::Access.Set { value }) { return false; }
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

fn option(c: editor::Config&, setting: tui::Setting, access: tui::Access) -> bool {
    let v .= c.view;
    match setting {
        AtomicSave => tui::flag(c.atomic_save, access),
        AutoCompletion => tui::flag(c.auto_completion, access),
        AutoFormat => tui::flag(c.auto_format, access),
        AutoInfo => tui::flag(c.auto_info, access),
        AutoPairs => tui::flag(c.auto_pairs, access),
        AutoSaveAfterDelayEnable => tui::flag(c.save_after_delay, access),
        AutoSaveAfterDelayTimeout => unsigned(c, setting, c.save_timeout, access, MAX_DELAY_MS),
        AutoSaveFocusLost => tui::flag(c.auto_save, access),
        BufferPickerStartPosition => tui::choice(c.buffer_previous, START_POSITIONS, access),
        ClipboardArgs of => clipboard::arguments_option(c.clipboard, c.clipboard_data, of.at, access),
        ClipboardCommand of => clipboard::command_option(c.clipboard, c.clipboard_data, of.at, access),
        ClipboardProvider => clipboard::provider_option(c.clipboard, access),
        CompletionReplace => tui::flag(c.completion_replace, access),
        CompletionTimeout => unsigned(c, setting, c.completion_timeout, access, MAX_DELAY_MS),
        CompletionTriggerLen => tui::integer(c.trigger_len, access, 0, 255),
        ContinueComments => tui::flag(c.continue_comments, access),
        CursorSmearDuration => unsigned(c, setting, v.smear_duration, access, MAX_SIZE),
        DefaultLineEnding => tui::choice(c.line_ending, LINE_ENDINGS, access),
        DefaultYankRegister => register(c.yank_register, access),
        EditorConfig => tui::flag(c.editor_config, access),
        FileExplorerFlattenDirs => tui::flag(c.explorer.flatten, access),
        FileExplorerFollowSymlinks => tui::flag(c.explorer.follow, access),
        FileExplorerGitExclude => tui::flag(c.explorer.git_exclude, access),
        FileExplorerGitGlobal => tui::flag(c.explorer.git_global, access),
        FileExplorerGitIgnore => tui::flag(c.explorer.git_ignore, access),
        FileExplorerHidden => tui::flag(c.explorer.hidden, access),
        FileExplorerIgnore => tui::flag(c.explorer.ignore, access),
        FileExplorerParents => tui::flag(c.explorer.parents, access),
        FilePickerDeduplicateLinks => tui::flag(c.files.dedup, access),
        FilePickerFollowSymlinks => tui::flag(c.files.follow, access),
        FilePickerGitExclude => tui::flag(c.files.git_exclude, access),
        FilePickerGitGlobal => tui::flag(c.files.git_global, access),
        FilePickerGitIgnore => tui::flag(c.files.git_ignore, access),
        FilePickerHidden => tui::flag(c.files.hidden, access),
        FilePickerIgnore => tui::flag(c.files.ignore, access),
        FilePickerMaxDepth => unsigned(c, setting, c.files.depth, access, MAX_SIZE),
        FilePickerParents => tui::flag(c.files.parents, access),
        GuttersLineNumbersMinWidth => unsigned(c, setting, v.min_line_width, access, MAX_SIZE),
        IdleTimeout => unsigned(c, setting, c.idle_timeout, access, MAX_DELAY_MS),
        IndentHeuristic => {
            match access {
                Get to => { to.out.append(c.indent_heuristic); },
                Set from => {
                    if !contains(["hybrid", "tree-sitter", "simple"], from.value) { return false; }
                    c.indent_heuristic.clear();
                    c.indent_heuristic.append(from.value);
                },
            }
            return true;
        },
        InlineDiagnosticsMaxDiagnostics => unsigned(c, setting, v.diagnostics.max_diagnostics, access,
                                                    MAX_SIZE),
        InsertFinalNewline => tui::flag(c.insert_final_newline, access),
        JumpLabelAlphabet => {
            match access {
                Get to => { to.out.append(c.labels); },
                Set from => {
                    if !unique_alphabet(from.value) { return false; }
                    c.labels.clear();
                    c.labels.append(from.value);
                },
            }
            return true;
        },
        LspAutoDocumentHighlight => tui::flag(c.auto_highlight, access),
        LspAutoSignatureHelp => tui::flag(c.auto_signature_help, access),
        LspDisplayInlayHints => tui::flag(c.display_hints, access),
        LspDisplayMessages => tui::flag(c.display_messages, access),
        LspDisplayProgressMessages => tui::flag(c.display_progress, access),
        LspDisplaySignatureHelpDocs => tui::flag(c.display_signature_docs, access),
        LspEnable => tui::flag(c.lsp, access),
        LspGotoReferenceIncludeDeclaration => tui::flag(c.include_declaration, access),
        LspInlayHintsLengthLimit => hint_limit(c, access),
        LspSnippets => tui::flag(c.snippets, access),
        MiddleClickPaste => tui::flag(c.middle_click_paste, access),
        Mouse => tui::flag(c.mouse, access),
        MouseYankRegister => register(c.mouse_yank, access),
        PathCompletion => tui::flag(c.path_completion, access),
        PreviewCompletionInsert => tui::flag(c.preview_completion, access),
        ScrollLines => tui::integer(c.scroll_lines, access, -9223372036854775807-1, 9223372036854775807),
        Scrolloff => unsigned(c, setting, v.scrolloff, access, MAX_SIZE),
        SearchSmartCase => tui::flag(c.smart_case, access),
        SearchWrapAround => tui::flag(c.wrap_search, access),
        Shell => shell(c, access),
        SmartTabEnable => tui::flag(c.tab_smart, access),
        SmartTabSupersedeMenu => tui::flag(c.tab_supersede, access),
        TerminalArgs => arguments(c.terminal_args, access),
        TerminalCommand => text_field(c.terminal_command, access),
        TextWidth => unsigned(c, setting, c.text_width, access, MAX_SIZE),
        TrimFinalNewlines => tui::flag(c.trim_final, access),
        TrimTrailingWhitespace => tui::flag(c.trim_trailing, access),
        WordCompletionEnable => tui::flag(c.word_completion, access),
        WordCompletionTriggerLength => tui::integer(c.word_trigger, access, 1, 255),
        WorkspaceLspRoots => arguments(c.workspace_roots, access),
        WorkspaceTrustLevel => tui::choice(c.trust_level, TRUST_LEVELS, access),
        WorkspaceTrustPrompt => tui::flag(c.trust_prompt, access),
        WorkspaceTrustTrusted => arguments(c.trusted, access),
        _ => tui::view_option(v, c.layout_bytes, setting, access),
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
    found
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
    c.explorer = src.explorer;
    c.files = src.files;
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
