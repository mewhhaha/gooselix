// Feed user and workspace language files to the same loader as the editor.
// Return the resolved fields that affect detection, commands and rendering.
import os;
import json;
import binary;
import dap.config;
import lsp.language_options;
import lsp.config;
import lsp.registry;
import stdx.string_list;
import lsp.jsonrpc;
import core.syntax;
import stdx.token_list;
import loader.toml_tree;
import loader.language_config;
import core.syntax.languages;
import core.syntax.config;

fn write_tokens(tokens: const u8[:], defined: bool, out: u8[>..]&) {
    if !defined { out.append("null"); return; }
    out.push('[');
    var at = 0;
    while at < tokens.len {
        if at > 0 { out.push(','); }
        json::format_string(out, token_list::next(tokens, at));
    }
    out.push(']');
}

fn resolved(id: i64, data: u8[>..]&) {
    let v = syntax::language(id);
    data.push('[');
    for value, i in [v.name, v.scope, v.extensions, v.globs, v.shebangs, v.unit, v.comment_tokens, v.block_tokens,
                    v.formatter, v.arguments, v.pairs, v.grammar, v.injection_regex, v.wrap_indicator] {
        if i > 0 { data.push(','); }
        if i >= 2 && i <= 4 { write_tokens(value, true, data); }
        else if i == 6 { write_tokens(value, v.has_comments, data); }
        else if i == 7 { write_tokens(value, v.has_blocks, data); }
        else if i == 9 { string_list::write(value, data); }
        else { json::format_string(data, value); }
    }
    for n in [v.tab_width, v.text_width, v.soft_wrap, v.wrap_at_text_width, v.max_wrap, v.max_indent_retain,
              v.rainbow_brackets] { format(data, ",", n); }
    data.push(',');
    json::format_bool(data, v.auto_format);
    data.push(',');
    if v.rulers.len == 0 { data.append("null"); }
    else {
        data.push('[');
        let columns = syntax::ruler_columns(id);
        for i in columns.len/2 {
            if i > 0 { data.push(','); }
            format(data, binary::u16le(columns, i*2) as i64);
        }
        data.push(']');
    }
    data.push(']');
}

fn services(t: const toml::Tree&, lang: const u8[:], out: u8[>..]&) {
    var roots: u8[>..] = [];
    var workspaces: u8[>..] = [];
    lsp::workspace_paths(t, lang, roots, workspaces);
    var actions: u8[>..] = [];
    var persistent: u8[>..] = [];
    var names: u8[>..] = [];
    lsp::server_names(t, lang, names);
    svc::configured_save_actions(t, lang, actions);
    let severity = svc::diagnostic_options(t, lang, persistent);
    let words, paths, trigger = svc::completion_options(t, lang);
    out.push('[');
    json::format_string(out, lsp::language_id(t, lang));
    out.push(',');
    string_list::write(roots, out);
    out.push(',');
    string_list::write(workspaces, out);
    format(out, ",", words, ",", paths, ",", trigger, ",", severity);
    out.push(',');
    write_tokens(persistent, true, out);
    out.push(',');
    write_tokens(actions, true, out);
    out.push(',');
    write_tokens(names, true, out);
    out.append(",[");
    var first = true;
    var at = 0;
    while at < names.len {
        let name = token_list::next(names, at);
        var plan = lsp::ServerConfig {};
        plan.name.append(name);
        lsp::language_features(t, lang, plan);
        if !first { out.push(','); }
        first = false;
        out.push('[');
        json::format_string(out, plan.only);
        out.push(',');
        json::format_string(out, plan.excluded);
        out.push(']');
    }
    out.append("]]");
}

fn server(t: const toml::Tree&, name: const u8[:], out: u8[>..]&) {
    if langconfig::server(t, name) < 0 && lsp::server(name).program.len == 0 { out.append("null"); return; }
    var plan = lsp::ServerConfig {};
    lsp::configure(t, name, plan);
    out.append("{\"command\":");
    json::format_string(out, plan.program);
    out.append(",\"args\":");
    string_list::write(plan.arguments, out);
    out.append(",\"environment\":");
    string_list::write(plan.environment, out);
    out.append(",\"config\":");
    out.append(plan.settings);
    format(out, ",\"timeout\":", plan.timeout, ",\"required-root-patterns\":");
    if plan.require_root { string_list::write(plan.required_roots, out); }
    else { out.append("null"); }
    out.push('}');
}

fn debugger(t: const toml::Tree&, name: const u8[:], out: u8[>..]&) {
    var c = dap::Config {};
    dap::configure(c, name, t);
    if !c.configured { out.append("null"); return; }
    out.append("{\"name\":");
    json::format_string(out, c.name);
    out.append(",\"transport\":");
    json::format_string(out, if c.unsupported { c.transport[..] } else if c.tcp { "tcp" } else { "stdio" });
    out.append(",\"command\":");
    json::format_string(out, c.program);
    out.append(",\"args\":");
    string_list::write(c.arguments, out);
    out.append(",\"port-arg\":");
    if c.has_port_arg { json::format_string(out, c.port_arg); }
    else { out.append("null"); }
    out.append(",\"templates\":");
    out.append(c.templates);
    out.append(",\"quirks\":{\"absolute_paths\":");
    json::format_bool(out, c.absolute_paths);
    out.append("}}");
}

fn test_language(input: const u8[:]) {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let request, err = json::parse(input, nodes, strings);
    assert(err.len == 0);
    let name = rpc::text(rpc::nth(request, 0));
    var p = syntax::Profiles {};
    var message: u8[>..] = [];
    var files .= rpc::first(rpc::nth(request, 2));
    var source = toml::Tree {};
    while files {
        if !langconfig::add(source, rpc::text(files), message) { print("null"); return; }
        files .= files.next;
    }
    if !syntax::load_profiles(p, source, message) { print("null"); return; }
    syntax::install_profiles(p);
    let id = syntax::language_id(name);
    if id < 0 { print("[]"); return; }
    var data: u8[>..] = [];
    data.append("{\"syntax\":");
    resolved(id, data);
    data.append(",\"debugger\":");
    debugger(source, name, data);
    data.append(",\"services\":");
    services(source, name, data);
    data.append(",\"server\":");
    server(source, rpc::text(rpc::nth(request, 1)), data);
    data.push('}');
    print(data);
}

fn workspace_case(input: const u8[:]) {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let request, err = json::parse(input, nodes, strings);
    assert(err.len == 0);
    let cwd = rpc::text(rpc::nth(request, 0));
    let file = rpc::text(rpc::nth(request, 1));
    var markers: u8[>..] = [];
    var dirs: u8[>..] = [];
    var entry .= rpc::first(rpc::nth(request, 2));
    while entry {
        string_list::add(markers, rpc::text(entry));
        entry .= entry.next;
    }
    entry .= rpc::first(rpc::nth(request, 3));
    while entry {
        string_list::add(dirs, rpc::text(entry));
        entry .= entry.next;
    }
    var path: u8[>..] = [];
    let named = lsp::find_workspace_info(file, cwd, markers, path, dirs);
    var out: u8[>..] = [];
    out.push('[');
    json::format_string(out, path);
    out.push(',');
    json::format_bool(out, named);
    out.push(',');
    json::format_bool(out, lsp::matches_roots(path, markers));
    out.push(']');
    print(out);
}

fn main() {
    let av = args();
    let roots = av.len > 1 && av[1] == "--workspaces";
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') {
        if line.len == 0 { continue; }
        if roots { workspace_case(line); } else { test_language(line); }
    }
}
