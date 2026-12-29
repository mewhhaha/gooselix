// Display-oriented Markdown for helix-term/src/ui/markdown.rs. Maintain
// byte ranges in the rendered (delimiter-free) text, so reflow can split
// a span across several rows without losing its styling.
namespace tui;
import std;
import core.line_ending;
import tui.widgets.paragraph;
import term.ui.color;
import term.ui.syntax;
import core.syntax.layers;
import core.syntax;

struct FencedCode { first: i64, past: i64, language: u8[..64] = "" }

root struct Markdown {
    swatches: bool = false,
    values: bool = false,
    text: u8[>..] = [],
    spans: Highlight[>..] = [],
    code: FencedCode[>..] = [],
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
              language: const u8[:], base: Style) {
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
        if doc.swatches { append_markdown(doc,"■ ",color_swatch(base,c.rgb)); }
        let style = if doc.values { patch(base,color_preview(c.rgb)) } else { base };
        append_markdown(doc,text[c.start..c.end],style);
        p = c.end;
    }
    append_markdown(doc,text[p..],base);
}

fn inline_markdown(doc: Markdown&, theme: const Theme&, text: const u8[:], base: Style) {
    var p = 0;
    var start = 0;
    while p < text.len {
        let c = text[p];
        var scope: const u8[:] = "";
        var left = 1;
        var right = 1;
        var end = -1;
        var extra = 0;
        if c == '\\' && p + 1 < text.len {
            append_markdown(doc,text[start..p],base);
            p += 1;
            start = p;
        } else if c == 96 || c == '*' || c == '~' || c == '_' {
            if p + 1 < text.len && text[p + 1] == c { left = 2; right = 2; }
            if c == '_' && p > 0 && ascii::is_alnum(text[p-1]) { p += 1; continue; }
            if c == '~' && left != 2 { p += 1; continue; }
            if c == 96 { scope = "markup.raw.inline"; }
            else if c == '~' { scope = "markup.strikethrough"; }
            else if left == 2 { scope = "markup.bold"; }
            else { scope = "markup.italic"; }
            end = find(text[p + left..],text[p..p + left]);
        } else if c == '[' {
            let close = find(text[p + 1..],"](");
            if close > 0 {
                let tail = find(text[p + close + 3..],")");
                if tail >= 0 { end = close; extra = tail + 2; scope = "markup.link.text"; }
            }
        } else if c == '<' && starts_with(text[p..],"<code>") {
            left = 6;
            right = 7;
            scope = "markup.raw.inline";
            end = find(text[p + left..],"</code>");
        }
        if end > 0 {
            append_markdown(doc,text[start..p],base);
            let item = text[p + left..p + left + end];
            let style = patch(base,get_style(theme,scope));
            if scope == "markup.raw.inline" { color_code(doc,theme,item,"",style); }
            else { append_markdown(doc,item,style); }
            p += left + end + right + extra;
            start = p;
        } else { p += 1; }
    }
    append_markdown(doc,text[start..],base);
}

fn parse_markdown(doc: Markdown&, theme: const Theme&, body: const u8[:],
                  swatches: bool = false, values: bool = false) {
    doc.text.clear();
    doc.spans.clear();
    doc.code.clear();
    doc.swatches = swatches;
    doc.values = values;
    if (swatches || values) && parse_css_color(body) >= 0 {
        color_code(doc,theme,body,"",Style {});
        return;
    }
    var p = 0;
    var first = true;
    while p < body.len {
        let end = hx::line_end(body,p);
        let line = body[p..end];
        p = hx::next_grapheme(body,end);

        if !first { doc.text.push('\n'); }
        first = false;
        if starts_with(line,"```") || starts_with(line,"~~~") {
            let fence = line[..3];
            let language,_,_ = split_once(trim(line[3..]),' ');
            let start = p;
            var past = p;
            while p < body.len {
                let b = hx::line_end(body,p);
                let close = starts_with(body[p..b],fence);
                p = hx::next_grapheme(body,b);
                if close { break; }
                past = b;
            }
            let at = doc.text.len;
            color_code(doc,theme,body[start..past],language,get_style(theme,"markup.raw.block"));
            let tag,_,_ = split_once(language,',');
            // Inline swatches insert virtual glyphs and already carry color
            // styling. Retain offsets only for unchanged code blocks.
            if tag.len > 0 && tag.len <= 64 && at < doc.text.len && past-start == doc.text.len-at {
                var code = FencedCode { first: at, past: doc.text.len, .. };
                code.language.append(tag);
                to_lower(code.language);
                doc.code.push(code);
            }
            continue;
        }
        var level = 0;
        while level < min(6,line.len) && line[level] == '#' { level += 1; }
        if level > 0 && level < line.len && line[level] == ' ' {
            var scope: u8[>..] = [];
            format(scope,"markup.heading.",level);
            inline_markdown(doc,theme,line[level+1..],get_style(theme,scope));
        } else if starts_with(line,"- ") || starts_with(line,"* ") || starts_with(line,"+ ") {
            append_markdown(doc,"• ",get_style(theme,"markup.list.unnumbered"));
            inline_markdown(doc,theme,line[2..],Style {});
        } else if starts_with(line,"> ") {
            let style = get_style(theme,"markup.quote");
            append_markdown(doc,"│ ",style);
            inline_markdown(doc,theme,line[2..],style);
        } else if line == "---" || line == "***" {
            append_markdown(doc,"────────",get_style(theme,"ui.background.separator"));
        } else { inline_markdown(doc,theme,line,Style {}); }
    }
}

// Reuse document syntax for language-tagged examples in hover messages
// and completion details. Restrict native parsing to a single code sample
// so a large documentation page cannot displace every open language.
fn render_markdown(f: Frame&, doc: Markdown&, body: const u8[:]) {
    parse_markdown(doc,f.theme,body,f.color_swatches,f.color_values);
    if doc.code.len == 0 || f.syntax_spans.len > 0 { return; }
    var budget = 131072;
    for &code,i in doc.code {
        let text = doc.text[code.first..code.past];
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
            doc.spans.push(Highlight { start: code.first+span.start, end: code.first+span.end,
                                      style: span.style, order: order+span.order });
        }
        f.syntax_spans.clear();
    }
    sort(doc.spans) { a,b => a.start < b.start };
}
