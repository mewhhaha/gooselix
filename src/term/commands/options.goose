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
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(value,nodes,strings);
    if err.len > 0 { return false; }
    rpc::value(out,root);
    return true;
}

fn string_option(c: const Config&, name: const u8[:]) -> bool {
    if name == "soft-wrap.wrap-indicator" { return (c.wrap_set & 8) != 0; }
    if name == "terminal.command" || starts_with(name,"whitespace.render.") || ends_with(name,".command") {
        return true;
    }
    for key,i in keys::SETTINGS { if key == name { return keys::STRING_SETTING[i]; } }
    return false;
}

recursive fn option_json(c: Config&, name: const u8[:], out: u8[>..]&) -> bool {
    if name.len >= 512 { return false; }
    if name == "terminal" {
        if c.terminal_command.len == 0 { out.append("null"); return true; }
        out.append("{\"args\":");
        var args: u8[>..] = [];
        if !config::arguments(c.terminal_args,"get","",args) || !compact_json(args,out) { return false; }
        out.append(",\"command\":");
        json::format_string(out,c.terminal_command);
        out.push('}');
        return true;
    }
    if starts_with(name,"terminal.") && c.terminal_command.len == 0 { return false; }
    if name == "auto-pairs" && c.auto_pairs && c.pairs != "default" {
        out.push('{');
        var p = 0;
        while p < c.pairs.len {
            let at = hx::next_char(c.pairs,p);
            if at >= c.pairs.len { return false; }
            let end = hx::next_char(c.pairs,at);
            if p > 0 { out.push(','); }
            json::format_key(out,c.pairs[p..at]);
            json::format_string(out,c.pairs[at..end]);
            p = end;
        }
        out.push('}');
        return true;
    }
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
    var nodes: json::Node[>..] = [];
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

recursive fn write_setting(c: Config&, name: const u8[:], value: json::Node?, depth: i64 = 0) -> bool {
    guard value else { return false; }
    if depth > 4 || name.len >= 512 { return false; }
    if value.val == json::Value.Null {
        let bit = config::optional_wrap(name);
        if bit != 0 { config::reset_wrap(c,bit); return true; }
        if name == "terminal" { c.terminal_command.clear(); c.terminal_args.clear(); return true; }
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
        if name == "terminal" {
            if rpc::string(value,"command").len == 0 { return false; }
            c.terminal_args.clear();
        } else {
            var prefix: u8[..512] = "";
            format(prefix,name,".");
            var known = name == "whitespace.render";
            for field in keys::SETTINGS { if starts_with(field,prefix) { known = true; break; } }
            if !known { return false; }
        }
        var child: u8[..512] = "";
        while item {
            if item.key.len == 0 || name.len+item.key.len+1 >= child.cap || contains(item.key,'.') { return false; }
            child.clear();
            format(child,name,".",item.key);
            if !write_setting(c,child,item,depth+1) { return false; }
            item .= item.next;
        }
        return true;
    }
    let s,is_text = json::as_string(value);
    if is_text != (string_option(c,name) || name == "soft-wrap.wrap-indicator") { return false; }
    var raw: u8[>..] = [];
    if is_text { raw.append(s); } else { rpc::value(raw,value); }
    if name == "auto-pairs" { c.pairs.clear(); c.pairs.append("default"); }
    var ignored: u8[>..] = [];
    return config::option(c,name,"set",raw,ignored);
}

fn apply_setting(c: Config&, name: const u8[:], value: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(value,nodes,strings);
    if err.len > 0 { return false; }
    // Invalid nested keys or bad list elements must not publish half a change.
    var next = Config {};
    config::install(next,c);
    if !write_setting(next,name,root) { return false; }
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

fn command_option(e: Editor&, cmd: const u8[:], name: const u8[:], value: const u8[:]) {
    var key: u8[>..] = [];
    hx::to_lower_case(name,key);
    let at,index = array_key(key);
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
        if cmd == "toggle-option" && key == "line-number" && updated.len >= 2 {
            format(err,"Failed to parse config: unknown variant \x60",updated[1..updated.len-1],"\x60, expected \x60absolute\x60 or \x60relative\x60");
        } else { format(err,"Could not parse field \x60",arg,"\x60"); }
        command_error(e,cmd,err);
        return;
    }
    if cmd == "toggle-option" {
        var status: u8[>..] = [];
        format(status,"'",key,"' is now set to ",updated);
        message(e,status);
    }
    if key == "auto-pairs" { refresh_pairs(e); }
    e.config_changed = true;
    if !e.config.save_after_delay { e.save_due = -1; }
    e.redraw = true;
}
