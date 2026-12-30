// The same visitor deserializes TOML settings at startup and JSON
// settings for the interactive :set and :toggle commands.
namespace editor;
import std;
import json;
import core.chars;
import lsp.jsonrpc;
import term.commands.option_objects;
import term.config;
import term.config.validation;
import term.config.errors;
import term.settings;
import view.clipboard;
import view.graphics;

recursive fn write_setting(c: Config&, name: const u8[:], value: json::WireNode?,
                           err: u8[>..]&, depth: i64 = 0) -> bool {
    guard value else { return false; }
    if depth > 4 || name.len >= 512 { return false; }
    if value.val == json::WireValue.Null {
        let bit = config::optional_wrap(name);
        if bit != 0 { config::reset_wrap(c,bit); return true; }
        if name == "terminal" {
            c.has_terminal = false;
            c.terminal_command.clear();
            c.terminal_args.clear();
            return true;
        }
        if name == "smart-tab" {
            c.has_smart_tab = false;
            c.tab_smart = false;
            c.tab_supersede = false;
            return true;
        }
        if starts_with(name,"whitespace.render.") {
            if name == "whitespace.render.default" {
                c.whitespace_default = false;
                c.view.whitespace = false;
                return true;
            }
            for field,i in tui::WHITESPACE_NAMES {
                if i < 5 && name[18..] == field { c.view.render_whitespace[i] = -1; return true; }
            }
        }
        if name == "clipboard-provider.custom.yank-primary" || name == "clipboard-provider.custom.paste-primary" {
            let i = if ends_with(name,"yank-primary") { 2 } else { 3 };
            c.clipboard.commands[i] = clipboard::Span {};
            c.clipboard.args[i] = clipboard::Span {};
            return true;
        }
    }
    if rpc::object(value) {
        let list = config::variants(name);
        if list.len > 0 && name != "clipboard-provider" && config::field_type(name) != "DiagnosticFilter" {
            let text,ok = config::unit_variant(value,list,err);
            if !ok { return false; }
            var ignored: u8[>..] = [];
            return config::option(c,name,"set",text,ignored);
        }
        var item .= value.first;
        if name == "auto-pairs" {
            c.pairs.clear();
            c.auto_pairs = true;
            while item {
                let v = rpc::text(item);
                if item.key.len == 0 || v.len == 0 || hx::next_char(item.key,0) != item.key.len ||
                   hx::next_char(v,0) != v.len { return false; }
                c.pairs.append(item.key);
                c.pairs.append(v);
                item .= item.next;
            }
            return true;
        }
        if name == "clipboard-provider" || name == "clipboard-provider.custom" {
            if name == "clipboard-provider" && !rpc::object(json::member(value,"custom")) { return false; }
            c.clipboard = clipboard::Options {};
            c.clipboard.name.append("custom");
            c.clipboard_data.clear();
        } else if starts_with(name,"clipboard-provider.custom.") {
            let _,command = json::as_string(json::member(value,"command"));
            if !config::group_option(name) || !command { return false; }
            let action = name[26..];
            let i = if action == "yank" { 0 } else if action == "paste" { 1 }
                    else if action == "yank-primary" { 2 } else { 3 };
            c.clipboard.args[i] = clipboard::Span {};
        } else if !config::reset_group(c,name) { return false; }
        let group = config::group_index(name);
        if name == "buffer-picker" && !json::member(value,"start-position") { return false; }
        var child: u8[..512] = "";
        while item {
            if config::ignored_member(group,name,item.key) { item .= item.next; continue; }
            if !config::check_member(group,name,item.key,err) { return false; }
            if item.key.len == 0 || name.len+item.key.len+1 >= child.cap || contains(item.key,'.') { return false; }
            child.clear();
            format(child,name,".",item.key);
            if !write_setting(c,child,item,err,depth+1) {
                config::setting_error(child,item,err);
                return false;
            }
            item .= item.next;
        }
        return true;
    }
    // Derived struct deserializers also accept a positional sequence.
    // The gutter visitor treats a sequence as a list of gutter names.
    if rpc::array(value) && name != "gutters" {
        let group = config::group_index(name);
        if group >= 0 {
            if !config::reset_group(c,name) { return false; }
            var item .= value.first;
            if name == "buffer-picker" && !item { return false; }
            var child: u8[..512] = "";
            var i = 0;
            while item {
                let field = config::member_at(config::GROUPS[group].fields,i);
                if field.len == 0 { return false; }
                i += 1;
                child.clear();
                format(child,name,".",field);
                if !write_setting(c,child,item,err,depth+1) {
                    config::setting_error(child,item,err);
                    return false;
                }
                item .= item.next;
            }
            return true;
        }
    }
    let s,is_text = json::as_string(value);
    if starts_with(name,"auto-pairs.") {
        return is_text && update_pair(c,name[11..],s);
    }
    if is_text != config::text_option(name) { return false; }
    if name == "whitespace.render" && is_text && s != "all" && s != "none" { return false; }
    var raw: u8[>..] = [];
    if config::array_option(name) {
        if !config::setting_array(name,value,raw,err) { return false; }
    } else if is_text { raw.append(s); }
    else { rpc::value(raw,value); }
    if name == "auto-save" || name == "gutters" {
        if !config::reset_group(c,name) { return false; }
    }
    if name == "auto-pairs" { c.pairs.clear(); c.pairs.append("default"); }
    var ignored: u8[>..] = [];
    return config::option(c,name,"set",raw,ignored);
}
