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

fn begin_group(c: Config&, name: const u8[:], value: json::WireNode?, group: i64,
               sequence: bool) -> bool {
    if name == "clipboard-provider.custom" {
        c.clipboard = clipboard::Options {};
        c.clipboard.name.append("custom");
        c.clipboard_data.clear();
        return true;
    }
    if starts_with(name,"clipboard-provider.custom.") {
        let index = clipboard::action_index(name[26..]);
        if group < 0 || index < 0 { return false; }
        c.clipboard.args[index] = clipboard::Span {};
        return true;
    }
    if name == "buffer-picker" && !sequence && !json::member(value,"start-position") { return false; }
    config::reset_group(c,name)
}

fn elements(value: json::WireNode?) -> i64 {
    var count = 0;
    var item .= rpc::first(value);
    while item { count += 1; item .= item.next; }
    count
}

// Option fields can be omitted from a map. A positional sequence has to
// reach the last field without a default.
fn complete_sequence(name: const u8[:], value: json::WireNode?, err: u8[>..]&) -> bool {
    let provider = "clipboard-provider.custom";
    let required = if name == provider { "CommandProvider with 4 elements" }
                   else if starts_with(name,provider) { "Command with 2 elements" }
                   else if name == "buffer-picker" { "BufferPickerConfig with 1 element" } else { "" };
    let count = elements(value);
    if required.len == 0 || count >= (if name == provider { 4 } else { 1 }) { return true; }
    format(err,"invalid length ",count,", expected struct ",required);
    false
}

// serde reports an absent field after it has decoded the present ones.
fn complete_group(name: const u8[:], value: json::WireNode?, sequence: bool, err: u8[>..]&) -> bool {
    if sequence { return complete_sequence(name,value,err); }
    let fields = if name == "clipboard-provider.custom" { "yank paste" }
                 else if starts_with(name,"clipboard-provider.custom.") { "command" } else { "" };
    if fields.len == 0 { return true; }
    for field in split(fields,' ') {
        if !json::member(value,field) { format(err,"missing field \x60",field,"\x60"); return false; }
    }
    true
}

recursive fn write_setting(c: Config&, name: const u8[:], value: json::WireNode?,
                           err: u8[>..]&, depth: i64 = 0, from_toml: bool = false) -> bool {
    if decode_setting(c,name,value,err,depth,from_toml) { return true; }
    config::locate_error(name);
    false
}

recursive fn decode_setting(c: Config&, name: const u8[:], value: json::WireNode?,
                            err: u8[>..]&, depth: i64, from_toml: bool) -> bool {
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
    let object = rpc::object(value);
    if object {
        let list = config::variants(name);
        if list.len > 0 && config::field_type(name) != "DiagnosticFilter" {
            let item .= value.first;
            if name == "clipboard-provider" && item && item.key == "custom" && !item.next {
                return write_setting(c,"clipboard-provider.custom",item,err,depth+1,from_toml);
            }
            let text,ok = serde::unit_variant(value,list,err,from_toml);
            if !ok { return false; }
            var ignored: u8[>..] = [];
            return config::option(c,name,"set",text,ignored);
        }
        if name == "auto-pairs" {
            c.pairs.clear();
            c.auto_pairs = true;
            var item .= value.first;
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
    }

    // Derived structs accept both a map and a positional sequence.
    // The short gutters syntax interprets an array as gutter names.
    let sequence = rpc::array(value) && name != "gutters";
    let group = if object || sequence { config::group_index(name) } else { -1 };
    if object || (sequence && group >= 0) {
        if !begin_group(c,name,value,group,sequence) { return false; }
        var item .= value.first;
        var child: u8[..512] = "";
        var i = 0;
        while item {
            let key = if sequence { config::member_at(config::GROUPS[group].fields,i) } else { item.key };
            if sequence && key.len == 0 {
                format(err,"invalid length ",elements(value),", expected fewer elements in array");
                return false;
            }
            if !sequence && config::ignored_member(group,name,key) { item .= item.next; continue; }
            if !config::check_member(group,name,key,err) { return false; }
            if key.len == 0 || name.len+key.len+1 >= child.cap || contains(key,'.') { return false; }
            child.clear();
            format(child,name,".",key);
            if !write_setting(c,child,item,err,depth+1,from_toml) {
                config::setting_error(child,item,err,from_toml);
                // A positional field has no key to name.
                if sequence { config::invalid_setting.clear(); }
                return false;
            }
            i += 1;
            item .= item.next;
        }
        return complete_group(name,value,sequence,err);
    }
    let s,is_text = json::as_string(value);
    if starts_with(name,"auto-pairs.") {
        return is_text && update_pair(c,name[11..],s);
    }
    if is_text != config::text_option(name) { return false; }
    if name == "whitespace.render" && is_text && s != "all" && s != "none" { return false; }
    var raw: u8[>..] = [];
    if config::array_option(name) {
        if !config::setting_array(name,value,raw,err,from_toml) { return false; }
    } else if is_text { raw.append(s); }
    else { rpc::value(raw,value); }
    if name == "auto-save" || name == "gutters" {
        if !config::reset_group(c,name) { return false; }
    }
    if name == "auto-pairs" { c.pairs.clear(); c.pairs.append("default"); }
    var ignored: u8[>..] = [];
    return config::option(c,name,"set",raw,ignored);
}
