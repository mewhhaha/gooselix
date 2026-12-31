// helix-term/src/commands/typed.rs -- get_option, set_option and toggle_option.
// The statusline shows JSON, including quoted strings and null settings.
// The editor still keeps concrete, validated values for the hot rendering path.
namespace editor;
import std;
import json;
import stdx.serde;
import core.case_conversion;
import core.command_line;
import core.chars;
import lsp.jsonrpc;
import term.commands.setting_names;
import term.commands.option_objects;
import term.config.validation;
import term.config.value;
import term.config.errors;
import view.clipboard;
import view.graphics;
import term.config;
import term.settings;
import view.editor;
import view.workspace;
import view.register;

fn command_error(e: Editor&, cmd: const u8[:], err: const u8[:]) {
    var msg: u8[>..] = [];
    format(msg,"'",cmd,"': ",err);
    fail(e,msg);
}

// Name the command that failed. The status already holds the reason.
fn explain(e: Editor&, cmd: const u8[:]) {
    var reason: u8[>..] = [];
    reason.append(e.status);
    command_error(e,cmd,reason);
}

fn compact_json(value: const u8[:], out: u8[>..]&) -> bool {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(value,nodes,strings,true);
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

fn apply_setting(c: Config&, name: const u8[:], value: const u8[:], message: u8[>..]&) -> bool {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(value,nodes,strings,true);
    if err.len > 0 { return false; }
    json::order_objects(nodes);
    // Invalid nested keys or bad list elements must not publish half a change.
    var next = Config {};
    config::copy_settings(next,c);
    if !write_setting(next,name,root,message) || !clipboard::valid(next.clipboard) {
        config::setting_error(name,root,message,false);
        return false;
    }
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
    // Words are separated as on the command line, JSON values by JSON's
    // whitespace. A line break from an expansion belongs to a word.
    let separators = if kind == "string" { " \t" } else { " \t\r\n" };
    while p < input.len {
        if contains(separators,input[p]) { p += 1; continue; }
        item.clear();
        if kind == "string" {
            var error: u8[>..] = [];
            let t = cmdline::next_token(input,p,false,true,content,error);
            if t.kind == cmdline::TokenKind.Invalid { format(err,"failed to parse values: ",error); return false; }
            json::format_string(item,content);
        } else if !rpc::stream_value(input,p,item,err,"failed to parse value: ") { return false; }
        if found < 0 && item == current { found = values.items.len; }
        reg::add(values,item);
    }
    if values.items.len == 0 { return false; }
    // The Rust command collects the entire stream before checking types.
    // Syntax errors in later values take precedence over a wrong kind.
    if kind != "string" {
        for i in values.items.len {
            let value = reg::get(values,i);
            if setting_type(value) != kind {
                format(err,"value '",value,"' has a different type than '",current,"'");
                return false;
            }
        }
    }
    out.append(reg::get(values,(found+1)%values.items.len));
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
    let arg = if cmd == "toggle-option" { value } else { trim(value) };
    var updated: u8[>..] = [];
    if cmd == "toggle-option" {
        if !toggle_value(key,current,arg,updated,err) { command_error(e,cmd,err); return; }
    } else if starts_with(current,"\"") { json::format_string(updated,arg); }
    else { updated.append(arg); }
    var array: u8[>..] = [];
    if at >= 0 && !indexed_option(e.config,key,at,index,updated,array) { return; }
    var details: u8[>..] = [];
    let applied = if at >= 0 { apply_setting(e.config,key[..at],array,details) }
                  else { apply_setting(e.config,key,updated,details) };
    if !applied {
        if cmd == "toggle-option" && details.len > 0 {
            format(err,"Failed to parse config: ",details);
        } else { format(err,"Could not parse field \x60",arg,"\x60"); }
        command_error(e,cmd,err);
        return;
    }
    if cmd == "toggle-option" {
        var status: u8[>..] = [];
        format(status,"'",key,"' is now set to ",updated);
        message(e,status);
    }
    if key == "auto-pairs" || starts_with(key,"auto-pairs.") { refresh_pairs(e); }
    if starts_with(key,"workspace-trust") { refresh_workspace_policy(e); }
    e.config_changed = true;
    tui::refresh_views(e.tree);
    if !e.config.save_after_delay { e.save_due = -1; }
    e.redraw = true;
}
