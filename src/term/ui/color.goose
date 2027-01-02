// Port of helix-term/src/ui/color.rs. Color channels are stored as sRGB
// floats until compositing, then rounded to a terminal's 8-bit components.
namespace tui;
import std;
import math;
import tui.buffer;
import core.comment;
import term.ui.color.channels;
import term.ui.color.parser;

fn composite_rgba(r: f64, g: f64, b: f64, alpha: f64, background: i64) -> i64 {
    let c = css::rgba(r as f32, g as f32, b as f32, alpha as f32);
    css::composite(c, background)
}

// Compute the sRGB transfer exponent 2.4 (12/5) without a libm import.
fn linear(channel: i64) -> f64 {
    let x = (channel) / 255.0;
    if x <= 0.04045 { return x / 12.92; }
    let v = (x + 0.055) / 1.055;
    var root = 1.0;
    for _ in 9 { root = (4.0 * root + v / (root * root * root * root)) / 5.0; }
    v * v * root * root
}

// Preview colors have already been composited to eight bits per channel.
// Compute the transfer function once for each possible input.
var linear_channels: f64[256] = [0.0;256];
var channels_ready = false;

fn color_preview(rgb: i64) -> Style {
    if !channels_ready {
        for channel in 256 { linear_channels[channel] = linear(channel); }
        channels_ready = true;
    }
    let luminance = 0.2126 * linear_channels[(rgb >> 16) & 255] +
                    0.7152 * linear_channels[(rgb >> 8) & 255] +
                    0.0722 * linear_channels[rgb & 255];
    let dark = (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05);
    Style { fg: if dark { 0 } else { 0xffffff }, bg: rgb as i32, sub: DIM | REVERSED, .. }
}

fn color_swatch(base: Style, rgb: i64) -> Style {
    var style = base;
    // Reversal can replace an explicit background with an inherited
    // foreground. patch() would leave the old background in that case.
    if (style.add & REVERSED) != 0 { style.bg = style.fg; }
    style.fg = rgb as i32;
    style.add &= ~(DIM | REVERSED);
    style.sub |= DIM | REVERSED;
    style
}

fn decorate_colors(f: Frame&, size: i64, opts: const Options&) {
    f.color_swatches = opts.color_swatches;
    f.color_values = opts.color_values;
    if f.colors.len == 0 || (!opts.color_swatches && !opts.color_values) { return; }
    // The service normally supplies sorted starts in provider order.
    // Sorting is still needed for a mapped preview or an unsorted caller.
    for i in 1..f.colors.len {
        if f.colors[i-1].start > f.colors[i].start {
            sort(f.colors) { a, b => a.start < b.start || (a.start == b.start && a.order < b.order) };
            break;
        }
    }
    if !opts.color_swatches { return; }
    // Swatches affect layout and motion, even on a line outside the
    // viewport. Emit measured single-cell glyphs in source order. The
    // padding layer follows all reports at the same byte.
    var i = 0;
    while i < f.colors.len {
        let at = f.colors[i].start;
        let before = f.inlays.len;
        while i < f.colors.len && f.colors[i].start == at {
            let c = f.colors[i];
            i += 1;
            if c.end > size { continue; }
            let color = composite_rgba(c.r, c.g, c.b, c.a, f.base.bg);
            inlay(f, at, "■", color);
            f.inlays[f.inlays.len-1].columns = 1;
        }
        let count = f.inlays.len-before;
        for j in count {
            inlay(f, at, " ", f.base.fg);
            f.inlays[f.inlays.len-1].columns = 1;
            f.inlays[f.inlays.len-1].whitespace = true;
        }
    }
}

// Value overlays never affect layout. Preserve provider precedence
// across the left edge, but only composite the visible colors.
fn color_overlays(f: Frame&, size: i64, first: i64, past: i64) {
    if !f.color_values { return; }
    var end = -1;
    for &c in f.colors {
        if c.start >= past { break; }
        if c.start < end || c.end > size { continue; }
        end = c.end;
        if c.end <= first { continue; }
        let color = composite_rgba(c.r, c.g, c.b, c.a, f.base.bg);
        highlight_style(f, max(first, c.start), min(past, c.end), color_preview(color));
    }
}

fn css_space(c: u8) -> bool { c == ' ' || c == 9 || c == 10 || c == 12 || c == 13 }

fn lower_equal(word: const u8[:], name: const u8[:]) -> bool {
    if word.len != name.len { return false; }
    for ch, i in word {
        let lower = if 'A' <= ch && ch <= 'Z' { ch + 32 } else { ch };
        if lower != name[i] { return false; }
    }
    true
}

fn color_function(name: const u8[:]) -> bool {
    for s in ["rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch"] {
        if lower_equal(name, s) { return true; }
    }
    false
}

fn parse_css_color(raw: const u8[:], background: i64 = INHERIT) -> i64 {
    let start = hx::skip_space(raw, 0, raw.len);
    let value = raw[start..hx::trim_space_end(raw, start, raw.len)];
    if value.len == 0 { return INHERIT; }
    if value[0] == '#' {
        let c, ok = css::hex_color(value[1..]);
        return if ok { css::composite(c, background) } else { INHERIT };
    }
    // Normalize only the parser input. The original source offsets are
    // retained for hover highlights and Tailwind's resolved comments.
    var normalized: u8[>..] = [];
    for c, i in value {
        if c >= 128 { return INHERIT; }
        if c >= 'A' && c <= 'Z' || (c != ' ' && css_space(c)) {
            if normalized.len == 0 { normalized.append(value[..i]); }
            normalized.push(if css_space(c) { ' ' } else { c+32 });
        } else if normalized.len > 0 { normalized.push(c); }
    }
    let channels, ok = css::parse(if normalized.len > 0 { normalized } else { value });
    return if ok { css::composite(channels, background) } else { INHERIT };
}

struct CssColor { start: i64, end: i64, rgb: i64 }

fn css_identifier(c: u8) -> bool {
    ascii::is_alnum(c) || c == '_' || c == '-' || c == '\\' || c >= 128
}

fn css_word_end(text: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < text.len && css_identifier(text[p]) { p += 1; }
    p
}

fn css_quoted_end(text: const u8[:], start: i64) -> i64 {
    var p = start + 1;
    while p < text.len {
        if text[p] == '\\' { p += 2; }
        else if text[p] == text[start] { return p + 1; }
        else { p += 1; }
    }
    text.len
}

fn css_comment_end(text: const u8[:], start: i64) -> i64 {
    let end = find(text[start+2..], "*/");
    return if end < 0 { text.len } else { start + end + 4 };
}

fn css_function_end(text: const u8[:], open: i64) -> i64 {
    var p = open + 1;
    var depth = 1;
    while p < text.len {
        let c = text[p];
        if c == 39 || c == '"' { p = css_quoted_end(text, p); }
        else if c == '/' && starts_with(text[p..], "/*") { p = css_comment_end(text, p); }
        else if c == '\\' { p += 2; }
        else {
            if c == '(' { depth += 1; }
            if c == ')' { depth -= 1; }
            p += 1;
            if depth == 0 { return p; }
        }
    }
    -1
}

fn css_property_name(text: const u8[:], out: u8[>..]&) -> bool {
    var p = 0;
    var word: u8[>..] = [];
    while p < text.len {
        if text[p] == '/' && starts_with(text[p..], "/*") {
            let close = find(text[p+2..], "*/");
            if close < 0 { return false; }
            p += close + 4;
            word.push(' ');
        } else { word.push(text[p]); p += 1; }
    }
    let name = trim(word);
    if name.len == 0 { return false; }
    let first = name[0];
    if !ascii::is_alpha(first) && first != '-' && first != '_' && first != '$' && first != '@' {
        return false;
    }
    for c in name[1..] { if !ascii::is_alnum(c) && c != '-' && c != '_' { return false; } }
    out.append(name);
    to_lower(out);
    true
}

fn named_color_property(property: const u8[:]) -> bool {
    if starts_with(property, "--") || starts_with(property, "$") || starts_with(property, "@") ||
       ends_with(property, "-color") { return true; }
    var off = 0;
    for prefix in ["-webkit-", "-moz-", "-ms-", "-o-"] {
        if starts_with(property, prefix) { off = prefix.len; break; }
    }
    for key in ["color", "background", "background-image", "border", "border-top", "border-right",
        "border-bottom", "border-left", "border-block", "border-block-start", "border-block-end",
        "border-inline", "border-inline-start", "border-inline-end", "border-image", "border-image-source",
        "outline", "fill", "stroke", "text-stroke", "box-shadow", "text-shadow", "text-decoration",
        "text-emphasis", "column-rule", "filter", "backdrop-filter", "mask", "mask-image", "list-style",
        "list-style-image"] {
        if property[off..] == key { return true; }
    }
    false
}

fn declaration_value(text: const u8[:], start: i64) -> bool {
    // A selector such as red:blue can initially look like a declaration.
    var p = start;
    while p < text.len {
        let c = text[p];
        if c == 39 || c == '"' { p = css_quoted_end(text, p); }
        else if c == '/' && starts_with(text[p..], "/*") { p = css_comment_end(text, p); }
        else if c == '(' {
            p = css_function_end(text, p);
            if p < 0 { return false; }
        } else if c == '{' { return false; }
        else if c == ';' || c == '}' { return true; }
        else { p += 1; }
    }
    true
}

fn css_add(text: const u8[:], start: i64, end: i64, bg: i64, out: CssColor[>..]&) {
    let color = parse_css_color(text[start..end], bg);
    if color >= 0 { out.push(CssColor { start: start, end: end, rgb: color }); }
}

// Explicit literals in comments are useful even when a server returns the
// resolved value inside a declaration containing an unresolved variable.
fn comment_colors(text: const u8[:], start: i64, end: i64, bg: i64, out: CssColor[>..]&) {
    var p = start;
    while p < end {
        let c = text[p];
        if c == '#' && (p == 0 || (!css_identifier(text[p-1]) && text[p-1] != '#')) {
            let next = min(end, css_word_end(text, p+1));
            css_add(text, p, next, bg, out);
            p = next;
        } else if css_identifier(c) {
            let next = css_word_end(text, p);
            if next < end && text[next] == '(' && color_function(text[p..next]) {
                let close = css_function_end(text, next);
                if close >= 0 && close <= end {
                    if close == text.len || !css_identifier(text[close]) { css_add(text, p, close, bg, out); }
                    p = close;
                    continue;
                }
            }
            p = next;
        } else { p += 1; }
    }
}

fn hidden_comments(text: const u8[:], start: i64, end: i64, bg: i64, out: CssColor[>..]&) {
    var p = start;
    while p < end {
        let c = text[p];
        if c == 39 || c == '"' { p = css_quoted_end(text, p); }
        else if c == '/' && starts_with(text[p..], "/*") {
            let close = min(end, css_comment_end(text, p));
            comment_colors(text, p+2, close, bg, out);
            p = close;
        } else { p += 1; }
    }
}

fn css_color_ranges(text: const u8[:], bg: i64, out: CssColor[>..]&) {
    var p = 0;
    var statement = 0;
    var in_value = false;
    var named = false;
    var parens = 0;
    var property: u8[>..] = [];
    while p < text.len {
        let c = text[p];
        if c == 39 || c == '"' { p = css_quoted_end(text, p); }
        else if c == '/' && starts_with(text[p..], "/*") {
            let close = css_comment_end(text, p);
            comment_colors(text, p+2, close, bg, out);
            if trim(text[statement..p]).len == 0 { statement = close; }
            p = close;
        } else if parens == 0 && (c == '{' || c == '}' || c == ';') {
            in_value = false;
            named = false;
            p += 1;
            statement = p;
        } else if parens == 0 && c == '\n' {
            p += 1;
            statement = p;
        } else if parens == 0 && c == ':' {
            property.clear();
            in_value = css_property_name(text[statement..p], property) && declaration_value(text, p+1);
            named = in_value && named_color_property(property);
            p += 1;
        } else if in_value && c == '#' {
            let end = css_word_end(text, p+1);
            if p == 0 || (!css_identifier(text[p-1]) && text[p-1] != '#') { css_add(text, p, end, bg, out); }
            p = end;
        } else if css_identifier(c) {
            let end = css_word_end(text, p);
            let name = text[p..end];
            if end < text.len && text[end] == '(' {
                if lower_equal(name, "url") || lower_equal(name, "var") ||
                   lower_equal(name, "env") || lower_equal(name, "attr") {
                    let close = css_function_end(text, end);
                    let past = if close >= 0 { close } else { text.len };
                    if !lower_equal(name, "url") { hidden_comments(text, end+1, past, bg, out); }
                    p = past;
                    continue;
                }
                if in_value && color_function(name) {
                    let close = css_function_end(text, end);
                    if close >= 0 {
                        if close == text.len || !css_identifier(text[close]) { css_add(text, p, close, bg, out); }
                        p = close;
                        continue;
                    }
                }
            } else if in_value && named { css_add(text, p, end, bg, out); }
            p = end;
        } else {
            if c == '(' { parens += 1; }
            if c == ')' { parens = max(0, parens-1); }
            p += 1;
        }
    }
}
