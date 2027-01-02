// helix-term/src/commands/syntax.rs. The workspace picker uses the same
// ignore rules as the file picker, with a separate resumable directory walk.
namespace svc;

import lsp.diagnostics;
import loader.walk;
import core.syntax;
import core.syntax.tree_sitter;
import core.search.compiler;
import core.search.matcher;
import core.search.workspace;

var syntax_options = walk::Options { ignore: true, git_ignore: true, .. };
var syntax_smart_case = true;

fn syntax_settings(settings: const editor::Config&) {
    syntax_options = walk::options(settings, false);
    syntax_options.all_files = true;
    syntax_smart_case = settings.smart_case;
}

let TAG_KINDS: const u8[:][11] = [
    "class", "constant", "enum", "field", "function", "interface",
    "macro", "module", "section", "struct", "type",
];

struct Tag {
    kind: i64, start: i64, end: i64, name: i64, past: i64,
}

struct IndexedTag { tag: Tag, row: i64, last_row: i64 }

var tag_pattern = hxre::Program {};
var tag_machine = hxre::Machine {};
var tag_file_pattern = hxre::Program {};
var tag_file_machine = hxre::Machine {};

// Rust uses grep's smart-case matching to find candidate files. Within a
// file, the rope regex builder sets case_insensitive to the option itself,
// even if an uppercase query made the initial file filter case sensitive.
fn compile_tags(pattern: const u8[:]) -> bool {
    var err: u8[>..] = [];
    var names: u8[>..] = [];
    names.append(if syntax_smart_case { "(?i-m)" } else { "(?-m)" });
    names.append(pattern);
    hxre::compile(tag_pattern, names, false, false, err) &&
        hgrep::compile(tag_file_pattern, pattern, syntax_smart_case)
}

// Keep the surrounding text available for ^, $, \b, \A and \z. The range
// limits consumption to the capture, as regex_input_at_bytes does.
fn tag_match(text: const u8[:], first: i64, past: i64) -> bool {
    var it = hxre::Iter { at: first, .. };
    let hit = hxre::next_match(tag_pattern, tag_machine, text, it, past, false);
    hit.start >= 0
}

fn tag_range(matches: const ts::Capture[:], first: i64, past: i64, out: Tag[>..]&) {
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
        // A definition spanning several query windows belongs to the one
        // containing its start byte.
        if t.kind < 0 || t.start < first || t.start >= past { continue; }
        if t.name < 0 { t.name = t.start; t.past = t.end; }
        if out.len >= unix::document_limit() / 64 { return; }
        out.push(t);
    }
}

fn collect_tags(language: const u8[:], text: const u8[:], out: Tag[>..]&) {
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    if !ts::layers(language, text, 0, text.len, -1, layers, spans) { return; }
    var matches: ts::Capture[>..] = [];
    let window = max(4096, min(2 * 1024 * 1024, unix::document_limit() / 256));
    for layer in layers {
        var first = layer.start;
        while first < layer.end && !ts::cancelled() {
            let past = min(first + window, layer.end);
            matches.clear();
            if !ts::layer_query(layer, spans, text, ts::Kind.Tags, first, past, -1, matches) { break; }
            tag_range(matches, first, past, out);
            first = past;
        }
    }
}

fn index_tags(text: const u8[:], language: const u8[:], indexed: IndexedTag[>..]&) {
    var tags: Tag[>..] = [];
    collect_tags(language, text, tags);
    if tags.len == 0 || ts::cancelled() { return; }
    var offsets: i64[>..] = [];
    lsp::index_document(text, offsets);
    let doc = lsp::Document { text, offsets, lsp::OffsetEncoding.Utf8 };
    for t, i in tags {
        if i % 512 == 0 && ts::cancelled() { return; }
        if t.name < 0 || t.past > text.len || t.past < t.name ||
           t.start < 0 || t.end > text.len || t.end < t.start { continue; }
        let row = lsp::pos_to_lsp_pos(doc, t.start).line;
        let last = lsp::pos_to_lsp_pos(doc, t.end).line;
        indexed.push(IndexedTag { t, row, last });
    }
}
