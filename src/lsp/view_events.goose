// helix-view's SelectionDidChange and DocumentDidChange, as the automatic
// queries use them. Every document keeps one cursor for each split that ever
// showed it. Focusing a split or editing it from another one is no event.
namespace svc;

import lsp.state;
import lsp.preferences;
import lsp.documents;
import event.debounce;

struct ViewCursor {
    document: i64, view: i64,
    cursor: i64 = 0, start: i64 = 0, end: i64 = 0, version: i64 = -1,
    exists: bool = true,    // the split is still open
    shown: bool = true,     // and shows this document
    focused: bool = false,
    highlight: bool = false, // ask for document highlights
    hint: bool = false,      // ask for code actions after the delay
    actions: bool = false,   // the server offers some here
    found: bool = false,
    request: i64 = 0,        // identifies the pending query of code actions
}

var view_cursors: ViewCursor[>..] = [];
var hint_timer = event::Debounce {};
// Servers that finished their initialization, and the ones seen by the queries.
struct ServerGreeting {
    ready: i64 = 0,
    known: i64 = 0,
}
var greeting = ServerGreeting {};

fn view_cursor(index: i64, view: i64) -> i64 {
    for v, i in view_cursors {
        if v.document == index && v.view == view { return i; }
    }
    -1
}

fn forget_cursors(index: i64) {
    var count = 0;
    for v in view_cursors {
        if v.document == index { continue; }
        view_cursors[count] = v;
        count++;
    }
    view_cursors.pop_n(view_cursors.len - count);
}

fn queue_hint(v: ViewCursor&) {
    if !preferences.action_hints { return; }
    v.hint = true;
    event::schedule(hint_timer, rpc::now(), 200);
}

// DiagnosticsDidChange concerns every split that shows the document.
fn report_arrived(file: const u8[:]) {
    for &v in view_cursors {
        if v.shown && stored(documents[v.document].file) == file { queue_hint(v); }
    }
}

fn show_actions(v: ViewCursor&, visible: bool) {
    if v.actions == visible { return; }
    v.actions = visible;
    event::request_redraw(redraw);
}

fn place_cursor(index: i64, view: i64, cursor: i64, start: i64, end: i64, focused: bool, moved: bool) {
    if index < 0 { return; }
    for &v in view_cursors { if v.view == view { v.exists = true; v.shown = v.document == index; } }
    var at = view_cursor(index, view);
    let fresh = at < 0;
    if fresh {
        at = view_cursors.len;
        view_cursors.push(ViewCursor { document: index, view: view, .. });
    }
    let v .= view_cursors[at];
    let version = documents[index].version;
    let changed = version != v.version || cursor != v.cursor || start != v.start || end != v.end;
    let event = fresh || moved || (changed && focused && v.focused);
    v.cursor = cursor;
    v.start = start;
    v.end = end;
    v.version = version;
    v.focused = focused;
    if !event { return; }
    v.highlight = true;
    show_actions(v, false);
    queue_hint(v);
}

fn begin_cursors() {
    for &v in view_cursors { v.exists = false; v.shown = false; }
}

fn end_cursors() {
    var count = 0;
    for v in view_cursors {
        if !v.exists { continue; }
        view_cursors[count] = v;
        view_cursors[count].focused = v.focused && v.view == viewpoint.view && v.document == foreground;
        count++;
    }
    view_cursors.pop_n(view_cursors.len - count);
}

// A new server answers for the focused split only. The others ask again
// after their next change.
fn greet_servers() {
    if greeting.known == greeting.ready { return; }
    greeting.known = greeting.ready;
    let at = view_cursor(foreground, viewpoint.view);
    if at < 0 { return; }
    view_cursors[at].highlight = true;
    queue_hint(view_cursors[at]);
}
