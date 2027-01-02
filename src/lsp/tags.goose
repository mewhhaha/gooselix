// Document symbol pickers use the active syntax tree immediately. A
// workspace picker retains its worker and cached definitions until closed.
namespace svc;

import lsp.tags.worker;
import view.encoding;
import term.ui.picker.handlers;

fn tag_menu(workspace: bool, refresh: bool) {
    begin_menu(if workspace { pick::Table.SyntaxWorkspaceSymbols } else { pick::Table.SyntaxSymbols }, buffer.version);
    result.dynamic_symbols = workspace;
    result.refresh_menu = refresh;
    result.preview = true;
    menu.dynamic_symbols = workspace;
    menu.syntax_search = workspace;
    let limit = unix::document_limit();
    var label: u8[>..] = [];
    for row in scan.rows {
        let kind = TAG_KINDS[row.kind];
        let name = scan.data[row.name.a..row.name.b];
        let file = scan.data[row.path.a..row.path.b];
        let item = Item { kind: ItemKind.Symbol, start: row.start, end: row.end,
                          row: row.row, last_row: row.last_row, .. };
        let relative = if !workspace { "" } else if file.len == 0 { "[scratch]" }
                       else if file == scan.workspace { "" } else { path::relative(file, scan.workspace) };
        label.clear();
        let _ = encoding::path_label(relative, label);
        if file.len > limit - menu.data.len || menu.items.len >= limit / 128 ||
           kind.len + name.len + label.len + 3 > limit - result.menu.len {
            scan.truncated = true;
            break;
        }
        if workspace { add_row([kind, name, label], item, file); }
        else { add_row([kind, name], item, file); }
    }
    if menu.items.len == 0 { result.empty_menu = true; }
    if scan.truncated { status("Symbol list exceeds the size limit for this build", event::Severity.Warning); }
    scan.published = scan.rows.len;
    scan.publish_at = rpc::now() + max(100, scan.rows.len / 200);
}

fn start_tags(pattern: const u8[:]) {
    cancel_tag_query();
    if pattern.len < 3 { tag_menu(true, true); return; }
    result.clear_status = true;
    if scan.workspace.len == 0 {
        // find_workspace_in starts at the file itself. With no marker,
        // search open documents only and display an empty active path.
        let base = if buffer.path.len > 0 { buffer.path[..] } else { buffer.cwd[..] };
        path::workspace(base, scan.workspace);
    }
    if launch_tag_worker(pattern) { scan.running = true; return; }
    // A process limit may prevent a fork. Keep the same definitions and
    // file filtering in a resumable local walk.
    if !compile_tags(pattern) {
        pick::query_failed("Failed to compile regex");
        tag_menu(true, true);
        return;
    }
    var err: u8[>..] = [];
    begin_tag_walk(err);
    if err.len > 0 { pick::query_failed(err); }
}

fn advance_tags() {
    let done = if tag_channel.pid > 0 { poll_tag_worker() }
               else { advance_tag_walk(clock_ns() + 4000000) };
    if scan.rows.len != scan.published && (done || rpc::now() >= scan.publish_at) { tag_menu(true, true); }
    if done || scan.truncated {
        if scan.truncated && !done { let _ = tag_command(""); }
        scan.running = false;
    }
}
