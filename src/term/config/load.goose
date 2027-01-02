// helix-term/src/config.rs. First decode both documents, keeping TOML
// key boundaries. Merge the editor trees before applying serde defaults.
// Keymaps have their own trie merge and the local theme wins as a unit.
namespace config;
import os;
import json;
import core.command_line;
import loader.toml_tree;
import loader.toml_value;
import loader.toml_error;
import lsp.jsonrpc;
import platform.process;
import stdx.serde;
import term.logging;
import term.config;
import term.config.validation;
import term.config.value;
import term.config.errors;
import term.settings;
import term.keymap;
import view.graphics;
import view.clipboard;
import view.theme;

// MappableCommand::from_str. A command is a static name, a typed command
// after a colon or a macro after an at sign.
fn check_action(command: const u8[:], err: u8[>..]&) -> bool {
    if starts_with(command, ":") {
        let name, _, _ = cmdline::split_command(command[1..]);
        if name.len == 0 { err.append("Expected typable command name"); }
        else if keys::typed(name) < 0 { format(err, "No TypableCommand named '", command, "'"); }
    } else if starts_with(command, "@") {
        var key: u8[>..] = [];
        var p = 1;
        while p >= 0 && p < command.len { p = keys::parse_key(command, p, key, err, true); }
    } else if keys::static_id(command) < 0 { format(err, "No command named '", command, "'"); }
    err.len == 0
}

// The parsed document that a value was read from. A fault is where its
// source is underlined, unless the values were merged from two documents.
struct Source {
    tree: const toml::Tree&,
    nodes: const json::WireNode[>..]&,
    fault: toml::Span = toml::Span {},
}

fn sequence(s: Source&, id: i64, action: u8[>..]&, err: u8[>..]&) -> bool {
    var macro = false;
    var i = toml::first(s.tree, id);
    while i >= 0 {
        let entry = s.tree.entries[i];
        if !toml::is_string(s.tree, i) {
            s.fault = entry.source;
            serde::unexpected(s.nodes[i], "a string", err);
            return false;
        }
        let command = toml::text(s.tree, i);
        if !check_action(command, err) { return false; }
        if command[0] == '@' { macro = true; }
        action.append(command);
        action.push(0);
        i = entry.next;
    }
    // The terminators tell a sequence of one or no commands from a single
    // command and from an empty table, which denotes a prefix.
    if action.len == 0 { action.push(0); }
    if macro { err.append("macro keybindings may not be used in command sequences"); }
    !macro
}

fn child_key(s: Source&, id: i64, out: u8[..64]&, err: u8[>..]&) -> bool {
    var name: u8[>..] = [];
    s.fault = s.tree.entries[id].name;
    if !keys::parse_name(toml::name(s.tree, id), name, err) { return false; }
    if name.len > out.cap { err.append("The key name is too long"); return false; }
    out.append(name);
    true
}

recursive fn bindings(c: editor::Config&, s: Source&, id: i64, mode: editor::Mode,
                      prefix: const u8[:], key: const u8[:], err: u8[>..]&) -> bool {
    s.fault = s.tree.entries[id].source;
    if toml::is_table(s.tree, id) {
        // A mapping without an action opens the prefix, even an empty one.
        if prefix.len+key.len+1 > 192 || (key.len > 0 && !keys::bind(c, mode, prefix, key, "")) {
            err.append("The key sequence is too long");
            return false;
        }
        var path: u8[..192] = "";
        path.append(prefix);
        if prefix.len > 0 { path.push(' '); }
        path.append(key);
        var i = toml::first(s.tree, id);
        while i >= 0 {
            var name: u8[..64] = "";
            if !child_key(s, i, name, err) { return false; }
            if !bindings(c, s, i, mode, path, name, err) { return false; }
            i = s.tree.entries[i].next;
        }
        return true;
    }
    var action: u8[>..] = [];
    if toml::is_array(s.tree, id) {
        if !sequence(s, id, action, err) { return false; }
    } else if toml::is_string(s.tree, id) {
        action.append(toml::text(s.tree, id));
        if !check_action(action, err) { return false; }
    } else {
        serde::unexpected(s.nodes[id], "a command, list of commands, or sub-keymap", err);
        return false;
    }
    if key.len == 0 { serde::unexpected(s.nodes[id], "a map", err); return false; }
    if keys::bind(c, mode, prefix, key, action) { return true; }
    err.append("The key sequence is too long");
    false
}

// A theme name can come from another build. An unusable one falls back
// to the default theme and does not reject the configuration.
fn theme_name(name: const u8[:]) -> const u8[:] {
    if tui::valid_theme(name) { return name; }
    hxlog::record(hxlog::WARN, "helix_term::application", "Failed to load theme ", name);
    "default"
}

// A date is a string for every other setting, but not in an untagged enum.
fn theme_text(t: const toml::Tree&, id: i64) -> bool {
    id >= 0 && t.entries[id].kind == toml::Kind.Text
}

fn read_theme(c: editor::Config&, t: const toml::Tree&, id: i64) -> bool {
    if theme_text(t, id) {
        tui::constant_theme(c.view);
        c.theme.clear();
        c.theme.append(theme_name(toml::text(t, id)));
        return true;
    }
    if !toml::is_table(t, id) || !toml::record(t, id, 3, "light dark fallback") { return false; }
    var adaptive = tui::AdaptiveTheme {};
    for field in ["light", "dark", "fallback"] {
        let value = toml::member(t, id, field);
        if value < 0 && field == "fallback" { continue; }
        if !theme_text(t, value) { return false; }
        if !tui::adaptive_name(adaptive, field, theme_name(toml::text(t, value))) { return false; }
    }
    tui::use_adaptive(c.view, adaptive, c.theme);
    true
}

fn read_keys(c: editor::Config&, s: Source&, id: i64, err: u8[>..]&) -> bool {
    s.fault = s.tree.entries[id].source;
    if !toml::is_table(s.tree, id) { serde::unexpected(s.nodes[id], "a map", err); return false; }
    var i = toml::first(s.tree, id);
    while i >= 0 {
        let mode, valid = editor::mode_named(toml::name(s.tree, i));
        if !valid {
            s.fault = s.tree.entries[i].name;
            format(err, "Invalid mode '", toml::name(s.tree, i), "'");
            return false;
        }
        if !bindings(c, s, i, mode, "", "", err) { return false; }
        i = s.tree.entries[i].next;
    }
    true
}

fn read_general(c: editor::Config&, s: Source&, root: i64, err: u8[>..]&) -> bool {
    var i = toml::first(s.tree, root);
    while i >= 0 {
        let name = toml::name(s.tree, i);
        let entry = s.tree.entries[i];
        if name == "theme" {
            if !read_theme(c, s.tree, i) {
                s.fault = entry.source;
                err.append("data did not match any variant of untagged enum Config");
                return false;
            }
        } else if name == "keys" {
            if !read_keys(c, s, i, err) { return false; }
        } else if name != "editor" {
            s.fault = entry.name;
            serde::unknown("field", name, "theme keys editor", err);
            return false;
        }
        i = entry.next;
    }
    true
}

fn read_editor(c: editor::Config&, root: json::WireNode?, err: u8[>..]&) -> bool {
    let list = rpc::array(root);
    if !list && !rpc::object(root) { serde::unexpected(root, "struct Config", err); return false; }
    var field .= rpc::first(root);
    var index = 0;
    while field {
        let name = if list { member_at(GROUPS[0].fields, index) } else { field.key };
        if name.len == 0 || !check_member(0, "", name, err) { return false; }
        if !editor::write_setting(c, name, field, err, 0, true) {
            setting_error(name, field, err, true);
            if list { invalid_setting.clear(); }
            return false;
        }
        index += 1;
        field .= field.next;
    }
    true
}

// Parse one document and read everything but its editor table, which
// might have to be merged first. Return the root of its tree.
fn read_document(c: editor::Config&, t: toml::Tree&, text: const u8[:], err: u8[>..]&) -> i64 {
    let root = toml::document(t, text);
    if root < 0 { toml::explain_fault(t, text, err); return -1; }
    toml::sort_tables(t, root);
    var nodes: json::WireNode[>..] = [];
    toml::values(t, nodes);
    var message: u8[>..] = [];
    var source = Source { tree: t, nodes: nodes, .. };
    if read_general(c, source, root, message) { return root; }
    toml::explain(text, source.fault, message, err);
    -1
}

// The errors end with a line break, as those of the toml crate do.
fn load(c: editor::Config&, text: const u8[:], err: u8[>..]&, local: const u8[:] = "") -> bool {
    var t = toml::Tree {};
    let user = read_document(c, t, text, err);
    if user < 0 { return false; }
    var settings = toml::member(t, user, "editor");
    if local.len != 0 {
        let workspace = read_document(c, t, local, err);
        if workspace < 0 { return false; }
        let overlay = toml::member(t, workspace, "editor");
        if settings < 0 { settings = overlay; }
        else if overlay >= 0 { toml::merge(t, settings, overlay, 3); toml::sort_tables(t, settings); }
    }
    if settings < 0 { return true; }
    var nodes: json::WireNode[>..] = [];
    toml::values(t, nodes);
    var message: u8[>..] = [];
    invalid_setting.clear();
    if read_editor(c, nodes[settings], message) { return true; }
    err.append(message);
    if invalid_setting.len > 0 { format(err, "\nin \x60", invalid_setting, "\x60"); }
    err.push('\n');
    false
}

fn terminal_defaults(c: editor::Config&) {
    var value: u8[>..] = [];
    var file: u8[>..] = [];
    if env("TMUX", value) && value.len > 0 && proc::which("tmux", file) {
        c.has_terminal = true;
        c.terminal_command.append("tmux");
        c.terminal_args.append("split-window\0");
        return;
    }
    value.clear();
    file.clear();
    if env("WEZTERM_UNIX_SOCKET", value) && value.len > 0 && proc::which("wezterm", file) {
        c.has_terminal = true;
        c.terminal_command.append("wezterm");
        c.terminal_args.append("cli\0split-pane\0");
    }
}
// Config::load_default validates trusted project settings, then pins
// the workspace trust policy to the values from the user's file.
fn load_workspace(c: editor::Config&, user: const u8[:], local: const u8[:], err: u8[>..]&) -> bool {
    var merged = editor::Config {};
    merged.config_file.append(c.config_file);
    merged.log_file.append(c.log_file);
    merged.view.cell_width = c.view.cell_width;
    merged.view.cell_height = c.view.cell_height;
    terminal_defaults(merged);
    if !load(merged, user, err, local) { return false; }
    merged.trust_level = c.trust_level;
    merged.trust_prompt = c.trust_prompt;
    merged.trusted.clear();
    merged.trusted.append(c.trusted);
    copy_settings(c, merged);
    true
}
