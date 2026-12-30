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
import term.ui.syntax;
import term.ui.text;
import core.syntax.layers;
import core.syntax;

struct FencedCode {
    first: i64, past: i64, language: u8[..64] = "",
    raw_start: i64 = 0, raw_end: i64 = 0,
    swatch_start: i64 = 0, swatch_end: i64 = 0,
    tab_start: i64 = 0, tab_end: i64 = 0,
}

root struct Markdown {
    swatches: bool = false,
    values: bool = false,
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
    doc.text.append(text);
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
    let css = lower_equal(language,"css") || lower_equal(language,"scss") ||
              lower_equal(language,"sass") || lower_equal(language,"less");
    let plain = language.len == 0 || lower_equal(language,"plaintext");
    if (!doc.swatches && !doc.values) || (!css && !plain) {
        append_markdown(doc,text,base);
        return;
    }
    let bg = patch(patch(get_style(theme,"ui.background"),get_style(theme,"ui.popup")),base).bg;
    var colors: CssColor[>..] = [];
    if css { css_color_ranges(text,bg,colors); }
    else {
        let value = trim(text);
        let rgb = parse_css_color(value,bg);
        if rgb >= 0 {
            let at = find(text,value);
            colors.push(CssColor { start: at, end: at+value.len, rgb: rgb });
        }
    }
    var p = 0;
    for c in colors {
        if c.start < p { continue; }
        append_markdown(doc,text[p..c.start],base);
        if doc.swatches {
            if fenced { doc.offsets.push(c.start); }
            append_markdown(doc,"■ ",color_swatch(base,c.rgb));
            if doc.spans.len > 0 { doc.spans[doc.spans.len-1].order = 0x7ffffffe; }
        }
        let style = if doc.values { patch(base,color_preview(c.rgb)) } else { base };
        append_markdown(doc,text[c.start..c.end],style);
        if doc.values && doc.spans.len > 0 { doc.spans[doc.spans.len-1].order = 0x7ffffffe; }
        p = c.end;
    }
    append_markdown(doc,text[p..],base);
}

fn markdown_entity(value: const u8[:]) -> i64 {
    if value.len < 2 { return -1; }
    if value[0] != '#' {
        var lo = 0;
        var hi = md_entities::NAMES.len;
        while lo < hi {
            let at = lo+(hi-lo)/2;
            let order = compare(md_entities::NAMES[at],value);
            if order == 0 { return md_entities::VALUES[at]; }
            if order < 0 { lo = at+1; } else { hi = at; }
        }
        return -1;
    }
    let hex = value[1] == 'x' || value[1] == 'X';
    let start = if hex { 2 } else { 1 };
    if start >= value.len { return -1; }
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

fn markdown_close(text: const u8[:], at: i64, run: i64) -> i64 {
    let c = text[at];
    var p = at+run;
    if p == text.len || (c != 96 && is_space(text[p])) { return -1; }
    while p < text.len {
        if text[p] == '\\' && c != 96 && p+1 < text.len { p += 2; continue; }
        if text[p] != c { p += 1; continue; }
        let start = p;
        while p < text.len && text[p] == c { p += 1; }
        if run != p-start { continue; }
        if c != 96 && is_space(text[start-1]) { continue; }
        if c == '_' && p < text.len && ascii::is_alnum(text[p]) { continue; }
        return start;
    }
    -1
}

fn markdown_html_tag(tag: const u8[:]) -> bool {
    var p = if starts_with(tag,"/") { 1 } else { 0 };
    if p >= tag.len || !ascii::is_alpha(tag[p]) { return false; }
    while p < tag.len && (ascii::is_alnum(tag[p]) || tag[p] == '-') { p += 1; }
    p == tag.len || (tag[p] == '/' && p+1 == tag.len) || is_space(tag[p])
}

fn setext_level(body: const u8[:], first: i64) -> i64 {
    if first >= body.len { return 0; }
    let raw = body[first..hx::line_end(body,first)];
    if starts_with(raw,"    ") { return 0; }
    let line = trim(raw);
    if line.len == 0 || (line[0] != '=' && line[0] != '-') { return 0; }
    for ch in line { if ch != line[0] { return 0; } }
    if line[0] == '=' { 1 } else { 2 }
}

fn inline_markdown(doc: Markdown&, theme: const Theme&, text: const u8[:], base: Style) {
    markdown_spans(doc,theme,text,base,0);
}

// A bounded nesting depth also bounds recursive work for a malformed
// server response. Byte delimiters only consume complete ASCII code units.
recursive fn markdown_spans(doc: Markdown&, theme: const Theme&, text: const u8[:],
                            base: Style, depth: i64) {
    if depth >= 16 { append_markdown(doc,text,base); return; }
    var p = 0;
    var start = 0;
    let links = doc.references.len > 0 || find(text,"](") >= 0;
    var no_tags = false;
    while p < text.len {
        let c = text[p];
        if c == '\\' && p+1 < text.len && text[p+1] > 32 && text[p+1] < 127 && !ascii::is_alnum(text[p+1]) {
            append_markdown(doc,text[start..p],base);
            start = p+1;
            p += 2;
            continue;
        }
        if c == '&' {
            let semi = find(text[p..min(p+34,text.len)],";");
            if semi > 1 {
                let entity = markdown_entity(text[p+1..p+semi]);
                if entity >= 0 {
                    var bytes: u8[>..] = [];
                    push_utf8(bytes,entity & 0x1fffff);
                    if entity > 0x1fffff { push_utf8(bytes,entity >> 21); }
                    append_markdown(doc,text[start..p],base);
                    // Entity references are separate Markdown spans. The
                    // terminal skips standalone zero-width spans without
                    // dropping joiners from ordinary emoji graphemes.
                    if entity > 0x1fffff || entity < 128 || ((hx::unicode_attrs(entity)>>13)&3) != 0 {
                        append_markdown(doc,bytes,base);
                    }
                    p += semi+1;
                    start = p;
                    continue;
                }
            }
        }
        if c == 96 || c == '*' || c == '~' || c == '_' {
            var run = 1;
            while p+run < text.len && text[p+run] == c { run += 1; }
            if (c == '_' && p > 0 && ascii::is_alnum(text[p-1])) ||
               (c == '~' && run != 2) { p += run; continue; }
            let close = markdown_close(text,p,run);
            if close > p+run {
                append_markdown(doc,text[start..p],base);
                var item = text[p+run..close];
                if c == 96 {
                    if item.len > 2 && item[0] == ' ' && item[item.len-1] == ' ' && trim(item).len > 0 {
                        item = item[1..item.len-1];
                    }
                    color_code(doc,theme,item,"",get_style(theme,"markup.raw.inline"));
                } else {
                    let modifier = if c == '~' { CROSSED_OUT } else if run % 2 == 0 { BOLD }
                                   else if run >= 3 { ITALIC | BOLD } else { ITALIC };
                    markdown_spans(doc,theme,item,patch(base,Style { add: modifier, .. }),depth+1);
                }
                p = close+run;
                start = p;
            } else { p += run; }
            continue;
        }
        if c == '[' && links {
            let close,end = markdown_link(text,p,doc.references,doc.labels);
            if close > p {
                let before = if p > start && text[p-1] == '!' { p-1 } else { p };
                append_markdown(doc,text[start..before],base);
                markdown_spans(doc,theme,text[p+1..close],base,depth+1);
                p = end;
                start = p;
                continue;
            }
        }
        if c == '<' && !no_tags {
            let close = find(text[p+1..],">");
            if close < 0 { no_tags = true; }
            else {
                let tag = text[p+1..p+1+close];
                let end = p+close+2;
                if tag == "code" || starts_with(tag,"code ") {
                    let tail = find(text[end..],"</code>");
                    if tail >= 0 {
                        append_markdown(doc,text[start..p],base);
                        color_code(doc,theme,text[end..end+tail],"",get_style(theme,"markup.raw.inline"));
                        p = end+tail+7;
                        start = p;
                        continue;
                    }
                }
                if find(tag," ") < 0 && (find(tag,"://") > 0 || find(tag,"@") > 0) {
                    append_markdown(doc,text[start..p],base);
                    append_markdown(doc,tag,base);
                    p = end;
                    start = p;
                    continue;
                }
                // pulldown-cmark emits inline HTML separately from text.
                // The terminal keeps tag contents and skips the delimiters.
                if markdown_html_tag(tag) {
                    append_markdown(doc,text[start..p],base);
                    p = end;
                    start = p;
                    continue;
                }
            }
        }
        p += 1;
    }
    append_markdown(doc,text[start..],base);
}

fn markdown_rule(s: const u8[:]) -> bool {
    if s.len < 3 || (s[0] != '-' && s[0] != '*' && s[0] != '_') { return false; }
    var count = 0;
    for c in s {
        if c == s[0] { count += 1; }
        else if !is_space(c) { return false; }
    }
    count >= 3
}

fn markdown_item(s: const u8[:]) -> i64,i64 {
    if s.len < 2 { return 0,-1; }
    if (s[0] == '-' || s[0] == '*' || s[0] == '+') && is_space(s[1]) { return 2,-1; }
    var at = 0;
    var n = 0;
    while at < min(s.len,9) && ascii::is_digit(s[at]) {
        n = n*10+(s[at]-'0') as i64;
        at += 1;
    }
    if at > 0 && at+1 < s.len && (s[at] == '.' || s[at] == ')') && is_space(s[at+1]) {
        return at+2,n;
    }
    return 0,-1;
}

fn markdown_fence(doc: Markdown&, theme: const Theme&, body: const u8[:], first: i64,
                  line: const u8[:], indent: i64) -> i64 {
    var count = 3;
    while count < line.len && line[count] == line[0] { count += 1; }
    let fence = line[..count];
    let language,_,_ = split_once(trim(line[count..]),' ');
    let tag,_,_ = split_once(language,',');
    var p = first;
    var source: u8[>..] = [];
    var any = false;
    while p < body.len {
        let end = hx::line_end(body,p);
        let row = body[p..end];
        p = hx::next_grapheme(body,end,true);
        let marker = trim(row);
        if starts_with(marker,fence) {
            var close = true;
            for c in marker[count..] { if c != fence[0] { close = false; break; } }
            if close { break; }
        }
        var remove = 0;
        while remove < min(row.len,indent) && row[remove] == ' ' { remove += 1; }
        if any { source.push('\n'); }
        source.append(row[remove..]);
        any = true;
    }
    var code = FencedCode { first: doc.text.len, past: 0, .. };
    code.swatch_start = doc.offsets.len;
    code.tab_start = doc.tabs.len;
    // Both Markdown::dimensions and its syntax display replace tabs
    // by four spaces, independent of indentation and tab stops. Keep
    // the original source for grammars where a literal tab matters.
    let style = get_style(theme,"markup.raw.inline");
    if find(source,"\t") < 0 { color_code(doc,theme,source,tag,style,true); }
    else {
        var expanded: u8[>..] = [];
        var start = 0;
        for ch,i in source {
            if ch != '\t' { continue; }
            if source.len <= 131072 { doc.tabs.push(i); }
            expanded.append(source[start..i]);
            expanded.append("    ");
            start = i+1;
        }
        expanded.append(source[start..]);
        color_code(doc,theme,expanded,tag,style,true);
    }
    if tag.len > 0 && tag.len <= 64 && code.first < doc.text.len {
        code.past = doc.text.len;
        code.language.append(tag);
        to_lower(code.language);
        code.swatch_end = doc.offsets.len;
        code.tab_end = doc.tabs.len;
        if code.swatch_end > code.swatch_start || code.tab_end > code.tab_start {
            code.raw_start = doc.raw.len;
            doc.raw.append(source);
            code.raw_end = doc.raw.len;
        }
        doc.code.push(code);
    }
    p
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
    markdown_references(body,doc.references,doc.labels);
    let base = get_style(theme,"ui.text");
    if (swatches || values) && parse_css_color(body) >= 0 {
        color_code(doc,theme,body,"",base);
        return;
    }
    var p = 0;
    var paragraph_end = false;
    var in_list = false;
    var loose_list = false;
    var after_html = false;
    var list_indents: i64[..64] = [];
    var list_numbers: i64[..64] = [];
    while p < body.len {
        let end = hx::line_end(body,p);
        let row = body[p..end];
        p = hx::next_grapheme(body,end,true);
        var indent = 0;
        while indent < row.len && row[indent] == ' ' { indent += 1; }
        var line = trim(row);
        while line.len > 0 && line[0] == '>' { line = trim(line[1..]); }
        if line.len == 0 { paragraph_end = true; continue; }
        if indent < 4 && doc.references.len > 0 && reference_definition(line) >= 0 { continue; }

        let rule = markdown_rule(line);
        let item,n = markdown_item(line);
        let list = !rule && item > 0;
        let fence = starts_with(line,"```") || starts_with(line,"~~~");
        var level = 0;
        while level < min(6,line.len) && line[level] == '#' { level += 1; }
        let atx = level > 0 && (level == line.len || is_space(line[level]));
        let underline = if indent < 4 && !atx && !rule && !list && !fence { setext_level(body,p) } else { 0 };
        let heading = atx || underline > 0;
        if underline > 0 {
            p = hx::next_grapheme(body,hx::line_end(body,p),true);
            level = underline;
        }
        let continuation = in_list && !list && !rule && !heading && !fence &&
                           !paragraph_end && indent > 0;
        if in_list && list && paragraph_end { loose_list = true; }
        if line == "<br>" || line == "<br/>" || line == "<br />" {
            paragraph_end = true;
            continue;
        }
        if doc.text.len > 0 && !after_html {
            doc.text.push('\n');
            if paragraph_end || heading || fence || rule || (!continuation && in_list != list) {
                doc.text.push('\n');
            }
            if loose_list && !list && !continuation { doc.text.push('\n'); }
        }
        after_html = starts_with(line,"<!--") && ends_with(line,"-->");
        if after_html {
            append_markdown(doc,line,get_style(theme,"markup.raw.inline"));
            continue;
        }
        paragraph_end = heading || fence || rule;
        in_list = list || continuation;
        if !in_list { loose_list = false; }
        if !in_list { list_indents.clear(); list_numbers.clear(); }
        if fence { p = markdown_fence(doc,theme,body,p,line,indent); continue; }
        if rule {
            append_markdown(doc,"───",get_style(theme,"punctuation.special"));
        } else if heading {
            var scope: u8[>..] = [];
            format(scope,"markup.heading.",level);
            let title = if atx { trim(line[level..]) } else { line };
            var tail = title.len;
            if atx {
                while tail > 0 && title[tail-1] == '#' { tail -= 1; }
                if tail > 0 && !is_space(title[tail-1]) { tail = title.len; }
            }
            inline_markdown(doc,theme,trim(title[..tail]),get_style(theme,scope));
        } else if list {
            while list_indents.len > 0 && list_indents[list_indents.len-1] > indent {
                list_indents.pop_n(1);
                list_numbers.pop_n(1);
            }
            if list_indents.len < 64 &&
               (list_indents.len == 0 || list_indents[list_indents.len-1] < indent) {
                list_indents.push(indent);
                list_numbers.push(n);
            }
            let depth = list_indents.len-1;
            for _ in depth { append_markdown(doc,"  ",base); }
            if n < 0 {
                list_numbers[depth] = -1;
                append_markdown(doc,"• ",get_style(theme,"markup.list.unnumbered"));
            } else {
                if list_numbers[depth] < 0 { list_numbers[depth] = n; }
                var prefix: u8[..32] = "";
                format(prefix,list_numbers[depth],". ");
                list_numbers[depth] += 1;
                append_markdown(doc,prefix,get_style(theme,"markup.list.numbered"));
            }
            inline_markdown(doc,theme,trim(line[item..]),base);
        } else if indent >= 4 && !continuation {
            append_markdown(doc,row[4..],get_style(theme,"markup.raw.inline"));
        } else {
            if continuation {
                for _ in list_indents.len-1 { append_markdown(doc,"  ",base); }
            }
            inline_markdown(doc,theme,line,base);
        }
    }
    // A loose list ends both a paragraph and a top-level list. The Rust
    // renderer removes one final blank line, leaving the other visible.
    if in_list && loose_list { doc.text.append("\n\n"); }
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

// Reuse document syntax for language-tagged examples in hover messages
// and completion details. Restrict native parsing to a single code sample
// so a large documentation page cannot displace every open language.
fn render_markdown(f: Frame&, doc: Markdown&, body: const u8[:]) {
    parse_markdown(doc,f.theme,body,f.color_swatches,f.color_values);
    highlight_markdown(f,doc);
}

fn highlight_markdown(f: Frame&, doc: Markdown&) {
    if doc.code.len == 0 || f.syntax_spans.len > 0 { return; }
    var budget = 131072;
    for &code,i in doc.code {
        let insertions = doc.offsets[code.swatch_start..code.swatch_end];
        let tabs = doc.tabs[code.tab_start..code.tab_end];
        let text = if insertions.len > 0 || tabs.len > 0 { doc.raw[code.raw_start..code.raw_end] }
                   else { doc.text[code.first..code.past] };
        if i >= 16 || text.len > budget { break; }
        budget -= text.len;
        if code.language == "plaintext" || code.language == "text" { continue; }
        var opts = Options {};
        if code.language == "goose" { opts.language.append("goose"); }
        else {
            let id = ts::injection_language(code.language);
            if id < 0 { continue; }
            opts.language.append(syntax::language_name(id));
        }
        let native = doc.code.len == 1;
        if native { opts.revision = preview_revision(f,text); }
        var cache = LineCache {};
        highlight_document(f,"",text,0,text.len,cache,opts,native);
        let order = doc.spans.len;
        for span in f.syntax_spans {
            let a = code_offset(tabs,span.start,3);
            let b = code_offset(tabs,span.end,3);
            doc.spans.push(Highlight { start: code.first+code_offset(insertions,a),
                                      end: code.first+code_offset(insertions,b),
                                      style: span.style, order: order+span.order });
        }
        f.syntax_spans.clear();
    }
    sort(doc.spans) { a,b => a.start < b.start };
}

// Cache styled text and wrapping independently. An edit, a different
// completion item, a palette reload or new color settings invalidate
// the styled text. Very large responses are rendered without retention.
fn layout_markdown(f: Frame&, doc: Markdown&, body: const u8[:], width: i64,
                   rows: TextLine[>..]&) -> i64 {
    let hit = body.len > 0 && f.popup_source == body &&
              f.popup_values == f.color_values && f.popup_swatches == f.color_swatches;
    if hit {
        doc.text.clear();
        doc.spans.clear();
        doc.text.append(f.popup_text);
        doc.spans.append(f.popup_spans);
        if width == f.popup_width {
            rows.clear();
            rows.append(f.popup_rows);
            doc.measured_rows = f.popup_measured_rows;
            return f.popup_measure;
        }
    } else { render_markdown(f,doc,body); }
    let _ = wrap_text(doc.text,width,false,rows);
    let measure,height = text_required_size(doc.text,max(0,width));
    doc.measured_rows = height;
    if body.len <= 131072 && doc.spans.len <= 8192 && rows.len <= 8192 {
        if !hit {
            f.popup_source.clear();
            f.popup_text.clear();
            f.popup_spans.clear();
            f.popup_source.append(body);
            f.popup_text.append(doc.text);
            f.popup_spans.append(doc.spans);
            f.popup_values = f.color_values;
            f.popup_swatches = f.color_swatches;
        }
        f.popup_width = width;
        f.popup_measure = measure;
        f.popup_measured_rows = height;
        f.popup_rows.clear();
        f.popup_rows.append(rows);
    }
    measure
}
