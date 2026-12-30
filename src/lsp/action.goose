// helix-view/src/action.rs. Higher priority actions are presented first.
// The sequence number stabilizes ties when several providers return fixes.
namespace svc;

import lsp.result;
import lsp.jsonrpc;

struct Action {
    priority: i64, sequence: i64, provider: i64, item: json::Node?,
}

fn action_priority(item: json::Node?) -> i64 {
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

fn append_actions(provider: i64, items: json::Node?, choices: Action[>..]&) {
    var item .= rpc::first(items);
    while item {
        if !rpc::nonnull(json::member(item, "disabled")) {
            choices.push(Action { action_priority(item), choices.len, provider, item });
        }
        item .= item.next;
    }
}

fn display_actions(choices: Action[>..]&) {
    if choices.len == 0 { status("No code actions available", event::Severity.Error); return; }
    sort(choices) { a, b =>
        if a.priority != b.priority { a.priority > b.priority } else { a.sequence < b.sequence }
    }
    begin_menu("", buffer.version);
    result.dialog = true;
    for choice in choices {
        var bytes: u8[>..] = [];
        rpc::value(bytes, choice.item);
        let item = Item { kind: ItemKind.CodeAction, provider: choice.provider, .. };
        add_item(rpc::string(choice.item, "title"), item, bytes);
    }
}
