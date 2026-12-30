// helix-term/src/commands/dap.rs. Launch and attach use language templates.
// Never start an adapter specified by an untrusted workspace config.
namespace dap;

import dap.registry;
import platform.socket;
import dap.transport;
import lsp.config;
import core.command_line;

root struct Config {
    name: u8[>..] = [], program: u8[>..] = [], arguments: u8[>..] = [],
    port_arg: u8[>..] = [], templates: u8[>..] = [],
    tcp: bool = false,
    transport: u8[>..] = [], error: u8[>..] = [],
    host: u8[>..] = [], port: i64 = 0,
    request: u8[>..] = [], params: u8[>..] = [],
}

fn option(c: Config&, key: const u8[:], raw: const u8[:]) {
    if key == "name" { c.name.clear(); let _ = toml::decode(raw, c.name); }
    else if key == "command" { c.program.clear(); let _ = toml::decode(raw, c.program); }
    else if key == "transport" {
        c.transport.clear();
        let _ = toml::decode(raw, c.transport);
        c.tcp = c.transport == "tcp";
    } else if key == "args" {
        c.arguments.clear();
        let _ = toml::array(raw, c.arguments, 0);
    } else if key == "port-arg" {
        c.port_arg.clear();
        let _ = toml::decode(raw, c.port_arg);
    } else if key == "templates" {
        c.templates.clear();
        lsp::write_config(c.templates, raw);
    }
}

fn flush_template(entries: u8[>..]&, settings: lsp::Settings&) {
    if settings.properties.len == 0 { return; }
    entries.push(if entries.len == 0 { '[' } else { ',' });
    lsp::write_properties(settings, entries);
    settings.properties.clear();
    settings.names.clear();
    settings.values.clear();
}

fn configure(c: Config&, language: const u8[:], user: const u8[:]) {
    let builtin = adapter(language);
    c.name.append(builtin.name);
    c.program.append(builtin.program);
    c.arguments.append(builtin.args);
    c.templates.append(builtin.templates);
    c.port_arg.append(builtin.port_arg);
    c.tcp = builtin.transport == "tcp";
    c.transport.append(builtin.transport);
    var reader = toml::Reader {};
    var name: u8[>..] = [];
    var templates: u8[>..] = [];
    var settings = lsp::Settings {};
    while toml::next(user, reader) {
        if reader.header {
            if reader.section == "language" || reader.section == "language.debugger.templates" {
                flush_template(templates, settings);
                if reader.section == "language" { name.clear(); }
            }
            continue;
        }
        let raw = user[reader.start..reader.end];
        if reader.section == "language" && reader.key == "name" {
            name.clear();
            let _ = toml::decode(raw, name);
        }
        if name != language { continue; }
        if reader.section == "language" && reader.key == "debugger" {
            for member in toml::elements(raw) {
                let eq = toml::key_end(member, 0, '=');
                if eq > 0 { option(c, trim(member[..eq]), trim(member[eq + 1..])); }
            }
        } else if reader.section == "language.debugger" { option(c, reader.key, raw); }
        else if reader.section == "language.debugger.templates" { lsp::set_property(settings, reader.key, raw); }
        else if reader.section == "language.debugger.templates.args" {
            var key: u8[>..] = [];
            format(key, "args.", reader.key);
            lsp::set_property(settings, key, raw);
        }
    }
    flush_template(templates, settings);
    if templates.len > 0 {
        c.templates.clear();
        c.templates.append(templates);
        c.templates.push(']');
    }
}

fn read_config(c: Config&, language: const u8[:], cwd: const u8[:], file: const u8[:], trusted: bool) {
    var user: u8[>..] = [];
    lsp::language_config(cwd, file, trusted, user);
    configure(c, language, user);
    var override: u8[>..] = [];
    if env("GOOSELIX_DAP", override) {
        c.program.clear();
        c.program.append(override);
        c.arguments.clear();
        c.tcp = false;
        c.transport.clear();
        c.transport.append("stdio");
    }
    if c.name.len == 0 && c.program.len > 0 { c.name.append(language); }
}

struct Param { a: i64, b: i64 }
root struct Params {
    data: u8[>..] = [],
    args: Param[>..] = [],
}

fn add_param(args: Params&, val: const u8[:]) {
    let start = args.data.len;
    args.data.append(val);
    args.args.push(Param { start, args.data.len });
}

fn param(args: const Params&, i: i64) -> const u8[:] {
    if i < 0 || i >= args.args.len { return ""; }
    let span = args.args[i];
    return args.data[span.a..span.b];
}

fn prepare_dap_params(choices: json::WireNode?, words: const Params&, start: i64,
                      cwd: const u8[:], args: Params&) {
    var option .= rpc::first(choices);
    var i = start;
    while i < words.args.len {
        var value: u8[>..] = [];
        let mode = rpc::string(option, "completion");
        value.append(param(words, i));
        if value.len > 0 && (mode == "filename" || mode == "directory") {
            var full: u8[>..] = [];
            var normalized: u8[>..] = [];
            path::join(cwd, value, full);
            if path::canonicalize(full, normalized) && path::metadata(normalized).exists {
                add_param(args, normalized);
            } else { add_param(args, value); }
        } else { add_param(args, value); }
        if option { option .= option.next; }
        i++;
    }
}

fn substitute(text: const u8[:], values: const Params&, out: u8[>..]&) {
    var i = 0;
    while i < text.len {
        if text[i] == '{' {
            var j = i + 1;
            while j < text.len && ascii::is_digit(text[j]) { j++; }
            if j < text.len && text[j] == '}' {
                let index, valid = parse_int(text[i + 1..j]);
                if valid && index >= 0 && index < values.args.len {
                    out.append(param(values, index));
                    i = j + 1;
                    continue;
                }
            }
        }
        out.push(text[i]);
        i++;
    }
}

recursive fn map_value(value: json::WireNode?, args: const Params&, out: u8[>..]&, depth: i64 = 0) {
    if depth > 64 { out.append("null"); return; }
    let text, string = json::as_string(value);
    if string {
        var bytes: u8[>..] = [];
        substitute(text, args, bytes);
        let integer, valid = parse_int(bytes);
        if valid && integer >= 0 { format(out, integer); }
        else { json::format_string(out, bytes); }
    } else if rpc::array(value) || rpc::object(value) {
        let obj = rpc::object(value);
        out.push(if obj { '{' } else { '[' });
        var item .= rpc::first(value);
        var first = true;
        while item {
            if !first { out.push(','); }
            if obj { json::format_key(out, item.key); }
            map_value(item, args, out, depth + 1);
            first = false;
            item .= item.next;
        }
        out.push(if obj { '}' } else { ']' });
    } else { rpc::value(out, value); }
}

fn parse_address(c: Config&, address: const u8[:]) -> bool {
    let at = path::last_separator(address, ':');
    if at < 1 { return false; }
    let port = net::unsigned(address[at+1..],65535);
    var bytes: u8[..16] = [];
    if port <= 0 || net::address(address[..at],bytes) < 0 { return false; }
    c.tcp = true;
    c.host.clear();
    c.host.append(address[..at]);
    c.port = port;
    true
}

fn start_params(c: Config&, input: const u8[:], remote: bool, file: const u8[:], cwd: const u8[:]) -> bool {
    var token: u8[>..] = [];
    var error: u8[>..] = [];
    var pos = 0;
    if remote && trim(input).len > 0 {
        let _ = cmdline::next_token(input, pos, false, true, token, error);
        if !parse_address(c, token) { c.error.append("invalid socket address syntax"); return false; }
    } else {
        if c.program.len == 0 {
            if c.name.len > 0 { format(c.error, "No command configured for debug adapter '", c.name, "'"); }
            else { c.error.append("No debug adapter available for language"); }
            return false;
        }
        if c.tcp && c.port_arg.len == 0 {
            c.error.append("TCP debug adapter requires a port-arg");
            return false;
        }
        if !c.tcp && c.transport.len > 0 && c.transport != "stdio" {
            format(c.error, "Unsupported debug adapter transport '", c.transport, "'");
            return false;
        }
    }
    let raw = trim(input[pos..]);
    var parsed: json::WireNode[>..] = [];
    var bytes: u8[>..] = [];
    c.params.append("{\"cwd\":");
    json::format_string(c.params, cwd);
    if starts_with(raw, "{") {
        let root, err = json::parse(raw, parsed, bytes);
        if err.len > 0 || !rpc::object(root) { return false; }
        let request = rpc::string(root, "request");
        c.request.append(if request.len == 0 { "launch" } else { request });
        var item .= rpc::first(root);
        while item {
            if item.key != "request" && item.key != "cwd" {
                c.params.push(',');
                json::format_key(c.params, item.key);
                rpc::value(c.params, item);
            }
            item .= item.next;
        }
    } else {
        var words = Params {};
        loop {
            let item = cmdline::next_token(input, pos, false, true, token, error);
            if item.kind == cmdline::TokenKind.Invalid { return false; }
            if item.kind == cmdline::TokenKind.End { break; }
            add_param(words, token);
        }
        let templates, _ = json::parse(c.templates, parsed, bytes);
        var selected .= rpc::first(templates);
        let name = param(words, 0);
        if name.len > 0 {
            while selected {
                if rpc::string(selected, "name") == name { break; }
                selected .= selected.next;
            }
        }
        if selected {
            c.request.append(rpc::string(selected, "request"));
            var values = Params {};
            prepare_dap_params(json::member(selected, "completion"), words, if name.len > 0 { 1 } else { 0 },
                               cwd, values);
            var pair .= rpc::first(json::member(selected, "args"));
            while pair {
                if pair.key != "cwd" {
                    c.params.push(',');
                    json::format_key(c.params, pair.key);
                    map_value(pair, values, c.params);
                }
                pair .= pair.next;
            }
        } else if rpc::first(templates) {
            c.error.append("No debug config with given name");
            return false;
        } else {
            // An explicit executable also works with a custom stdio adapter.
            c.request.append("launch");
            c.params.append(",\"program\":");
            json::format_string(c.params, if name.len > 0 { name } else { file });
            if words.args.len > 1 {
                c.params.append(",\"args\":[");
                for i in 1..words.args.len {
                    if i != 1 { c.params.push(','); }
                    json::format_string(c.params, param(words, i));
                }
                c.params.push(']');
            }
        }
    }
    c.params.push('}');
    if c.request == "launch" || c.request == "attach" { return true; }
    format(c.error, "Unsupported request '", c.request, "'");
    false
}

fn tcp_args(config: const Config&, port: i64, out: u8[>..]&) {
    out.append(config.arguments);
    for part in split(config.port_arg, ' ') {
        if part.len == 0 { continue; }
        if out.len > 0 { out.push(0); }
        let start = find(part, "{}");
        if start >= 0 { format(out, part[..start], port, part[start + 2..]); }
        else { out.append(part); }
    }
}
