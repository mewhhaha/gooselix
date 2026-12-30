// Parameter syntax and scales follow csscolorparser 0.8.4 (MIT).
// The caller enforces the narrower set of CSS functions accepted in
// Helix hover text and normalizes ASCII whitespace and case.
namespace css;
import std;
import math;
import view.graphics;
import term.ui.color.channels;
import term.ui.css_names;

enum Model { Rgb, Hsl, Hwb, Lab, Lch, Oklab, Oklch, Unknown }

fn model(name: const u8[:]) -> Model {
    if name == "rgb" || name == "rgba" { return Model.Rgb; }
    if name == "hsl" || name == "hsla" { return Model.Hsl; }
    if name == "hwb" { return Model.Hwb; }
    if name == "lab" { return Model.Lab; }
    if name == "lch" { return Model.Lch; }
    if name == "oklab" { return Model.Oklab; }
    if name == "oklch" { return Model.Oklch; }
    Model.Unknown
}

fn invalid() -> Channels, bool { return rgba(0.0,0.0,0.0,0.0),false; }

fn from_bytes(rgb: i64, a: i64) -> Channels {
    rgba(((rgb>>16)&255)/255.0,((rgb>>8)&255)/255.0,(rgb&255)/255.0,a/255.0)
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
    if n == 4 || n == 8 { return from_bytes(color>>8,color&255),true; }
    return from_bytes(color,255),true;
}

fn named(name: const u8[:]) -> Channels, bool {
    if name == "transparent" { return rgba(0.0,0.0,0.0,0.0),true; }
    var lo = 0;
    var hi = tui::CSS_COLORS.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        let cmp = compare(tui::CSS_COLORS[mid].name,name);
        if cmp < 0 { lo = mid+1; }
        else if cmp > 0 { hi = mid; }
        else { return from_bytes(tui::CSS_COLORS[mid].rgb,255),true; }
    }
    return invalid();
}

fn space(s: const u8[:], at: i64&) -> bool {
    let start = at;
    while at < s.len && s[at] == ' ' { at += 1; }
    return start != at;
}

fn parameter(s: const u8[:], at: i64&) -> const u8[:] {
    let start = at;
    var depth = 0;
    while at < s.len {
        let c = s[at];
        if depth == 0 && (c == ' ' || c == ',' || c == '/') { break; }
        if c == '(' { depth += 1; }
        else if c == ')' { depth = max(0,depth-1); }
        at += 1;
    }
    return s[start..at];
}

fn decimal(s: const u8[:]) -> f32, bool {
    let raw,ok = parse_flt(s);
    let value = raw as f32;
    return value,ok && is_finite(value);
}

fn angle(token: const u8[:]) -> f32, bool {
    if ends_with(token,"turn") {
        let v,ok = decimal(token[..token.len-4]);
        return v*360.0,ok;
    }
    if ends_with(token,"grad") {
        let v,ok = decimal(token[..token.len-4]);
        return v*360.0/400.0,ok;
    }
    if ends_with(token,"rad") {
        let v,ok = decimal(token[..token.len-3]);
        return v*((180.0/PI) as f32),ok;
    }
    if ends_with(token,"deg") { return decimal(token[..token.len-3]); }
    decimal(token)
}

fn number(mode: Model, index: i64, token: const u8[:]) -> f32, bool {
    if token == "none" { return 0.0,true; }
    let hue = mode == Model.Hsl || mode == Model.Hwb;
    let polar = mode == Model.Lch || mode == Model.Oklch;
    if (hue && index == 0) || (polar && index == 2) { return angle(token); }
    let percent = ends_with(token,"%");
    let v,ok = decimal(if percent { token[..token.len-1] } else { token });
    if !ok { return 0.0,false; }
    if !percent {
        if mode == Model.Rgb && index < 3 { return v/255.0,true; }
        return v,true;
    }
    let n = v/100.0;
    if mode == Model.Rgb || index == 3 || hue { return n,true; }
    let modern = mode == Model.Oklab || mode == Model.Oklch;
    if index == 0 { return if modern { n } else { n*100.0 },true; }
    if polar { return if modern { n*0.4 } else { n*150.0 },true; }
    let scale: f32 = if modern { 0.4 } else { 125.0 };
    return (n+1.0)*scale-scale,true;
}

fn absolute(mode: Model, params: const u8[:]) -> Channels, bool {
    var values: f32[4] = [0.0,0.0,0.0,1.0];
    var at = 0;
    let _ = space(params,at);
    for i in 4 {
        let token = parameter(params,at);
        if token.len == 0 { return invalid(); }
        let v,ok = number(mode,i,token);
        if !ok { return invalid(); }
        values[i] = v;
        let separated = space(params,at);
        if at == params.len {
            if i < 2 { return invalid(); }
            break;
        }
        if i >= 3 { return invalid(); }
        if params[at] == ',' || (i == 2 && params[at] == '/') {
            at += 1;
            let _ = space(params,at);
        } else if !separated { return invalid(); }
    }
    let x = values[0];
    let y = values[1];
    let z = values[2];
    let a = values[3].clamp(0.0,1.0);
    if mode == Model.Rgb {
        return rgba(x.clamp(0.0,1.0),y.clamp(0.0,1.0),z.clamp(0.0,1.0),a),true;
    }
    if mode == Model.Hsl || mode == Model.Hwb { return hue_color(x,y,z,mode == Model.Hwb,a),true; }
    let light = max(x,0.0);
    if mode == Model.Lch || mode == Model.Oklch {
        return lch_color(light,max(y,0.0),z,mode == Model.Oklch,a),true;
    }
    return lab_color(light,y,z,mode == Model.Oklab,a),true;
}

fn parse(value: const u8[:]) -> Channels, bool {
    if value.len == 0 { return invalid(); }
    if value[0] == '#' { return hex_color(value[1..]); }
    if value[value.len-1] != ')' { return named(value); }
    let open = find(value,"(");
    if open <= 0 { return invalid(); }
    let mode = model(value[..open]);
    if mode == Model.Unknown { return invalid(); }
    absolute(mode,value[open+1..value.len-1])
}
