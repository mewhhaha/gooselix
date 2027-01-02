// Editor handoff for both protocols. Each poll yields at most one action
// that changes the document, so offsets always refer to a single revision.
namespace svc;

import std;
import stdx.path;
import core.selection;
import view.register;
import event.lib;
import lsp.command;
import lsp.last_menu;
import lsp.lib;
import term.ui.picker.table;
import tui.buffer;
import view.tree;

// A request for text, or for a typed command that result.prompt starts.
enum Ask { Nothing, CommandLine, Value { command: Command } }

struct Edit { start: i64, end: i64, a: i64, b: i64 }

root struct Result {
    status: u8[>..] = [], clear_status: bool = false,
    popup: u8[>..] = [], popup_kind: tui::PopupKind = tui::PopupKind.Hover, dismiss_signature: bool = false,
    prompt: u8[>..] = [], ask: Ask = Ask.Nothing,
    yank_register: i64 = '+',
    title: u8[>..] = [], // of a prompt
    table: pick::Table = pick::Table.Menu,
    menu: u8[>..] = [], empty_menu: bool = false, dialog: bool = false,
    completion_row: i64 = -1, paged_completion: bool = false,
    dynamic_symbols: bool = false, refresh_menu: bool = false, preview: bool = false,
    path: u8[>..] = [], url: u8[>..] = [],
    show_document: bool = false, take_focus: bool = false, external: bool = false,
    show_provider: i64 = 0, show_id: u8[>..] = [],
    // A negative row keeps the selection that the view already has.
    row: i64 = 0, col: i64 = 0, split: tui::Split = tui::Split.Replace, center: bool = false, stack_frame: bool = false,
    completion: bool = false, error: bool = false, push_jump: bool = false, show_diagnostic: bool = false,
    edits: Edit[>..] = [],
    // A WorkspaceEdit and the server whose position encoding it uses.
    workspace: u8[>..] = [], edit_provider: i64 = 0, renaming: bool = false,
    workspace_provider: i64 = 0, workspace_id: u8[>..] = [],
    command_provider: i64 = 0, after_command: u8[>..] = [],
    // A formatted hidden document can occupy a full document budget. Keep
    // it separate from the active document's replacements.
    file: u8[>..] = [], original: u8[>..] = [], updated: u8[>..] = [],
    data: u8[>..] = [],
    selections: hx::Range[>..] = [],
    primary: i64 = 0,
}

var result = Result {};
// Keep each diagnostic as a register fragment. A message can itself
// contain newlines or be empty. Only clipboard providers need a separator.
var diagnostic_yank = reg::Values {};
var redraw = event::Redraw {};
var messages = event::Status {};

fn clear_result() {
    result.status.clear();
    result.clear_status = false;
    result.popup.clear();
    result.dismiss_signature = false;
    result.prompt.clear();
    result.ask = Ask.Nothing;
    result.yank_register = '+';
    diagnostic_yank.items.clear();
    diagnostic_yank.data.clear();
    result.title.clear();
    result.menu.clear();
    result.completion_row = -1;
    result.paged_completion = false;
    result.empty_menu = false;
    result.dialog = false;
    result.dynamic_symbols = false;
    result.refresh_menu = false;
    result.preview = false;
    result.path.clear();
    result.url.clear();
    result.stack_frame = false;
    result.show_document = false;
    result.take_focus = false;
    result.external = false;
    result.show_provider = 0;
    result.show_id.clear();
    result.row = 0;
    result.col = 0;
    result.split = tui::Split.Replace;
    result.completion = false;
    result.error = false;
    result.push_jump = false;
    result.center = false;
    result.show_diagnostic = false;
    result.edits.clear();
    result.workspace.clear();
    result.edit_provider = 0;
    result.renaming = false;
    result.workspace_provider = 0;
    result.workspace_id.clear();
    result.command_provider = 0;
    result.after_command.clear();
    result.file.clear();
    result.original.clear();
    result.updated.clear();
    result.data.clear();
    result.selections.clear();
    result.primary = 0;
}

fn has_workspace_edits() -> bool {
    result.edits.len > 0 || result.file.len > 0 || result.workspace.len > 0
}

fn menu_ready() -> bool { result.menu.len > 0 || result.paged_completion }

fn busy() -> bool {
    result.path.len > 0 || result.url.len > 0 || has_workspace_edits() || result.selections.len > 0 ||
    menu_ready() || result.empty_menu || result.popup.len > 0 || result.ask != Ask.Nothing || diagnostic_yank.items.len > 0
}

fn status(message: const u8[:], severity: event::Severity = event::Severity.Info) {
    if message.len == 0 { return; }
    let _ = event::report(messages, message, severity);
    event::request_redraw(redraw);
}

fn present() -> bool {
    if result.status.len == 0 {
        let severity, ok = event::receive(messages, result.status);
        result.error = ok && severity == event::Severity.Error;
        result.clear_status = ok && result.status.len == 0;
        if ok { event::request_redraw(redraw); }
    }
    return event::start_frame(redraw) || busy();
}

fn select(r: hx::Range) {
    result.selections.push(r);
    event::request_redraw(redraw);
}

// A completion menu and the signature popup can arrive together, so the
// popup keeps its own kind and replaces an earlier popup.
fn show(kind: tui::PopupKind, content: const u8[:]) {
    result.popup_kind = kind;
    result.popup.clear();
    result.popup.append(content);
    event::request_redraw(redraw);
}

fn jump(path: const u8[:], line: i64, col: i64) {
    result.path.append(path);
    result.row = max(line, 0);
    result.col = max(col, 0);
    result.center = true;
    event::request_redraw(redraw);
}

// Focus a file as it was last viewed.
fn visit(path: const u8[:]) {
    jump(path, 0, 0);
    result.row = -1;
}

// Select a range that a command jumped to and center the view on it.
fn reveal(r: hx::Range) {
    result.center = true;
    select(r);
}

fn edit(start: i64, end: i64, replacement: const u8[:]) {
    let a = result.data.len;
    result.data.append(replacement);
    result.edits.push(Edit { start, end, a, result.data.len });
    event::request_redraw(redraw);
}

enum ItemKind { Jump, Completion, CodeAction, Thread, Frame, Exception, Execute, Symbol, Template }

struct Item {
    kind: ItemKind = ItemKind.Jump,
    a: i64 = 0, b: i64 = 0,
    start: i64 = -1, end: i64 = -1,
    row: i64 = 0, col: i64 = 0, last_row: i64 = -1, last_col: i64 = -1,
    index: i64 = 0, provider: i64 = 0,
    // LSP completion items reference a retained response and option.
    // A path references the directory snapshot. Other actions own bytes in Menu.data.
    completion_queue: i64 = -1, completion_option: i64 = -1,
    pending: i64 = 0, resolved: bool = false, show_diagnostic: bool = false,
    pause: bool = false, // stop the chosen thread
}

// Ranked indices reference the stable sortText order within a provider.
// Positive priority selects a local item. Other priorities count back
// through the provider queues, with the last provider ranked first.
struct Ranked {
    score: i64, weak: bool, preselect: bool, priority: i32, order: u32,
    resolved: bool = false,
}

root struct Menu {
    // Large completion menus retain the ranking instead of duplicating
    // every provider's actions, display bytes and styles on each edit.
    ranked: Ranked[>..] = [], order: u32[>..] = [], paged: bool = false,
    pending_row: i64 = -1, pending_request: i64 = 0,
    styles: i64[>..] = [],
    // The preview uses the item as selected. Resolution can update its
    // menu row and the edit later used on acceptance.
    preview_index: i64 = -1, preview_a: i64 = 0, preview_b: i64 = 0,
    resolve_index: i64 = -1, resolve_due: event::Debounce = event::Debounce {},
    items: Item[>..] = [],
    data: u8[>..] = [],
    revision: i64 = 0,
    version: i64 = -1,
    dynamic_symbols: bool = false,
    syntax_search: bool = false, changed_files: bool = false,
}

var menu = Menu {};

fn menu_count() -> i64 { if menu.paged { menu.ranked.len } else { menu.items.len } }

fn ranked_index(index: i64) -> i64 {
    if menu.order.len > 0 { menu.order[index] } else { index }
}

fn cancel_resolution() {
    menu.resolve_index = -1;
    event::dismiss(menu.resolve_due);
}

// Dismissing an old popup invalidates its actions without consuming a new
// status line or document transaction already waiting for the editor.
fn dismiss() {
    cancel_resolution();
    menu.ranked.clear();
    menu.order.clear();
    menu.paged = false;
    menu.pending_row = -1;
    menu.pending_request = 0;
    menu.styles.clear();
    menu.preview_index = -1;
    menu.items.clear();
    menu.data.clear();
    menu.version = -1;
    menu.dynamic_symbols = false;
    menu.syntax_search = false;
    menu.changed_files = false;
}

fn begin_menu(table: pick::Table, version: i64 = -1, completion: bool = false) {
    if picker_open && !completion { copy_menu(spare_menu, menu); }
    dismiss();
    menu.revision += 1;
    menu.version = version;
    result.table = table;
    result.menu.clear();
    result.completion_row = -1;
    result.paged_completion = false;
    result.empty_menu = false;
    result.dialog = false;
    result.dynamic_symbols = false;
    result.refresh_menu = false;
    result.preview = false;
    result.completion = completion;
}

fn append_label(label: const u8[:]) { write_label(result.menu, label); }

fn write_label(dst: u8[>..]&, label: const u8[:]) {
    // Control characters take no cells in a menu. Tabs separate its columns
    // and newlines its rows, so neither may come from a label.
    for c in label { if c >= 32 && c != 127 { dst.push(c); } }
}

// A picker row shows the first line of each cell.
fn write_cell(dst: u8[>..]&, field: const u8[:]) {
    let first, _, _ = split_once(field, '\n');
    write_label(dst, first);
}

fn add_item(label: const u8[:], action: Item, payload: const u8[:] = "") {
    if menu.items.len != 0 { result.menu.push('\n'); }
    // The menus in helix-term/src/ui/menu.rs show the first line of a title.
    let first, _, _ = split_once(label, '\n');
    append_label(if action.kind == ItemKind.CodeAction { first } else { label });
    if label.len == 0 { result.menu.push(' '); }
    add_action(action, payload);
}

fn add_row(fields: const u8[:][:], action: Item, payload: const u8[:] = "") {
    if menu.items.len != 0 { result.menu.push('\n'); }
    for field, i in fields {
        if i > 0 { result.menu.push('\t'); }
        write_cell(result.menu, field);
    }
    add_action(action, payload);
}

fn add_action(action: Item, payload: const u8[:]) {
    var item = action;
    item.a = menu.data.len;
    menu.data.append(payload);
    item.b = menu.data.len;
    menu.items.push(item);
    if item.kind == ItemKind.Jump || item.kind == ItemKind.Symbol ||
       ((item.kind == ItemKind.Frame || item.kind == ItemKind.Thread) && payload.len != 0) {
        result.preview = true;
    }
    event::request_redraw(redraw);
}

fn open_item(item: Item, payload: const u8[:]) {
    if item.start >= 0 { result.push_jump = true; reveal(hx::range(item.start, item.end)); }
    else { jump(payload, item.row, item.col); }
}
