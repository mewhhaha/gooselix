// helix-view/src/action.rs. Higher priority actions are presented first.
// The sequence number stabilizes ties when several providers return fixes.
namespace svc;

import lsp.result;
import lsp.jsonrpc;
import lsp.connections;
import lsp.incoming;
import lsp_types.responses;

struct Action {
    priority: i64, sequence: i64, provider: i64, title: i64, payload: i64, end: i64,
}

root struct Actions {
    entries: Action[>..] = [],
    bytes: u8[>..] = [],
}

fn action_priority(item: json::WireNode?) -> i64 {
    let kind = rpc::string(item, "kind");
    let category, rest, _ = split_once(kind, '.');
    var priority = 0;
    if category == "quickfix" { priority = 28; }
    else if category == "refactor" {
        let op, _, _ = split_once(rest, '.');
        priority = if op == "extract" { 24 } else if op == "inline" { 20 }
                   else if op == "rewrite" { 16 } else if op == "move" { 12 }
                   else if op == "surround" { 8 } else { 4 };
    } else if category == "source" { priority = 4; }
    if rpc::first(json::member(item, "diagnostics")) != null { priority += 2; }
    if rpc::boolean(item, "isPreferred") { priority++; }
    priority
}

// Large responses already expose each item's original bytes. Preserve
// opaque extension fields exactly for a later codeAction/resolve request.
fn append_actions(c: Connection, items: json::WireNode?, choices: Actions&) {
    let use_wire = c.wire.decode_ticket != 0 && c.wire.decode_ticket == incoming::packet.state.ticket &&
                   incoming::packet.state.report >= 0 && incoming::member(0, "result") == incoming::packet.state.report;
    let payload = if use_wire { rpc::input(c.wire)[c.wire.consumed - incoming::packet.state.length..c.wire.consumed] }
                  else { "" };
    let limit = unix::document_limit();
    let kept = choices.entries.len;
    if rpc::nonnull(items) && !rpc::array(items) { return; }
    var index = 0;
    var item .= rpc::first(items);
    while item {
        if !lsp::code_action(item) { choices.entries.pop_n(choices.entries.len - kept); return; }
        if !rpc::nonnull(json::member(item, "disabled")) {
            let title = rpc::string(item, "title");
            var encoded: u8[>..] = [];
            if !use_wire { rpc::value(encoded, item); }
            let bytes = if use_wire { incoming::array_item(payload, index) } else { encoded[..] };
            let at = choices.bytes.len;
            if choices.entries.len >= limit / 128 || at + title.len + bytes.len + choices.entries.len >= limit {
                status("Code actions exceed memory limit", event::Severity.Error);
                return;
            }
            choices.bytes.append(title);
            choices.bytes.append(bytes);
            choices.entries.push(Action { action_priority(item), choices.entries.len, c.client.id,
                                          at, at + title.len, choices.bytes.len });
        }
        index++;
        item .= item.next;
    }
}

fn display_actions(choices: Actions&) {
    if choices.entries.len == 0 { status("No code actions available", event::Severity.Error); return; }
    sort(choices.entries) { a, b =>
        if a.priority != b.priority { a.priority > b.priority } else { a.sequence < b.sequence }
    }
    begin_menu(pick::Table.Menu, buffer.version);
    result.dialog = true;
    for choice in choices.entries {
        let item = Item { kind: ItemKind.CodeAction, provider: choice.provider, .. };
        add_item(choices.bytes[choice.title..choice.payload], item, choices.bytes[choice.payload..choice.end]);
    }
}
