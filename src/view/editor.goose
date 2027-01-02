// helix-view/src/editor.rs. A session owns all editor state, including
// the shared undo arena and registers. A view identifies its own selection
// independently of the document it is currently displaying.
namespace editor;
import term.logging;
import os;
import core.selection;
import core.chars;
import core.search;
import core.search.preview;
import core.search.matcher;
import core.editor_config;
import core.graphemes;
import core.position;
import core.line_ending;
import core.line_index;
import core.live_text;
import core.history;
import core.transaction;
import lsp.buffer;
import core.syntax;
import core.syntax.transport;
import core.syntax.config;
import core.auto_pairs;
import loader.walk;
import term.settings;
import term.commands.command;
import loader.workspace_trust;
import term.ui.annotations;
import view.document;
import view.workspace;
import view.graphics;
import view.wrap;
import view.jump;
import view.object_selections;
import view.register;
import view.tree;
import stdx.path;
import stdx.write_job;
import platform.linux;
import lsp.command;
import term.ui.picker.table;
import tui.buffer;

enum Paste { Before, After, Cursor, Replace }

// What a shell command gets and where its output goes.
enum ShellAction { Pipe, PipeTo, Insert, Append, Keep }

enum Prompt {
    None,
    Command,
    Search { forward: bool },
    Filter { action: hx::RegexAction },
    Shell { action: ShellAction },
    Answer { command: svc::Command },
}

enum Picker { None, Files, Explorer, Search, Buffers, Jumps, Commands, Service }

// How a picker opens the selected row.
enum Accept { Wait, Here, Split { split: tui::Split }, Background }

// Work for the services, done after the key that asked for it.
enum Request {
    None,
    Accept { item: i64 },
    Dismiss,
    ReloadConfig,
    Trust { change: trust::Change },
    Inspect { what: keys::Inspection },
    Ask { command: svc::Command },
    Repeat { command: svc::Command },
}

struct RegexPreview {
    doc: i64 = -1,
    revision: i64 = -1,
    generation: i64 = -1,
    progress: hx::MatchProgress = hx::MatchProgress.Pending,
    motion: hx::MotionScan = hx::MotionScan {},
    hit: hxre::Hit = hxre::Hit {},
    scan: hx::SelectionScan = hx::SelectionScan {},
    bounds: hx::GraphemeBoundaryCursor = hx::GraphemeBoundaryCursor {},
}

struct PickerRange {
    bytes: hx::Range,
    anchor: i64 = 0,
    head: i64 = 0,
    revision: i64 = -1,
}

// Most file picker rows are already valid filenames. Keep the original
// path only for labels that needed a display substitution.
struct RawPath { index: i64, first: i64, past: i64 }

struct Choice {
    doc: i64 = -1,
    jump: i64 = -1,
    a: i64 = 0,
    b: i64 = 0,
    row: i64 = -1,
    last_row: i64 = -1,
}

// A path that a buffer has left. Notify servers between input events.
struct ClosedPath { first: i64, end: i64 }

struct Directory { name: u8[..4096] = "" }

struct Visit { view: i64, doc: i64 }
struct Expansion { view: i64, start: i64, count: i64, primary: i64 }

// The position in the encoded key stream is a byte offset. The
// replacement distances use Unicode scalar counts, like Ropey.
struct CompletionChange { event: i64, before: i64, after: i64, first: i64, end: i64 }

// Where the keys of a replay come from. Dot repeats the last insert.
enum ReplaySource { Register { name: i64 }, Mapping, Dot }

struct Replay { source: ReplaySource, first: i64, pos: i64, end: i64, remaining: i64, enter: bool }

// The path is fixed for :write-as, but :write follows any rename
// requested by a code action. Requests precede the immutable disk jobs.
struct SavePreparation {
    doc: i64,
    name: u8[..4096] = "",
    explicit: bool,
    force: bool,
    format: bool,
    actions: bool,
    external: bool,
    manual: bool = false,
    background: bool,
    chain: i64 = -1,
    formatter: i64 = -1,
}

// The destination may be renamed again before the next service tick.
// Retain the completed write's path in event_paths until then.
struct SavedDocument {
    doc: i64,
    first: i64,
    end: i64,
    created: bool,
}

struct SaveJob {
    doc: i64,
    branch: i64,
    lines: i64,
    bytes: i64,
    created: bool,
    notice: i64 = 0,
    name: u8[..4096] = "",
    writer: disk::Writer = disk::Writer {},
}

// Document::saved_file_times. A document that moved to another path knows
// when it last read or wrote the earlier one.
struct SaveTime { doc: i64, mtime: i64, path: u8[..4096] = "" }

root struct Editor {
    config: Config&,
    history: hx::History&,
    registers: reg::Registers&,
    docs: Document[>..] = [],
    workspaces: Workspace[>..] = [],
    workspace_names: u8[>..] = [],
    reserved_bytes: i64 = 0,
    tree: tui::Tree = tui::Tree {},
    views: ViewState[>..] = [],
    doc: i64 = -1,
    save_times: SaveTime[>..] = [],
    saved_docs: SavedDocument[>..] = [],
    async_writes: bool = false,
    preparing: SavePreparation[>..] = [],
    writes: SaveJob[>..] = [],
    hidden_changed: bool = false,
    closed_paths: ClosedPath[>..] = [],
    event_paths: u8[>..] = [],
    save_due: i64 = -1,
    ranges: hx::Range[>..] = [],
    primary: i64 = 0,
    mode: Mode = Mode.Normal,
    restore_cursor: bool = false,
    revision: i64 = 0,
    serial: i64 = 0,
    cwd: u8[>..] = [],
    root: u8[>..] = [],
    dirs: Directory[>..] = [],
    last_cwd: u8[>..] = [],
    pairs: hx::Pair[>..] = [],
    jumps: JumpList[>..] = [],
    visits: Visit[>..] = [],
    status: u8[>..] = [],
    error: bool = false,
    quit: bool = false,
    exit_code: i32 = 0,
    strict: bool = false,
    local_trust: bool = false,
    server_trust: bool = true,
    ask_trust: bool = false,
    trust_selection: i64 = 0,
    workspace_events: bool = false,
    prompt_workspace: i64 = -1,
    service_dialog: bool = false,
    service_preview: bool = false,
    dynamic_symbols: bool = false,
    config_changed: bool = false,
    languages_changed: bool = false,
    root_changed: bool = false,
    project_settings: bool = false,
    project_profiles: bool = false,
    user_settings: u8[>..] = [],
    synced_doc: i64 = -1,
    moved: MovedCursor[>..] = [],
    synced_revision: i64 = -1,
    request_count: i64 = 0,
    request_reg: i64 = -1,
    completion_due: i64 = -1,
    completion_view: i64 = 0,
    completion_pos: i64 = 0,
    completion_fast: bool = false,
    insert_commands: i64 = 0,
    service_active: bool = false,
    headless: bool = false,
    suspended: bool = false,
    redraw: bool = true,
    center_startup: bool = false,
    follow: bool = true,
    count: i64 = 0,
    register: i64 = -1,
    pending: keys::Waiting = keys::Waiting.None,
    pending_keys: u8[>..] = [],
    pending_ch: i64 = -1,
    pending_mode: Mode = Mode.Normal,
    copy_data: u8[>..] = [],
    copy_items: reg::Span[>..] = [],
    surround_positions: i64[>..] = [],
    surround_saved: hx::Range[>..] = [],
    surround_primary: i64 = 0,
    surround_revision: i64 = -1,
    prefix: u8[>..] = [],
    sticky: u8[>..] = [],
    sticky_mode: Mode = Mode.Normal,
    sticky_help_hidden: bool = false,
    callback_help_hidden: bool = false,
    last_motion: keys::Command = keys::Command.NoOp,
    last_char: i64 = -1,
    last_count: i64 = 1,
    insert_command: keys::Command = keys::Command.Insert { keys::Insert.NormalMode },
    last_insert: u8[>..] = [],
    // Letters that were typed right after the key that is handled now. What
    // is still here afterwards was inserted together with it.
    typed_ahead: u8[>..] = [],
    insert_changes: CompletionChange[>..] = [],
    insert_text: u8[>..] = [],
    insert_count: i64 = 1,
    recording: i64 = -1,
    macro_keys: u8[>..] = [],
    record_start: i64 = 0,
    replaying: Replay[>..] = [],
    queued: u8[>..] = [],
    prompt: u8[>..] = [],
    prompt_pos: i64 = 0,
    prompt_kind: Prompt = Prompt.None,
    prompt_label: u8[>..] = [],
    prompt_ranges: hx::Range[>..] = [],
    regex: RegexPreview = RegexPreview {},
    scan_ranges: hx::PreviewRun[>..] = [],
    prompt_primary: i64 = 0,
    prompt_top: i64 = 0,
    prompt_left: i64 = 0,
    prompt_wrap: i64 = 0,
    prompt_virtual: i64 = 0,
    prompt_history: i64 = -1,
    prompt_register: bool = false, rename_register: i64 = -1,
    prompt_original: u8[>..] = [],
    prompt_offsets: i64[>..] = [],
    prompt_ends: i64[>..] = [],
    prompt_width: i64 = 0,
    prompt_styles: walk::EntryKind[>..] = [],
    prompt_matches: reg::Span[>..] = [],
    prompt_dirty: bool = true,
    // Character positions to return to when :goto is canceled. As in Helix
    // they outlive the prompt until a :goto succeeds or is canceled.
    goto_ranges: hx::Range[>..] = [],
    goto_primary: i64 = 0,
    prompt_theme: u8[>..] = [],
    prompt_options: u8[>..] = [],
    prompt_complete: i64 = -1,
    search_reverse: bool = false,
    picker: Picker = Picker.None,
    picker_root: u8[>..] = [],
    picker_pos: i64 = 0,
    picker_count: i64 = 0,
    picker_reg: i64 = -1,
    picker_total: i64 = 0,
    picker_page: i64 = 10,
    picker_due: i64 = -1,
    picker_busy: bool = false,
    picker_accept: Accept = Accept.Wait,
    picker_register: bool = false,
    picker_pattern: u8[>..] = [],
    picker_fields: u8[>..] = [],
    picker_path: u8[>..] = [],
    picker_published: i64 = 0,
    picker_anchor_row: i64 = -1,
    picker_anchor_byte: i64 = -1,
    picker_refresh: i64 = 0,
    picker_preview: bool = true,
    preview: u8[>..] = [],
    preview_line: i64 = -1,
    preview_last_line: i64 = -1,
    preview_name: u8[>..] = [],
    preview_index: i64 = -1,
    preview_doc: i64 = -1,
    preview_revision: i64 = -1,
    choice_data: u8[>..] = [],
    raw_paths: RawPath[>..] = [],
    file_rows: i64 = 0,
    picker_ranges: PickerRange[>..] = [],
    targets: Choice[>..] = [],
    picker_split: tui::Split = tui::Split.Replace,
    picker_default: tui::Split = tui::Split.Replace,
    pending_directories: u8[>..] = [],
    directory_split: tui::Split = tui::Split.Replace,
    // The open file picker lists names that no open document has.
    picker_unmatched: bool = false,
    table: pick::Table = pick::Table.Files,
    choices: u8[>..] = [],
    filtered: u8[>..] = [],
    candidates: i64[>..] = [],
    choice: i64 = 0,
    query: u8[>..] = [],
    popup_kind: tui::PopupKind = tui::PopupKind.Hover,
    popup: u8[>..] = [],
    popup_offset: i64 = 0,
    popup_over: bool = false,
    popup_fresh: bool = false,
    question_page: i64 = 10,
    request: Request = Request.None,
    request_arg: u8[>..] = [],
    picker_opened: i64 = 0,
    last_picker: Picker = Picker.None,
    last_table: pick::Table = pick::Table.Files,
    completion: bool = false,
    completion_start: i64 = 0,
    completion_doc: i64 = -1,
    completion_revision: i64 = -1,
    completion_pending: i64 = -1,
    completion_step: i64 = 0,
    completion_event: i64 = 0,
    completion_before: hx::Revision = hx::Revision {},
    completion_ranges: hx::Range[>..] = [],
    completion_primary: i64 = 0,
    completion_items: u8[>..] = [],
    completion_selected: i64 = -1,
    completion_ahead: u8[>..] = [], // text deleted after the cursor while the menu was open
    mouse_down: hx::Range = hx::Range { anchor: -1, head: -1, .. },
    completion_height: i64 = 10,
    // Selections from before the mouse moved them below an open menu.
    // A suggestion is previewed at the place it was requested for.
    menu_ranges: hx::Range[>..] = [],
    menu_primary: i64 = 0,
    labels: hx::Range[>..] = [],
    alphabet: i64[>..] = [],
    label_first: i64 = -1,
    label_extend: bool = false,
    label_origin: hx::Range = hx::Range { 0, 0 },
    syntax_stack: Expansion[>..] = [],
    syntax_ranges: hx::Range[>..] = [],
}

// Shared parser and search caches may outlive an Editor instance. Even
// newly opened documents must have distinct identities within the process.
var revision_counter = 0;
fn fresh_revision() -> i64 {
    revision_counter++;
    revision_counter
}

fn advance_revision(e: Editor&) { e.revision = fresh_revision(); }

fn init(e: Editor&) {
    let _ = path::working_dir(e.cwd);
    path::workspace(e.cwd, e.root);
    svc::detach_text(-1);
    hx::load_text(hx::live, "", unix::document_limit());
    // Match the fork's TestBackend for commands run without a terminal.
    // The first real frame replaces this rectangle with the tty dimensions.
    tui::resize(e.tree, tui::screen(120, 150));
}

inline fn picking(e: const Editor&) -> bool { e.picker != Picker.None }
inline fn prompting(e: const Editor&) -> bool { e.prompt_kind != Prompt.None }

fn clear_status(e: Editor&) { e.status.clear(); e.error = false; }

fn message(e: Editor&, msg: const u8[:]) {
    clear_status(e);
    e.status.append(msg);
}

fn fail(e: Editor&, msg: const u8[:]) {
    hxlog::record(hxlog::DEBUG, "helix_view::editor", msg);
    message(e, msg);
    e.error = true;
    if e.strict { e.exit_code = 1; }
}

// Inactive documents are stored in a pool of their own.
inline fn active_text(e: const Editor&) -> const u8[:] { hx::live_text() }

// The start of the text with everything up to some lines behind POS and the
// view, and ROWS more. In a large text that an edit has divided, this leaves
// the rest where it is.
fn view_text(e: const Editor&, vp: const tui::Viewport&, pos: i64, rows: i64 = 0) -> const u8[:] {
    // Parsers need all of it.
    if hx::live.rest.len == 0 || ts::available(e.docs[e.doc].language) { return hx::live_text(); }
    let revision = e.docs[e.doc].revision;
    let row = max(vp.top, hx::line_number(hx::live, pos, revision));
    let past = hx::line_pos(hx::live, row+3*vp.height+min(rows, hx::line_count("", revision)), revision);
    hx::text_through(hx::live, max(past, pos)+hx::REACH/2)
}

fn text_through(e: const Editor&, pos: i64, rows: i64 = 0) -> const u8[:] {
    view_text(e, e.tree.nodes[e.tree.focus].vp, pos, rows)
}

// Tell those that draw or measure TEXT what comes behind it.
fn note_unseen(opts: tui::Options&, text: const u8[:]) {
    opts.unseen = hx::live.size-text.len;
    if opts.unseen > 0 { opts.last_empty = hx::text_between(hx::live, hx::live.size-1, hx::live.size) == "\n"; }
}

// The same with all cursors. The ranges are in order.
fn near_text(e: const Editor&, rows: i64 = 0) -> const u8[:] {
    text_through(e, hx::hi(e.ranges[e.ranges.len-1]), rows)
}

// A few lines around one of the cursors, and where they start.
fn text_around(e: const Editor&, r: hx::Range) -> const u8[:], i64 {
    if e.ranges.len > hx::MANY_EDITS { return hx::live_text(), 0; }
    hx::text_around(hx::live, r)
}

// Run F on the text near the cursors, and again on all of it if it got close
// to the end of that.
fn move_near<F>(e: Editor&) {
    var before: hx::Range[>..] = [];
    before.append(e.ranges);
    let text = near_text(e);
    F(text);
    if text.len == hx::live.size { return; }
    for r in e.ranges {
        if hx::hi(r)+2 < text.len { continue; }
        e.ranges.clear();
        e.ranges.append(before);
        F(active_text(e));
        return;
    }
}

// A document whose selection was set in a split, even to what it was. The
// services hear about it with the next poll, as of SelectionDidChange.
struct MovedCursor { view: i64, doc: i64 }

fn selection_moved(e: Editor&) {
    let view = e.tree.focus;
    for m in e.moved { if m.view == view && m.doc == e.doc { return; } }
    e.moved.push(MovedCursor { view: view, doc: e.doc });
}

fn normalize(e: Editor&) {
    hx::ensure_invariants(hx::live, e.ranges, e.primary);
    selection_moved(e);
}

fn select(e: Editor&, r: hx::Range) {
    e.ranges.clear();
    e.ranges.push(r);
    e.primary = 0;
    normalize(e);
}

fn cursor(e: const Editor&) -> i64 {
    let r = e.ranges[e.primary];
    let text, base = text_around(e, hx::point(r.head));
    base+hx::cursor(text, hx::range(r.anchor-base, r.head-base))
}
fn count(e: const Editor&) -> i64 { max(1, e.count) }
fn selected_register(e: const Editor&, fallback: i64) -> i64 {
    if e.register >= 0 { e.register } else { fallback }
}
fn dirty(e: const Editor&) -> bool { hx::modified(e.docs[e.doc].branch) }

fn read_register(e: const Editor&, name: i64, out: reg::Values&, limit: i64 = -1) {
    var short: u8[>..] = [];
    let file = if name == '%' { path::display(e.docs[e.doc].path, e.cwd, short) } else { "" };
    let text = if name == '.' { active_text(e) } else { "" };
    reg::read(e.registers, name, text, e.ranges, file, out, limit);
}

fn write_register(e: Editor&, name: i64, values: const reg::Values&) -> bool {
    if reg::write(e.registers, name, values) { return true; }
    fail(e, e.registers.error);
    false
}

fn refresh_pairs(e: Editor&) { language_pairs(e, e.docs[e.doc].language); }

// The pairs at the primary cursor, where ch is about to be typed or deleted.
fn refresh_pairs(e: Editor&, ch: i64) {
    let doc = e.docs[e.doc];
    let here = e.config.auto_pairs && ts::available(doc.language) && e.ranges.len > 0;
    language_pairs(e, if here {
        hx::pair_language(active_text(e), e.ranges[e.primary], doc.language, doc.revision, ch,
                          e.config.pairs, e.ranges.len > 1)
    } else { doc.language });
}

fn language_pairs(e: Editor&, id: i64) {
    e.pairs.clear();
    if !e.config.auto_pairs { return; }
    if !ts::available(e.docs[e.doc].language) { load_pairs(e.config.pairs, e.pairs); return; }
    // Document::auto_pairs uses the primary syntax layer when available.
    // False and an absent language setting both fall back to the editor.
    // True selects Helix's built-in map, even with custom editor pairs.
    let pairs = if id < 0 { "inherit" } else { syntax::language(id).pairs };
    load_pairs(if pairs != "inherit" { pairs } else { e.config.pairs[..] }, e.pairs);
}

// A counted dot is a single editor event in Helix. Leave its history
// open across iterations, except for explicit commit_undo_checkpoint.
fn finishing_repeat(e: const Editor&) -> bool {
    if e.replaying.len == 0 { return true; }
    let frame = e.replaying[e.replaying.len-1];
    frame.source != ReplaySource.Dot || frame.remaining == 1
}

fn checkpoint(e: Editor&) {
    if e.doc < 0 || !e.docs[e.doc].branch.pending { return; }
    let id = e.docs[e.doc].branch.current;
    hx::checkpoint(e.history, e.docs[e.doc].branch, e.ranges, e.primary);
    if id == e.docs[e.doc].branch.current {
        map_committed(e.jumps, e.doc, e.history, id);
    }
}

// Servers see didClose for the old path before didOpen for the new one.
fn unregister_file(e: Editor&, id: i64) {
    if id == e.doc { e.synced_doc = -1; }
    if !e.service_active || e.docs[id].path.len == 0 { return; }
    let first = e.event_paths.len;
    e.event_paths.append(e.docs[id].path);
    e.closed_paths.push(ClosedPath { first, e.event_paths.len });
}

fn document_id(e: const Editor&, name: const u8[:]) -> i64 {
    for doc, i in e.docs { if doc.active && doc.path == name { return i; } }
    -1
}

// TEXT can already be in a slot.
fn new_buffer(e: Editor&, name: const u8[:], text: const u8[:], slot: i64 = -1,
              settings: ec::Settings = ec::Settings {}) -> i64 {
    if text.len > unix::document_limit()-e.reserved_bytes {
        fail(e, "Open buffers exceed the document size limit for this build");
        return -1;
    }
    e.hidden_changed = true;
    e.reserved_bytes += text.len;
    let id = e.docs.len;
    let workspace = remember_workspace(e, name);
    let doc .= e.docs.push(Document { workspace: workspace, reserved_bytes: text.len, .. });
    // A document without a file counts as saved now, so an existing
    // file only stops a save if it changes later.
    doc.last_disk.mtime = time_ns();
    mark_focused(e, id);
    if name.len <= doc.path.cap { doc.path.append(name); }
    doc.branch = hx::new_history(e.history);
    advance_revision(e);
    doc.revision = e.revision;
    doc.editor_config = settings;
    doc.crlf = e.config.line_ending == LineEnding.Crlf;
    detect(doc, text);
    if slot == hx::live.slot {
        assert(id == 0 && e.doc < 0);
        e.doc = id;
    } else if slot >= 0 {
        doc.slot = slot;
        hx::hold_slot(slot);
    } else { store_text(e.docs[..], id, text); }
    // Only Editor::open tells the hooks about a document.
    if name.len > 0 { workspace_opened(e, id); }
    id
}

// Helix initializes new documents with a single native line ending.
// An existing empty file and an empty stdin stream stay byte-for-byte empty.
fn new_scratch(e: Editor&) -> i64 {
    new_buffer(e, "", if e.config.line_ending == LineEnding.Crlf { "\r\n" } else { "\n" })
}

// Where a view was in a document, if it has shown it.
fn view_state(e: Editor&, view: i64, doc: i64) -> ViewState? {
    for &s in e.views { if s.view == view && s.doc == doc { return s; } }
    null
}

fn own_state(e: Editor&, view: i64, doc: i64) -> ViewState& {
    let known .= view_state(e, view, doc);
    if known { known } else { e.views.push(ViewState { view: view, doc: doc, .. }) }
}

// helix-view/src/editor.rs. Leaving Insert mode also finishes any
// deferred whitespace cleanup and restores the head after an append.
fn try_restore_indent(e: Editor&) {
    let branch = e.docs[e.doc].branch;
    if !branch.pending { return; }
    hx::compose_revision(e.history, branch.current);
    let rev = e.history.revisions[branch.current];
    if rev.end != rev.first+1 { return; }
    let step = e.history.steps[rev.first];
    if step.end != step.first+1 { return; }
    let patch = e.history.patches[step.first];
    if patch.deleted != patch.inserted || patch.old_start == 0 { return; }
    let pos = cursor(e);
    if patch.old_start+patch.end-patch.inserted != pos || pos >= hx::live.size { return; }
    let text = near_text(e);
    let start = hx::line_start(text, pos);
    if start <= patch.old_start || pos != hx::line_end(text, pos) || pos == start { return; }
    let first = hx::next_grapheme(text, patch.old_start);
    if !hx::str_is_line_ending(text[patch.old_start..first]) { return; }
    var p = first;
    while p < pos {
        if !hx::char_is_whitespace(hx::char_at(text, p)) { return; }
        p = hx::next_char(text, p);
    }
    var t = hx::Transaction {};
    hx::delete(t, start, pos);
    let _ = apply(e, t);
}

fn normal_mode(e: Editor&, finish: bool = true) {
    if e.mode == Mode.Normal { return; }
    e.mode = Mode.Normal;
    try_restore_indent(e);
    if e.restore_cursor {
        for &r in e.ranges {
            let text, base = text_around(e, hx::point(r.head));
            let head = if r.head > r.anchor { base+hx::prev_grapheme(text, r.head-base, true) } else { hx::hi(r) };
            r = hx::range(hx::lo(r), head);
        }
        normalize(e);
        e.restore_cursor = false;
    }
    if finish && finishing_repeat(e) { checkpoint(e); }
}

fn save_view(e: Editor&) {
    if e.doc < 0 || e.tree.count == 0 { return; }
    checkpoint(e);
    let view = e.tree.focus;
    let state .= own_state(e, view, e.doc);
    store_selection(state, e.ranges, e.primary);
    state.vp = e.tree.nodes[view].vp;
}

fn restore_view(e: Editor&, source: i64) {
    let s .= view_state(e, source, e.doc);
    if s {
        e.tree.nodes[e.tree.focus].vp = s.vp;
        e.ranges.clear();
        e.ranges.append(stored_ranges(s));
        e.primary = s.primary;
        hx::ensure_invariants(hx::live, e.ranges, e.primary);
    } else {
        e.tree.nodes[e.tree.focus].vp = tui::Viewport {};
        select(e, hx::point(0));
    }
}

// Document::mark_as_focused orders the buffer picker. It follows a change
// of focus and every opened file, but not the closing of a view.
fn mark_focused(e: Editor&, doc: i64) {
    e.serial++;
    e.docs[doc].last_access = e.serial;
}

// Keep the text of OLD, unless it is negative, and make the one of DOC active.
fn switch_text(e: Editor&, old: i64, doc: i64) {
    if old >= 0 && (old != e.synced_doc || e.docs[old].revision != e.synced_revision) { e.hidden_changed = true; }
    let waiting = e.docs[doc].slot;
    let next = if waiting >= 0 { waiting } else { hx::free_slot() };
    let stays = old >= 0 && next >= 0 && hx::live.size >= hx::LARGE_TEXT;
    if stays { e.docs[old].slot = hx::park_text(e.docs[old].revision); }
    else if old >= 0 { store_text(e.docs[..], old, active_text(e)); }
    svc::detach_text(if stays { hx::live.slot } else { -1 });
    if stays || waiting >= 0 { hx::use_slot(next); }
    if waiting < 0 {
        svc::keep_shared(hx::live.slot);
        hx::load_text(hx::live, pooled_text(e.docs[doc]), unix::document_limit());
    }
    release_text(e.docs[doc]);
}

fn activate(e: Editor&, view: i64, doc: i64) {
    let old = e.doc;
    if old != doc {
        switch_text(e, if old >= 0 && e.docs[old].active { old } else { -1 }, doc);
        e.restore_cursor = false;
    }
    e.tree.focus = view;
    e.tree.nodes[view].doc = doc;
    e.doc = doc;
    hx::index_lines(active_text(e), e.docs[doc].revision);
    hxlog::record(hxlog::DEBUG, "helix_view::editor", "Focused ", e.docs[doc].path);
    restore_view(e, view);
    e.follow = true;
    refresh_pairs(e);
}

// Keep access histories per pane. The stored order is oldest to newest.
// Removing a document also removes its history in panes that are hidden.
fn forget_visits(e: Editor&, view: i64, doc: i64) {
    var keep = 0;
    for entry in e.visits {
        if (view < 0 || view == entry.view) && (doc < 0 || doc == entry.doc) { continue; }
        e.visits[keep] = entry;
        keep++;
    }
    e.visits.pop_n(e.visits.len-keep);
}

fn last_visit(e: Editor&, view: i64) -> i64 {
    for back in e.visits.len {
        let i = e.visits.len-1-back;
        if e.visits[i].view == view {
            let id = e.visits[i].doc;
            forget_visits(e, view, id);
            return id;
        }
    }
    -1
}

fn retire_document(e: Editor&, id: i64) {
    forget_visits(e, -1, id);
    for &state in e.views { if state.doc == id { release_state(state); } }
    for &list in e.jumps { forget_jumps(list, id); }
    unregister_file(e, id);
    release_text(e.docs[id]);
    e.reserved_bytes -= e.docs[id].reserved_bytes;
    e.docs[id].reserved_bytes = 0;
    e.docs[id].active = false;
    e.hidden_changed = true;
}

fn leave_document(e: Editor&, target: i64) {
    let old = e.doc;
    let view = e.tree.focus;
    if old < 0 || view <= 0 || !e.docs[old].active { return; }
    var scratch = old != target && e.docs[old].path.len == 0 && !dirty(e);
    if scratch {
        for node, i in e.tree.nodes {
            if node.view && node.doc == old && i != view { scratch = false; break; }
        }
        if scratch { retire_document(e, old); return; }
    }
    push_jump(e);
    if old == target { return; }
    forget_visits(e, view, old);
    e.visits.push(Visit { view: view, doc: old });
    if e.docs[old].modified_since_accessed {
        e.docs[old].modified_since_accessed = false;
        let list .= e.jumps[view];
        if list.last_modified[0] != old {
            list.last_modified[1] = list.last_modified[0];
            list.last_modified[0] = old;
        }
    }
}

// Temporary activations for applying hidden edits, writes and history
// traversal do not push jumps or change the pane's buffer history.
fn switch(e: Editor&, doc: i64, split: tui::Split = tui::Split.Replace, record: bool = true) {
    if doc < 0 || doc >= e.docs.len || !e.docs[doc].active { return; }
    if record && e.doc >= 0 && e.docs[e.doc].active { normal_mode(e, false); }
    save_view(e);
    let source = e.tree.focus;
    if split == tui::Split.Replace && record { leave_document(e, doc); }
    var view = source;
    if split != tui::Split.Replace || view == 0 {
        view = tui::split(e.tree, doc, split == tui::Split.Vertical);
        if e.jumps.len <= view { e.jumps.resize(view+1, JumpList {}); }
        let list .= e.jumps[view];
        clear_jumps(list);
        if source != 0 && doc == e.doc {
            clone_jumps(list, e.jumps[source], view);
            clone_expansions(e, source, view);
            for i in e.visits.len {
                let entry = e.visits[i];
                if entry.view == source { e.visits.push(Visit { view: view, doc: entry.doc }); }
            }
        } else {
            let _ = remember(list, view, doc, [hx::point(0)], 0);
            list.current = 0;
        }
    }
    activate(e, view, doc);
    if record { mark_focused(e, doc); }
}

// commands.rs::split copies the selection and scroll offset after switching.
// Explicit file and picker targets keep the new pane's initial position,
// even when they name the same document. Both paths clone the view history.
fn split_current(e: Editor&, split: tui::Split) {
    let source = e.tree.focus;
    // The new pane takes the pre-switch selection, while the old pane
    // returns to Normal mode and restores its own append cursor.
    var saved: hx::Range[>..] = [];
    let primary = e.primary;
    if e.mode != Mode.Normal { saved.append(e.ranges); }
    switch(e, e.doc, split);
    restore_view(e, source);
    if saved.len > 0 {
        e.ranges.clear();
        e.ranges.append(saved);
        e.primary = primary;
        normalize(e);
    }
}

fn focus(e: Editor&, view: i64) {
    if view == e.tree.focus || !tui::is_view(e.tree, view) { return; }
    normal_mode(e, false);
    save_view(e);
    activate(e, view, e.tree.nodes[view].doc);
    mark_focused(e, e.doc);
}

fn release(e: Editor&) {
    hx::invalidate_lines();
    for &list in e.jumps { clear_jumps(list); }
    for &d in e.docs { release_text(d); }
    for &s in e.views { release_state(s); }
    reg::clear(e.registers, -1);
}

// Forget what was derived from the text and language of the document.
fn refresh(e: Editor&, replayed: i64 = -1) {
    if replayed < 0 { advance_revision(e); }
    else { e.revision = replayed; }
    e.docs[e.doc].revision = e.revision;
    ts::bind_document(e.doc, e.revision);
    e.follow = true;
}

fn changed(e: Editor&, replayed: i64 = -1) {
    refresh(e, replayed);
    e.docs[e.doc].version++;
    e.docs[e.doc].modified_since_accessed = true;
    if e.config.save_after_delay { e.save_due = clock_ns()+e.config.save_timeout*1000000; }
}

// Growable arrays are independent in the sparse stack. A Range and an
// Edit each store four i64 fields. The history also retains a fifth word
// for every patch, plus a pair of words per step and snapshots of ranges.
fn selection_limit() -> i64 { unix::document_limit()/32 }

fn edit_budget(e: const Editor&, insert_only: bool) -> hx::EditBudget {
    let limit = unix::document_limit();
    let space = limit-e.reserved_bytes+e.docs[e.doc].reserved_bytes-hx::live.size;
    return hx::EditBudget {
        bytes: if insert_only { max(0, space) } else { limit },
        history: max(0, limit-e.history.data.len),
        edits: limit/32, selections: limit/32,
    };
}

fn edit_failure(e: Editor&, reason: hx::EditFailure) -> bool {
    if reason == hx::EditFailure.Selection { fail(e, "Too many selections for this build"); }
    else if reason == hx::EditFailure.Changes { fail(e, "Too many changes for this build"); }
    else if reason == hx::EditFailure.History { fail(e, "Edit exceeds the undo history size limit for this build"); }
    else { fail(e, "Edit exceeds the document size limit for this build"); }
    false
}

fn history_fits(e: const Editor&, t: const hx::Transaction&) -> bool {
    if t.edits.len == 0 { return true; }
    let limit = unix::document_limit();
    let before = if e.docs[e.doc].branch.pending { 0 } else { e.ranges.len };
    if t.edits.len > limit/40-e.history.patches.len || e.history.steps.len >= limit/16 ||
       (before > 0 && e.history.revisions.len >= limit/136) { return false; }
    let available = limit/32-e.history.ranges.len-before;
    let count = if t.selection.len > 0 { t.selection.len } else { e.ranges.len };
    if count <= available { return true; }
    if available < 1 { return false; }
    // A dense deletion can collapse many ranges to a single cursor.
    // Count that normalized result only when the upper bound is too big.
    var ranges: hx::Range[>..] = [];
    var primary = e.primary;
    if t.selection.len > 0 { ranges.append(t.selection); }
    else { ranges.append(e.ranges); hx::map_ranges(active_text(e), t, ranges[..]); }
    hx::normalize(ranges, primary);
    ranges.len <= available
}

fn apply(e: Editor&, t: hx::Transaction&) -> bool {
    if t.failure != hx::EditFailure.None { return edit_failure(e, t.failure); }
    if t.edits.len == 0 && t.selection.len == 0 { return true; }
    if !hx::prepare(t, hx::live.size) {
        fail(e, "Overlapping or invalid edits");
        return false;
    }
    let doc .= e.docs[e.doc];
    let old_size = hx::live.size;
    let size = old_size+t.offset;
    let growth = max(0, size-doc.reserved_bytes);
    if growth > unix::document_limit()-e.reserved_bytes { return edit_failure(e, hx::EditFailure.Document); }
    // Every recorded patch stores both the removed and inserted bytes.
    if e.history.data.len+2*t.data.len-t.offset > unix::document_limit() || !history_fits(e, t) {
        return edit_failure(e, hx::EditFailure.History);
    }
    e.reserved_bytes += growth;
    doc.reserved_bytes += growth;
    if t.edits.len == 0 {
        let old = hx::Replaced { "" };
        hx::select_after(old, t, e.ranges, e.primary);
        hx::ensure_invariants(hx::live, e.ranges, e.primary);
        return true;
    }
    let before = doc.revision;
    let focus = e.tree.focus;
    hx::record(e.history, doc.branch, hx::live, e.ranges, e.primary, t);
    var starts: i64[>..] = [];
    hx::replaced_starts(e.history, starts);
    let old = hx::Replaced { e.history.data, starts };
    map_view_positions(e.tree, e.views, e.doc, old, t, before);
    tui::map_annotations(e.doc, before, old, t);
    each_pane(e.views, focus, e.doc) { s => hx::map_ranges(old, t, stored_ranges(s)); };
    hx::select_after(old, t, e.ranges, e.primary);
    hx::finish_cancelled(e.history, doc.branch);
    changed(e);
    svc::record_change(t);
    hx::apply_text(hx::live, t);
    hx::ensure_invariants(hx::live, e.ranges, e.primary);
    hx::update_lines(hx::live, t, before, e.revision);
    ts::advance_document(before, e.revision, old_size, size, t.edits);
    tui::advance_wraps(t.edits[0].start, before, e.revision);
    tui::advance_annotations(e.doc, before, e.revision);
    finish_view_positions(e.tree, e.views, e.doc, e.revision);
    each_pane(e.views, focus, e.doc) { s => align_state(s); };
    true
}

fn travel(e: Editor&, delta: i64, chronological: bool = false, by_time: bool = false,
          require_all: bool = false) {
    if delta > 0 && e.docs[e.doc].branch.pending {
        message(e, "Already at newest change");
        return;
    }
    checkpoint(e);
    let first_revision = e.docs[e.doc].revision;
    var first = hx::live.size;
    var size = first;
    var current = first_revision;
    let focus = e.tree.focus;
    let moved, complete = hx::travel_steps(e.history, e.docs[e.doc].branch, hx::live, e.ranges, e.primary,
                                           delta, chronological, by_time) { t, starts, before =>
        if before {
            let old = hx::Replaced { e.history.data, starts };
            if t.edits.len > 0 { first = min(first, t.edits[0].start); }
            size = hx::live.size;
            map_view_positions(e.tree, e.views, e.doc, old, t, current);
            tui::map_annotations(e.doc, current, old, t);
            svc::record_change(t);
            each_pane(e.views, focus, e.doc) { s => hx::map_ranges(old, t, stored_ranges(s)); };
            each_jump(e.jumps, e.doc) { s => hx::map_ranges(old, t, stored_ranges(s)); };
        } else {
            // Keep one document event for the whole command, with the
            // correct index and anchors at every intermediate revision.
            let next = fresh_revision();
            hx::update_lines(hx::live, t, current, next);
            tui::advance_annotations(e.doc, current, next);
            ts::advance_document(current, next, size, hx::live.size, t.edits);
            current = next;
            each_pane(e.views, focus, e.doc) { s => align_state(s); };
            each_jump(e.jumps, e.doc) { s => align_state(s); };
        }
    };
    if !moved || (require_all && !complete) {
        message(e, if delta < 0 { "Already at oldest change" } else { "Already at newest change" });
        if !moved { return; }
    }
    changed(e, current);
    tui::advance_wraps(first, first_revision, current);
    finish_view_positions(e.tree, e.views, e.doc, current);
}

fn push_jump(e: Editor&) {
    checkpoint(e);
    let view = e.tree.focus;
    let _ = remember(e.jumps[view], view, e.doc, e.ranges, e.primary);
}

fn jump_to(e: Editor&, state: ViewState) {
    if !e.docs[state.doc].active { return; }
    if state.doc != e.doc { switch(e, state.doc, tui::Split.Replace, false); }
    e.ranges.clear();
    e.ranges.append(stored_ranges(state));
    e.primary = state.primary;
    let branch = e.docs[e.doc].branch;
    if branch.pending { hx::committed_ranges(e.history, branch.current, active_text(e), e.ranges); }
    normalize(e);
    e.follow = true;
}

fn jump(e: Editor&, delta: i64) -> bool {
    let view = e.tree.focus;
    let index = next_jump(e.jumps[view], delta, view, e.doc, e.ranges, e.primary);
    if index < 0 { return false; }
    let state = e.jumps[view].entries[index];
    jump_to(e, state);
    true
}
