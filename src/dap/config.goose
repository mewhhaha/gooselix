// helix-term/src/commands/dap.rs. Launch and attach use language templates.
// Never start an adapter specified by an untrusted workspace config.
namespace dap;

import dap.registry;
import platform.socket;
import dap.transport;
import stdx.string_list;
import stdx.path;
import loader.language_config;
import loader.language_snapshot;
import loader.language_schema;
import loader.toml_tree;
import loader.toml_json;
import loader.toml_value;
import core.command_line;
import core.chars;

root struct Config {
    name: u8[>..] = [], program: u8[>..] = [], arguments: u8[>..] = [],
    port_arg: u8[>..] = [], templates: u8[>..] = [],
    configured: bool = false, has_port_arg: bool = false, absolute_paths: bool = false,
    tcp: bool = false,
    transport: u8[>..] = [], unsupported: bool = false, error: u8[>..] = [],
    host: u8[>..] = [], port: i64 = 0,
    request: dap_types::Command = dap_types::Command.Launch, params: u8[>..] = [],
}

// An advanced completion and an entire template may be specified
// positionally. Normalize both forms for the interactive prompt.
fn write_completions(t: const toml::Tree&, id: i64, out: u8[>..]&) {
    out.push('[');
    var i = toml::first(t, id);
    while i >= 0 {
        if i != toml::first(t, id) { out.push(','); }
        if toml::is_string(t, i) { toml::write_json(t, i, out); }
        else {
            out.push('{');
            for key, position in ["name", "completion", "default"] {
                if position > 0 { out.push(','); }
                json::format_key(out, key);
                toml::write_json(t, toml::field(t, i, key, position), out);
            }
            out.push('}');
        }
        i = t.entries[i].next;
    }
    out.push(']');
}

fn write_templates(t: const toml::Tree&, id: i64, out: u8[>..]&) {
    out.push('[');
    var i = toml::first(t, id);
    while i >= 0 {
        if i != toml::first(t, id) { out.push(','); }
        out.push('{');
        for key, position in ["name", "request", "completion", "args"] {
            if position > 0 { out.push(','); }
            json::format_key(out, key);
            let field = toml::field(t, i, key, position);
            if position == 2 { write_completions(t, field, out); }
            else { toml::write_json(t, field, out); }
        }
        out.push('}');
        i = t.entries[i].next;
    }
    out.push(']');
}

fn configure(c: Config&, language: const u8[:], t: const toml::Tree&) {
    let id = toml::member(t, langconfig::profile(t, language), "debugger");
    if id < 0 {
        let builtin = adapter(language);
        c.name.append(builtin.name);
        c.program.append(builtin.program);
        c.arguments.append(builtin.args);
        c.templates.append(builtin.templates);
        c.port_arg.append(builtin.port_arg);
        c.tcp = builtin.tcp;
        c.configured = builtin.name.len > 0;
        c.has_port_arg = builtin.port_arg.len > 0;
        c.absolute_paths = builtin.absolute_paths;
    } else {
        if !langconfig::validate(t, c.error) { return; }
        c.configured = true;
        c.name.append(toml::text(t, toml::field(t, id, "name", 0)));
        c.transport.append(toml::text(t, toml::field(t, id, "transport", 1)));
        c.tcp = c.transport == "tcp";
        c.unsupported = !c.tcp && c.transport != "stdio";
        c.program.append(toml::text(t, toml::field(t, id, "command", 2)));
        let _ = string_list::read(t, toml::field(t, id, "args", 3), c.arguments);
        let port = toml::field(t, id, "port-arg", 4);
        c.has_port_arg = port >= 0;
        c.port_arg.append(toml::text(t, port));
        write_templates(t, toml::field(t, id, "templates", 5), c.templates);
        let quirks = toml::field(t, id, "quirks", 6);
        c.absolute_paths = toml::flag(t, toml::field(t, quirks, "absolute_paths", 0)) == 1;
    }
}

fn read_config(c: Config&, language: const u8[:], cwd: const u8[:], file: const u8[:], trusted: bool) {
    var user = toml::Tree {};
    if !langconfig::service_config(user, cwd, file, trusted, c.error) { return; }
    configure(c, language, user);
    var override: u8[>..] = [];
    if env("GOOSELIX_DAP", override) {
        c.program.clear();
        c.program.append(override);
        c.arguments.clear();
        c.tcp = false;
        c.unsupported = false;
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
            if path::physical(full, normalized) && hx::valid_utf8(normalized) {
                add_param(args, normalized);
            } else { add_param(args, value); }
        } else { add_param(args, value); }
        if option { option .= option.next; }
        i++;
    }
}

// Helix substitutes {0}, then {1}, and so on. Only a later pass can
// expand a placeholder introduced by a previous argument. Reject excess
// growth before copying, since one argument can duplicate the next one.
fn substitute(text: const u8[:], values: const Params&, out: u8[>..]&, limit: i64) -> bool {
    if text.len > limit { return false; }
    out.append(text);
    var pattern: u8[>..] = [];
    var next: u8[>..] = [];
    for i in values.args.len {
        if find(out, "{") < 0 { break; }
        pattern.clear();
        format(pattern, "{", i, "}");
        var offset = find(out, pattern);
        if offset < 0 { continue; }
        let value = param(values, i);
        next.clear();
        var pos = 0;
        while offset >= 0 {
            if next.len + offset + value.len > limit { return false; }
            next.append(out[pos..pos+offset]);
            next.append(value);
            pos += offset + pattern.len;
            offset = find(out[pos..], pattern);
        }
        if next.len + out.len - pos > limit { return false; }
        next.append(out[pos..]);
        out.clear();
        out.append(next);
    }
    true
}

fn map_argument(text: const u8[:], args: const Params&, out: u8[>..]&) -> bool {
    var bytes: u8[>..] = [];
    let limit = unix::document_limit() - 1024 - out.len;
    if !substitute(text, args, bytes, limit) { return false; }
    let integer, valid = parse_uint(bytes);
    if valid { format_uint(out, integer); }
    else {
        if rpc::escaped_len(bytes) + 2 > limit { return false; }
        rpc::write_string(out, bytes);
    }
    true
}

fn map_value(value: json::WireNode?, args: const Params&, out: u8[>..]&) -> bool {
    rpc::map_strings(out, value) { text => map_argument(text, args, out) }
}

fn parse_address(c: Config&, address: const u8[:]) -> bool {
    let at = path::last_separator(address, ':');
    if at < 1 { return false; }
    let port = net::unsigned(address[at+1..], 65535);
    var bytes: u8[..16] = [];
    if port < 0 || net::numeric_address(address[..at], bytes) < 0 { return false; }
    c.tcp = true;
    c.host.clear();
    c.host.append(address[..at]);
    c.port = port;
    true
}

// debug_remote parses the optional SocketAddr before dap_start_impl
// applies workspace trust and looks up a language adapter.
fn endpoint(c: Config&, input: const u8[:], remote: bool) -> i64 {
    if !remote || trim(input).len == 0 { return 0; }
    var token: u8[>..] = [];
    var error: u8[>..] = [];
    var pos = 0;
    let item = cmdline::next_token(input, pos, false, true, token, error);
    if item.kind == cmdline::TokenKind.Invalid || !parse_address(c, token) {
        c.error.append("invalid socket address syntax");
        return -1;
    }
    pos
}

fn start_params(c: Config&, input: const u8[:], remote: bool, file: const u8[:], cwd: const u8[:]) -> bool {
    let pos = endpoint(c, input, remote);
    pos >= 0 && launch_params(c, input[pos..], file, cwd)
}

fn launch_params(c: Config&, input: const u8[:], file: const u8[:], cwd: const u8[:]) -> bool {
    if c.error.len > 0 { return false; }
    var token: u8[>..] = [];
    var error: u8[>..] = [];
    var pos = 0;
    let raw = trim(input);
    if c.host.len > 0 {
        // A server connection still uses the language's templates. The
        // programmatic service API can also supply a complete JSON request.
        if !c.configured && c.program.len == 0 && !starts_with(raw, "{") {
            c.error.append("No debug adapter available for language");
            return false;
        }
        c.tcp = true;
    } else {
        if c.program.len == 0 {
            if c.configured { format(c.error, "No command configured for debug adapter '", c.name, "'"); }
            else { c.error.append("No debug adapter available for language"); }
            return false;
        }
        if !string_list::usable(c.arguments) || (c.tcp && contains(c.port_arg, 0)) {
            c.error.append("Invalid debug adapter argument");
            return false;
        }
        if c.tcp && !c.has_port_arg && c.port_arg.len == 0 {
            c.error.append("TCP debug adapter requires a port-arg");
            return false;
        }
        if c.unsupported {
            format(c.error, "Unsupported debug adapter transport '", c.transport, "'");
            return false;
        }
    }
    var parsed: json::WireNode[>..] = [];
    var bytes: u8[>..] = [];
    c.params.append("{\"cwd\":");
    json::format_string(c.params, cwd);
    if starts_with(raw, "{") {
        let root, err = json::parse(raw, parsed, bytes);
        if err.len > 0 || !rpc::object(root) { return false; }
        let request = rpc::string(root, "request");
        if request.len > 0 && !read_request(c, request) { return false; }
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
        if words.args.len > 0 {
            while selected {
                if rpc::string(selected, "name") == name { break; }
                selected .= selected.next;
            }
        }
        if selected {
            if !read_request(c, rpc::string(selected, "request")) { return false; }
            var values = Params {};
            prepare_dap_params(json::member(selected, "completion"), words, if words.args.len > 0 { 1 } else { 0 },
                               cwd, values);
            var pair .= rpc::first(json::member(selected, "args"));
            while pair {
                if pair.key != "cwd" {
                    c.params.push(',');
                    json::format_key(c.params, pair.key);
                    if !map_value(pair, values, c.params) {
                        c.error.append("Debug template expansion exceeds memory limit");
                        return false;
                    }
                }
                pair .= pair.next;
            }
        } else if c.configured || rpc::first(templates) {
            c.error.append("No debug config with given name");
            return false;
        } else {
            // An explicit executable also works with a custom stdio adapter.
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
    true
}

fn read_request(c: Config&, name: const u8[:]) -> bool {
    if name != "launch" && name != "attach" { format(c.error, "Unsupported request '", name, "'"); return false; }
    c.request = if name == "launch" { dap_types::Command.Launch } else { dap_types::Command.Attach };
    true
}

fn tcp_args(config: const Config&, port: i64, out: u8[>..]&) {
    out.append(config.arguments);
    // Session-local callers may supply a final argument without its
    // terminator, just as proc::spawn accepts for a stdio launch.
    if out.len > 0 && out[out.len-1] != 0 { out.push(0); }
    // helix-dap/src/client.rs::tcp_process replaces every occurrence,
    // then splits on literal spaces, retaining even the last empty arg.
    var i = 0;
    while i < config.port_arg.len {
        let c = config.port_arg[i];
        if c == '{' && i+1 < config.port_arg.len && config.port_arg[i+1] == '}' {
            format(out, port);
            i += 2;
        } else {
            out.push(if c == ' ' { 0 } else { c });
            i++;
        }
    }
    out.push(0);
}
