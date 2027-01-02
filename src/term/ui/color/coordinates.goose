// Inverse transforms for the origin of a relative CSS color. Adapted
// from csscolorparser 0.8.4 (MIT, see LICENSE-MIT). The variables are
// expressed in each function's units, including degrees for polar hues.
namespace css;
import std;
import math;
import term.ui.color.channels;

fn to_linear(x: f32) -> f32 {
    if x < 0.04045 { return x/12.92; }
    positive_power((x+0.055)/1.055, 2.4 as f32)
}

fn cube_root(x: f32) -> f32 {
    if x < 0.0 { return -positive_power(-x, 1.0/3.0); }
    positive_power(x, 1.0/3.0)
}

fn lab_f(t: f32) -> f32 {
    let delta: f32 = 6.0/29.0;
    let d2 = delta*delta;
    if t > d2*delta { return cube_root(t); }
    t/(3.0*d2) + ((4.0/29.0) as f32)
}

// atan2 for the two chromatic axes. Swap the axes and subtract pi/4
// when needed so the arctangent series sees |t| <= tan(pi/8).
fn polar_angle(b: f64, a: f64) -> f32 {
    if a == 0.0 && b == 0.0 { return 0.0; }
    let x = if a < 0.0 { -a } else { a };
    let y = if b < 0.0 { -b } else { b };
    var t = min(x, y)/max(x, y);
    var angle = 0.0;
    if t > 0.414213562373095 {
        t = (t-1.0)/(t+1.0);
        angle = PI/4.0;
    }
    var term = t;
    for i in 20 {
        angle += term/(2*i+1);
        term *= -t*t;
    }
    if y > x { angle = PI/2.0-angle; }
    if a < 0.0 { angle = PI-angle; }
    if b < 0.0 { angle = -angle; }
    angle as f32
}

fn lab_variables(mode: Model, c: Channels) -> f32[4] {
    let r = to_linear(c.r);
    let g = to_linear(c.g);
    let b = to_linear(c.b);
    var light: f32 = 0.0;
    var u: f32 = 0.0;
    var v: f32 = 0.0;
    if mode == Model.Oklab || mode == Model.Oklch {
        let ll = cube_root(0.4122214708*r + 0.5363325363*g + 0.0514459929*b);
        let mm = cube_root(0.2119034982*r + 0.6806995451*g + 0.1073969566*b);
        let ss = cube_root(0.0883024619*r + 0.2817188376*g + 0.6299787005*b);
        light = 0.2104542553*ll + 0.7936177850*mm - 0.0040720468*ss;
        u = 1.9779984951*ll - 2.4285922050*mm + 0.4505937099*ss;
        v = 0.0259040371*ll + 0.7827717662*mm - 0.8086757660*ss;
    } else {
        let x = lab_f((0.4124564*r + 0.3575761*g + 0.1804375*b)/0.95047);
        let y = lab_f(0.2126729*r + 0.7151522*g + 0.0721750*b);
        let z = lab_f((0.0193339*r + 0.1191920*g + 0.9503041*b)/1.08883);
        light = 116.0*y-16.0;
        u = 500.0*(x-y);
        v = 200.0*(y-z);
    }
    let alpha = c.a.clamp(0.0, 1.0);
    if mode == Model.Lab || mode == Model.Oklab { return [light, u, v, alpha]; }
    let degrees = polar_angle(v, u)*((180.0/PI) as f32);
    [light, sqrt(u*u+v*v), degrees, alpha]
}

fn variables(mode: Model, c: Channels) -> f32[4] {
    if mode == Model.Rgb { return [c.r*255.0, c.g*255.0, c.b*255.0, c.a]; }
    if mode != Model.Hsl && mode != Model.Hsv && mode != Model.Hwb { return lab_variables(mode, c); }
    let r = c.r.clamp(0.0, 1.0);
    let g = c.g.clamp(0.0, 1.0);
    let b = c.b.clamp(0.0, 1.0);
    let alpha = c.a.clamp(0.0, 1.0);
    let low = min(r, min(g, b));
    let high = max(r, max(g, b));
    let d = high-low;
    var hue: f32 = 0.0;
    if low != high {
        let dr = (high-r)/d;
        let dg = (high-g)/d;
        let db = (high-b)/d;
        let h = if high == r { db-dg } else if high == g { 2.0+dr-db } else { 4.0+dg-dr };
        hue = modulo(h*60.0, 360.0);
    }
    if mode == Model.Hwb { return [hue, low*100.0, (1.0-high)*100.0, alpha]; }
    let light = (high+low)/2.0;
    var s: f32 = 0.0;
    if low != high {
        if mode == Model.Hsv { s = d/high; }
        else if light < 0.5 { s = d/(high+low); }
        else { s = d/(2.0-high-low); }
    }
    let value = if mode == Model.Hsv { high } else { light };
    [hue, s.clamp(0.0, 1.0)*100.0, value*100.0, alpha]
}
