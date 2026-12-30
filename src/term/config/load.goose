// helix-term/src/config.rs. First decode both documents, keeping TOML
// key boundaries. Merge the editor trees before applying serde defaults.
// Keymaps have their own trie merge and the local theme wins as a unit.
namespace config;
import os;
import json;
import loader.toml_tree;
import lsp.jsonrpc;
import platform.process;
import term.config;
import term.config.validation;
import term.config.value;
import term.config.errors;
import term.settings;
import term.keymap;
import view.graphics;
import view.clipboard;
import view.theme;

struct MapNode {
    prefix: u8[..192] = "",
    key: u8[..64] = "",
    value: json::WireNode?,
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
fn bindings(c: editor::Config&, mode: const u8[:], trie: json::WireNode?, err: u8[>..]&) -> bool {
    if !rpc::object(trie) || (mode != "normal" && mode != "insert" && mode != "select") { return false; }
    var tasks: MapNode[>..] = [];
    tasks.push(MapNode { value:trie, .. });
    var index = 0;
    var name: u8[>..] = [];
    var action: u8[>..] = [];
    while index < tasks.len {
        let task = tasks[index];
        index += 1;
        action.clear();
        let value .= task.value;
        if rpc::object(value) {
            var item .= rpc::first(value);
            while item {
                if !keys::parse_name(item.key,name,err) { return false; }
                let space = task.prefix.len > 0;
                if task.prefix.len+task.key.len+(if space { 1 } else { 0 }) > 192 || name.len > 64 { return false; }
                let child .= tasks.push(MapNode { value:item, .. });
                child.prefix.append(task.prefix);
                if space { child.prefix.push(' '); }
                child.prefix.append(task.key);
                child.key.append(name);
                item .= item.next;
            }
        } else if rpc::array(value) {
            // An empty sequence consumes this binding. An empty table
            // still denotes a prefix and merges with existing subkeys.
            var item .= rpc::first(value);
            if !item { action.append("no_op"); }
            while item {
                let cmd = rpc::text(item);
                if !valid_action(cmd) || cmd[0] == '@' { return false; }
                if action.len > 0 { action.push(0); }
                action.append(cmd);
                item .= item.next;
            }
        } else {
            let cmd = rpc::text(value);
            if !valid_action(cmd) { return false; }
            action.append(cmd);
        }
        if task.key.len != 0 && !keys::bind(c,mode,task.prefix,task.key,action) { return false; }
    }
    true
}

fn read_theme(c: editor::Config&, node: json::WireNode?) -> bool {
    if rpc::object(node) {
        var adaptive = tui::AdaptiveTheme {};
        var item .= rpc::first(node);
        while item {
            if !tui::adaptive_name(adaptive,item.key,rpc::text(item)) { return false; }
            item .= item.next;
        }
        if adaptive.light.len == 0 || adaptive.dark.len == 0 { return false; }
        tui::use_adaptive(c.view,adaptive,c.theme);
    } else {
        let name = rpc::text(node);
        if !tui::valid_theme(name) { return false; }
        tui::constant_theme(c.view);
        c.theme.clear();
        c.theme.append(name);
    }
    true
}

fn read_general(c: editor::Config&, root: json::WireNode?, err: u8[>..]&) -> bool {
    var field .= rpc::first(root);
    while field {
        if field.key == "theme" {
            if !read_theme(c,field) { err.append("Invalid theme"); return false; }
        } else if field.key == "keys" {
            if !rpc::object(field) { err.append("Invalid keymap"); return false; }
            var mode .= field.first;
            while mode {
                if !bindings(c,mode.key,mode,err) {
                    if err.len == 0 { format(err,"Invalid key binding in ",mode.key); }
                    return false;
                }
                mode .= mode.next;
            }
        } else if field.key != "editor" {
            format(err,"Unknown configuration key ",field.key);
            return false;
        }
        field .= field.next;
    }
    true
}

fn read_editor(c: editor::Config&, root: json::WireNode?, err: u8[>..]&) -> bool {
    let list = rpc::array(root);
    if !list && !rpc::object(root) { err.append("Invalid editor settings"); return false; }
    var field .= rpc::first(root);
    var index = 0;
    while field {
        let name = if list { member_at(GROUPS[0].fields,index) } else { field.key };
        if name.len == 0 || !check_member(0,"",name,err) || !editor::write_setting(c,name,field,err) {
            if err.len == 0 { format(err,"Invalid value for editor.",name); }
            return false;
        }
        index += 1;
        field .= field.next;
    }
    if !clipboard::valid(c.clipboard) { err.append("Custom clipboard requires yank and paste commands"); return false; }
    true
}

fn load(c: editor::Config&, text: const u8[:], err: u8[>..]&, local: const u8[:] = "") -> bool {
    var t = toml::Tree {};
    let user = toml::document(t,text);
    if user < 0 { format(err,"Malformed TOML near byte ",t.error); return false; }
    var settings = toml::member(t,user,"editor");
    var workspace = -1;
    if local.len != 0 {
        workspace = toml::document(t,local);
        if workspace < 0 { format(err,"Malformed TOML near byte ",t.error); return false; }
        let overlay = toml::member(t,workspace,"editor");
        if settings < 0 { settings = overlay; }
        else if overlay >= 0 { toml::merge(t,settings,overlay,3); }
    }
    var nodes: json::WireNode[>..] = [];
    toml::values(t,nodes);
    if !read_general(c,nodes[user],err) { return false; }
    if workspace >= 0 && !read_general(c,nodes[workspace],err) { return false; }
    settings < 0 || read_editor(c,nodes[settings],err)
}

fn terminal_defaults(c: editor::Config&) {
    var value: u8[>..] = [];
    var file: u8[>..] = [];
    if env("TMUX",value) && value.len > 0 && proc::which("tmux",file) {
        c.has_terminal = true;
        c.terminal_command.append("tmux");
        c.terminal_args.append("split-window\0");
        return;
    }
    value.clear();
    file.clear();
    if env("WEZTERM_UNIX_SOCKET",value) && value.len > 0 && proc::which("wezterm",file) {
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
    if !load(merged,user,err,local) { return false; }
    merged.trust_level = c.trust_level;
    merged.trust_prompt = c.trust_prompt;
    merged.trusted.clear();
    merged.trusted.append(c.trusted);
    copy_settings(c,merged);
    true
}
