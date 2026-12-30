// Helix debugger commands. The session and breakpoint state are independent
// of the visible buffer and survive navigation to a different source file.
namespace dap;

import dap.handlers;
import dap.parameters;

namespace msg = dap_types;

fn launch_picker() {
    cancel_parameters();
    if running() { svc::status("Debugger is already running"); return; }
    var config = Config {};
    read_config(config, svc::buffer.language, svc::buffer.cwd, svc::buffer.path, svc::trusted);
    if config.program.len == 0 { svc::status("No debug adapter available for language"); return; }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list, _ = json::parse(config.templates, parsed, decoded);
    var item .= rpc::first(list);
    if item == null {
        svc::result.prompt.append("debug-start ");
        event::request_redraw(svc::redraw);
        return;
    }
    svc::begin_menu("Debug configuration", svc::buffer.version);
    while item {
        let label = rpc::string(item, "name");
        var encoded: u8[>..] = [];
        rpc::value(encoded, item);
        svc::add_item(label, svc::Item { kind: svc::ItemKind.Template, .. }, encoded);
        item .= item.next;
    }
}

fn command(name: const u8[:], arg: const u8[:], cursor: i64) -> bool {
    if name == "dap_parameter" { submit_parameter(arg); return true; }
    if name == "dap_launch" && arg.len == 0 { launch_picker(); return true; }
    if name == "debug-start" || name == "dbg" || name == "dap_launch" {
        launch(arg, false);
        return true;
    }
    if name == "debug-remote" || name == "dbg-tcp" { launch(arg, true); return true; }
    if name == "prepare_condition" || name == "prepare_log" {
        let source = find_source(svc::buffer.path);
        let line = hx::line_number(svc::buffer.text, cursor);
        if find_point(source, line) < 0 { svc::status("No breakpoint on this line"); return true; }
        let condition = name == "prepare_condition";
        svc::result.prompt_kind.append(if condition { "dap_edit_condition" } else { "dap_edit_log" });
        svc::result.prompt.append(breakpoint_value(condition, cursor));
        event::request_redraw(svc::redraw);
        return true;
    }
    if name == "dap_toggle_breakpoint" || name == "dap_edit_condition" || name == "dap_edit_log" {
        edit_breakpoint(name, arg, cursor);
        return true;
    }
    if !starts_with(name, "dap_") && name != "debug-eval" { return false; }
    if !running() { svc::status("No active debug session"); return true; }
    if name == "dap_terminate" { terminate(); return true; }
    if name == "dap_restart" {
        if !session().can_restart { svc::status("Debug adapter does not support restart"); }
        else { invalidate_stop(); let _ = guarded(msg::Restart, ""); }
        return true;
    }
    if name == "debug-eval" { evaluate(arg); }
    else if name == "dap_continue" { step(msg::Continue); }
    else if name == "dap_pause" { step(msg::Pause); }
    else if name == "dap_step_in" { step(msg::StepIn); }
    else if name == "dap_step_out" { step(msg::StepOut); }
    else if name == "dap_next" { step(msg::Next); }
    else if name == "dap_switch_thread" { threads(true); }
    else if name == "dap_switch_stack_frame" { frame_picker(); }
    else if name == "dap_variables" { request_variables(); }
    else if name == "dap_enable_exceptions" { set_exceptions(true); }
    else if name == "dap_disable_exceptions" { set_exceptions(false); }
    else { return false; }
    true
}
