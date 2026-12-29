// Cooperative background services share the terminal event loop. No service
// keeps a reference into an editor buffer between calls.
namespace svc;

import lsp.handlers;
import vcs.service;
import dap.lib;

fn set_enabled(enable: bool, display_hints: bool = false) {
    let changed = enable != lsp_enabled;
    lsp_enabled = enable;
    if changed {
        if enable { start_servers(); }
        else { stop_servers(); colors.clear(); clear_links(); }
    }
    if inlay_hints != display_hints || changed {
        inlay_hints = display_hints;
        if !inlay_hints || !enable { lsp::remove_hints(hints, -1); }
        else {
            for c in connections {
                if c.client.initialized { event::schedule(c.client.refresh, rpc::now(), 0); }
            }
        }
        event::request_redraw(redraw);
    }
}

fn sync(file: const u8[:], text: const u8[:], language: const u8[:], cwd: const u8[:]) {
    let changed = trust_changed;
    trust_changed = false;
    let switched = changed || buffer.version == 0 || file != buffer.path || language != buffer.language || cwd != buffer.cwd;
    if !switched && buffer.text == text { return; }
    var restart = false;
    if switched {
        var root: u8[>..] = [];
        if file.len > 0 {
            var user: u8[>..] = [];
            lsp::language_config(cwd, file, trusted, user);
            lsp::workspace(user, language, file, cwd, root);
        }
        restart = changed || language != buffer.language || file.len == 0 || buffer.path.len == 0;
        var connected = false;
        for c in connections {
            if c.wire.handle <= 0 { continue; }
            connected = true;
            if c.client.cwd != root { restart = true; }
            send_changes(c);
            lsp::did_close(c.client, c.wire);
        }
        restart = restart || !connected;
        if restart { stop_servers(); }
    } else { map_diagnostics(text); }
    clear_groups();
    clear_links();
    update_buffer(file, text, language, cwd, switched);
    lsp::remove_hints(hints, -1);
    colors.clear();
    deferred.version = -1;
    if switched {
        refresh_git();
        if restart { start_servers(); }
    } else { vcs::update_document(git_diff, rpc::now(), false); }
    for c in connections {
        if !c.client.initialized { continue; }
        cancel_stale(c);
        if switched { open_document(c); }
        else { event::schedule(c.client.changed, rpc::now(), 24); }
    }
}

fn saved() {
    for c in connections {
        if !c.client.initialized { continue; }
        send_changes(c);
        let _ = lsp::did_save(c.client, c.wire, buffer.text);
    }
    file_event(buffer.path, 2);
    refresh_git();
}

fn stop() {
    clear_groups();
    clear_links();
    dap::shutdown();
    answer_prompt("");
    stop_servers();
    lsp::remove_hints(hints, -1);
    colors.clear();
    deferred.version = -1;
    dismiss();
}

fn command(name: const u8[:], arg: const u8[:], cursor: i64, start: i64, end: i64) -> bool {
    if name == "goto_next_tabstop" || name == "goto_prev_tabstop" {
        if !tabstop(name == "goto_next_tabstop", cursor) { return false; }
        placeholder_choices();
        return true;
    }
    if name == "yank-diagnostic" { yank_diagnostic(arg, start, end); return true; }
    if dap::command(name, arg, cursor) { return true; }
    if git_command(name, cursor, start, end) || diagnostic_motion(name, cursor) { return true; }
    var method: u8[>..] = [];
    method.append(name);
    var value: u8[>..] = [];
    value.append(arg);
    language_command(method, value, clamp(cursor, 0, buffer.text.len),
                     clamp(start, 0, buffer.text.len), clamp(end, 0, buffer.text.len))
}

fn accept(index: i64) {
    if index < 0 || index >= menu.items.len { dismiss(); return; }
    if menu.version >= 0 && menu.version != buffer.version {
        dismiss();
        status("Document changed while picker was open");
        return;
    }
    let item = menu.items[index];
    var bytes: u8[>..] = [];
    bytes.append(menu.data[item.a..item.b]);
    dismiss();
    if !language_item(item, bytes) { dap::accept(item, bytes); }
}

fn poll() -> bool {
    poll_git(false);
    dap::poll();
    if prompt_provider != 0 && (menu.items.len == 0 || menu.items[0].kind != ItemKind.ServerMessage) {
        answer_prompt("");
    }
    for c in connections { poll_connection(c); }
    resume_group();
    resume_command();
    present()
}
