// helix-term/src/commands/typed.rs -- get_option, set_option and toggle_option.
// The statusline shows JSON, including quoted strings and null settings.
// The editor still keeps concrete, validated values for the hot rendering path.
namespace editor;
import std;
import json;
import core.case_conversion;
import core.command_line;
import core.chars;
import lsp.jsonrpc;
import term.commands.setting_names;
import term.commands.option_objects;
import term.config.validation;
import view.clipboard;
import view.graphics;
import term.config;
import term.settings;
import view.editor;
import view.register;

fn command_error(e: Editor&, cmd: const u8[:], err: const u8[:]) {
    var msg: u8[>..] = [];
    format(msg,"'",cmd,"': ",err);
    fail(e,msg);
}

fn compact_json(value: const u8[:], out: u8[>..]&) -> bool {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(value,nodes,strings);
    if err.len > 0 { return false; }
    json::order_objects(nodes);
    rpc::value(out,root);
    return true;
}

fn string_option(c: const Config&, name: const u8[:]) -> bool {
    if name == "soft-wrap.wrap-indicator" { return (c.wrap_set & 8) != 0; }
    return config::text_option(name);
}

recursive fn option_json(c: Config&, name: const u8[:], out: u8[>..]&) -> bool {
    if name.len >= 512 { return false; }
    let special,ok = variant_json(c,name,out);
    if special { return ok; }
    // SETTINGS is sorted by full serde name. Its finite key tree bounds
    // recursion even if the command contains thousands of path components.
    var prefix: u8[..512] = "";
    format(prefix,name,".");
    var previous: u8[..512] = "";
    for key in keys::SETTINGS {
        if !starts_with(key,prefix) { continue; }
        let child,_,_ = split_once(key[prefix.len..],'.');
        if child == previous { continue; }
        out.push(if previous.len > 0 { ',' } else { '{' });
        previous.clear();
        previous.append(child);
        json::format_key(out,child);
        if !option_json(c,key[..prefix.len+child.len],out) { return false; }
    }
    if previous.len > 0 { out.push('}'); return true; }
    var raw: u8[>..] = [];
    if !config::option(c,name,"get","",raw) { return false; }
    if string_option(c,name) { json::format_string(out,raw); return true; }
    return compact_json(raw,out);
}

fn array_key(name: const u8[:]) -> i64, i64 {
    var p = name.len;
    while p > 0 && name[p-1] >= '0' && name[p-1] <= '9' { p -= 1; }
    if p == 0 || p == name.len || name[p-1] != '.' || (name[p]=='0' && p+1 < name.len) { return -1,-1; }
    let i,ok = parse_int(name[p..]);
    if !ok || i < 0 { return -1,-1; }
    return p-1,i;
}

// Format an array element, or the full array with one element replaced.
fn indexed_option(c: Config&, key: const u8[:], split: i64, index: i64,
                  value: const u8[:], out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !option_json(c,key[..split],raw) { return false; }
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let arr,err = json::parse(raw,nodes,strings);
    if err.len > 0 || !rpc::array(arr) { return false; }
    var child .= rpc::first(arr);
    var n = 0;
    if value.len > 0 { out.push('['); }
    while child {
        if value.len > 0 {
            if n > 0 { out.push(','); }
            if n == index { out.append(value); } else { rpc::value(out,child); }
        } else if n == index { rpc::value(out,child); return true; }
        n += 1;
        child .= child.next;
    }
    if value.len > 0 { out.push(']'); }
    return index < n;
}

recursive fn write_setting(c: Config&, name: const u8[:], value: json::WireNode?, depth: i64 = 0) -> bool {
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
            if !config::group_option(name) || rpc::string(value,"command").len == 0 { return false; }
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
            if item.key.len == 0 || name.len+item.key.len+1 >= child.cap || contains(item.key,'.') { return false; }
            child.clear();
            format(child,name,".",item.key);
            if !write_setting(c,child,item,depth+1) { return false; }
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
                if !write_setting(c,child,item,depth+1) { return false; }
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
    if is_text { raw.append(s); } else { rpc::value(raw,value); }
    if config::array_option(name) && !config::valid_array(name,raw) { return false; }
    if name == "auto-save" || name == "gutters" {
        if !config::reset_group(c,name) { return false; }
    }
    if name == "auto-pairs" { c.pairs.clear(); c.pairs.append("default"); }
    var ignored: u8[>..] = [];
    return config::option(c,name,"set",raw,ignored);
}

fn apply_setting(c: Config&, name: const u8[:], value: const u8[:]) -> bool {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(value,nodes,strings);
    if err.len > 0 { return false; }
    json::order_objects(nodes);
    // Invalid nested keys or bad list elements must not publish half a change.
    var next = Config {};
    config::install(next,c);
    if !write_setting(next,name,root) || !clipboard::valid(next.clipboard) { return false; }
    config::install(c,next);
    return true;
}

fn setting_type(value: const u8[:]) -> const u8[:] {
    if starts_with(value,"\"") { return "string"; }
    if starts_with(value,"[") { return "array"; }
    if starts_with(value,"{") { return "object"; }
    if value == "null" { return "null"; }
    if value == "true" || value == "false" { return "boolean"; }
    return "number";
}

// StreamDeserializer accepts lists of JSON values. Keep whitespace inside
// quoted strings and nested arrays, then validate each value with json::parse.
fn json_end(input: const u8[:], pos: i64) -> i64 {
    var p = pos;
    var quote = false;
    var bracket = 0;
    while p < input.len {
        let c = input[p];
        if quote {
            if c == '\\' { p = min(input.len,p+2); continue; }
            if c == '"' {
                quote = false;
                if bracket == 0 { return p+1; }
            }
        } else if c == '"' { quote = true; }
        else if c == '[' || c == '{' { bracket += 1; }
        else if c == ']' || c == '}' {
            bracket -= 1;
            if bracket == 0 { return p+1; }
        } else if bracket == 0 && (c <= ' ' || (p > pos && (c == '[' || c == '{'))) { break; }
        p += 1;
    }
    return p;
}

fn toggle_value(name: const u8[:], current: const u8[:], input: const u8[:],
                out: u8[>..]&, err: u8[>..]&) -> bool {
    let kind = setting_type(current);
    if kind == "null" { format(err,"Configuration ",name," cannot be toggled"); return false; }
    if (kind == "boolean") != (input.len == 0) {
        format(err,"Bad arguments. For ",kind," configurations use: \x60:toggle ",name);
        if kind != "boolean" { err.append(" val1 val2 ..."); }
        err.push(96);
        return false;
    }
    if kind == "boolean" { json::format_bool(out,current == "false"); return true; }
    var values = reg::Values {};
    var item: u8[>..] = [];
    var content: u8[>..] = [];
    var p = 0;
    var found = -1;
    while p < input.len {
        if input[p] <= ' ' { p += 1; continue; }
        item.clear();
        if kind == "string" {
            var error: u8[>..] = [];
            let t = cmdline::next_token(input,p,false,true,content,error);
            if t.kind == cmdline::TokenKind.Invalid { format(err,"failed to parse values: ",error); return false; }
            json::format_string(item,content);
        } else {
            let end = json_end(input,p);
            if end <= p || !compact_json(input[p..end],item) {
                format(err,"failed to parse value: expected value at line 1 column ",p+1);
                return false;
            }
            if setting_type(item) != kind {
                format(err,"value '",item,"' has a different type than '",current,"'");
                return false;
            }
            p = end;
        }
        if found < 0 && item == current { found = values.items.len; }
        reg::add(values,item);
    }
    if values.items.len == 0 { return false; }
    out.append(reg::get(values,(found+1)%values.items.len));
    return true;
}

fn setting_error(key: const u8[:], value: const u8[:], err: u8[>..]&) -> bool {
    let list = config::variants(key);
    if list.len > 0 && value.len >= 2 {
        var count = 0;
        for _ in split(list,' ') { count += 1; }
        format(err,"Failed to parse config: unknown variant \x60",value[1..value.len-1],"\x60, expected ");
        if count > 2 { err.append("one of "); }
        var first = true;
        for variant in split(list,' ') {
            if !first { err.append(if count == 2 { " or " } else { ", " }); }
            format(err,"\x60",variant,"\x60");
            first = false;
        }
    } else if key == "jump-label-alphabet" {
        err.append("Failed to parse config: jump-label-alphabet must contain unique characters");
    } else if key == "whitespace.render" {
        err.append("Failed to parse config: data did not match any variant of untagged enum WhitespaceRender");
    } else if key == "default-yank-register" || key == "mouse-yank-register" ||
              starts_with(key,"whitespace.characters.") || key == "indent-guides.character" {
        format(err,"Failed to parse config: invalid value: string ",value,", expected a character");
    } else { return false; }
    return true;
}

fn command_option(e: Editor&, cmd: const u8[:], name: const u8[:], value: const u8[:]) {
    var key: u8[>..] = [];
    hx::to_lower_case(name,key);
    let offset,index = array_key(key);
    let at = if starts_with(key,"auto-pairs.") { -1 } else { offset };
    var current: u8[>..] = [];
    var err: u8[>..] = [];
    let ok = if at >= 0 { indexed_option(e.config,key,at,index,"",current) }
             else { option_json(e.config,key,current) };
    if !ok {
        format(err,"Unknown key \x60",key,"\x60");
        command_error(e,cmd,err);
        return;
    }
    if cmd == "get-option" { message(e,current); return; }
    let arg = trim(value);
    var updated: u8[>..] = [];
    if cmd == "toggle-option" {
        if !toggle_value(key,current,arg,updated,err) { command_error(e,cmd,err); return; }
    } else if starts_with(current,"\"") { json::format_string(updated,arg); }
    else { updated.append(arg); }
    var array: u8[>..] = [];
    if at >= 0 && !indexed_option(e.config,key,at,index,updated,array) { return; }
    let applied = if at >= 0 { apply_setting(e.config,key[..at],array) }
                  else { apply_setting(e.config,key,updated) };
    if !applied {
        if cmd != "toggle-option" || !setting_error(key,updated,err) {
            format(err,"Could not parse field \x60",arg,"\x60");
        }
        command_error(e,cmd,err);
        return;
    }
    if cmd == "toggle-option" {
        var status: u8[>..] = [];
        format(status,"'",key,"' is now set to ",updated);
        message(e,status);
    }
    if key == "auto-pairs" || starts_with(key,"auto-pairs.") { refresh_pairs(e); }
    e.config_changed = true;
    if !e.config.save_after_delay { e.save_due = -1; }
    e.redraw = true;
}
