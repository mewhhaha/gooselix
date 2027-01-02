// Parameter syntax and scales follow csscolorparser 0.8.4 (MIT).
// The caller enforces the narrower set of CSS functions accepted in
// Helix hover text and normalizes ASCII whitespace and case.
namespace css;
import std;
import math;
import view.graphics;
import term.ui.color.channels;
import term.ui.color.coordinates;
import term.ui.color.expression;
import term.ui.css_names;

fn model(name: const u8[:], nested: bool) -> Model {
    if name == "rgb" || name == "rgba" { return Model.Rgb; }
    if name == "hsl" || name == "hsla" { return Model.Hsl; }
    if name == "hwb" || nested && name == "hwba" { return Model.Hwb; }
    if nested && (name == "hsv" || name == "hsva") { return Model.Hsv; }
    if name == "lab" { return Model.Lab; }
    if name == "lch" { return Model.Lch; }
    if name == "oklab" { return Model.Oklab; }
    if name == "oklch" { return Model.Oklch; }
    Model.Unknown
}

fn invalid() -> Channels, bool { return rgba(0.0, 0.0, 0.0, 0.0), false; }

fn from_bytes(rgb: i64, a: i64) -> Channels {
    rgba(((rgb>>16)&255)/255.0, ((rgb>>8)&255)/255.0, (rgb&255)/255.0, a/255.0)
}

fn hex_color(digits: const u8[:]) -> Channels, bool {
    let n = digits.len;
    if n != 3 && n != 4 && n != 6 && n != 8 { return invalid(); }
    var color = 0;
    for digit in digits {
        let v = tui::nibble(digit);
        if v < 0 { return invalid(); }
        color = if n <= 4 { color*256+v*17 } else { color*16+v };
    }
    if n == 4 || n == 8 { return from_bytes(color>>8, color&255), true; }
    return from_bytes(color, 255), true;
}

fn named(name: const u8[:]) -> Channels, bool {
    if name == "transparent" { return rgba(0.0, 0.0, 0.0, 0.0), true; }
    var lo = 0;
    var hi = tui::CSS_COLORS.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        let cmp = compare(tui::CSS_COLORS[mid].name, name);
        if cmp < 0 { lo = mid+1; }
        else if cmp > 0 { hi = mid; }
        else { return from_bytes(tui::CSS_COLORS[mid].rgb, 255), true; }
    }
    return invalid();
}

fn parameter(s: const u8[:], at: i64&) -> const u8[:] {
    let start = at;
    var depth = 0;
    while at < s.len {
        let c = s[at];
        if depth == 0 && (c == ' ' || c == ',' || c == '/') { break; }
        if c == '(' { depth += 1; }
        else if c == ')' { depth = max(0, depth-1); }
        at += 1;
    }
    return s[start..at];
}

fn angle(token: const u8[:]) -> f32, bool {
    if ends_with(token, "turn") {
        let v, ok = decimal(token[..token.len-4]);
        return v*360.0, ok;
    }
    if ends_with(token, "grad") {
        let v, ok = decimal(token[..token.len-4]);
        return v*360.0/400.0, ok;
    }
    if ends_with(token, "rad") {
        let v, ok = decimal(token[..token.len-3]);
        return v*((180.0/PI) as f32), ok;
    }
    if ends_with(token, "deg") { return decimal(token[..token.len-3]); }
    decimal(token)
}

fn number(mode: Model, index: i64, token: const u8[:]) -> f32, bool {
    if token == "none" { return 0.0, true; }
    let hue = mode == Model.Hsl || mode == Model.Hsv || mode == Model.Hwb;
    let polar = mode == Model.Lch || mode == Model.Oklch;
    if (hue && index == 0) || (polar && index == 2) { return angle(token); }
    let percent = ends_with(token, "%");
    let v, ok = decimal(if percent { token[..token.len-1] } else { token });
    if !ok { return 0.0, false; }
    if !percent {
        if mode == Model.Rgb && index < 3 { return v/255.0, true; }
        return v, true;
    }
    let n = v/100.0;
    if mode == Model.Rgb || index == 3 || hue { return n, true; }
    let modern = mode == Model.Oklab || mode == Model.Oklch;
    if index == 0 { return if modern { n } else { n*100.0 }, true; }
    if polar { return if modern { n*0.4 } else { n*150.0 }, true; }
    let scale: f32 = if modern { 0.4 } else { 125.0 };
    return (n+1.0)*scale-scale, true;
}

fn absolute(mode: Model, params: const u8[:]) -> Channels, bool {
    var values: f32[4] = [0.0, 0.0, 0.0, 1.0];
    var at = 0;
    for i in 4 {
        let token = parameter(params, at);
        if token.len == 0 { return invalid(); }
        let v, ok = number(mode, i, token);
        if !ok { return invalid(); }
        values[i] = v;
        let separated = space(params, at);
        if at == params.len {
            if i < 2 { return invalid(); }
            break;
        }
        if i >= 3 { return invalid(); }
        if params[at] == ',' || (i == 2 && params[at] == '/') {
            at += 1;
            let _ = space(params, at);
        } else if !separated { return invalid(); }
    }
    return assemble(mode, values, false), true;
}

fn assemble(mode: Model, values: const f32[4]&, relative: bool) -> Channels {
    let x = values[0];
    let y = values[1];
    let z = values[2];
    let a = if relative { values[3] } else { values[3].clamp(0.0, 1.0) };
    if mode == Model.Rgb {
        if relative { return rgba(x/255.0, y/255.0, z/255.0, a); }
        return rgba(x.clamp(0.0, 1.0), y.clamp(0.0, 1.0), z.clamp(0.0, 1.0), a);
    }
    if mode == Model.Hsl || mode == Model.Hsv || mode == Model.Hwb {
        if relative { return hue_color(x, y/100.0, z/100.0, mode, a); }
        return hue_color(x, y, z, mode, a);
    }
    let light = max(x, 0.0);
    if mode == Model.Lch || mode == Model.Oklch {
        return lch_color(light, max(y, 0.0), z, mode == Model.Oklch, a);
    }
    return lab_color(light, y, z, mode == Model.Oklab, a);
}

fn relative_color(mode: Model, origin: Channels, params: const u8[:]) -> Channels, bool {
    let vars = variables(mode, origin);
    let names = channel_names(mode);
    var values: f32[4] = [0.0, 0.0, 0.0, vars[3]];
    var at = 0;
    for i in 4 {
        let s = parameter(params, at);
        if s.len == 0 { return invalid(); }
        let v, ok = evaluate(s, names, vars);
        if !ok { return invalid(); }
        values[i] = v;
        let separated = space(params, at);
        if i < 2 {
            if !separated { return invalid(); }
        } else if at == params.len { break; }
        else if i == 2 && params[at] == '/' {
            at += 1;
            let _ = space(params, at);
        } else { return invalid(); }
    }
    return assemble(mode, values, true), true;
}

// Only the outermost color passes through Helix's CSS syntax gate.
// An origin can use the underlying parser's extra HSV and hex forms.
recursive fn parse(value: const u8[:], depth: i64 = 0) -> Channels, bool {
    if depth > MAX_DEPTH || value.len == 0 { return invalid(); }
    if value[0] == '#' { return hex_color(value[1..]); }
    if value[value.len-1] != ')' {
        if depth > 0 {
            let color, ok = hex_color(value);
            if ok { return color, true; }
        }
        return named(value);
    }
    let open = find(value, "(");
    if open <= 0 { return invalid(); }
    let mode = model(value[..open], depth > 0);
    if mode == Model.Unknown { return invalid(); }
    let params = value[open+1..value.len-1];
    var at = 0;
    let _ = space(params, at);
    if !starts_with(params[at..], "from ") { return absolute(mode, params[at..]); }
    at += 4;
    let _ = space(params, at);
    let source = parameter(params, at);
    if !space(params, at) { return invalid(); }
    let origin, ok = parse(source, depth+1);
    if !ok { return invalid(); }
    relative_color(mode, origin, params[at..])
}
