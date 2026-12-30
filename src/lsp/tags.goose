// helix-term/src/commands/syntax.rs. The workspace picker uses the same
// ignore rules as the file picker, with a separate resumable directory walk.
namespace svc;

import lsp.diagnostics;
import loader.walk;
import core.structure;
import core.syntax;
import core.syntax.tree_sitter;
import core.search.compiler;
import core.search.matcher;

var syntax_options = walk::Options { ignore: true, git_ignore: true, .. };
var syntax_smart_case = true;

fn syntax_settings(settings: const editor::Config&) {
    syntax_options = walk::options(settings, false);
    syntax_smart_case = settings.smart_case;
}

let TAG_KINDS: const u8[:][11] = [
    "class", "constant", "enum", "field", "function", "interface",
    "macro", "module", "section", "struct", "type",
];

struct Tag {
    kind: i64, start: i64, end: i64, name: i64, past: i64,
}

fn native_tags(language: const u8[:], text: const u8[:], out: Tag[>..]&) -> bool {
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    if !ts::layers(language, text, 0, text.len, -1, layers, spans) { return false; }
    var available = false;
    var matches: ts::Capture[>..] = [];
    for layer in layers {
        matches.clear();
        if !ts::layer_query(layer, spans, text, "tags", 0, text.len, -1, matches) { continue; }
        available = true;
        var i = 0;
        while i < matches.len {
            let group = matches[i].group;
            var t = Tag { -1, 0, 0, -1, 0 };
            while i < matches.len && matches[i].group == group {
                let cap = matches[i];
                i++;
                if cap.name == "name" { t.name = cap.start; t.past = cap.end; }
                else if starts_with(cap.name, "definition.") {
                    for kind, j in TAG_KINDS {
                        if cap.name[11..] != kind { continue; }
                        t.kind = j;
                        t.start = cap.start;
                        t.end = cap.end;
                        break;
                    }
                }
            }
            if t.kind < 0 { continue; }
            if t.name < 0 { t.name = t.start; t.past = t.end; }
            out.push(t);
        }
    }
    available
}

fn collect_tags(language: const u8[:], text: const u8[:], out: Tag[>..]&) {
    if native_tags(language, text, out) { return; }
    // A build without an installed grammar can still use the structural
    // scanner. Never parse an inactive file with the focused file's grammar.
    let previous = ts::active;
    ts::activate(language);
    defer { ts::activate(previous); }
    var symbols: hx::Symbol[>..] = [];
    hx::syntax_symbols(text, symbols);
    for s in symbols {
        let kind = if s.kind == 'f' { 4 } else if s.kind == 't' { 10 } else { 1 };
        out.push(Tag { kind, s.start, s.end, s.name_start, s.name_end });
    }
}

struct TagRow {
    kind: i64, name: SavedSpan, path: SavedSpan, start: i64, end: i64, row: i64, last_row: i64,
}

root struct TagScan {
    running: bool = false,
    workspace: u8[>..] = [],
    rows: TagRow[>..] = [],
    data: u8[>..] = [],
    files: u8[>..] = [],
    document: i64 = -1,
    pos: i64 = 0, done: bool = false,
    publish_at: i64 = 0, published: i64 = -1,
}

var scan = TagScan {};
var tag_walk = walk::Walker {};
var tag_patterns = glob::Set {};
var tag_rules: walk::Rule[>..] = [];
var tag_pattern = hxre::Program {};
var tag_machine = hxre::Machine {};

fn stop_tags() {
    scan.running = false;
    scan.workspace.clear();
    scan.rows.clear();
    scan.data.clear();
    scan.files.clear();
    scan.document = -1;
    scan.pos = 0;
    scan.done = false;
    scan.publish_at = 0;
    scan.published = -1;
    tag_walk.stack.clear();
    tag_walk.names.clear();
    tag_walk.full.clear();
    tag_walk.base.clear();
    tag_walk.files_only.clear();
    tag_rules.clear();
    glob::restore(tag_patterns, glob::Mark { code: 0, intervals: 0, bytes: 0 });
}

fn keep_tag_bytes(text: const u8[:]) -> SavedSpan {
    let a = scan.data.len;
    scan.data.append(text);
    SavedSpan { a, scan.data.len }
}

fn tag_match(text: const u8[:]) -> bool {
    var it = hxre::Iter {};
    let hit = hxre::next_match(tag_pattern, tag_machine, text, it, text.len, false);
    hit.start >= 0
}

fn scan_tags(file: const u8[:], text: const u8[:], language: const u8[:], workspace: bool) {
    var tags: Tag[>..] = [];
    collect_tags(language, text, tags);
    if tags.len == 0 { return; }
    var offsets: i64[>..] = [];
    lsp::index_document(text, offsets);
    let doc = lsp::Document { text, offsets, lsp::OffsetEncoding.Utf8 };
    let saved = keep_tag_bytes(file);
    for t in tags {
        if t.name < 0 || t.past > text.len || t.past < t.name ||
           t.start < 0 || t.end > text.len || t.end < t.start { continue; }
        let name = text[t.name..t.past];
        if workspace && !tag_match(name) { continue; }
        let row = lsp::pos_to_lsp_pos(doc, t.start).line;
        let last = lsp::pos_to_lsp_pos(doc, t.end).line;
        let label = keep_tag_bytes(name);
        scan.rows.push(TagRow { t.kind, label, saved, t.start, t.end, row, last });
    }
}

fn tag_menu(workspace: bool, refresh: bool) {
    begin_menu(if workspace { "Syntax workspace symbols" } else { "Syntax symbols" }, buffer.version);
    result.dynamic_symbols = workspace;
    result.refresh_menu = refresh;
    result.preview = true;
    menu.dynamic_symbols = workspace;
    menu.syntax_search = workspace;
    for row in scan.rows {
        let kind = TAG_KINDS[row.kind];
        let name = scan.data[row.name.a..row.name.b];
        let file = scan.data[row.path.a..row.path.b];
        let item = Item { kind: ItemKind.Symbol, start: row.start, end: row.end,
                          row: row.row, last_row: row.last_row, .. };
        if workspace {
            let relative = if file.len == 0 { "[scratch]" } else if file == scan.workspace { "" }
                           else { path::relative(file, scan.workspace) };
            add_row([kind, name, relative], item, file);
        } else { add_row([kind, name], item); }
    }
    if menu.items.len == 0 { result.empty_menu = true; }
    scan.published = scan.rows.len;
    scan.publish_at = rpc::now() + 100;
}

fn start_tags(pattern: const u8[:]) {
    stop_tags();
    if pattern.len < 3 { tag_menu(true, true); return; }
    var err: u8[>..] = [];
    if !hxre::compile(tag_pattern, pattern, syntax_smart_case, false, err) {
        status("Failed to compile regex", event::Severity.Error);
        tag_menu(true, true);
        return;
    }
    // find_workspace_in starts at the file itself. With no marker, only
    // open documents participate and the active file has an empty path.
    let base = if buffer.path.len > 0 { buffer.path[..] } else { buffer.cwd[..] };
    path::workspace(base, scan.workspace);
    var rules = walk::Rules { patterns: tag_patterns, list: tag_rules, options: syntax_options };
    scan.done = scan.workspace == buffer.path || !walk::begin(tag_walk, rules, scan.workspace, err);
    if err.len > 0 { status(err, event::Severity.Error); }
    scan.running = true;
}

fn scan_tag_file(name: const u8[:]) {
    if name.len == 0 { return; }
    var full: u8[>..] = [];
    path::join(scan.workspace, name, full);
    if full == buffer.path || document_index(full) >= 0 { return; }
    let meta = path::metadata(full);
    if !path::regular(meta) || meta.size > 1024 * 1024 { return; }
    var text: u8[>..] = [];
    if !read_target(full, text) || find(text, "\x00") >= 0 || !tag_match(text) { return; }
    let id = syntax::detect(full, text);
    if id < 0 { return; }
    var language: u8[>..] = [];
    language.append(syntax::language_name(id));
    scan_tags(full, text, language, true);
}

fn advance_tags() {
    let until = clock_ns() + 4000000;
    while clock_ns() < until {
        if scan.document == -1 {
            scan_tags(buffer.path, buffer.text, buffer.language, true);
            scan.document++;
        } else if scan.document < documents.len {
            let i = scan.document;
            scan.document++;
            if i == foreground || documents[i].version < 0 { continue; }
            let doc = documents[i];
            scan_tags(stored(doc.file), stored(doc.text), stored(doc.language), true);
        } else if scan.pos < scan.files.len {
            var end = scan.pos;
            while end < scan.files.len && scan.files[end] != '\n' { end++; }
            scan_tag_file(scan.files[scan.pos..end]);
            scan.pos = end + 1;
        } else if scan.done {
            if scan.rows.len != scan.published { tag_menu(true, true); }
            stop_tags();
            return;
        } else {
            scan.files.clear();
            scan.pos = 0;
            var rules = walk::Rules { patterns: tag_patterns, list: tag_rules, options: syntax_options };
            scan.done = !walk::advance(tag_walk, rules, scan.files, min(until, clock_ns() + 1000000));
        }
    }
    if scan.rows.len != scan.published && rpc::now() >= scan.publish_at { tag_menu(true, true); }
}
