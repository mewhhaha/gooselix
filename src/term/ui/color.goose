// Port of helix-term/src/ui/color.rs. Color channels are stored as sRGB
// floats until compositing, then rounded to a terminal's 8-bit components.
namespace tui;
import std;
import math;
import tui.buffer;
import term.ui.css_names;

fn component(value: f64, alpha: f64, base: i64) -> i64 {
    let source = if is_finite(value) { clamp(value,0.0,1.0) } else { 0.0 };
    return floor(source * 255.0 * alpha + (base) * (1.0 - alpha) + 0.5) as i64;
}

fn composite_rgba(r: f64, g: f64, b: f64, alpha: f64, background: i64) -> i64 {
    let a = if background < 0 || background >= INDEXED || !is_finite(alpha) { 1.0 }
            else { clamp(alpha,0.0,1.0) };
    return (component(r,a,(background >> 16) & 255) << 16) |
           (component(g,a,(background >> 8) & 255) << 8) |
           component(b,a,background & 255);
}

// The WASM host has sqrt but no libm pow import. Use Newton iteration for
// the rational exponents 2.4 (12/5) and 1/2.4 (5/12) in the sRGB transfer.
fn linear(channel: i64) -> f64 {
    let x = (channel) / 255.0;
    if x <= 0.04045 { return x / 12.92; }
    let v = (x + 0.055) / 1.055;
    var root = 1.0;
    for _ in 9 { root = (4.0 * root + v / (root * root * root * root)) / 5.0; }
    v * v * root * root
}

fn gamma_srgb(x: f64) -> f64 {
    if x <= 0.0031308 { return 12.92 * x; }
    if x >= 1.0 { return 1.0; }
    var third = 1.0;
    for _ in 11 { third = (2.0 * third + x / (third * third)) / 3.0; }
    1.055 * third * sqrt(sqrt(third)) - 0.055
}

fn color_preview(rgb: i64) -> Style {
    let luminance = 0.2126 * linear((rgb >> 16) & 255) +
                    0.7152 * linear((rgb >> 8) & 255) + 0.0722 * linear(rgb & 255);
    let dark = (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05);
    Style { fg: if dark { 0 } else { 0xffffff }, bg: rgb, sub: DIM | REVERSED, .. }
}

fn color_swatch(base: Style, rgb: i64) -> Style {
    let bg = if (base.add & REVERSED) != 0 { base.fg } else { base.bg };
    patch(base,Style { fg: rgb, bg: bg, sub: DIM | REVERSED, .. })
}

fn decorate_colors(f: Frame&, size: i64, opts: const Options&) {
    f.color_swatches = opts.color_swatches;
    f.color_values = opts.color_values;
    if f.colors.len == 0 || (!opts.color_swatches && !opts.color_values) { return; }
    // The service normally supplies sorted starts in provider order.
    // Sorting is still needed for a mapped preview or an unsorted caller.
    for i in 1..f.colors.len {
        if f.colors[i-1].start > f.colors[i].start {
            sort(f.colors) { a,b => a.start < b.start || (a.start == b.start && a.order < b.order) };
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
            let color = composite_rgba(c.r,c.g,c.b,c.a,f.base.bg);
            inlay(f,at,"■",color);
            f.inlays[f.inlays.len-1].columns = 1;
        }
        let count = f.inlays.len-before;
        for j in count {
            inlay(f,at," ",f.base.fg);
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
        let color = composite_rgba(c.r,c.g,c.b,c.a,f.base.bg);
        highlight_style(f,max(first,c.start),min(past,c.end),color_preview(color));
    }
}

fn named_color(name: const u8[:]) -> i64 {
    var lo = 0;
    var hi = CSS_COLORS.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        let cmp = compare(CSS_COLORS[mid].name,name);
        if cmp < 0 { lo = mid + 1; }
        else if cmp > 0 { hi = mid; }
        else { return CSS_COLORS[mid].rgb; }
    }
    INHERIT
}

fn css_hex(raw: const u8[:], bg: i64) -> i64 {
    if raw.len == 4 || raw.len == 7 { return from_hex(raw); }
    if raw.len != 5 && raw.len != 9 { return INHERIT; }
    let short = raw.len == 5;
    var color = 0;
    for i in 1..raw.len {
        let n = nibble(raw[i]);
        if n < 0 { return INHERIT; }
        color = if short { color * 256 + n * 17 } else { color * 16 + n };
    }
    return composite_rgba((((color >> 24) & 255)) / 255.0,
                          (((color >> 16) & 255)) / 255.0,
                          (((color >> 8) & 255)) / 255.0,
                          ((color & 255)) / 255.0,bg);
}

fn css_space(c: u8) -> bool { c == ' ' || c == 9 || c == 10 || c == 12 || c == 13 }

fn lower_equal(word: const u8[:], name: const u8[:]) -> bool {
    if word.len != name.len { return false; }
    for ch,i in word {
        let lower = if 'A' <= ch && ch <= 'Z' { ch + 32 } else { ch };
        if lower != name[i] { return false; }
    }
    true
}

fn color_function(name: const u8[:]) -> bool {
    for s in ["rgb","rgba","hsl","hsla","hwb","lab","lch","oklab","oklch"] {
        if lower_equal(name,s) { return true; }
    }
    false
}

fn css_number(token: const u8[:], percent: f64, angle: bool = false) -> f64, bool {
    var n = token.len;
    var scale = 1.0;
    if angle {
        if ends_with(token,"turn") { n -= 4; scale = 360.0; }
        else if ends_with(token,"grad") { n -= 4; scale = 0.9; }
        else if ends_with(token,"rad") { n -= 3; scale = 180.0 / PI; }
        else if ends_with(token,"deg") { n -= 3; }
    } else if ends_with(token,"%") { n -= 1; scale = percent / 100.0; }
    if n < 1 || n > 64 { return 0.0,false; }
    var tmp: u8[..64] = [];
    tmp.append(token[..n]);
    let v,ok = parse_flt(tmp[..]);
    let value = v * scale;
    return value,ok && is_finite(value) && abs(value) < 1.0e12;
}

// Sine for color angles, reduced to [-pi/2, pi/2]. The degree-15
// expansion's truncation error is below an 8-bit channel's precision.
fn sine(degrees: f64) -> f64 {
    var h = degrees - 360.0 * floor((degrees + 180.0) / 360.0);
    if h > 90.0 { h = 180.0 - h; }
    if h < -90.0 { h = -180.0 - h; }
    let x = h * PI / 180.0;
    var result = x;
    var term = x;
    for i in 1..8 {
        term *= -(x * x) / ((2 * i * (2 * i + 1)));
        result += term;
    }
    result
}

fn hue_channel(hue: f64, offset: f64) -> f64 {
    let h = hue / 60.0 + offset;
    let x = h - 6.0 * floor(h / 6.0);
    clamp(abs(x - 3.0) - 1.0,0.0,1.0)
}

fn hue_color(hue: f64, second: f64, third: f64, hwb: bool, a: f64, bg: i64) -> i64 {
    let s = clamp(second,0.0,1.0);
    let l = clamp(third,0.0,1.0);
    let chroma = if hwb { max(0.0,1.0 - s - l) } else { (1.0 - abs(2.0*l - 1.0))*s };
    let m = if hwb { s / max(1.0,s+l) } else { l - chroma / 2.0 };
    return composite_rgba(hue_channel(hue,0.0)*chroma + m,hue_channel(hue,4.0)*chroma + m,
                          hue_channel(hue,2.0)*chroma + m,a,bg);
}

fn cube(x: f64) -> f64 { x*x*x }
fn reverse_lab(x: f64) -> f64 {
    return if x > 6.0 / 29.0 { cube(x) } else { (116.0*x - 16.0) * 27.0 / 24389.0 };
}

// CIE Lab D50 -> linear sRGB D65 (Bradford adaptation), and OKLab ->
// LMS -> linear sRGB. Matrices follow CSS Color 4, sample conversions.
fn lab_color(l: f64, ch1: f64, ch2: f64, ok: bool, alpha: f64, bg: i64) -> i64 {
    var r = 0.0;
    var g = 0.0;
    var b = 0.0;
    if ok {
        let ll = cube(l + 0.3963377774*ch1 + 0.2158037573*ch2);
        let mm = cube(l - 0.1055613458*ch1 - 0.0638541728*ch2);
        let ss = cube(l - 0.0894841775*ch1 - 1.2914855480*ch2);
        r = 4.0767416621*ll - 3.3077115913*mm + 0.2309699292*ss;
        g = -1.2684380046*ll + 2.6097574011*mm - 0.3413193965*ss;
        b = -0.0041960863*ll - 0.7034186147*mm + 1.7076147010*ss;
    } else {
        let t = (l + 16.0) / 116.0;
        let x = 0.9642956764 * reverse_lab(t + ch1 / 500.0);
        let y = reverse_lab(t);
        let z = 0.8251046025 * reverse_lab(t - ch2 / 200.0);
        r = 3.1341359569*x - 1.6173863322*y - 0.4906619460*z;
        g = -0.9787955029*x + 1.9162545673*y + 0.0334427312*z;
        b = 0.0719553799*x - 0.2289768264*y + 1.4053860583*z;
    }
    return composite_rgba(gamma_srgb(r),gamma_srgb(g),gamma_srgb(b),alpha,bg);
}

fn css_function(name: const u8[:], params: const u8[:], bg: i64) -> i64 {
    if !color_function(name) { return INHERIT; }
    let hue = starts_with(name,"hs") || name == "hwb";
    let ok_lab = starts_with(name,"ok");
    let polar = ends_with(name,"lch");
    let rgb = starts_with(name,"rgb");
    var values: f64[4] = [0.0,0.0,0.0,1.0];
    var count = 0;
    var pos = 0;
    var comma = false;
    while pos < params.len && css_space(params[pos]) { pos += 1; }
    while pos < params.len {
        if count >= 4 { return INHERIT; }
        let start = pos;
        while pos < params.len && !css_space(params[pos]) && params[pos] != ',' && params[pos] != '/' {
            pos += 1;
        }
        let angle = (hue && count == 0) || (polar && count == 2);
        let scale = if count == 3 || hue { 1.0 } else if rgb { 255.0 }
            else if ok_lab { if count == 0 { 1.0 } else { 0.4 } }
            else if count == 0 { 100.0 } else if polar { 150.0 } else { 125.0 };
        let value,valid = css_number(params[start..pos],scale,angle);
        if !valid { return INHERIT; }
        values[count] = value;
        count += 1;
        while pos < params.len && css_space(params[pos]) { pos += 1; }
        if pos >= params.len { break; }
        if params[pos] == ',' || params[pos] == '/' {
            if params[pos] == '/' {
                if count != 3 || comma { return INHERIT; }
            } else {
                if count > 1 && !comma { return INHERIT; }
                comma = true;
            }
            pos += 1;
            while pos < params.len && css_space(params[pos]) { pos += 1; }
            if pos == params.len { return INHERIT; }
        } else if comma || count == 3 { return INHERIT; }
    }
    if count < 3 { return INHERIT; }
    let a = values[3];
    if rgb { return composite_rgba(values[0]/255.0,values[1]/255.0,values[2]/255.0,a,bg); }
    if hue { return hue_color(values[0],values[1],values[2],name == "hwb",a,bg); }
    let x = if polar { values[1] * sine(values[2]+90.0) } else { values[1] };
    let y = if polar { values[1] * sine(values[2]) } else { values[2] };
    return lab_color(values[0],x,y,ok_lab,a,bg);
}

fn parse_css_color(raw: const u8[:], background: i64 = INHERIT) -> i64 {
    let value = trim(raw);
    if value.len == 0 || value.len > 512 { return INHERIT; }
    if value[0] == '#' { return css_hex(value,background); }
    var lower: u8[..512] = [];
    lower.append(value);
    to_lower(lower[..]);
    if lower == "transparent" { return composite_rgba(0.0,0.0,0.0,0.0,background); }
    if lower[lower.len-1] != ')' { return named_color(lower); }
    let open = find(lower,"(");
    if open <= 0 { return INHERIT; }
    return css_function(lower[..open],lower[open+1..lower.len-1],background);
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
    let end = find(text[start+2..],"*/");
    return if end < 0 { text.len } else { start + end + 4 };
}

fn css_function_end(text: const u8[:], open: i64) -> i64 {
    var p = open + 1;
    var depth = 1;
    while p < text.len {
        let c = text[p];
        if c == 39 || c == '"' { p = css_quoted_end(text,p); }
        else if c == '/' && starts_with(text[p..],"/*") { p = css_comment_end(text,p); }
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
        if text[p] == '/' && starts_with(text[p..],"/*") {
            let close = find(text[p+2..],"*/");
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
    if starts_with(property,"--") || starts_with(property,"$") || starts_with(property,"@") ||
       ends_with(property,"-color") { return true; }
    var off = 0;
    for prefix in ["-webkit-","-moz-","-ms-","-o-"] {
        if starts_with(property,prefix) { off = prefix.len; break; }
    }
    for key in ["color","background","background-image","border","border-top","border-right",
        "border-bottom","border-left","border-block","border-block-start","border-block-end",
        "border-inline","border-inline-start","border-inline-end","border-image","border-image-source",
        "outline","fill","stroke","text-stroke","box-shadow","text-shadow","text-decoration",
        "text-emphasis","column-rule","filter","backdrop-filter","mask","mask-image","list-style",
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
        if c == 39 || c == '"' { p = css_quoted_end(text,p); }
        else if c == '/' && starts_with(text[p..],"/*") { p = css_comment_end(text,p); }
        else if c == '(' {
            p = css_function_end(text,p);
            if p < 0 { return false; }
        } else if c == '{' { return false; }
        else if c == ';' || c == '}' { return true; }
        else { p += 1; }
    }
    true
}

fn css_add(text: const u8[:], start: i64, end: i64, bg: i64, out: CssColor[>..]&) {
    let color = parse_css_color(text[start..end],bg);
    if color >= 0 { out.push(CssColor { start: start, end: end, rgb: color }); }
}

// Explicit literals in comments are useful even when a server returns the
// resolved value inside a declaration containing an unresolved variable.
fn comment_colors(text: const u8[:], start: i64, end: i64, bg: i64, out: CssColor[>..]&) {
    var p = start;
    while p < end {
        let c = text[p];
        if c == '#' && (p == 0 || (!css_identifier(text[p-1]) && text[p-1] != '#')) {
            let next = min(end,css_word_end(text,p+1));
            css_add(text,p,next,bg,out);
            p = next;
        } else if css_identifier(c) {
            let next = css_word_end(text,p);
            if next < end && text[next] == '(' && color_function(text[p..next]) {
                let close = css_function_end(text,next);
                if close >= 0 && close <= end {
                    if close == text.len || !css_identifier(text[close]) { css_add(text,p,close,bg,out); }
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
        if c == 39 || c == '"' { p = css_quoted_end(text,p); }
        else if c == '/' && starts_with(text[p..],"/*") {
            let close = min(end,css_comment_end(text,p));
            comment_colors(text,p+2,close,bg,out);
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
        if c == 39 || c == '"' { p = css_quoted_end(text,p); }
        else if c == '/' && starts_with(text[p..],"/*") {
            let close = css_comment_end(text,p);
            comment_colors(text,p+2,close,bg,out);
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
            in_value = css_property_name(text[statement..p],property) && declaration_value(text,p+1);
            named = in_value && named_color_property(property);
            p += 1;
        } else if in_value && c == '#' {
            let end = css_word_end(text,p+1);
            if p == 0 || (!css_identifier(text[p-1]) && text[p-1] != '#') { css_add(text,p,end,bg,out); }
            p = end;
        } else if css_identifier(c) {
            let end = css_word_end(text,p);
            let name = text[p..end];
            if end < text.len && text[end] == '(' {
                if lower_equal(name,"url") || lower_equal(name,"var") ||
                   lower_equal(name,"env") || lower_equal(name,"attr") {
                    let close = css_function_end(text,end);
                    let past = if close >= 0 { close } else { text.len };
                    if !lower_equal(name,"url") { hidden_comments(text,end+1,past,bg,out); }
                    p = past;
                    continue;
                }
                if in_value && color_function(name) {
                    let close = css_function_end(text,end);
                    if close >= 0 {
                        if close == text.len || !css_identifier(text[close]) { css_add(text,p,close,bg,out); }
                        p = close;
                        continue;
                    }
                }
            } else if in_value && named { css_add(text,p,end,bg,out); }
            p = end;
        } else {
            if c == '(' { parens += 1; }
            if c == ')' { parens = max(0,parens-1); }
            p += 1;
        }
    }
}
