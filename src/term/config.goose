// helix-term/src/config.rs and helix-view/src/editor.rs. The editor uses
// the same option handlers at startup and for :set, :toggle and :get.
namespace config;
import os;
import json;
import core.chars;
import term.settings;
import term.keymap;
import term.config.validation;
import term.commands.setting_names;
import loader.toml;
import stdx.path;
import view.graphics;
import view.clipboard;
import view.theme;

fn boolean(target: bool&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" { out.append(if target { "true" } else { "false" }); }
    else if op == "toggle" { target = !target; }
    else if value == "true" { target = true; }
    else if value == "false" { target = false; }
    else { return false; }
    return true;
}

fn integer(target: i64&, op: const u8[:], value: const u8[:], out: u8[>..]&, lo: i64, hi: i64) -> bool {
    if op == "get" { format(out,target); return true; }
    let n,ok = parse_int(value);
    if !ok || n < lo || n > hi { return false; }
    target = n;
    return true;
}

// Rust stores sizes and millisecond delays in unsigned 64-bit fields.
// Preserve the exact value for serialization. No document can reach
// 2^31 cells, and a timer must fit in the signed nanosecond clock even
// after adding the current time. Clamp only the operational value.
const MAX_DELAY_MS: i64 = 4611686018427;

fn unsigned_option(large: editor::LargeNumber[>..]&, name: const u8[:], target: i64&,
                   op: const u8[:], value: const u8[:], out: u8[>..]&, limit: i64 = 2147483647) -> bool {
    var slot = -1;
    for &entry, i in large { if entry.key == name { slot = i; break; } }
    if op == "get" {
        if slot >= 0 { format_uint(out,large[slot].number); }
        else if target < 0 { out.append("null"); }
        else { format(out,target); }
        return true;
    }
    let missing = name == "file-picker.max-depth" && value == "null";
    let n, ok = parse_uint(value);
    if !missing && !ok { return false; }
    if !missing && n > (limit as u64) {
        if slot < 0 {
            slot = large.len;
            large.push(editor::LargeNumber { number:n, .. });
            large[slot].key.append(name);
        } else { large[slot].number = n; }
        target = limit;
    } else {
        if slot >= 0 {
            large[slot] = large[large.len-1];
            large.pop_n(1);
        }
        target = if missing { -1 } else { n as i64 };
    }
    true
}

fn shape(target: i64&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" {
        out.append(if target == tui::BAR { "bar" } else if target == tui::UNDERLINE { "underline" }
            else if target == tui::NO_CURSOR { "hidden" } else { "block" });
    } else {
        if value != "bar" && value != "underline" && value != "block" && value != "hidden" { return false; }
        target = tui::cursor_kind(value);
    }
    return true;
}

fn text_field(target: u8[>..]&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" { out.append(target); }
    else if op == "set" && !contains(value,0) { target.clear(); target.append(value); }
    else { return false; }
    true
}

fn arguments(target: u8[>..]&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" {
        out.push('[');
        if target.len > 0 {
            var first = true;
            for arg in split(target,0) {
                if !first { out.append(", "); }
                first = false;
                json::format_string(out,arg);
            }
        }
        out.push(']');
        return true;
    }
    var args: u8[>..] = [];
    if op != "set" || !toml::array(value,args,0) { return false; }
    target.clear();
    target.append(args);
    true
}

// A missing optional value differs from an explicit value equal to its
// fallback. Rendering always operates on concrete values.
fn optional_wrap(name: const u8[:]) -> i64 {
    if name == "soft-wrap.enable" { return 16; }
    if name == "soft-wrap.max-wrap" { return 1; }
    if name == "soft-wrap.max-indent-retain" { return 2; }
    if name == "soft-wrap.wrap-at-text-width" { return 4; }
    if name == "soft-wrap.wrap-indicator" { return 8; }
    return 0;
}

fn reset_wrap(c: editor::Config&, bit: i64) {
    let v = tui::Options {};
    if bit == 1 { c.view.max_wrap = v.max_wrap; }
    if bit == 2 { c.view.max_indent_retain = v.max_indent_retain; }
    if bit == 4 { c.view.wrap_at_text_width = v.wrap_at_text_width; }
    if bit == 8 { c.view.wrap_indicator = v.wrap_indicator; }
    if bit == 16 { c.view.soft_wrap = v.soft_wrap; }
    c.wrap_set &= ~bit;
}

fn option(c: editor::Config&, name: const u8[:], op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    let bit = optional_wrap(name);
    if op == "get" && bit != 0 && (c.wrap_set & bit) == 0 { out.append("null"); return true; }
    if !raw_option(c,name,op,value,out) { return false; }
    if op != "get" {
        c.wrap_set |= bit;
        if starts_with(name,"terminal.") { c.has_terminal = true; }
        if starts_with(name,"smart-tab.") { c.has_smart_tab = true; }
        if name == "whitespace.render" {
            c.whitespace_specific = starts_with(value,"{");
            c.whitespace_default = c.whitespace_specific && toml::field(value,"default").len > 0;
        }
        if starts_with(name,"whitespace.render.") {
            if !c.whitespace_specific && name != "whitespace.render.default" { c.view.whitespace = false; }
            c.whitespace_specific = true;
            if name == "whitespace.render.default" { c.whitespace_default = true; }
        }
    }
    return true;
}

fn raw_option(c: editor::Config&, name: const u8[:], op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    let v .= c.view;
    if starts_with(name,"clipboard-provider") {
        return clipboard::option(c.clipboard,c.clipboard_data,name,op,value,out);
    }
    if starts_with(name,"statusline.") || name == "gutters" || name == "gutters.layout" || name == "rulers" {
        return tui::layout_option(v,c.layout_bytes,name,op,value,out);
    }
    if name == "inline-diagnostics.max-diagnostics" {
        return unsigned_option(c.large_numbers,name,v.diagnostics.max_diagnostics,op,value,out);
    }
    if starts_with(name,"inline-diagnostics.") || name == "end-of-line-diagnostics" {
        return tui::diagnostic_option(v,name,op,value,out);
    }
    if name == "preview-completion-insert" { return boolean(c.preview_completion,op,value,out); }
    if name == "completion-replace" { return boolean(c.completion_replace,op,value,out); }
    if name == "workspace-lsp-roots" { return arguments(c.workspace_roots,op,value,out); }
    if name == "workspace-trust.trusted" { return arguments(c.trusted,op,value,out); }
    if name == "idle-timeout" { return unsigned_option(c.large_numbers,name,c.idle_timeout,op,value,out,MAX_DELAY_MS); }
    if name == "mouse-yank-register" {
        if op == "get" { push_utf8(out,c.mouse_yank); }
        else if hx::next_char(value,0) == value.len && value.len > 0 { c.mouse_yank = hx::char_at(value,0); }
        else { return false; }
        return true;
    }
    if name == "mouse" { return boolean(c.mouse,op,value,out); }
    if name == "middle-click-paste" { return boolean(c.middle_click_paste,op,value,out); }
    if name == "auto-pairs" { return boolean(c.auto_pairs,op,value,out); }
    if name == "smart-tab.enable" { return boolean(c.tab_smart,op,value,out); }
    if name == "smart-tab.supersede-menu" { return boolean(c.tab_supersede,op,value,out); }
    if name == "continue-comments" { return boolean(c.continue_comments,op,value,out); }
    if name == "auto-completion" { return boolean(c.auto_completion,op,value,out); }
    if name == "path-completion" { return boolean(c.path_completion,op,value,out); }
    if name == "completion-timeout" { return unsigned_option(c.large_numbers,name,c.completion_timeout,op,value,out,MAX_DELAY_MS); }
    if name == "word-completion.trigger-length" { return integer(c.word_trigger,op,value,out,1,255); }
    if name == "word-completion.enable" { return boolean(c.word_completion,op,value,out); }
    if name == "auto-format" { return boolean(c.auto_format,op,value,out); }
    if name == "auto-save" || name == "auto-save.focus-lost" { return boolean(c.auto_save,op,value,out); }
    if name == "auto-save.after-delay.enable" { return boolean(c.save_after_delay,op,value,out); }
    if name == "auto-save.after-delay.timeout" { return unsigned_option(c.large_numbers,name,c.save_timeout,op,value,out,MAX_DELAY_MS); }
    if name == "auto-info" { return boolean(c.auto_info,op,value,out); }
    if name == "atomic-save" { return boolean(c.atomic_save,op,value,out); }
    if name == "insert-final-newline" { return boolean(c.insert_final_newline,op,value,out); }
    if name == "trim-final-newlines" { return boolean(c.trim_final,op,value,out); }
    if name == "trim-trailing-whitespace" { return boolean(c.trim_trailing,op,value,out); }
    if name == "editor-config" { return boolean(c.editor_config,op,value,out); }
    if name == "file-picker.follow-symlinks" { return boolean(c.follow_symlinks,op,value,out); }
    if name == "file-picker.deduplicate-links" { return boolean(c.deduplicate_links,op,value,out); }
    if name == "file-picker.parents" { return boolean(c.parents,op,value,out); }
    if name == "file-picker.ignore" { return boolean(c.ignore,op,value,out); }
    if name == "file-picker.git-global" { return boolean(c.git_global,op,value,out); }
    if name == "file-picker.git-exclude" { return boolean(c.git_exclude,op,value,out); }
    if name == "file-picker.max-depth" {
        return unsigned_option(c.large_numbers,name,c.max_depth,op,value,out);
    }
    if name == "buffer-picker.start-position" {
        if op == "get" { out.append(if c.buffer_previous { "previous" } else { "current" }); }
        else if op == "set" && (value == "previous" || value == "current") { c.buffer_previous = value == "previous"; }
        else { return false; }
        return true;
    }
    if name == "file-explorer.hidden" { return boolean(c.explorer_hidden,op,value,out); }
    if name == "file-explorer.follow-symlinks" { return boolean(c.explorer_follow_symlinks,op,value,out); }
    if name == "file-explorer.parents" { return boolean(c.explorer_parents,op,value,out); }
    if name == "file-explorer.ignore" { return boolean(c.explorer_ignore,op,value,out); }
    if name == "file-explorer.git-ignore" { return boolean(c.explorer_git_ignore,op,value,out); }
    if name == "file-explorer.git-global" { return boolean(c.explorer_git_global,op,value,out); }
    if name == "file-explorer.git-exclude" { return boolean(c.explorer_git_exclude,op,value,out); }
    if name == "file-explorer.flatten-dirs" { return boolean(c.explorer_flatten_dirs,op,value,out); }
    if name == "file-picker.hidden" { return boolean(c.hidden,op,value,out); }
    if name == "file-picker.git-ignore" { return boolean(c.git_ignore,op,value,out); }
    if name == "search.smart-case" { return boolean(c.smart_case,op,value,out); }
    if name == "search.wrap-around" { return boolean(c.wrap_search,op,value,out); }
    if name == "workspace-trust.level" {
        if op == "get" { out.append(if c.trust_level == 2 { "insecure" } else if c.trust_level == 0 { "none" } else { "servers" }); }
        else if value == "insecure" { c.trust_level = 2; }
        else if value == "none" { c.trust_level = 0; }
        else if value == "servers" { c.trust_level = 1; }
        else { return false; }
        return true;
    }
    if name == "workspace-trust.prompt" { return boolean(c.trust_prompt,op,value,out); }
    if name == "shell" {
        var shell: u8[>..] = [];
        if op == "get" {
            shell.append(c.shell);
            if c.shell_args.len > 0 { shell.push(0); shell.append(c.shell_args); }
            return arguments(shell,op,value,out);
        }
        if !arguments(shell,op,value,out) { return false; }
        let program,rest,_ = split_once(shell,0);
        c.shell.clear(); c.shell.append(program);
        c.shell_args.clear(); c.shell_args.append(rest);
        return true;
    }
    if name == "terminal.command" { return text_field(c.terminal_command,op,value,out); }
    if name == "terminal.args" { return arguments(c.terminal_args,op,value,out); }
    if name == "lsp.snippets" { return boolean(c.snippets,op,value,out); }
    if name == "lsp.goto-reference-include-declaration" { return boolean(c.include_declaration,op,value,out); }
    if name == "lsp.auto-document-highlight" { return boolean(c.auto_highlight,op,value,out); }
    if name == "lsp.display-messages" { return boolean(c.display_messages,op,value,out); }
    if name == "lsp.display-progress-messages" { return boolean(c.display_progress,op,value,out); }
    if name == "lsp.inlay-hints-length-limit" {
        if op == "get" && c.hint_limit == 0 { out.append("null"); return true; }
        if op == "set" && value == "null" { c.hint_limit = 0; return true; }
        return integer(c.hint_limit,op,value,out,1,255);
    }
    if name == "lsp.auto-signature-help" { return boolean(c.auto_signature_help,op,value,out); }
    if name == "lsp.display-signature-help-docs" { return boolean(c.display_signature_docs,op,value,out); }
    if name == "lsp.display-inlay-hints" { return boolean(c.display_hints,op,value,out); }
    if name == "rainbow-brackets" { return boolean(v.rainbow_brackets,op,value,out); }
    if name == "lsp.enable" { return boolean(c.lsp,op,value,out); }
    if name == "lsp.display-color-values" { return boolean(v.color_values,op,value,out); }
    if name == "lsp.display-color-swatches" { return boolean(v.color_swatches,op,value,out); }
    if name == "cursorline" { return boolean(v.cursorline,op,value,out); }
    if name == "cursorcolumn" { return boolean(v.cursorcolumn,op,value,out); }
    if name == "color-modes" { return boolean(v.color_modes,op,value,out); }
    if name == "soft-wrap.enable" { return boolean(v.soft_wrap,op,value,out); }
    if name == "indent-guides.render" { return boolean(v.indent_guides,op,value,out); }
    if name == "cursor-smear.enabled" { return boolean(v.cursor_smear,op,value,out); }
    if name == "cursor-smear.duration" { return unsigned_option(c.large_numbers,name,v.smear_duration,op,value,out); }
    if name == "cursor-smear.max-distance" { return integer(v.smear_max_distance,op,value,out,0,65535); }
    if name == "cursor-smear.frame-rate" { return integer(v.smear_frame_rate,op,value,out,0,65535); }
    if name == "cursor-shape.insert" { return shape(v.cursor_insert,op,value,out); }
    if name == "cursor-shape.normal" { return shape(v.cursor_normal,op,value,out); }
    if name == "cursor-shape.select" { return shape(v.cursor_select,op,value,out); }
    if name == "scrolloff" { return unsigned_option(c.large_numbers,name,v.scrolloff,op,value,out); }
    if name == "scroll-lines" { return integer(c.scroll_lines,op,value,out,-9223372036854775807-1,9223372036854775807); }
    if name == "text-width" { return unsigned_option(c.large_numbers,name,c.text_width,op,value,out); }
    if name == "completion-trigger-len" { return integer(c.trigger_len,op,value,out,0,255); }
    if name == "gutters.line-numbers.min-width" { return unsigned_option(c.large_numbers,name,v.min_line_width,op,value,out); }
    if name == "soft-wrap.max-wrap" { return integer(v.max_wrap,op,value,out,0,65535); }
    if name == "soft-wrap.max-indent-retain" { return integer(v.max_indent_retain,op,value,out,0,65535); }
    if name == "indent-heuristic" {
        if op == "get" { out.append(c.indent_heuristic); return true; }
        if value != "hybrid" && value != "tree-sitter" && value != "simple" { return false; }
        c.indent_heuristic.clear();
        c.indent_heuristic.append(value);
        return true;
    }
    if name == "line-number" {
        if op == "get" { out.append(if v.relative { "relative" } else { "absolute" }); }
        else if op == "toggle" { v.relative = !v.relative; }
        else if value == "relative" || value == "absolute" { v.relative = value == "relative"; }
        else { return false; }
        return true;
    }
    if name == "bufferline" || name == "popup-border" || name == "true-color" || name == "undercurl" || name == "kitty-keyboard-protocol" ||
       starts_with(name,"whitespace.") ||
       starts_with(name,"indent-guides.") || starts_with(name,"soft-wrap.") {
        return tui::display_option(v,name,op,value,out);
    }
    if name == "default-line-ending" {
        if op == "get" { out.append(if c.native_line_ending { "native" } else if c.default_crlf { "crlf" } else { "lf" }); }
        else if op == "set" && (value == "native" || value == "crlf" || value == "lf") {
            c.default_crlf = value == "crlf";
            c.native_line_ending = value == "native";
        } else { return false; }
        return true;
    }
    if name == "default-yank-register" {
        if op == "get" { push_utf8(out,c.yank_register); }
        else if hx::next_char(value,0) == value.len && value.len > 0 { c.yank_register = hx::char_at(value,0); }
        else { return false; }
        return true;
    }
    if name == "jump-label-alphabet" {
        if op == "get" { out.append(c.labels); }
        else if unique_alphabet(value) { c.labels.clear(); c.labels.append(value); }
        else { return false; }
        return true;
    }
    return false;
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
    var ignored: u8[>..] = [];
    var found = false;
    for key in keys::SETTINGS {
        if key.len <= name.len || key[name.len] != '.' || !starts_with(key,name) { continue; }
        found = true;
        let bit = optional_wrap(key);
        if bit != 0 { reset_wrap(c,bit); continue; }
        raw.clear();
        if !option(defaults,key,"get","",raw) || !option(c,key,"set",raw,ignored) { return false; }
    }
    return found;
}

struct MapNode {
    prefix: u8[..192] = "",
    key: u8[..64] = "",
    raw: const u8[:],
}

fn valid_action(command: const u8[:]) -> bool {
    if command.len == 0 { return false; }
    if command[0] == ':' {
        let line = trim(command[1..]);
        var end = 0;
        while end < line.len && line[end] > ' ' { end += 1; }
        return keys::typed(line[..end]) >= 0;
    }
    if command[0] != '@' { return keys::static_id(command) >= 0; }
    var key: u8[>..] = [];
    var p = 1;
    while p < command.len {
        p = keys::parse_macro(command,p,key);
        if p < 0 { return false; }
    }
    true
}

fn mapping(c: editor::Config&, mode: const u8[:], prefix: const u8[:], key: const u8[:],
           raw: const u8[:]) -> bool {
    if key.len > 64 || prefix.len > 192 { return false; }
    var tasks: MapNode[>..] = [];
    let root .= tasks.push(MapNode { raw:raw, .. });
    root.key.append(key);
    root.prefix.append(prefix);
    var index = 0;
    while index < tasks.len {
        let task = tasks[index];
        index += 1;
        if task.raw.len == 0 { return false; }
        var action: u8[>..] = [];
        if task.raw[0] == '{' {
            for item in toml::elements(task.raw) {
                let at = toml::key_end(item,0,'=');
                var child: u8[>..] = [];
                if at < 0 || !toml::decode(item[..at],child) { return false; }
                var name: u8[>..] = [];
                var error: u8[>..] = [];
                if !keys::parse_name(child,name,error) { return false; }
                if task.prefix.len+task.key.len+1 > 192 || name.len > 64 { return false; }
                let node .= tasks.push(MapNode { raw:trim(item[at+1..]), .. });
                node.prefix.append(task.prefix);
                if node.prefix.len > 0 { node.prefix.push(' '); }
                node.prefix.append(task.key);
                node.key.append(name);
            }
        } else if task.raw[0] == '[' {
            if !valid_array("keys",task.raw) || !toml::array(task.raw,action,0) { return false; }
            // An empty sequence consumes this binding. An empty table
            // still denotes a prefix and merges with existing subkeys.
            if toml::elements(task.raw).len == 0 { action.append("no_op"); }
            for cmd in split(action,0) { if !valid_action(cmd) || cmd[0] == '@' { return false; } }
        } else if !quoted(task.raw) || !toml::decode(task.raw,action) || !valid_action(action) { return false; }
        if !keys::bind(c,mode,task.prefix,task.key,action) { return false; }
    }
    return true;
}

fn load_pairs(c: editor::Config&, name: const u8[:], raw: const u8[:]) -> bool {
    if c.pairs == "default" { c.pairs.clear(); }
    var val: u8[>..] = [];
    if !quoted(trim(raw)) || !toml::decode(raw,val) || name.len == 0 || val.len == 0 || hx::next_char(name,0) != name.len ||
        hx::next_char(val,0) != val.len { return false; }
    c.auto_pairs = true;
    c.pairs.append(name);
    c.pairs.append(val);
    return true;
}

// A TOML inline table and an ordinary section have identical semantics.
// Iterate a pending list so arbitrarily nested groups need no recursion.
struct PendingOption { key: u8[..512] = "", raw: const u8[:] }

fn load_option(c: editor::Config&, name: const u8[:], input: const u8[:]) -> bool {
    if name.len > 512 { return false; }
    var first = PendingOption { raw:input, .. };
    first.key.append(name);
    var pending: PendingOption[>..] = [];
    pending.push(first);
    var value: u8[>..] = [];
    var ignored: u8[>..] = [];
    var i = 0;
    while i < pending.len {
        let current = pending[i];
        i += 1;
        let key = current.key[..];
        let raw = current.raw;
        if raw.len == 0 { return false; }
        if raw[0] == '{' && !group_option(key) { return false; }
        if raw[0] == '{' && key != "auto-pairs" && key != "whitespace.render" {
            if key == "terminal" { c.has_terminal = true; }
            for item in toml::elements(raw) {
                let at = toml::key_end(item,0,'=');
                if at < 0 { return false; }
                var next = PendingOption { key:current.key,raw:trim(item[at+1..]) };
                if !toml::dotted(item[..at],next.key) { return false; }
                pending.push(next);
            }
            continue;
        }
        if array_option(key) {
            if !valid_array(key,raw) || !option(c,key,"set",raw,ignored) { return false; }
        } else if key == "auto-pairs" && raw[0] == '{' {
            if c.pairs == "default" { c.pairs.clear(); }
            c.auto_pairs = true;
            for item in toml::elements(raw) {
                let at = toml::key_end(item,0,'=');
                var left: u8[>..] = [];
                if at < 0 || !toml::decode(item[..at],left) || !load_pairs(c,left,item[at+1..]) { return false; }
            }
        } else {
            value.clear();
            if key == "whitespace.render" && raw[0] == '{' {
                for item in toml::elements(raw) {
                    let at = toml::key_end(item,0,'=');
                    if at < 0 || !quoted(trim(item[at+1..])) { return false; }
                }
            } else if quoted(raw) != text_option(key) { return false; }
            if raw[0] == '+' || raw[0] == '-' || ascii::is_digit(raw[0]) {
                let n,ok = toml::integer(raw);
                if !ok { return false; }
                format(value,n);
            } else if !toml::decode(raw,value) { return false; }
            if !option(c,key,"set",value,ignored) { return false; }
            if key == "auto-pairs" { c.pairs.clear(); c.pairs.append("default"); }
        }
    }
    true
}

fn load(c: editor::Config&, text: const u8[:], err: u8[>..]&) -> bool {
    var r = toml::Reader {};
    var name: u8[>..] = [];
    while toml::next(text,r) {
        if r.header {
            let category,section,_ = split_once(r.section,'.');
            var valid = !r.list;
            if category == "editor" {
                valid = valid && group_option(section);
                if section == "terminal" { c.has_terminal = true; }
                if section == "auto-pairs" && c.pairs == "default" { c.pairs.clear(); c.auto_pairs = true; }
                if section == "whitespace.render" { c.whitespace_specific = true; }
            } else if category == "keys" {
                let mode,_,_ = split_once(section,'.');
                valid = valid && (section.len == 0 || mode == "normal" || mode == "insert" || mode == "select");
            } else { valid = valid && r.section == "theme"; }
            if !valid { format(err,"Unknown configuration table ",r.section); return false; }
            continue;
        }
        let raw = text[r.start..r.end];
        if starts_with(r.section,"keys.") {
            let mode,rest,_ = split_once(r.section[5..],'.');
            var prefix: u8[>..] = [];
            if rest.len > 0 {
                for node in split(rest,'.') {
                    var part: u8[>..] = [];
                    if !keys::parse_name(node,part,err) || !keys::bind(c,mode,prefix,part,"") { return false; }
                    if prefix.len > 0 { prefix.push(' '); }
                    prefix.append(part);
                }
            }
            var key: u8[>..] = [];
            if !keys::parse_name(r.key,key,err) { return false; }
            if !mapping(c,mode,prefix,key,raw) {
                format(err,"Invalid key binding ",r.key);
                return false;
            }
            continue;
        }
        if (r.section.len == 0 && r.key == "theme") || r.section == "theme" {
            let field = if r.section.len == 0 { "" } else { r.key[..] };
            if !tui::theme_option(c.view,field,raw,c.theme) { err.append("Invalid theme"); return false; }
            continue;
        }
        if r.section == "editor.auto-pairs" {
            if !load_pairs(c,r.key,raw) { format(err,"Invalid pair ",r.key); return false; }
            continue;
        }
        name.clear();
        if r.section.len > 0 { format(name,r.section,"."); }
        name.append(r.key);
        if name == "editor" && raw[0] == '{' {
            if !load_option(c,"",raw) { err.append("Invalid editor settings"); return false; }
            continue;
        }
        if !starts_with(name,"editor.") { format(err,"Unknown configuration key ",name); return false; }
        if !load_option(c,name[7..],raw) { format(err,"Invalid value for ",name); return false; }
    }
    if r.error { format(err,"Malformed TOML near byte ",r.pos); return false; }
    if !clipboard::valid(c.clipboard) { err.append("Custom clipboard requires yank and paste commands"); return false; }
    if !tui::valid_adaptive(c.view) { err.append("Adaptive themes require both dark and light names"); return false; }
    return true;
}

// Config::load_default validates trusted project settings, then pins
// the workspace trust policy to the values from the user's file.
fn load_workspace(c: editor::Config&, text: const u8[:], err: u8[>..]&) -> bool {
    let level = c.trust_level;
    let prompt = c.trust_prompt;
    var trusted: u8[>..] = [];
    trusted.append(c.trusted);
    let ok = load(c,text,err);
    c.trust_level = level;
    c.trust_prompt = prompt;
    c.trusted.clear();
    c.trusted.append(trusted);
    ok
}

fn user_dir(out: u8[>..]&) {
    if !env("XDG_CONFIG_HOME",out) || out.len == 0 { let _ = env("HOME",out); out.append("/.config"); }
    out.append("/helix");
}

fn paths(c: editor::Config&, config: const u8[:], log: const u8[:]) {
    if config.len > 0 { c.config_file.append(config); }
    else { user_dir(c.config_file); c.config_file.append("/config.toml"); }
    if log.len > 0 { c.log_file.append(log); }
    else {
        if !env("XDG_CACHE_HOME",c.log_file) || c.log_file.len == 0 {
            let _ = env("HOME",c.log_file);
            c.log_file.append("/.cache");
        }
        c.log_file.append("/helix/gooselix.log");
    }
}

// Publish a validated configuration only after both config files parsed.
// Root structures own their arrays, so copy the variable-length fields.
fn install(c: editor::Config&, src: const editor::Config&) {
    c.view = src.view;
    c.layout_bytes.clear(); c.layout_bytes.append(src.layout_bytes);
    c.theme.clear(); c.theme.append(src.theme);
    c.config_file.clear(); c.config_file.append(src.config_file);
    c.log_file.clear(); c.log_file.append(src.log_file);
    c.bindings.clear(); c.bindings.append(src.bindings);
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
    clipboard::install(c.clipboard,c.clipboard_data);
    c.mouse = src.mouse;
    c.mouse_yank = src.mouse_yank;
    c.idle_timeout = src.idle_timeout;
    c.workspace_roots.clear(); c.workspace_roots.append(src.workspace_roots);
    c.native_line_ending = src.native_line_ending;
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
    c.default_crlf = src.default_crlf;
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
    c.shell.clear(); c.shell.append(src.shell);
    c.shell_args.clear(); c.shell_args.append(src.shell_args);
    c.labels.clear(); c.labels.append(src.labels);
    c.large_numbers.clear(); c.large_numbers.append(src.large_numbers);
}
