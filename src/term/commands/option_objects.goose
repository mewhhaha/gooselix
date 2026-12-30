// Variants in the editor settings that can be a scalar, a map or null.
// Keep their serialized shape separate from the renderer's resolved values.
namespace editor;
import json;
import core.auto_pairs;
import core.chars;
import lsp.jsonrpc;
import term.settings;
import view.clipboard;
import view.document;
import view.graphics;

fn argument_json(data: const u8[:], out: u8[>..]&) {
    out.push('[');
    if data.len > 0 {
        var first = true;
        for arg in split(data,0) {
            if !first { out.push(','); }
            json::format_string(out,arg);
            first = false;
        }
    }
    out.push(']');
}

fn program_json(command: const u8[:], args: const u8[:], omit_empty: bool, out: u8[>..]&) {
    out.push('{');
    if !omit_empty || args.len > 0 {
        json::format_key(out,"args");
        argument_json(args,out);
        out.push(',');
    }
    json::format_key(out,"command");
    json::format_string(out,command);
    out.push('}');
}

fn custom_clipboard_json(c: const Config&, out: u8[>..]&) {
    out.append("{\"custom\":{");
    let names = ["yank","paste","yank-primary","paste-primary"];
    for index,i in [1,3,0,2] {
        if i > 0 { out.push(','); }
        json::format_key(out,names[index]);
        let command = clipboard::bytes(c.clipboard_data,c.clipboard.commands[index]);
        if command.len == 0 { out.append("null"); }
        else { program_json(command,clipboard::bytes(c.clipboard_data,c.clipboard.args[index]),false,out); }
    }
    out.append("}}");
}

fn whitespace_json(c: const Config&, out: u8[>..]&) {
    out.push('{');
    json::format_key(out,"default");
    if !c.whitespace_default { out.append("null"); }
    else { json::format_string(out,if c.view.whitespace { "all" } else { "none" }); }
    for i in [1,4,2,0,3] {
        out.push(',');
        json::format_key(out,tui::WHITESPACE_NAMES[i]);
        let value = c.view.render_whitespace[i];
        if value < 0 { out.append("null"); }
        else { json::format_string(out,if value == 1 { "all" } else { "none" }); }
    }
    out.push('}');
}

fn pairs_json(c: const Config&, out: u8[>..]&) {
    var pairs: hx::Pair[>..] = [];
    load_pairs(c.pairs,pairs);
    sort(pairs) { a,b => a.open < b.open };
    var ch: u8[>..] = [];
    out.push('{');
    for pair,i in pairs {
        if i > 0 { out.push(','); }
        ch.clear();
        push_utf8(ch,pair.open);
        json::format_key(out,ch);
        ch.clear();
        push_utf8(ch,pair.close);
        json::format_string(out,ch);
    }
    out.push('}');
}

fn update_pair(c: Config&, name: const u8[:], value: const u8[:]) -> bool {
    if !c.auto_pairs || c.pairs == "default" || name.len == 0 || hx::next_char(name,0) != name.len ||
       value.len == 0 || hx::next_char(value,0) != value.len { return false; }
    var pairs: hx::Pair[>..] = [];
    load_pairs(c.pairs,pairs);
    var found = false;
    c.pairs.clear();
    for pair in pairs {
        push_utf8(c.pairs,pair.open);
        if pair.open == hx::char_at(name,0) { c.pairs.append(value); found = true; }
        else { push_utf8(c.pairs,pair.close); }
    }
    return found;
}

fn variant_json(c: const Config&, name: const u8[:], out: u8[>..]&) -> bool, bool {
    var data: u8[>..] = [];
    var prefix = 0;
    if name == "terminal" || starts_with(name,"terminal.") {
        prefix = "terminal".len;
        if c.has_terminal { program_json(c.terminal_command,c.terminal_args,true,data); }
        else { data.append("null"); }
    } else if name == "auto-pairs" || starts_with(name,"auto-pairs.") {
        prefix = "auto-pairs".len;
        if c.auto_pairs && c.pairs != "default" { pairs_json(c,data); }
        else { json::format_bool(data,c.auto_pairs); }
    } else if name == "clipboard-provider" || starts_with(name,"clipboard-provider.") {
        if c.clipboard.name != "custom" { return name != "clipboard-provider",false; }
        prefix = "clipboard-provider".len;
        custom_clipboard_json(c,data);
    } else if name == "whitespace.render" || starts_with(name,"whitespace.render.") {
        if !c.whitespace_specific { return name != "whitespace.render",false; }
        prefix = "whitespace.render".len;
        whitespace_json(c,data);
    } else if !c.has_smart_tab && (name == "smart-tab" || starts_with(name,"smart-tab.")) {
        prefix = "smart-tab".len;
        data.append("null");
    } else { return false,false; }
    if name.len == prefix { out.append(data); return true,true; }
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root,err = json::parse(data,nodes,strings);
    if err.len > 0 { return true,false; }
    var item .= root;
    for key in split(name[prefix+1..],'.') {
        item .= json::member(item,key);
        if !item { return true,false; }
    }
    rpc::value(out,item);
    return true,true;
}
