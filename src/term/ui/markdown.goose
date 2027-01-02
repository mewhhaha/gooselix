// Display-oriented Markdown for helix-term/src/ui/markdown.rs. Maintain
// byte ranges in the rendered (delimiter-free) text, so reflow can split
// a span across several rows without losing its styling.
namespace tui;
import std;
import core.line_ending;
import tui.widgets.paragraph;
import term.ui.color;
import term.ui.markdown_entities;
import term.ui.markdown_links;
import term.ui.markdown_inline;
import term.ui.markdown_blocks;
import term.ui.syntax;
import term.ui.text;
import core.syntax.recognized;
import core.syntax.layers;
import core.syntax.transport;
import core.syntax;

struct FencedCode {
    first: i64, past: i64, language_id: i64 = -1, goose: bool = false,
    raw_start: i64 = 0, raw_end: i64 = 0,
    swatch_start: i64 = 0, swatch_end: i64 = 0,
    tab_start: i64 = 0, tab_end: i64 = 0,
}

root struct Markdown {
    swatches: bool = false,
    values: bool = false,
    inline_text: bool = false,
    html_code: bool = false,
    // The pending row has events, although they may add no text.
    started: bool = false,
    // Some code still lacks the colors of its parser.
    unfinished: bool = false,
    measured_rows: i64 = 0,
    text: u8[>..] = [],
    spans: Highlight[>..] = [],
    code: FencedCode[>..] = [],
    raw: u8[>..] = [],
    offsets: i64[>..] = [],
    tabs: i64[>..] = [],
    references: MarkdownReference[>..] = [],
    labels: u8[>..] = [],
}

fn append_markdown(doc: Markdown&, text: const u8[:], style: Style) {
    if text.len == 0 { return; }
    let start = doc.text.len;
    // Rust TUI treats tabs and line endings within a span as zero-width.
    // Only explicit break events and block boundaries start a display row.
    if doc.inline_text && (contains(text, '\t') || contains(text, '\n') || contains(text, '\r')) {
        for ch in text {
            if ch != '\t' && ch != '\r' && ch != '\n' { doc.text.push(ch); }
        }
        if doc.text.len == start { return; }
    } else { doc.text.append(text); }
    if style == (Style {}) { return; }
    let i = doc.spans.len;
    if i > 0 && doc.spans[i - 1].style == style && doc.spans[i - 1].end == start {
        doc.spans[i - 1].end = doc.text.len;
    } else {
        doc.spans.push(Highlight { start: start, end: doc.text.len, style: style, order: i });
    }
}

fn color_code(doc: Markdown&, theme: const Theme&, text: const u8[:],
              language: const u8[:], base: Style, fenced: bool = false) {
    let css = lower_equal(language, "css") || lower_equal(language, "scss") ||
              lower_equal(language, "sass") || lower_equal(language, "less");
    let plain = language.len == 0 || lower_equal(language, "plaintext");
    if (!doc.swatches && !doc.values) || (!css && !plain) {
        append_markdown(doc, text, base);
        return;
    }
    let bg = patch(patch(get_style(theme, "ui.background"), get_style(theme, "ui.popup")), base).bg;
    var colors: CssColor[>..] = [];
    if css { css_color_ranges(text, bg, colors); }
    else {
        let value = trim(text);
        let rgb = parse_css_color(value, bg);
        if rgb >= 0 {
            let at = find(text, value);
            colors.push(CssColor { start: at, end: at+value.len, rgb: rgb });
        }
    }
    var p = 0;
    for c in colors {
        if c.start < p { continue; }
        append_markdown(doc, text[p..c.start], base);
        if doc.swatches {
            if fenced { doc.offsets.push(c.start); }
            append_markdown(doc, "■ ", color_swatch(base, c.rgb));
            if doc.spans.len > 0 { doc.spans[doc.spans.len-1].order = 0x7ffffffe; }
        }
        let style = if doc.values { patch(base, color_preview(c.rgb)) } else { base };
        append_markdown(doc, text[c.start..c.end], style);
        if doc.values && doc.spans.len > 0 { doc.spans[doc.spans.len-1].order = 0x7ffffffe; }
        p = c.end;
    }
    append_markdown(doc, text[p..], base);
}

fn markdown_entity(value: const u8[:]) -> i64 {
    if value.len < 2 { return -1; }
    if value[0] != '#' {
        var lo = 0;
        var hi = md_entities::NAMES.len;
        while lo < hi {
            let at = lo+(hi-lo)/2;
            let order = compare(md_entities::NAMES[at], value);
            if order == 0 { return md_entities::VALUES[at]; }
            if order < 0 { lo = at+1; } else { hi = at; }
        }
        return -1;
    }
    let hex = value[1] == 'x' || value[1] == 'X';
    let start = if hex { 2 } else { 1 };
    if start >= value.len || value.len > 8 { return -1; }
    var number = 0;
    for c in value[start..] {
        let digit = if ascii::is_digit(c) { (c-'0') as i64 }
                    else if c >= 'a' && c <= 'f' { 10+(c-'a') as i64 }
                    else if c >= 'A' && c <= 'F' { 10+(c-'A') as i64 } else { -1 };
        if digit < 0 || (!hex && digit > 9) { return -1; }
        number = number*(if hex { 16 } else { 10 })+digit;
        if number > 0x10ffff { return 0xfffd; }
    }
    if number == 0 || (number >= 0xd800 && number <= 0xdfff) { return 0xfffd; }
    number
}

// The fork filters Text events into Code events after a block-level
// <code> opener. Breaks, inline tags and the Markdown delimiters still
// follow the usual parser rules, even across intervening block boundaries.
fn md_styled(doc: Markdown&, theme: const Theme&, text: const u8[:], style: Style) {
    if doc.html_code { color_code(doc, theme, text, "", get_style(theme, "markup.raw.inline")); }
    else { append_markdown(doc, text, style); }
}

fn md_text(doc: Markdown&, theme: const Theme&, text: const u8[:], style: Style,
           info: bool = false, open_heading: bool = false) {
    var p = 0;
    var start = 0;
    while p < text.len {
        if info && text[p] == '\\' && p+1 < text.len && text[p+1] < 128 && hx::char_is_punctuation(text[p+1]) {
            md_styled(doc, theme, text[start..p], style);
            start = p+1;
            p += 2;
            continue;
        }
        if text[p] == '&' {
            let semi = find(text[p..min(p+34, text.len)], ";");
            if semi > 1 {
                let entity = markdown_entity(text[p+1..p+semi]);
                if entity >= 0 {
                    var bytes: u8[>..] = [];
                    push_utf8(bytes, entity & 0x1fffff);
                    if entity > 0x1fffff { push_utf8(bytes, entity >> 21); }
                    md_styled(doc, theme, text[start..p], style);
                    // A standalone zero-width entity produces no cell.
                    if info || entity > 0x1fffff || entity < 128 || ((hx::unicode_attrs(entity)>>13)&3) != 0 {
                        md_styled(doc, theme, bytes, style);
                    }
                    p += semi+1;
                    start = p;
                    continue;
                }
            }
        }
        p += 1;
    }
    if open_heading && start > 0 && trim_start(text[start..]).len == 0 { return; }
    md_styled(doc, theme, text[start..], style);
}

// Each byte of a line break becomes a space, two for the breaks in returns.
// Offset is the position of source in the text that returns refers to.
fn md_code_span(doc: Markdown&, theme: const Theme&, source: const u8[:], offset: i64, returns: const i64[:]) {
    var normalized: u8[>..] = [];
    if find(source, "\n") >= 0 {
        var next = 0;
        while next < returns.len && returns[next] < offset { next++; }
        for c, i in source {
            normalized.push(if c == '\n' { ' ' } else { c });
            if next < returns.len && returns[next] == offset+i {
                normalized.push(' ');
                next++;
            }
        }
    }
    let item = if normalized.len > 0 { normalized[..] } else { source };
    let style = get_style(theme, "markup.raw.inline");
    if item.len > 2 && item[0] == ' ' && item[item.len-1] == ' ' && trim(item).len > 0 {
        color_code(doc, theme, item[1..item.len-1], "", style);
    } else { color_code(doc, theme, item, "", style); }
}

// Paired link events keep nested images on the same style stack as
// emphasis. The label contents have already been tokenized once.
fn inline_markdown(doc: Markdown&, theme: const Theme&, text: const u8[:], base: Style,
                   indent: i64, open_heading: bool, offset: i64, returns: const i64[:]) {
    var tokens: InlineToken[>..] = [];
    var pairs: EmphasisPair[>..] = [];
    var styles: Style[>..] = [];
    inline_tokens(text, doc.references, doc.labels, tokens, pairs);
    let normal = get_style(theme, "ui.text");
    var style = base;
    var p = 0;
    var last_break = -1;
    for token in tokens {
        if token.first > p { md_text(doc, theme, text[p..token.first], style); }
        let start = token.first;
        let end = token.past;
        // Tight items omit paragraph tags. If an inline tag starts the
        // next row after a heading or code block, it supplies the indent.
        if indent > 1 && doc.text.len == 0 &&
           (token.event == InlineEvent.Link || token.event == InlineEvent.Image ||
            token.event == InlineEvent.Auto || (token.starts >= 0 && token.right == end-start)) {
            md_prefix(doc, indent);
        }
        if token.event == InlineEvent.Delimiter {
            if token.ends > 0 {
                styles.pop_n(token.ends);
                style = if styles.len == 0 { base } else { styles[styles.len-1] };
            }
            md_styled(doc, theme, text[start+token.left..end-token.right], style);
            var pair = token.starts;
            while pair >= 0 {
                let matched = pairs[pair];
                style = patch(normal, Style { add: matched.modifier, .. });
                styles.push(style);
                pair = matched.inner;
            }
        } else if token.event == InlineEvent.Code {
            let first = start+token.value;
            md_code_span(doc, theme, text[first..end-token.value], offset+first, returns);
        } else if token.event == InlineEvent.Link || token.event == InlineEvent.Image {
            style = normal;
            styles.push(style);
        } else if token.event == InlineEvent.LinkEnd {
            styles.pop_n(1);
            style = if styles.len == 0 { base } else { styles[styles.len-1] };
        } else if token.event == InlineEvent.Auto {
            md_styled(doc, theme, text[start+1..end-1], normal);
        } else if token.event == InlineEvent.Break {
            if (doc.text.len > 0 && doc.text.len != last_break) || indent > 0 {
                doc.text.push('\n');
                md_prefix(doc, indent);
                last_break = doc.text.len;
            }
        } else if token.event == InlineEvent.Escape {
            md_styled(doc, theme, text[start+1..end], style);
        }
        p = end;
    }
    // ATX headings extend the last text token up to the closer. If
    // whitespace is all that follows a closing delimiter, code span or
    // entity at the end of the line, there is no final text token.
    if open_heading && tokens.len > 0 && trim_start(text[p..]).len == 0 {
        let last = tokens[tokens.len-1];
        if last.event == InlineEvent.Code || last.left == last.past-last.first { p = text.len; }
    }
    md_text(doc, theme, text[p..], style, false, open_heading);
    if doc.text.len == last_break && indent == 0 { doc.text.pop_n(1); }
}

// highlighted_code_block uses normal text beneath a grammar's captures.
// Unrecognized and plain code samples retain the raw Markdown style.
fn code_base(theme: const Theme&, code: FencedCode&, tag: const u8[:], word: const u8[:]) -> Style {
    code.goose = word == "goose" || starts_with(word, "goose,");
    if tag.len > 0 && !code.goose {
        let hit = ts::injection_match(tag);
        if hit.language >= 0 && ts::available(syntax::language_name(hit.language)) {
            code.language_id = hit.language;
            return get_style(theme, "ui.text");
        }
        // The lexical fallback is useful for whole language IDs and
        // aliases. A substring alone (e.g. "tex" within "plaintext")
        // should not apply an unrelated lexer to an unparsed example.
        if hit.start == 0 && syntax::recognized(hit.language) && (hit.length == word.len ||
                             (hit.length < word.len && word[hit.length] == ',')) {
            code.language_id = hit.language;
        }
    }
    get_style(theme, "markup.raw.inline")
}

fn markdown_code(doc: Markdown&, theme: const Theme&, source: const u8[:], tag: const u8[:]) {
    var code = FencedCode { first: doc.text.len, past: 0, .. };
    // The syntax loader matches the full, case-sensitive info string.
    // Only the color preview uses the first whitespace-delimited word.
    let annotate = tag.len > 0 && doc.code.len < 16;
    var past = 0;
    while past < tag.len && !hx::char_is_space(hx::char_at(tag, past)) { past = hx::next_char(tag, past); }
    let word = tag[..past];
    code.swatch_start = doc.offsets.len;
    code.tab_start = doc.tabs.len;
    // Both Markdown::dimensions and its syntax display replace tabs
    // by four spaces, independent of indentation and tab stops. Keep
    // the original source for grammars where a literal tab matters.
    let style = if annotate { code_base(theme, code, tag, word) }
                else { get_style(theme, "markup.raw.inline") };
    if find(source, "\t") < 0 { color_code(doc, theme, source, word, style, true); }
    else {
        var expanded: u8[>..] = [];
        var start = 0;
        for ch, i in source {
            if ch != '\t' { continue; }
            if source.len <= 131072 { doc.tabs.push(i); }
            expanded.append(source[start..i]);
            expanded.append("    ");
            start = i+1;
        }
        expanded.append(source[start..]);
        color_code(doc, theme, expanded, word, style, true);
    }
    if annotate && code.first < doc.text.len {
        code.past = doc.text.len;
        code.swatch_end = doc.offsets.len;
        code.tab_end = doc.tabs.len;
        if code.swatch_end > code.swatch_start || code.tab_end > code.tab_start {
            code.raw_start = doc.raw.len;
            doc.raw.append(source);
            code.raw_end = doc.raw.len;
        }
        doc.code.push(code);
    }
}

fn md_pending(doc: Markdown&, pending: Markdown&, force: bool) -> bool {
    if !force && !pending.started && pending.text.len == 0 { return false; }
    let start = doc.text.len;
    for span in pending.spans {
        var next = span;
        next.start += start;
        next.end += start;
        doc.spans.push(next);
    }
    doc.text.append(pending.text);
    doc.text.push('\n');
    pending.text.clear();
    pending.spans.clear();
    pending.started = false;
    true
}

// A soft or hard break has already pushed a line in the Rust renderer.
// Only the last row of a tight item waits for a following code block or
// rule. Keep spans on both sides in the corresponding byte coordinates.
fn md_completed(doc: Markdown&, pending: Markdown&) {
    var past = pending.text.len;
    while past > 0 && pending.text[past-1] != '\n' { past--; }
    if past == 0 { return; }
    var kept = 0;
    for span in pending.spans {
        var next = span;
        if span.end <= past {
            next.start += doc.text.len;
            next.end += doc.text.len;
            doc.spans.push(next);
        } else {
            next.start -= past;
            next.end -= past;
            pending.spans[kept] = next;
            kept++;
        }
    }
    doc.text.append(pending.text[..past]);
    pending.text[..pending.text.len-past].move_from(pending.text[past..]);
    pending.text.pop_n(past);
    pending.spans.pop_n(pending.spans.len-kept);
}

fn md_prefix(pending: Markdown&, depth: i64) {
    for _ in max(0, depth-1) { pending.text.append("  "); }
}

// Render the events in helix-term's push_line order. A tight list omits
// paragraph tags. Code and rules are emitted before the pending item spans.
fn md_render_blocks(doc: Markdown&, theme: const Theme&, plan: const MarkdownBlocks&) {
    var pending = Markdown { swatches: doc.swatches, values: doc.values, inline_text: true, .. };
    for ev in plan.events {
        if ev.kind != BlockKind.Definition { continue; }
        let first = pending.labels.len;
        let hash = reference_key(plan.source[ev.first..ev.past], pending.labels);
        if pending.labels.len > first {
            pending.references.push(MarkdownReference { hash: hash, first: first, past: pending.labels.len });
        }
    }
    sort(pending.references) { a, b => a.hash < b.hash };
    let base = get_style(theme, "ui.text");
    let raw = get_style(theme, "markup.raw.inline");
    var blank = false;
    for ev in plan.events {
        let kind = ev.kind;
        let depth = ev.depth;
        let content = plan.source[ev.first..ev.past];
        if (kind == BlockKind.ListStart && depth > 1) || kind == BlockKind.ItemEnd {
            if md_pending(doc, pending, false) { blank = false; }
        } else if kind == BlockKind.ListEnd {
            if depth == 0 { doc.text.push('\n'); blank = true; }
        } else if kind == BlockKind.Item {
            md_prefix(pending, depth);
            if ev.value < 0 { append_markdown(pending, "• ", get_style(theme, "markup.list.unnumbered")); }
            else {
                var prefix: u8[..32] = "";
                format(prefix, ev.value, ". ");
                append_markdown(pending, prefix, get_style(theme, "markup.list.numbered"));
            }
        } else if kind == BlockKind.Rule {
            md_completed(doc, pending);
            append_markdown(doc, "───", get_style(theme, "punctuation.special"));
            doc.text.append("\n\n");
            blank = true;
        } else if kind == BlockKind.Html {
            if pending.text.len == 0 { md_prefix(pending, depth); }
            if ev.value != 0 { pending.html_code = ev.value > 0; }
            append_markdown(pending, content, raw);
            // The CRLF of a tag is an event that shows nothing in this row.
            if content.len > 0 { pending.started = true; }
        } else if kind == BlockKind.Code {
            md_completed(doc, pending);
            if pending.text.len == 0 { md_prefix(pending, depth); }
            if ev.value >= 0 && pending.html_code {
                color_code(pending, theme, content[ev.value..], "", raw);
            } else if ev.value >= 0 {
                let info = content[..ev.value];
                if contains(info, '&') || contains(info, '\\') {
                    var decoded = Markdown {};
                    md_text(decoded, theme, info, Style {}, true);
                    markdown_code(doc, theme, content[ev.value..], decoded.text);
                } else { markdown_code(doc, theme, content[ev.value..], info); }
                doc.text.push('\n');
            }
            let _ = md_pending(doc, pending, depth > 0);
            doc.text.push('\n');
            blank = true;
        } else if kind == BlockKind.Heading || kind == BlockKind.Paragraph {
            var style = base;
            if kind == BlockKind.Heading {
                var scope: u8[..32] = "";
                format(scope, "markup.heading.", ev.value);
                style = get_style(theme, scope);
            }
            let tight = kind == BlockKind.Paragraph && ev.list >= 0 && !plan.lists[ev.list].loose;
            if !tight && pending.text.len == 0 { md_prefix(pending, depth); }
            inline_markdown(pending, theme, content, style, depth, ev.open_heading, ev.first, plan.returns);
            if !tight {
                let _ = md_pending(doc, pending, depth > 0);
                doc.text.push('\n');
                blank = true;
            }
        }
    }
    if md_pending(doc, pending, false) { blank = false; }
    if blank && doc.text.len > 0 { doc.text.pop_n(1); }
    // A block of code may consist of a single empty row.
    if doc.text == "\n" { doc.measured_rows = 1; }
    if doc.text.len > 0 { doc.text.pop_n(1); }
}

fn parse_markdown(doc: Markdown&, theme: const Theme&, body: const u8[:],
                  swatches: bool = false, values: bool = false) {
    doc.text.clear();
    doc.spans.clear();
    doc.code.clear();
    doc.raw.clear();
    doc.offsets.clear();
    doc.tabs.clear();
    doc.measured_rows = 0;
    doc.swatches = swatches;
    doc.values = values;
    doc.references.clear();
    doc.labels.clear();
    let base = get_style(theme, "ui.text");
    if (swatches || values) && parse_css_color(body) >= 0 {
        color_code(doc, theme, body, "", base);
        return;
    }
    var plan = MarkdownBlocks {};
    md_blocks(plan, body);
    md_render_blocks(doc, theme, plan);
}

fn code_offset(insertions: const i64[:], byte: i64, size: i64 = 4) -> i64 {
    var first = 0;
    var past = insertions.len;
    while first < past {
        let mid = (first+past)/2;
        if insertions[mid] < byte { first = mid+1; } else { past = mid; }
    }
    byte+first*size // "■ " adds four UTF-8 bytes, expanded tabs add three.
}

// Each language-tagged example uses a transient tree. The page cache
// already retains the combined spans, so avoid evicting document
// highlights for every block in a longer response.
fn render_markdown(f: Frame&, doc: Markdown&, body: const u8[:], colors: bool = false) {
    parse_markdown(doc, f.theme, body, colors && f.color_swatches, colors && f.color_values);
    highlight_markdown(f, doc);
}

fn highlight_markdown(f: Frame&, doc: Markdown&) {
    if doc.code.len == 0 || f.syntax_spans.len > 0 { return; }
    var budget = 131072;
    for &code, i in doc.code {
        let insertions = doc.offsets[code.swatch_start..code.swatch_end];
        let tabs = doc.tabs[code.tab_start..code.tab_end];
        let text = if insertions.len > 0 || tabs.len > 0 { doc.raw[code.raw_start..code.raw_end] }
                   else { doc.text[code.first..code.past] };
        if i >= 16 || text.len > budget { break; }
        budget -= text.len;
        var opts = Options {};
        if !code.goose && code.language_id < 0 { continue; }
        opts.language = if code.goose { GOOSE_LANGUAGE } else { code.language_id };
        opts.revision = fragment_revision(text);
        var cache = LineCache {};
        ts::be_patient(opts.revision, POPUP_NS);
        highlight_document(f, "", text, 0, text.len, cache, opts, true, -1, doc.code.len == 1);
        ts::impatient();
        if ts::frame.stopped { doc.unfinished = true; }
        let order = doc.spans.len;
        for span in f.syntax_spans {
            let a = code_offset(tabs, span.start, 3);
            let b = code_offset(tabs, span.end, 3);
            doc.spans.push(Highlight { start: code.first+code_offset(insertions, a),
                                      end: code.first+code_offset(insertions, b),
                                      style: span.style, order: order+span.order });
        }
        f.syntax_spans.clear();
    }
    sort(doc.spans) { a, b => a.start < b.start };
}

// Match the 8 MiB paragraph layout budget across two simultaneous cards.
// Include the original source used for exact cache comparisons.
const MAX_PAGE_BYTES = 4*1024*1024;

fn markdown_rows(text: const u8[:], width: i64, rows: TextLine[>..]&) -> i64 {
    let widest = wrap_text(text, width, false, rows);
    // Text joins a vector of lines. A final separator represents an
    // additional empty row, for example at the end of a loose list.
    if ends_with(text, "\n") { rows.push(TextLine { start: text.len, end: text.len, .. }); }
    widest
}

// Cache styled text and wrapping independently. An edit, a different
// completion item, a palette reload or new color settings invalidate
// the styled text. Very large responses are rendered without retention.
// Only a hover shows the colors that its text names.
fn layout_markdown(f: Frame&, doc: Markdown&, body: const u8[:], width: i64,
                   rows: TextLine[>..]&, colors: bool = false) -> i64 {
    ensure_syntax_generation(f);
    let values = colors && f.color_values;
    let swatches = colors && f.color_swatches;
    let hit = body.len > 0 && f.popup_source == body &&
              f.popup_values == values && f.popup_swatches == swatches;
    if hit {
        doc.text.clear();
        doc.spans.clear();
        doc.text.append(f.popup_text);
        doc.spans.append(f.popup_spans);
        doc.measured_rows = f.popup_measured_rows;
        if width == f.popup_width {
            rows.clear();
            rows.append(f.popup_rows);
            return f.popup_measure;
        }
    } else { render_markdown(f, doc, body, colors); }
    let _ = markdown_rows(doc.text, width, rows);
    let measure, estimated = text_required_size(doc.text, max(0, width));
    let height = if doc.text.len == 0 { doc.measured_rows }
                 else if ends_with(doc.text, "\n") { estimated+1 } else { estimated };
    doc.measured_rows = height;
    if !doc.unfinished && body.len + doc.text.len + bytes_of(doc.spans).len + bytes_of(rows).len <= MAX_PAGE_BYTES {
        if !hit {
            f.popup_source.clear();
            f.popup_text.clear();
            f.popup_spans.clear();
            f.popup_source.append(body);
            f.popup_text.append(doc.text);
            f.popup_spans.append(doc.spans);
            f.popup_values = values;
            f.popup_swatches = swatches;
        }
        f.popup_width = width;
        f.popup_measure = measure;
        f.popup_measured_rows = height;
        f.popup_rows.clear();
        f.popup_rows.append(rows);
    }
    measure
}
