// Helix debugger commands. The session and breakpoint state are independent
// of the visible buffer and survive navigation to a different source file.
namespace dap;

import dap.command;
import dap.handlers;
import dap.parameters;


fn launch_picker() {
    cancel_parameters();
    if commandable() { svc::status("Debugger is already running", event::Severity.Error); return; }
    var config = Config {};
    read_config(config, svc::buffer.language, svc::buffer.cwd, svc::buffer.path, svc::trusted.files);
    if config.program.len == 0 && config.name.len == 0 {
        svc::status("No debug adapter available for language", event::Severity.Error);
        return;
    }
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let list, _ = json::parse(config.templates, parsed, decoded);
    var item .= rpc::first(list);
    if item == null {
        svc::result.ask = svc::Ask.CommandLine;
        svc::result.prompt.append("debug-start ");
        event::request_redraw(svc::redraw);
        return;
    }
    svc::begin_menu(pick::Table.Templates, svc::buffer.version);
    while item {
        let label = rpc::string(item, "name");
        var encoded: u8[>..] = [];
        rpc::value(encoded, item);
        svc::add_item(label, svc::Item { kind: svc::ItemKind.Template, .. }, encoded);
        item .= item.next;
    }
}

fn command(command: Command, arg: const u8[:], cursor: i64) {
    match command {
        Parameter => { submit_parameter(arg); },
        Launch => { launch_picker(); },
        Start => { launch(arg, false, "debug-start"); },
        Connect => { launch(arg, true, "debug-remote"); },
        PrepareBreakpoint b => { prepare_breakpoint(b.text, cursor); },
        ToggleBreakpoint => { toggle_breakpoint(cursor); },
        EditBreakpoint b => { edit_breakpoint(b.text, arg, cursor); },
        Terminate => { terminate(); },
        _ => {
            if commandable() { control(command, arg); }
            else if command == Command.Restart { svc::status("Debugger is not running", event::Severity.Error); }
        },
    }
}

// The commands that need a debugger that runs.
fn control(command: Command, arg: const u8[:]) {
    match command {
        Restart => { restart(); },
        Evaluate => { evaluate(arg); },
        Continue => { step(dap_types::Command.Continue); },
        Pause => { request_threads(rpc::Purpose.Pause); },
        StepIn => { step(dap_types::Command.StepIn); },
        StepOut => { step(dap_types::Command.StepOut); },
        Next => { step(dap_types::Command.Next); },
        Threads => { request_threads(rpc::Purpose.Command); },
        Frames => { frame_picker(); },
        Variables => { request_variables(); },
        Exceptions e => { set_exceptions(e.stop); },
        _ => {},
    }
}
