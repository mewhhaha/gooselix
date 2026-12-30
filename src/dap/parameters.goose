// helix-term/src/commands/dap.rs debug_parameter_prompt. Walk one template
// at a time, keeping literal inputs out of the editor's command expansion.
namespace dap;

import dap.client;
import core.command_line;

root struct Parameters {
    options: u8[>..] = [],
    words: u8[>..] = [],
    completion: u8[>..] = [],
    fallback: u8[>..] = [],
    index: i64 = 0,
    version: i64 = -1,
}

var parameters = Parameters {};
var permitted = true;

fn allow_launch(allowed: bool) { permitted = allowed; }

fn parameter_completion() -> const u8[:] { parameters.completion[..] }

fn cancel_parameters() {
    parameters.options.clear();
    parameters.words.clear();
    parameters.completion.clear();
    parameters.fallback.clear();
    parameters.index = 0;
    parameters.version = -1;
}

fn launch(arg: const u8[:], remote: bool, command: const u8[:] = "") {
    if !permitted {
        var denied: u8[>..] = [];
        if command.len > 0 { format(denied, "'", command, "': "); }
        denied.append("Workspace is not trusted. Run \x60:workspace-trust\x60 to enable the debug adapter.");
        svc::status(denied, event::Severity.Error);
        return;
    }
    var config = Config {};
    read_config(config, svc::buffer.language, svc::buffer.cwd, svc::buffer.path, svc::trusted);
    if !start_params(config, arg, remote, svc::buffer.path, svc::buffer.cwd) {
        var message: u8[>..] = [];
        if command.len > 0 { format(message, "'", command, "': "); }
        if config.error.len > 0 { message.append(config.error); }
        else { message.append("Invalid debug configuration"); }
        svc::status(message, event::Severity.Error);
        return;
    }
    start_adapter(config, svc::buffer.cwd);
}

fn next_parameter() {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let list, err = json::parse(parameters.options, parsed, decoded);
    if err.len > 0 {
        cancel_parameters();
        svc::status("Invalid debug parameters", event::Severity.Error);
        return;
    }
    let item .= rpc::nth(list, parameters.index);
    guard item else {
        var words: u8[>..] = [];
        words.append(parameters.words);
        cancel_parameters();
        launch(words, false);
        return;
    }
    parameters.fallback.clear();
    parameters.fallback.append(rpc::string(item, "default"));
    parameters.completion.clear();
    parameters.completion.append(rpc::string(item, "completion"));
    let label = if rpc::object(item) { rpc::string(item, "name") } else { rpc::text(item) };
    if label.len > 0 { svc::result.title.append(label); }
    else if parameters.completion.len > 0 { svc::result.title.append(parameters.completion); }
    else { svc::result.title.append("Argument"); }
    svc::result.title.append(": ");
    svc::result.prompt_kind.append("dap_parameter");
    svc::result.prompt.append(parameters.fallback);
    event::request_redraw(svc::redraw);
}

fn choose_template(raw: const u8[:]) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let item, err = json::parse(raw, parsed, decoded);
    cancel_parameters();
    if err.len > 0 || !rpc::object(item) { svc::status("Invalid debug template"); return; }
    parameters.version = svc::buffer.version;
    cmdline::push_quoted(parameters.words,rpc::string(item, "name"));
    rpc::value(parameters.options, json::member(item, "completion"));
    next_parameter();
}

fn submit_parameter(input: const u8[:]) {
    if parameters.version != svc::buffer.version || parameters.version < 0 {
        cancel_parameters();
        svc::status("Debug target changed", event::Severity.Error);
        return;
    }
    if input.len == 0 { cmdline::push_quoted(parameters.words,parameters.fallback); }
    else { cmdline::push_quoted(parameters.words,input); }
    parameters.index++;
    next_parameter();
}
