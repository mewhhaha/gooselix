import tree_sitter.query_cache;
import tree_sitter.worker;
import os;
import core.syntax;
import core.history;
import core.transaction;
import view.editor;
import view.register;
import term.settings;
import core.syntax.transport;
import core.syntax.highlighter;
import core.syntax.layer_map;
import core.syntax.highlight_events;
import core.syntax.tree_sitter;
import core.object;
import core.selection;
import term.ui.editor;
import platform.process;

fn request_nodes(text: const u8[:], past: i64, revision: i64 = -1) -> bool {
    let source = ts::Source { language: syntax::language_id("python"), text: text, revision: revision, .. };
    ts::request(source, ts::Ask.Nodes { first: 0, past: past })
}

fn ranged(text: const u8[:], ranges: const ts::Span[:], first: i64, out: ts::Capture[>..]&) -> bool {
    let source = ts::Source { language: syntax::language_id("javascript"), text: text, ranges: ranges, .. };
    ts::captures_of(source, ts::Kind.Highlights, first, text.len, out)
}

fn scope_count(text: const u8[:], marks: const ts::Mark[:], scope: const u8[:],
               word: const u8[:]) -> i64 {
    var count = 0;
    for &m in marks {
        if m.name == scope && text[m.start..m.end] == word { count += 1; }
    }
    count
}

fn fixture(language: const u8[:], text: const u8[:], root: const u8[:],
           function: const u8[:], name: const u8[:], param: const u8[:]) {
    ts::activate(language);
    let nodes = ts::nodes(text);
    assert(nodes.len > 8 && nodes[0].kind == root && nodes[0].parent == -1);
    var named = false;
    var anonymous = false;
    for &node, i in nodes {
        assert(node.start >= 0 && node.end <= text.len && node.end >= node.start);
        if i > 0 {
            assert(node.parent >= 0 && node.parent < i);
            assert(nodes[node.parent].start <= node.start && nodes[node.parent].end >= node.end);
        }
        if node.field == "name" && text[node.start..node.end] == name { named = true; }
        if !node.named { anonymous = true; }
        assert(node.kind != "raw_text");
    }
    assert(named && anonymous);
    var marks: ts::Mark[>..] = [];
    assert(ts::highlights(language, text, 0, text.len, -1, 4, marks));
    assert(scope_count(text, marks, "function", name) == 1);
    assert(scope_count(text, marks, "variable.parameter", param) >= 2);
    let enclosing = if language == "html" { "rainbow.1" } else { "rainbow.0" };
    assert(scope_count(text, marks, enclosing, "(") >= 1);
    // The function of the HTML page belongs to an embedded language.
    var seen = language == "html";
    for c in ts::captures(text, ts::Kind.Textobjects) {
        if c.name == "function.around" { assert(text[c.start..c.end] == function); seen = true; }
    }
    assert(seen);
    for kind in [ts::Kind.Highlights, ts::Kind.Textobjects, ts::Kind.Locals, ts::Kind.Injections, ts::Kind.Indents, ts::Kind.Rainbows, ts::Kind.Tags] {
        let cs = ts::captures(text, kind);
        if ts::last_error.len > 0 { print(language, "/", ts::kind_name(kind), " ", ts::last_error); }
        assert(ts::last_error.len == 0);
        var group = -1;
        for &c in cs {
            assert(c.start <= c.end && c.end <= text.len && c.group >= group);
            group = c.group;
        }
    }
}

// The outer <div> keeps tag patterns open across the list. Rejected
// predicates must release their match slots before the next anchor.
fn match_slots() {
    var html: u8[>..] = [];
    html.append("<div>");
    for i in 12 {
        format(html, "<a href=\"/\" a=\"b\" class=\"i\" data-id=\"item\" id=\"a", i, "\">some text</a>\n");
    }
    html.append("<a href=\"x\">Link text</a></div>");
    var marks: ts::Mark[>..] = [];
    assert(ts::highlights("html", html, 0, html.len, 93101, 0, marks));
    assert(scope_count(html, marks, "markup.link.label", "some text") == 12);
    assert(scope_count(html, marks, "markup.link.label", "Link text") == 1);

    // Rebuild an attribute across the gap in the incremental source.
    let before = "<a hrXef=\"link\">text</a>";
    let after = "<a href=\"link\">text</a>";
    marks.clear();
    assert(ts::highlights("html", before, 0, before.len, 93102, 0, marks));
    assert(scope_count(before, marks, "markup.link.url", "link") == 0);
    ts::advance_document(93102, 93103, before.len, after.len, 5, after.len-5);
    marks.clear();
    assert(ts::highlights("html", after, 0, after.len, 93103, 0, marks));
    assert(scope_count(after, marks, "markup.link.url", "link") == 1);
}

fn incremental() {
    ts::activate("python");
    let samples = [
        "def test_a(a):\n    return a",
        "def test_b(b):\n    return b",
        "def test_猫(猫):\n    return 猫",
        "\n\ndef helper(y):\n    return y + 1\n",
        "def broken(\n",
        "",
    ];
    for text, i in samples {
        var seen = false;
        for c in ts::captures(text, ts::Kind.Textobjects) { if c.name == "test.around" { seen = true; } }
        assert(seen == (i < 3));
        var marks: ts::Mark[>..] = [];
        assert(ts::highlights("python", text, 0, text.len, i, 0, marks));
        if i == 2 { assert(scope_count(text, marks, "variable.parameter", "猫") == 2); }
        let count = marks.len;
        marks.clear();
        assert(ts::highlights("python", text, 0, text.len, i, 0, marks) && marks.len == count);
    }
    // A real multi-range parse, excluding a non-JavaScript interpolation.
    let mixed = "let a = 1; *!@!#* let b = 2;";
    var ranges: ts::Span[>..] = [
        ts::Span { start: 0, end: 10, .. },
        ts::Span { start: 18, end: mixed.len, .. },
    ];
    var filtered: ts::Capture[>..] = [];
    assert(ranged(mixed, ranges, 0, filtered));
    var identifiers = 0;
    for c in filtered {
        assert(c.end <= 10 || c.start >= 18);
        if c.name == "variable" { identifiers += 1; }
    }
    assert(identifiers == 2);
    // Equal source bytes can denote a different syntax tree after an
    // included range changes. Compare each incremental parse with the
    // identifiers that are actually inside the active ranges.
    for pass in 4 {
        let selected = if pass == 1 { ranges[1..] } else if pass == 2 { ranges[..] } else { ranges[..1] };
        filtered.clear();
        assert(ranged(mixed, selected, 0, filtered));
        identifiers = 0;
        for &c in filtered {
            if c.name != "variable" { continue; }
            assert((c.start < 10 && pass != 1) || (c.start >= 18 && (pass == 1 || pass == 2)));
            identifiers += 1;
        }
        assert(identifiers == selected.len);
    }
}

fn rendering() {
    var f = tui::Frame {};
    var opts = tui::Options { revision: 55, .. };
    opts.language = syntax::language_id("python");
    var cache = tui::LineCache {};
    let text = "def product(x):\n    return x * x\n";
    for _ in 2 {
        tui::begin_frame(f, 50, 5, "default");
        tui::highlight_document(f, "example.py", text, 0, text.len, cache, opts);
        assert(f.native_cache.entries[0].revision == opts.revision && f.native_cache.entries[0].first == 0);
        var function = false;
        for span in f.syntax_spans {
            if span.start == 4 && span.end == 11 {
                assert(span.style == tui::get_style(f.theme, "function"));
                function = true;
            }
        }
        assert(function);
    }
    tui::begin_frame(f, 50, 5, "base16_default");
    assert(f.native_cache.entries[0].revision < 0);
}

fn highlight_precedence() {
    var marks: ts::Mark[>..] = [];
    let rust = "fn f() { let response = json!({\"a\": 1, \"other\":false}); }\n";
    assert(ts::highlights("rust", rust, 0, rust.len, -1, 0, marks));
    for field in ["\"a\"", "\"other\""] {
        assert(scope_count(rust, marks, "variable.other.member", field) == 1);
        assert(scope_count(rust, marks, "string", field) == 0);
    }
    marks.clear();
    let source = "interface T { foo(x: string): void; }\n";
    assert(ts::highlights("typescript", source, 0, source.len, -1, 0, marks));
    assert(scope_count(source, marks, "keyword.operator", "void") == 1);
    assert(scope_count(source, marks, "type.builtin", "void") == 0);
}

// Go inserts invisible terminators. A byte seek into one of these
// gaps can fail while many later siblings still overlap the request.
fn hidden_terminators() {
    var text: u8[>..] = [];
    text.append("package main\n\nimport (\n\t\"fmt\"\n\t\"strings\"\n)\n\n");
    for _ in 12 { text.append("type Point struct {\n\tX int\n\tY int\n}\n\n"); }
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    var nodes: ts::Node[>..] = [];
    var window: ts::Node[>..] = [];
    assert(ts::layers("go", text, 0, text.len, 2450, layers, spans));
    assert(ts::layer_nodes(layers[0], spans, text, nodes, 0, text.len, 2450));
    for first in text.len {
        let past = min(text.len, first+64);
        window.clear();
        assert(ts::layer_nodes(layers[0], spans, text, window, first, past, 2450));
        var n = 0;
        for &node in nodes {
            if node.start >= past || node.end <= first { continue; }
            while n < window.len && window[n].end <= first { n += 1; }
            assert(n < window.len);
            assert(window[n].kind == node.kind && window[n].start == node.start && window[n].end == node.end);
            n += 1;
        }
    }
}

// A combined markdown-rustdoc injection crosses a gap at each line
// prefix. Keep the two host captures distinct so a theme can style
// regular comments and documentation independently.
fn documentation_scopes() {
    let source = "/// ```rust\n/// let n = 1;\n/// ```\n";
    var query = ts::HighlightQuery {};
    assert(ts::highlight_query(query, "rust", source, 0, source.len, 7901));
    for &m, i in query.marks { query.scopes.push(if starts_with(m.name, "_") { -1 } else { i }); }
    ts::highlights_at(query, find(source, "let"));
    let expected = ["comment.line", "comment.line.documentation", "markup.raw.block", "keyword.storage"];
    assert(query.active.len == expected.len);
    for id, i in query.active { assert(query.marks[id].name == expected[i]); }
}

fn additional_languages() {
    documentation_scopes();
    hidden_terminators();
    combined_layers();
    indexed_combined();
    cached_queries();
    layers_in_parts();
    highlight_precedence();
    many_languages();
    for language in ["typescript", "tsx", "markdown", "markdown.inline", "css", "json",
                     "go", "bash", "toml", "yaml", "lua"] {
        ts::activate(language);
        let text = "a = 1";
        assert(ts::nodes(text).len > 0);
        for kind in [ts::Kind.Highlights, ts::Kind.Textobjects, ts::Kind.Locals, ts::Kind.Injections, ts::Kind.Indents, ts::Kind.Rainbows, ts::Kind.Tags] {
            let _ = ts::captures(text, kind);
            if ts::last_error.len > 0 { print(language, "/", ts::kind_name(kind), " ", ts::last_error); }
            assert(ts::last_error.len == 0);
        }
    }
    let markdown = "# **Code**\n\n~~~python\ndef f(a):\n    return a\n~~~\n";
    var marks: ts::Mark[>..] = [];
    assert(ts::highlights("markdown", markdown, 0, markdown.len, -1, 0, marks));
    assert(scope_count(markdown, marks, "function", "f") == 1);
    var fenced: ts::Layer[>..] = [];
    var pieces: ts::Span[>..] = [];
    assert(ts::layers("markdown", markdown, 0, markdown.len, -1, fenced, pieces));
    var python = false;
    for layer in fenced {
        if layer.language != syntax::language_id("python") { continue; }
        assert(layer.past == layer.first+1);
        let source = pieces[layer.first];
        assert(trim(markdown[source.start..source.end]) == "def f(a):\n    return a");
        python = true;
    }
    assert(python);
}

// Reuse a parsed child for different requests. The query cursor and the
// branch cursor both take absolute bytes, while the reply is slice-relative.
fn injection_coordinates() {
    var text: u8[>..] = [];
    for _ in 420 { text.append("<p>😺</p>\r\n"); }
    text.append(" <script>x()</script>  <script>function adder(a){ return a+2; }</script>");
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    let at = find(text, "adder");
    assert(ts::layers("html", text, 0, text.len, 53010, layers, spans));
    assert(layers.len == 3);
    let layer = layers[2];
    assert(layer.language == syntax::language_id("javascript") && layer.start == at-9);
    var branch: ts::Node[>..] = [];
    assert(ts::layer_branch(layer, spans, text, branch, at, 53010));
    var name = false;
    for &node in branch {
        if node.start == at && node.end == at+5 && node.kind == "identifier" { name = true; }
        assert(node.start >= layer.start && node.end <= layer.end);
    }
    assert(name);
    var marks: ts::Mark[>..] = [];
    assert(ts::highlight_stack(layers, spans, text, at, at+5, 53010, 0, marks));
    assert(scope_count(text, marks, "function", "adder") == 1);
}

// Transfer a document larger than the query/reply budget. Limit the
// included range to one function so a slow machine can also parse it
// under the normal deadline. Test a separate absolute-offset injection.
fn large_source() {
    ts::shutdown();
    let offset = ts::MAX_PAYLOAD+1024;
    let code = "function sample(x) { return x; }";
    if ts::source_limit() < offset+code.len { return; }
    var text: u8[>..] = [];
    text.resize(offset, ' ');
    text.append(code);
    let spans = [ts::Span { start: offset, end: text.len, .. }];
    var captures: ts::Capture[>..] = [];
    assert(ranged(text, spans, offset, captures));
    var found = 0;
    for &c in captures {
        assert(c.start >= offset && c.end <= text.len);
        if c.name == "function" && text[c.start..c.end] == "sample" { found += 1; }
    }
    assert(found == 1);
    var injected: ts::Capture[>..] = [];
    let source = ts::Source { language: syntax::language_id("javascript"), text: code, base: offset,
                              ranges: spans, injected: true, .. };
    assert(ts::captures_of(source, ts::Kind.Highlights, 0, code.len, injected));
    assert(captures == injected);
    ts::shutdown();
}

// In a small build this 200 KiB file fits in the document and wire
// buffers, but its full tree and its highlight list both exceed the
// decoded record budget. Narrower queries must still work on the tree.
// Escapes take the least memory in the parser.
fn decoded_limits() {
    var text: u8[>..] = [];
    text.append("a = 1 + '");
    for _ in 100000 { text.append("\\n"); }
    text.append("'\n");
    ts::activate("python");
    ts::bind_document(21, 341);
    var nodes: ts::Node[>..] = [];
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    assert(ts::layers("python", text, 0, 20, 341, layers, spans));
    assert(!ts::layer_nodes(layers[0], spans, text, nodes, 0, text.len, 341));
    assert(nodes.len == 0 && ts::last_error.len == 0);
    assert(ts::layer_branch(layers[0], spans, text, nodes, 12, 341));
    assert(nodes.len > 0 && nodes.len < 256);
    var caps: ts::Capture[>..] = [];
    assert(ts::query("python", text, ts::Kind.Highlights, 0, 16, caps, 341));
    let before = caps.len;
    assert(before > 0 && before < 32);
    assert(!ts::query("python", text, ts::Kind.Highlights, 0, text.len, caps, 341));
    assert(caps.len == before && ts::last_error.len == 0);
    assert(ts::query("python", text, ts::Kind.Highlights, 0, 16, caps, 341));
    assert(caps.len == before*2);
    var marks: ts::Mark[>..] = [];
    assert(ts::highlights("python", text, 0, 16, 341, 3, marks));
    assert(scope_count(text, marks, "constant.numeric.integer", "1") == 1);
    ts::shutdown();
    print("Tree-sitter record limits passed");
}

// One result per language/kind pair, preserving all whitespace and NULs.
fn query_bytes() {
    var data: u8[>..] = [];
    read_stdin(data);
    var out: u8[>..] = [];
    for line in split(data, '\n') {
        if line.len == 0 { continue; }
        let language, kind, ok = split_once(line, '\t');
        assert(ok);
        var source: u8[>..] = [];
        for known in ts::KINDS {
            if ts::kind_name(known) == kind { let _ = ts::read_query(language, known, source); }
        }
        ts::put_u32(out, source.len);
        out.append(source);
    }
    write_stdout(out);
}

fn main() {
    var mode: u8[>..] = [];
    if arg_count() >= 2 { arg(1, mode); }
    if mode == "queries" { query_bytes(); return; }
    bounded_ranges();
    scope_precedence();
    injection_precedence();
    interpreter_markers();
    var source: u8[>..] = [];
    assert(ts::read_query("javascript", ts::Kind.Highlights, source));
    assert(source.len > 2000 && find(source, "@keyword.function") >= 0);
    for name in ["", "../rust", "./rust", "usr/rust", "rust/..", ".", "..", "ru\0st"] {
        assert(!ts::query_directory(name) && !ts::read_query(name, ts::Kind.Highlights, source));
    }
    assert(ts::query_directory("Rust 🦀"));
    var name: u8[>..] = [];
    name.resize(255, 'x');
    assert(ts::query_directory(name));
    name.push('x');
    assert(!ts::query_directory(name));
    ts::activate("unknown");
    assert(ts::nodes("hello").len == 0);
    if arg_count() < 2 { print("Tree-sitter query tests passed"); return; }
    if mode == "limits" { decoded_limits(); return; }
    let macros = "macro_rules! current { ($editor:expr) => {{ let view = $crate::view_mut!($editor); }}; }";
    var macro_marks: ts::Mark[>..] = [];
    assert(ts::highlights("rust", macros, 0, macros.len, -1, 0, macro_marks));
    assert(scope_count(macros, macro_marks, "variable.parameter", "$editor") == 2);
    assert(scope_count(macros, macro_marks, "variable", "editor") == 0);
    let rust = "fn sum(x: i32) -> i32 { x + 1 }";
    let js = "function add(x, y) { return x + y; }";
    let python = "def test_sum(a, b):\n    return a + b";
    fixture("rust", rust, "source_file", rust, "sum", "x");
    fixture("javascript", js, "program", js, "add", "x");
    fixture("html", "<script>function add(x, y) { return x + y; }</script>", "document", js, "add", "x");
    fixture("python", python, "module", python, "test_sum", "a");
    rainbow_scopes();
    bracket_overlay();
    match_slots();
    many_injections();
    incremental();
    long_function();
    paged_locals();
    partial_nodes();
    branch_nodes();
    session_reset();
    source_changes();
    document_changes();
    parse_deadline();
    large_source();
    interrupted_parser();
    retained_document();
    early_colors();
    alternating_documents();
    format_injection();
    injection_coordinates();
    javascript_predicates();
    rendering();
    if arg_count() > 2 { additional_languages(); }
    ts::shutdown();
    print("Tree-sitter integration tests passed");
}

// A viewport starting inside an injected language still inherits every
// enclosing rainbow scope. Its palette can change without reparsing.
fn rainbow_scopes() {
    let html = "<div><script>function f() { let x = [1, (2)]; }</script></div>";
    let start = find(html, "[1");
    var marks: ts::Mark[>..] = [];
    for first in [0, start] {
        marks.clear();
        assert(ts::highlights("html", html, first, html.len, 1840, 6, marks));
        assert(scope_count(html, marks, "rainbow.3", "[") == 1);
        assert(scope_count(html, marks, "rainbow.4", "(") == 1);
        if first == 0 {
            assert(scope_count(html, marks, "rainbow.0", "<") == 1);
            assert(scope_count(html, marks, "rainbow.1", "<") == 1);
        }
        marks.clear();
        assert(ts::highlights("html", html, first, html.len, 1840, 3, marks));
        assert(scope_count(html, marks, "rainbow.0", "[") == 1);
        assert(scope_count(html, marks, "rainbow.1", "(") == 1);
    }
    let rust = "fn f() { if a < b && b > c { g((a,b)) } let flags = i | j; }";
    marks.clear();
    assert(ts::highlights("rust", rust, 0, rust.len, 1841, 6, marks));
    for &m in marks {
        if starts_with(m.name, "rainbow.") {
            let token = rust[m.start..m.end];
            assert(token != "<" && token != ">" && token != "|");
        }
    }
    let python = "def f(x: tuple[int, str] = (1,'a')):\n    return x[0]";
    marks.clear();
    assert(ts::highlights("python", python, 0, python.len, 1842, 6, marks));
    assert(scope_count(python, marks, "rainbow.0", "[") == 1);
    assert(scope_count(python, marks, "rainbow.1", "(") == 1);
}

fn bracket_overlay() {
    var f = tui::Frame {};
    tui::begin_frame(f, 70, 8, "default");
    tui::set_style(f.theme, "ui.cursor.match", tui::Style { fg: 0xabcdef, .. });
    let rust = "fn main() { let x = [\"]\", 2]; if x < y && y > z { } }";
    let opts = tui::Options { revision: 1850, .. };
    let open = find(rust, "[");
    let quote = open+1;
    let close = find(rust, "];");
    assert(tui::document_match(f, "sample.rs", rust, open, opts) == close);
    assert(tui::document_match(f, "sample.rs", rust, close, opts) == open);
    assert(tui::document_match(f, "sample.rs", rust, quote, opts) == quote+2);
    assert(tui::document_match(f, "sample.rs", rust, quote+1, opts) == -1);
    assert(tui::document_match(f, "sample.rs", rust, find(rust, "<"), opts) == -1);
    assert(tui::document_match(f, "sample.txt", rust, open, opts) == -1);
    let html = "<div><script>console.log(\"text [a]\")</script></div>";
    let start = find(html, "\"");
    let injected = tui::Options { revision: 1851, .. };
    assert(tui::document_match(f, "sample.html", html, start, injected) == start+9);
    assert(tui::document_match(f, "sample.html", html, find(html, "</div>"), injected) == -1);
    assert(tui::document_match(f, "sample.html", html, html.len, injected) == -1);
}

// A declaration on the first page can remain in scope several pages
// later, while a parameter in a completed sibling must never escape.
fn paged_locals() {
    var text: u8[>..] = [];
    text.append("import package\n");
    for _ in 1200 { text.append("def earlier(hidden):\n    return hidden\n"); }
    text.append("def current(outer):\n");
    for _ in 4700 { text.append("    pass # é\n"); }
    let previous = text.len;
    text.append("    return outer + package.value + hidden\n");
    let end = text.len;
    for _ in 2000 { text.append("    pass # é\n"); }
    let first = text.len;
    assert(first > 2*ts::PREFIX_PAGE);
    text.append("    return outer + package.value + hidden\n");
    let edge = first-4096-ts::PREFIX_PAGE;
    for i in 3 {
        var marks: ts::Mark[>..] = [];
        if i == 1 {
            let at = text.len;
            text.append(" ");
            ts::advance_document(2670, 2671, at, text.len, at, 0);
            let earlier = ts::matching_prefix(syntax::language_id("python"), text, edge, 2671, 4);
            // The earlier page did not save its source. Its declarations
            // are still valid across a tracked edit to the end of the file.
            assert(earlier >= 0 && ts::prefixes.entries[earlier].stored == 0);
        }
        if i == 2 {
            text[7] = 'P';
            ts::advance_document(2671, 2672, text.len, text.len, 7, text.len-8);
            assert(ts::matching_prefix(syntax::language_id("python"), text, edge, 2672, 4) == -1);
        }
        assert(ts::highlights("python", text, first, text.len, 2670+i, 0, marks));
        assert(scope_count(text, marks, "variable.parameter", "outer") == 1);
        assert(scope_count(text, marks, "variable.parameter", "hidden") == 0);
        assert(scope_count(text, marks, "namespace", "package") == (if i == 2 { 0 } else { 1 }));
        let slot = ts::matching_prefix(syntax::language_id("python"), text, first, 2670+i);
        assert(slot >= 0 && ts::prefixes.entries[slot].count == 2);
        assert(ts::prefixes.entries[slot].size == text.len);
        // Moving back and forward by more than the cache's local window
        // reuses the earlier checkpoint and keeps only open definitions.
        marks.clear();
        assert(ts::highlights("python", text, previous, end, 2670+i, 0, marks));
        assert(scope_count(text, marks, "variable.parameter", "outer") == 1);
        assert(scope_count(text, marks, "variable.parameter", "hidden") == 0);
        assert(scope_count(text, marks, "namespace", "package") == (if i == 2 { 0 } else { 1 }));
        let earlier = ts::matching_prefix(syntax::language_id("python"), text, previous, 2670+i);
        assert(earlier >= 0 && ts::prefixes.entries[earlier].count == 2);
        assert(ts::prefixes.entries.len <= ts::PREFIX_LIMIT && ts::prefix_bytes() <= ts::PREFIX_BYTES);
    }

    // When every visible reference is resolved in its own function,
    // a distant jump and the next edit need no whole-prefix local scan.
    text.clear();
    let function = "fn plus_one(x: i32) -> i32 { x + 1 }\n";
    for _ in 2100 { text.append(function); }
    for i in 2 {
        var marks: ts::Mark[>..] = [];
        let start = text.len-function.len;
        if i == 1 { text[text.len-4] = '2'; }
        assert(ts::highlights("rust", text, start, text.len, 2680+i, 0, marks));
        assert(scope_count(text, marks, "variable.parameter", "x") == 2);
        assert(ts::matching_prefix(syntax::language_id("rust"), text, start, 2680+i) < 0);
    }
}

fn long_function() {
    var text: u8[>..] = [];
    text.append("def compute(long_name):\n");
    for _ in 3000 { text.append("    pass\n"); }
    let first = text.len;
    for i in 5 {
        var marks: ts::Mark[>..] = [];
        text.pop_n(text.len-first);
        if i == 2 { text.append("other = long_name\n"); }
        else { format(text, "    return long_name + ", i, "\n"); }
        if i == 4 { text[12] = 'x'; }
        assert(ts::highlights("python", text, first, text.len, 111+i, 0, marks));
        let expected = if i == 2 || i == 4 { 0 } else { 1 };
        assert(scope_count(text, marks, "variable.parameter", "long_name") == expected);
        assert(ts::matching_prefix(syntax::language_id("python"), text, first, 111+i) >= 0 && ts::prefixes.source.len > 0);
    }
}

fn alternating_documents() {
    ts::shutdown();
    var handles = [-1, -1];
    for doc, i in [0, 1, 0, 1, 2, 3, 4, 0, 5, 6, 7, 8, 2, 0, 4] {
        let revision = 7000+i;
        ts::bind_document(doc, revision);
        assert(ts::document_for(revision) == doc);
        var source: u8[>..] = [];
        var name: u8[>..] = [];
        format(name, "param", doc);
        format(source, "def func", doc, "(", name, "):\n");
        for _ in 2200+doc { source.append("    pass\n"); }
        let first = source.len;
        format(source, "    return ", name, " + ", i, "\n");
        var marks: ts::Mark[>..] = [];
        assert(ts::highlights("python", source, first, source.len, revision, 0, marks));
        assert(scope_count(source, marks, "variable.parameter", name) == 1);
        let prefix = ts::matching_prefix(syntax::language_id("python"), source, first, revision);
        assert(prefix >= 0 && ts::prefixes.entries[prefix].revision == revision);
        assert(ts::prefixes.entries.len <= ts::PREFIX_LIMIT && ts::prefix_bytes() <= ts::PREFIX_BYTES);
        let parser = ts::parser_for("python", ts::DOCUMENT, revision);
        assert(parser >= 0 && ts::parsers[parser].revision == revision);
        if i < 2 { handles[doc] = ts::parsers[parser].handle; }
        if i == 2 || i == 3 {
            assert(handles[0] != handles[1] && ts::parsers[parser].handle == handles[doc]);
            assert(ts::prefixes.entries.len == 2);
        }
        var live = 0;
        for &p in ts::parsers { if p.handle > 0 { live += 1; } }
        assert(live <= ts::MAX_PARSERS);
    }
    assert(ts::prefixes.entries.len == ts::PREFIX_LIMIT);
    ts::invalidate();
    assert(ts::documents.len == 0);
}

fn javascript_predicates() {
    ts::activate("javascript");
    let text = "function f(console) { return console; }\nconsole.log(0);";
    var marks: ts::Mark[>..] = [];
    assert(ts::highlights("javascript", text, 0, text.len, 220, 0, marks));
    assert(scope_count(text, marks, "variable.parameter", "console") == 2);
    assert(scope_count(text, marks, "variable.builtin", "console") == 1);
}

fn scope_precedence() {
    var candidates: ts::Mark[>..] = [];
    // In the order of the captures: a wrapper comes before its child, or
    // after it when the query depends on a later sibling.
    ts::mark(candidates, 0, 1, "type.builtin", 91, 2);
    ts::mark(candidates, 0, 1, "keyword.operator", 6, 1);
    ts::mark(candidates, 2, 3, "variable.other.member", 1, 1);
    ts::mark(candidates, 2, 3, "variable", 0, 1);
    ts::mark(candidates, 2, 3, "namespace", 3, 2);
    ts::mark(candidates, 4, 5, "variable.other.member", 17, 2);
    ts::mark(candidates, 4, 5, "function", 21, 1);
    var out: ts::Mark[>..] = [];
    assert(ts::resolve_marks(candidates, ts::no_ranges, out));
    assert(out.len == 3 && out[0].name == "keyword.operator");
    assert(out[1].name == "namespace" && out[2].name == "function");

    let text = "x x x x x x x";
    let caps = [
        ts::Capture { start: 0, end: 1, name: "local.definition.function", group: 0, .. },
        ts::Capture { start: 2, end: 3, name: "local.reference", group: 1, .. },
        ts::Capture { start: 4, end: 9, name: "local.scope", group: 2, .. },
        ts::Capture { start: 4, end: 5, name: "local.definition.variable", group: 3, .. },
        ts::Capture { start: 6, end: 7, name: "local.reference", group: 4, .. },
        ts::Capture { start: 8, end: 9, name: "local.reference", group: 5, .. },
        ts::Capture { start: 8, end: 9, name: "_", group: 6, pattern: 1, .. },
        ts::Capture { start: 10, end: 11, name: "local.definition.type", group: 7, .. },
        ts::Capture { start: 12, end: 13, name: "local.reference", group: 8, .. },
    ];
    out.clear();
    var locals: ts::Span[>..] = [];
    assert(ts::references(text, caps, 0, text.len, out, locals));
    assert(out.len == 2 && out[0].start == 6 && out[0].name == "variable");
    assert(out[1].start == 12 && out[1].name == "type");
}

fn bounded_ranges() {
    var content: ts::Span[>..] = [];
    let index = ts::children.len;
    ts::children.push(ts::Span { start: 74, end: 74, named: true, .. });
    let cap = ts::Capture { start: 65, end: 83, group: 0,
                        child_first: index, child_end: index+1, .. };
    assert(ts::include_content(cap, content, 32));
    ts::children.pop_n(1);
    assert(content.len == 1 && content[0].start == 65 && content[0].end == 83);
    var ranges: ts::Span[>..] = [
        ts::Span { start: 0, end: 10, .. },
        ts::Span { start: 17, end: 25, .. },
        ts::Span { start: 2, end: 20, .. },
    ];
    let layer = ts::Layer { start: 0, end: 25, first: 0, past: 2, .. };
    assert(!ts::restrict_spans(layer, ranges, 2, 3) && ranges.len == 3);
    assert(ts::restrict_spans(layer, ranges, 2, 32));
    assert(ranges.len == 4 && ranges[2].start == 2 && ranges[2].end == 10);
    assert(ranges[3].start == 17 && ranges[3].end == 20);
    var out: ts::Mark[>..] = [];
    let m = ts::Mark { start: 5, end: 22, name: "string", pattern: 3, .. };
    assert(ts::include_mark(out, ranges[2..], m, ts::mark_limit()));
    assert(out.len == 2 && out[0].start == 5 && out[0].end == 10);
    assert(out[1].start == 17 && out[1].end == 20);
    assert(!ts::include_mark(out, ranges[2..], m, out.len));
    assert(out.len == 2);
    ts::mark(out, 5, 10, "outside", 1, 1);
    ts::mark(out, 3, 11, "outer", 2, 4);
    ts::mark(out, 5, 10, "inner", 2, 1);
    ts::mark(out, 3, 11, "alias", 1, 1);
    assert(ts::mark_before(out[3], out[5]));
    ts::merge_marks(out, 2);
    assert(out.len == 4 && out[0].name == "string" && out[1].name == "string");
    assert(out[2].name == "inner" && out[3].name == "alias");
}

fn combined_layers() {
    let source = "<div>\n\nsome text\n\n</div>\n";
    var layers: ts::Layer[>..] = [];
    var ranges: ts::Span[>..] = [];
    let left = find(source, "</div>");
    assert(ts::layers("markdown", source, left, source.len, 320, layers, ranges));
    var html = false;
    for layer in layers {
        if layer.language != syntax::language_id("html") { continue; }
        assert(layer.start == 0 && layer.end >= left+6 && layer.past-layer.first >= 2);
        assert(ranges[layer.first].end <= find(source, "some text"));
        var caps: ts::Capture[>..] = [];
        for _ in 2 {
            caps.clear();
            assert(ts::layer_query(layer, ranges, source, ts::Kind.Highlights, 0, source.len, 320, caps));
            assert(caps.len > 0 && layer.id >= 0);
            let parser = ts::parser_for("html", ts::INJECTION);
            assert(parser >= 0 && ts::parsers[parser].layer_id == layer.id);
        }
        html = true;
    }
    assert(html);
}

fn indexed_combined() {
    let text = "/// Before *doc*.\nfn first() {}\n/// After \x60code\x60.\nfn second() {}\n";
    let a = find(text, "Before");
    let b = find(text, "After");
    let gap = find(text, "fn first");
    var child = -1;
    for query, i in [a, b, gap, b, a, b] {
        var layers: ts::Layer[>..] = [];
        var spans: ts::Span[>..] = [];
        let rev = if i < 4 { 9082 } else { 9083 };
        if i == 5 { ts::invalidate(); }
        assert(ts::layers("rust", text, query, query+3, rev, layers, spans));
        if query == gap { assert(layers.len == 1); continue; }
        assert(layers.len > 1 && layers[1].language == syntax::language_id("markdown-rustdoc"));
        let layer = layers[1];
        assert(layer.past-layer.first == 2);
        assert(spans[layer.first].start <= a && spans[layer.past-1].end > b);
        if i == 1 || i == 3 { assert(layer.id == child); }
        else { assert(layer.id != child); }
        child = layer.id;
        var caps: ts::Capture[>..] = [];
        assert(ts::layer_query(layer, spans, text, ts::Kind.Highlights, query, query+3, rev, caps));
        let parser = ts::parser_for("markdown-rustdoc", ts::INJECTION);
        assert(parser >= 0 && ts::parsers[parser].layer_id == child);
    }
}

// A compiled query survives the way through a file, and a damaged one does not.
fn cached_queries() {
    for name in ["rust", "html"] {
        var file: u8[>..] = [];
        assert(ts::grammar_path(name, file) && language::load(tsworker::lang, file));
        for kind in [ts::Kind.Highlights, ts::Kind.Injections, ts::Kind.Textobjects] {
            var source: u8[>..] = [];
            assert(ts::read_query(name, kind, source));
            var compiled = query::QueryBuilder {};
            var restored = query::QueryBuilder {};
            let error, _ = query::compile(compiled, tsworker::lang, source);
            assert(error == 0 && compiled.steps.len > 0);
            var data: u8[>..] = [];
            var again: u8[>..] = [];
            query::encode(compiled, 7, data);
            assert(query::decode(restored, 7, data) && restored.steps[..] == compiled.steps[..]);
            query::encode(restored, 7, again);
            assert(again == data);
            assert(!query::decode(restored, 8, data) && !query::decode(restored, 7, data[..data.len-1]));
            data[data.len/2] = 255-data[data.len/2];
            assert(!query::decode(restored, 7, data));
        }
    }
}

// A frame gets the colors of its lines while the parser is busy with the rest
// of a long text. For lines between complete items they are the final ones.
fn early_colors() {
    let pieces = ["fn first(a: u8) -> u8 { let b = a + 1; b }\n", "struct Pair { left: i64, right: String }\n",
                  "impl Pair { fn sum(&self) -> i64 { self.left } }\n", "const LIMIT: usize = 12;\n",
                  "enum Kind { One, Two(u8) }\n", "fn text() -> &'static str { \"a\\n\" }\n\n"];
    var seed = 11;
    ts::interactive = true;
    for round in 4 {
        ts::shutdown();
        var text: u8[>..] = [];
        while text.len < 400000 { text.append(pieces[random(seed, pieces.len)]); }
        let revision = 77000+round;
        let first = hx::line_start(text, round*30000);
        let past = hx::line_start(text, first+3000);
        var marks: ts::Mark[>..] = [];
        var early: ts::Mark[>..] = [];
        for _ in 2000 {
            ts::begin_frame();
            ts::be_patient(revision, 1000000000, first, past);
            assert(!ts::highlights("rust", text, first, past, revision, 0, marks));
            ts::impatient();
            if ts::early_highlights(syntax::language_id("rust"), text, first, past, revision, early) { break; }
            sleep_ms(5);
        }
        assert(early.len > 300 && marks.len == 0 && !ts::frame.early_arrived);
        for _ in 100 { if ts::highlights("rust", text, first, past, revision, 0, marks) { break; } }
        assert(marks.len == early.len);
        for &mark, i in marks { assert(mark.start == early[i].start && mark.end == early[i].end && mark.name == early[i].name); }
    }
    ts::interactive = false;
}

// The layers that a part of a text needs are the same that touch it if all of
// the text is resolved together.
fn layers_in_parts() {
    let pieces = ["/// Doc *text* with \x60code\x60.\nfn f() { g(1); }\n", "// plain words\n",
                  "fn m() { println!(\"{x}\", vec![1, /* inner */ 2]); }\n", "outer!(inner!(some(\"a\")), /// odd\n b);\n",
                  "macro_rules! m { ($a:expr) => { /// doc\n $a }; }\n", "fn j() { json!({\"a\": [1, {}]}); }\n\n"];
    let fences = ["# Title *x*\n\n", "Text with \x60code\x60 and <b>html</b>.\n\n", "\x60\x60\x60rust\n/// doc *y*\nfn f() {}\n\x60\x60\x60\n\n",
                  "- item **b**\n  - [link](url)\n\n", "<div>\n\n<script>let x = 1;</script>\n\n</div>\n\n", "> quote _c_\n> more\n\n"];
    var seed = 7;
    for language, kind in ["rust", "markdown"] {
        for _ in 3 {
            var text: u8[>..] = [];
            for _ in 30 { text.append((if kind == 0 { pieces } else { fences })[random(seed, 6)]); }
            var all: ts::Layer[>..] = [];
            var all_spans: ts::Span[>..] = [];
            assert(ts::layers(language, text, 0, text.len, -1, all, all_spans));
            assert(all.len > 10);
            for _ in 20 {
                let first = random(seed, text.len);
                let past = min(text.len, first+1+random(seed, 200));
                var part: ts::Layer[>..] = [];
                var spans: ts::Span[>..] = [];
                assert(ts::layers(language, text, first, past, -1, part, spans));
                var expected = 0;
                for layer in all {
                    let wanted = all_spans[layer.first..layer.past];
                    if layer.parent < 0 || !ts::visible_content(wanted, first, past) { continue; }
                    expected += 1;
                    var found = false;
                    for other in part[1..] {
                        found = found || (other.language == layer.language && other.depth == layer.depth &&
                                          same_spans(spans[other.first..other.past], wanted));
                    }
                    assert(found);
                }
                assert(part.len == expected+1);
            }
        }
    }
}

fn same_spans(a: const ts::Span[:], b: const ts::Span[:]) -> bool {
    if a.len != b.len { return false; }
    for span, i in a { if span.start != b[i].start || span.end != b[i].end { return false; } }
    true
}

fn random(seed: i64&, limit: i64) -> i64 {
    seed = (seed*1103515245+12345)%2147483648;
    (seed >> 8)%limit
}

fn partial_nodes() {
    var text: u8[>..] = [];
    let line = "fn value(x: u32) -> u32 { x + 1 }\n";
    for _ in 3000 { text.append(line); }
    text.append("fn here() {\n    let x = value(7);\n    ");
    let pos = text.len;
    text.append("\n}\n");
    for _ in 3000 { text.append(line); }
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    var nodes: ts::Node[>..] = [];
    assert(ts::layers("rust", text, pos, pos+1, -1, layers, spans));
    assert(ts::layer_nodes(layers[0], spans, text, nodes, pos, pos+1));
    assert(nodes.len >= 6 && nodes.len < 50 && nodes[0].kind == "source_file");
    var previous = false;
    var following = false;
    for &node, i in nodes {
        if i > 0 { assert(node.parent >= 0 && node.parent < i); }
        if node.kind == ";" && node.end == pos-5 { previous = true; }
        if node.kind == "}" && node.start == pos+1 { following = true; }
    }
    assert(previous && following);
    for limit in [1, 2, 64, 0] {
        nodes.clear();
        assert(ts::layer_branch(layers[0], spans, text, nodes, pos, -1, limit));
        var n = 0;
        var last = -1;
        for &node, i in nodes {
            if node.parent == 0 { n += 1; last = i; }
            if i > 0 { assert(node.parent >= 0 && node.parent < i); }
        }
        assert(n == (if limit == 0 { 6001 } else { 2*limit+3 }));
        assert(nodes[1].start == 0 && nodes[last].end == text.len-1);
        assert(nodes[last].kind == "function_item");
    }
    for edge in [0, text.len] {
        nodes.clear();
        assert(ts::layer_nodes(layers[0], spans, text, nodes, edge, edge));
        assert(nodes.len >= 2 && nodes.len < 50);
    }
}

fn interpreter_markers() {
    // A quoted shebang selects a language on the first or second line.
    // An unknown interpreter takes precedence over the fixed property.
    for source, i in ["'#!/bin/bash\n'", "  #!/usr/bin/env python3", " \r\n#!/bin/env -S node",
                     "line\nline\n#!/bin/bash", "  #!/bin/unknown", "  #!", "plain"] {
        let expected = ["bash", "python", "javascript", "ruby", "", "ruby", "ruby"];
        let group = [
            ts::Capture { start: 0, end: source.len, name: "injection.shebang", group: 0, .. },
            ts::Capture { start: 0, end: source.len, name: "injection.content", group: 0, injection: syntax::language_id("ruby"), .. },
        ];
        var queue: ts::Candidate[>..] = [];
        ts::candidates(source, group, 0, queue);
        if expected[i].len == 0 { assert(queue.len == 0); }
        else { assert(queue.len == 1 && queue[0].language == syntax::language_id(expected[i])); }
    }
}

fn injection_precedence() {
    var layers: ts::Layer[>..] = [ts::Layer { language: syntax::language_id("rust"), start: 0, end: 30, .. }];
    var spans: ts::Span[>..] = [];
    let content = [
        ts::Capture { start: 1, end: 14, name: "injection.content", group: 0, pattern: 2,
                      injection: syntax::language_id("rust"), include_children: true, .. },
        ts::Capture { start: 3, end: 13, name: "injection.content", group: 1, pattern: 6,
                      injection: syntax::language_id("json"), include_children: true, .. },
        ts::Capture { start: 15, end: 17, name: "injection.content", group: 2, pattern: 8,
                      injection: syntax::language_id("html"), .. },
        ts::Capture { start: 19, end: 22, name: "injection.content", group: 2, pattern: 8,
                      injection: syntax::language_id("html"), .. },
        ts::Capture { start: 25, end: 29, name: "injection.content", group: 3, pattern: 8,
                      injection: syntax::language_id("html"), .. },
    ];
    assert(ts::add_children(0, "012345678901234567890123456789", content, layers, spans, 0, 30, ts::layer_limits()));
    assert(layers.len == 4 && layers[1].language == syntax::language_id("json"));
    assert(layers[2].start == 15 && layers[2].end == 22 && layers[2].past-layers[2].first == 2);
    assert(layers[3].start == 25 && layers[3].end == 29);
    // Capacity exhaustion must not retain the first half of a disjoint
    // layer or invalidate the preceding sibling's range.
    for limits in [ts::LayerLimits { layers: 2, spans: 9 }, ts::LayerLimits { layers: 8, spans: 2 }] {
        layers.pop_n(layers.len-1);
        spans.clear();
        assert(!ts::add_children(0, "012345678901234567890123456789", content, layers, spans, 0, 30, limits));
        assert(layers.len == 2 && spans.len == 1 && spans[0].start == 3 && spans[0].end == 13);
    }
    // A chain of aliases injecting each other at the same offsets must
    // terminate even though legitimate nesting has no fixed depth.
    let json = syntax::language_id("json");
    let rust = syntax::language_id("rust");
    layers.pop_n(1);
    spans.clear();
    for lang in [json, rust] {
        let same = [ts::Capture { start: 0, end: 30, name: "injection.content", group: 0,
                                  injection: lang, include_children: true, .. }];
        let parent = layers.len-1;
        assert(ts::add_children(parent, "012345678901234567890123456789", same, layers, spans, 0, 30, ts::layer_limits()));
    }
    assert(layers.len == 2 && spans.len == 1 && layers[1].language == json);
    var adjacent: ts::Span[>..] = [
        ts::Span { start: 0, end: 10, .. },
        ts::Span { start: 10, end: 20, .. },
        ts::Span { start: 20, end: 25, .. },
        ts::Span { start: 2, end: 23, .. },
    ];
    let layer = ts::Layer { start: 0, end: 25, first: 0, past: 3, .. };
    assert(ts::restrict_spans(layer, adjacent, 3, 4));
    assert(adjacent.len == 4 && adjacent[3].start == 2 && adjacent[3].end == 23);
}

fn many_injections() {
    var html: u8[>..] = [];
    let line = "<script>var x=2;</script>\n";
    for _ in 160 { html.append(line); }
    var marks: ts::Mark[>..] = [];
    assert(ts::highlights("html", html, 0, html.len, 53012, 0, marks));
    assert(scope_count(html, marks, "constant.numeric.float", "2") == 160);

    // Combined documentation causes the root candidates to be indexed.
    // Reusing that index must preserve macros past the first 128 children.
    var rust: u8[>..] = [];
    rust.append("/// many calls\nfn main() {\n");
    for _ in 160 { rust.append("go!(1);\n"); }
    rust.append("}\n");
    for _ in 2 {
        var stack: ts::Layer[>..] = [];
        var spans: ts::Span[>..] = [];
        assert(ts::layers("rust", rust, 0, rust.len, 53013, stack, spans));
        var calls = 0;
        for layer in stack {
            if layer.parent == 0 && layer.language == syntax::language_id("rust") { calls += 1; }
        }
        assert(calls == 160);
    }
}

fn format_injection() {
    let source = "fn f() { anyhow!(\"No debug adapter\"); Ok(json!(lsp::ApplyWorkspaceEditResponse { applied: true })) }";
    hx::map_layers(source, -1, syntax::language_id("rust"));
    let fields = find(source, "applied");
    let json_layer = hx::layer_at(source, fields, fields);
    let json = hx::layer_map.layers[json_layer];
    assert(json.language == syntax::language_id("json") && source[json.start..json.end] == "{ applied: true }");
    let message = find(source, "No debug");
    let format_layer = hx::layer_at(source, message, message);
    let format_args = hx::layer_map.layers[format_layer];
    assert(format_args.language == syntax::language_id("rust-format-args") && format_args.depth == 2);
    assert(hx::layer_map.layers[format_args.parent].language == syntax::language_id("rust-format-args-macro"));
}

fn branch_nodes() {
    let source = "fn sum(xs: &[i32]) -> i32 { let n = 5; xs.iter().take(n).sum() }";
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    var nodes: ts::Node[>..] = [];
    var branch: ts::Node[>..] = [];
    assert(ts::layers("rust", source, 0, source.len, 2440, layers, spans));
    assert(ts::layer_nodes(layers[0], spans, source, nodes, 0, source.len, 2440));
    for at in source.len+1 {
        branch.clear();
        assert(ts::layer_branch(layers[0], spans, source, branch, at, 2440));
        assert(branch[0].child_for_byte == (at < source.len));
        var n = 0;
        for &node in nodes {
            if node.parent >= 0 {
                let parent .= nodes[node.parent];
                if parent.start > at || (parent.end <= at && !(at == source.len && parent.end == at)) {
                    continue;
                }
            }
            assert(n < branch.len && node.kind == branch[n].kind && node.field == branch[n].field);
            assert(node.start == branch[n].start && node.end == branch[n].end);
            if node.parent >= 0 {
                let a .= nodes[node.parent];
                let b .= branch[branch[n].parent];
                assert(a.start == b.start && a.end == b.end && a.kind == b.kind);
            }
            n += 1;
        }
        assert(n == branch.len);
    }
}

// Compare the native tree's entire node stream with a separate parser
// given the latest full source after an empty tree.
fn compare_document(e: const editor::Editor&, edited: bool) {
    let source = editor::active_text(e);
    let revision = e.docs[e.doc].revision;
    ts::bind_document(e.doc, revision);
    let parser = ts::parser_for("python", ts::DOCUMENT, revision);
    assert(parser >= 0);
    if edited {
        var runs: ts::Run[>..] = [];
        let size = ts::parsers[parser].source_size;
        assert(ts::runs_between(ts::parsers[parser].revision, revision, size, source.len, runs));
        assert(runs[0].len+runs[runs.len-1].len > 20);
    }
    assert(request_nodes(source, source.len, revision));
    assert(ts::parsers[parser].source_size == source.len);
    assert(ts::unparsed.runs.len == 1 && ts::unparsed.runs[0].len == source.len);
    var nodes: u8[>..] = [];
    nodes.append(ts::reply);
    assert(request_nodes("", 0));
    assert(request_nodes(source, source.len));
    assert(nodes == ts::reply);
}

// Follow random transactions and rebuild the text from what stayed the same.
fn source_changes() {
    ts::invalidate();
    var random = rng { s: 20270201 };
    for round in 300 {
        var old: u8[>..] = [];
        for _ in rand_int(random, 40) { old.push('a'+(rand_int(random, 26)) as u8); }
        var text: u8[>..] = [];
        text.append(old);
        let first = 1000000+round*100;
        let steps = 1+rand_int(random, 6);
        for step in steps {
            var t = hx::Transaction {};
            var at = 0;
            while at <= text.len && rand_int(random, 5) > 0 {
                let start = at+rand_int(random, 12);
                let end = start+rand_int(random, 4);
                if end > text.len { break; }
                hx::change(t, start, end, "0123456789"[..rand_int(random, 5)]);
                at = end+rand_int(random, 2);
            }
            if t.edits.len == 0 { hx::change(t, 0, 0, "x"); }
            let size = text.len;
            hx::apply_text(text, t);
            ts::advance_document(first+step, first+step+1, size, text.len, t.edits);
        }
        for known in 2 {
            // Without the parts, the hulls of the last transactions remain.
            if known == 1 { ts::forget_changes(0, 0); }
            var runs: ts::Run[>..] = [];
            assert(ts::runs_between(first, first+steps, old.len, text.len, runs));
            var changes: ts::Replacement[>..] = [];
            ts::replacements(runs, old.len, text.len, changes);
            var built: u8[>..] = [];
            var at = 0;
            for change in changes {
                built.append(old[at..change.old]);
                assert(built.len == change.now);
                built.append(text[change.now..change.now+change.inserted]);
                at = change.old+change.removed;
            }
            built.append(old[at..]);
            assert(built == text);
        }
    }
    ts::invalidate();
}

fn document_changes() {
    ts::shutdown();
    var config = editor::Config {};
    var history = hx::History {};
    var registers = reg::Registers {};
    var e = editor::Editor { config: config, history: history, registers: registers, .. };
    editor::init(e);
    let source = "# 界é\r\ndef original():\r\n    value = 42\r\n    return value\r\n# unchanged suffix\n";
    editor::switch(e, editor::new_buffer(e, "", source));
    compare_document(e, false);
    var t = hx::Transaction {};
    let start = find(source, "value");
    let last = find(source, "return value")+7;
    hx::change(t, last, last+5, "result_猫");
    hx::change(t, start, start+5, "result_猫");
    assert(editor::apply(e, t));
    editor::checkpoint(e);
    compare_document(e, true);
    // Several revisions before the next request, with changes on both
    // sides of the previous edit and a growing replacement.
    for text in ["name", "_a", "_b"] {
        hx::reset(t);
        let at = find(editor::active_text(e), "original");
        hx::change(t, at, at, text);
        assert(editor::apply(e, t));
    }
    var extra: u8[>..] = [];
    for _ in 500 { extra.append("    # changed line\r\n"); }
    hx::reset(t);
    let before = find(editor::active_text(e), "    return");
    hx::change(t, before, before, extra);
    assert(editor::apply(e, t));
    editor::checkpoint(e);
    compare_document(e, true);
    editor::travel(e, -1);
    compare_document(e, true);
    editor::travel(e, -1);
    assert(editor::active_text(e) == source);
    compare_document(e, true);
    editor::travel(e, 2);
    compare_document(e, true);
    // Each cursor is a change of its own.
    extra.clear();
    for i in 200 { format(extra, "def f", i, "(a):\n    return [a, ", i, "]\n"); }
    hx::reset(t);
    hx::change(t, 0, editor::active_text(e).len, extra);
    assert(editor::apply(e, t));
    compare_document(e, false);
    for text in ["é = a\n    return", "return b or", "yield"] {
        hx::reset(t);
        var at = 0;
        loop {
            let found = find(editor::active_text(e)[at..], "return");
            if found < 0 { break; }
            at += found+6;
            hx::change(t, at-6, at, text);
        }
        assert(t.edits.len == 200 && editor::apply(e, t));
        assert(ts::unparsed.runs.len == 201);
        compare_document(e, false);
    }
    // A replacement without a tracked transaction must send full text,
    // even if its length is unchanged.
    var replacement: u8[>..] = [];
    replacement.append("# a completely different document\nvalue = 1\n");
    replacement.resize(editor::active_text(e).len, ' ');
    ts::bind_document(e.doc, 1234567);
    assert(request_nodes(replacement, replacement.len, 1234567));
    var actual: u8[>..] = [];
    actual.append(ts::reply);
    assert(request_nodes(replacement, replacement.len));
    assert(actual == ts::reply);
    editor::release(e);
    ts::shutdown();
}

fn parse_deadline() {
    ts::shutdown();
    // A name can cross the boundary between two packets.
    var text: u8[>..] = [];
    text.push('#');
    text.resize(65530, 'x');
    text.append("\ndef 猫():\n    pass\n");
    var marks: ts::Mark[>..] = [];
    ts::bind_document(7, 211);
    assert(ts::highlights("python", text, 0, text.len, 211, 0, marks));
    assert(scope_count(text, marks, "function", "猫") == 1);

    // In the pinned Python grammar the external scanner repeatedly
    // scans the rest of the comment block after an expression. Check
    // cancellation through the protocol, without timing the test driver.
    text.clear();
    var line: u8[>..] = [];
    line.push('#');
    line.resize(2047, 'x');
    line.push('\n');
    for _ in 1024 { text.append(line); }
    ts::bind_document(7, 212);
    assert(request_nodes(text, 16, 212));
    var changed: u8[>..] = [];
    changed.push('a');
    changed.append(text);
    ts::advance_document(212, 213, text.len, changed.len, 0, text.len);
    ts::bind_document(7, 213);
    assert(!request_nodes(changed, 16, 213));
    assert(ts::last_error == "Tree-sitter timed out parsing python");
    assert(ts::parser_failures.len == 1 && ts::parser_for("python", ts::DOCUMENT, 213) < 0);
    ts::bind_document(8, 214);
    assert(request_nodes("ok = 1", 6, 214));
    ts::parser_failures[0].until = 0;
    ts::bind_document(7, 215);
    assert(request_nodes("ok = 2", 6, 215));
    assert(ts::parser_failures.len == 0);
    ts::shutdown();
}

fn interrupted_parser() {
    ts::shutdown();
    var marks: ts::Mark[>..] = [];
    let first = "fn sample() { let x = 1; }\n";
    let other = "fn other() { let y = 2; }\n";
    ts::bind_document(12, 101);
    ts::bind_document(13, 102);
    assert(ts::highlights("rust", first, 0, first.len, 101, 0, marks));
    let parser = ts::parser_for("rust", ts::DOCUMENT, 101);
    assert(parser >= 0);
    // Simulate a worker that exits between requests. No clock sleeps or
    // deliberately slow grammar are required.
    proc::close(ts::parsers[parser].handle);
    marks.clear();
    assert(!ts::highlights("rust", first, 0, first.len, 101, 0, marks));
    assert(ts::available("rust") && ts::parser_failures.len == 1);
    ts::bind_document(12, 103);
    assert(!ts::highlights("rust", first, 0, first.len, 103, 0, marks));
    let preview = ts::PREVIEW_REVISION_BASE+100;
    ts::bind_completion(preview, 103);
    assert(ts::parser_for("rust", ts::PREVIEW, preview) < 0);
    assert(ts::highlights("rust", other, 0, other.len, 102, 0, marks));
    assert(scope_count(other, marks, "function", "other") == 1);
    marks.clear();
    ts::parser_failures[0].until = 0;
    assert(ts::highlights("rust", first, 0, first.len, 103, 0, marks));
    assert(ts::parser_failures.len == 0 && scope_count(first, marks, "function", "sample") == 1);
    // A failed suggestion should not be retried on each Ctrl-N. The
    // original document, another preview and a later edit remain usable.
    ts::remember_failure(syntax::language_id("rust"), ts::PREVIEW, preview);
    ts::bind_completion(preview+1, 103);
    assert(ts::parser_for("rust", ts::PREVIEW, preview+1) < 0);
    assert(ts::parser_for("rust", ts::DOCUMENT, 103) >= 0);
    assert(ts::parser_for("rust", ts::TRANSIENT, preview+2) >= 0);
    ts::bind_completion(preview+3, 102);
    assert(ts::parser_for("rust", ts::PREVIEW, preview+3) >= 0);
    ts::bind_document(12, 104);
    ts::bind_completion(preview+4, 104);
    assert(ts::parser_for("rust", ts::PREVIEW, preview+4) >= 0);
    // Every failure in a row doubles the wait, up to a limit.
    for n in 6 {
        ts::remember_failure(syntax::language_id("rust"), ts::DOCUMENT, 103);
        assert(ts::parser_failures[ts::parser_failures.len-1].delay == min(ts::RETRY_NS << n, ts::LAST_RETRY_NS));
    }
    ts::invalidate();
    assert(ts::parser_failures.len == 0);
    ts::shutdown();
}

fn retained_document() {
    let source = "fn alpha() { let values = vec![Some(1),None]; }";
    let example = "fn beta() { let text = vec![42]; }";
    let revision = 5314;
    var out: ts::Mark[>..] = [];
    assert(ts::highlights("rust", source, 0, source.len, revision, 4, out));
    assert(scope_count(source, out, "function", "alpha") == 1);
    let document = ts::parser_for("rust");
    let macros = ts::parser_for("rust", ts::INJECTION);
    assert(document >= 0 && macros >= 0 && document != macros);
    let handle = ts::parsers[document].handle;
    assert(ts::parsers[document].revision == revision);
    assert(ts::parsers[macros].layer_id >= 0);
    var stack: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    assert(ts::layers("rust", source, 0, source.len, revision, stack, spans));
    assert(stack.len == 2 && stack[1].language == syntax::language_id("rust"));
    var branch: ts::Node[>..] = [];
    assert(ts::layer_branch(stack[1], spans, source, branch, find(source, "None"), revision));
    assert(ts::parsers[macros].layer_id == stack[1].id);
    for secondary in [-1, ts::PREVIEW_REVISION_BASE+15] {
        out.clear();
        assert(ts::highlights("rust", example, 0, example.len, secondary, 0, out));
        assert(scope_count(example, out, "function", "beta") == 1);
        assert(ts::parsers[document].handle == handle && ts::parsers[document].revision == revision);
        out.clear();
        assert(ts::highlights("rust", source, 0, source.len, revision, 0, out));
        assert(scope_count(source, out, "function", "alpha") == 1);
    }
}

fn many_languages() {
    let source = "~~~rust\nfn a() {}\n~~~\n~~~python\nx=1\n~~~\n~~~go\nx:=3\n~~~\n~~~javascript\nconst x=1\n~~~\n~~~css\n.x{}\n~~~\n~~~html\n<p/>\n~~~\n~~~lua\nx=3\n~~~\n";
    var marks: ts::Mark[>..] = [];
    assert(ts::highlights("markdown", source, 0, source.len, 6110, 0, marks));
    assert(scope_count(source, marks, "function", "a") == 1);
    var live = 0;
    var document = false;
    for &parser in ts::parsers {
        if parser.handle <= 0 { continue; }
        live += 1;
        if parser.language == syntax::language_id("markdown") && parser.revision == 6110 { document = true; }
    }
    assert(live == ts::MAX_PARSERS && document);
}

fn session_reset() {
    let a = "fn first() {}";
    let b = "fn second() {}";
    var out: ts::Mark[>..] = [];
    assert(ts::highlights("rust", a, 0, a.len, 42, 0, out));
    assert(scope_count(a, out, "function", "first") == 1);
    let parser = ts::parser_for("rust");
    let handle = ts::parsers[parser].handle;
    let generation = ts::generation;
    ts::invalidate();
    assert(ts::generation == generation+1);
    assert(ts::parsers[parser].revision < 0 && ts::parsers[parser].layer_id < 0);
    out.clear();
    assert(ts::highlights("rust", b, 0, b.len, 42, 0, out));
    assert(scope_count(b, out, "function", "second") == 1);
    assert(ts::parsers[parser].handle == handle);
}
