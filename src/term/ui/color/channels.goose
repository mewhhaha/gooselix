// Color conversions adapted from csscolorparser 0.8.4 (MIT, see
// LICENSE-MIT). Helix composites normalized channels in single precision
// in helix-view/src/document.rs before rounding to terminal RGB.
namespace css;
import std;
import math;
import binary;
import view.graphics;

enum Model { Rgb, Hsl, Hwb, Hsv, Lab, Lch, Oklab, Oklch, Unknown }

struct Channels { r: f32, g: f32, b: f32, a: f32 }

fn rgba(r: f32, g: f32, b: f32, a: f32) -> Channels {
    Channels { r:r,g:g,b:b,a:a }
}

fn component(value: f32, alpha: f32, base: i64) -> i64 {
    let source = if is_finite(value) { value.clamp(0.0,1.0) } else { 0.0 as f32 };
    let mixed = source*alpha + (base as f32)/255.0*(1.0-alpha);
    floor(((mixed*255.0) as f64)+0.5) as i64
}

fn composite(c: Channels, bg: i64) -> i64 {
    let a = if bg < 0 || bg >= tui::INDEXED || !is_finite(c.a) { 1.0 as f32 }
            else { c.a.clamp(0.0,1.0) };
    (component(c.r,a,(bg >> 16) & 255) << 16) |
    (component(c.g,a,(bg >> 8) & 255) << 8) |
     component(c.b,a,bg & 255)
}

fn modulo(n: f32, base: f32) -> f32 { ((n%base)+base)%base }

fn hue_channel(low: f32, high: f32, angle: f32) -> f32 {
    let h = modulo(angle,6.0);
    if h < 1.0 { return low+(high-low)*h; }
    if h < 3.0 { return high; }
    if h < 4.0 { return low+(high-low)*(4.0-h); }
    low
}

fn hue_color(degrees: f32, second: f32, third: f32, mode: Model, a: f32) -> Channels {
    var s = second.clamp(0.0,1.0);
    var l = third.clamp(0.0,1.0);
    let hue = modulo(degrees,360.0)/60.0;
    if mode == Model.Hwb {
        if s+l >= 1.0 {
            let grey = s/(s+l);
            return rgba(grey,grey,grey,a);
        }
        let scale = 1.0-s-l;
        return rgba(hue_channel(0.0,1.0,hue+2.0)*scale+s,hue_channel(0.0,1.0,hue)*scale+s,
                    hue_channel(0.0,1.0,hue-2.0)*scale+s,a);
    }
    if mode == Model.Hsv {
        let v = l;
        l = (2.0-s)*v/2.0;
        if l == 1.0 { s = 0.0; }
        else if l != 0.0 {
            let scale = if l < 0.5 { l*2.0 } else { 2.0-l*2.0 };
            s = s*v/scale;
        }
    }
    if s == 0.0 { return rgba(l,l,l,a); }
    let high = if l < 0.5 { l*(1.0+s) } else { l+s-l*s };
    let low = 2.0*l-high;
    rgba(hue_channel(low,high,hue+2.0),hue_channel(low,high,hue),hue_channel(low,high,hue-2.0),a)
}

// Reduce to [-pi/2, pi/2] and evaluate the sine in f64. The terminal
// WebAssembly host has no libm sine, cosine or power imports.
fn sine(radians: f64, cosine: bool = false) -> f32 {
    let tau = PI*2.0;
    var x = radians%tau;
    // Shift the phase in double precision after range reduction.
    if cosine { x += PI/2.0; }
    if x > PI { x -= tau; }
    if x < -PI { x += tau; }
    if x > PI/2.0 { x = PI-x; }
    if x < -PI/2.0 { x = -PI-x; }
    var result = x;
    var term = x;
    for i in 1..10 {
        term *= -(x*x)/(2*i*(2*i+1));
        result += term;
    }
    result as f32
}

// sRGB transfer and Lab cube roots use small fixed exponents of a
// positive f32 base. Use a power of two and a mantissa
// near one, so the log series has |z| <= 0.172. Reducing the exponential
// by ln(2) keeps both series accurate beyond the final f32 rounding.
fn positive_power(x: f32, power: f64) -> f32 {
    if !is_finite(x) || x <= 0.0 { return x; }
    let bits = binary::bits_of_f64(x);
    var exponent = ((bits >> 52) as i64)-1023;
    var m = binary::f64_of_bits((bits & 0x000fffffffffffff) | 0x3ff0000000000000);
    if m > 1.414213562373095 {
        m *= 0.5;
        exponent += 1;
    }
    let z = (m-1.0)/(m+1.0);
    let z2 = z*z;
    var term = z;
    var sum = z;
    for i in 1..11 {
        term *= z2;
        sum += term/(2*i+1);
    }
    let ln2 = 0.6931471805599453;
    let y = power*(2.0*sum+exponent*ln2);
    let shift = floor(y/ln2+0.5);
    let scale = binary::f64_of_bits(((shift+1023.0) as u64) << 52);
    let r = y-shift*ln2;
    var result = 1.0;
    for i in 14 { result = 1.0+r*result/(14-i); }
    return (result*scale) as f32;
}

fn gamma_srgb(x: f32) -> f32 {
    if x < 0.0031308 { return 12.92*x; }
    // Even at x = 1, the final multiply and subtraction round to just
    // below one. This matters when compositing 50% white on black.
    return 1.055*positive_power(x,(1.0/2.4) as f32)-0.055;
}

fn cube(x: f32) -> f32 { x*x*x }
fn reverse_lab(x: f32) -> f32 {
    let delta: f32 = 6.0/29.0;
    if x > delta { return cube(x); }
    (x - ((16.0/116.0) as f32))*3.0*(delta*delta)
}

// The fork's parser uses a D65 reference white for Lab. OKLab uses the
// inverse LMS transform. Both conversions produce linear sRGB.
fn lab_color(l: f32, ch1: f32, ch2: f32, ok: bool, alpha: f32) -> Channels {
    var r: f32 = 0.0;
    var g: f32 = 0.0;
    var b: f32 = 0.0;
    if ok {
        let ll = cube(l + 0.3963377774*ch1 + 0.2158037573*ch2);
        let mm = cube(l - 0.1055613458*ch1 - 0.0638541728*ch2);
        let ss = cube(l - 0.0894841775*ch1 - 1.2914855480*ch2);
        r = 4.0767416621*ll - 3.3077115913*mm + 0.2309699292*ss;
        g = -1.2684380046*ll + 2.6097574011*mm - 0.3413193965*ss;
        b = -0.0041960863*ll - 0.7034186147*mm + 1.7076147010*ss;
    } else {
        let t = (l+16.0)/116.0;
        let x = 0.95047*reverse_lab(t+ch1/500.0);
        let y = reverse_lab(t);
        let z = 1.08883*reverse_lab(t-ch2/200.0);
        r = 3.2404542*x - 1.5371385*y - 0.4985314*z;
        g = -0.9692660*x + 1.8760108*y + 0.0415560*z;
        b = 0.0556434*x - 0.2040259*y + 1.0572252*z;
    }
    rgba(gamma_srgb(r),gamma_srgb(g),gamma_srgb(b),alpha)
}

fn lch_color(l: f32, c: f32, hue: f32, ok: bool, alpha: f32) -> Channels {
    let radians = hue*((PI/180.0) as f32);
    let x = c*sine(radians,true);
    let y = c*sine(radians);
    lab_color(l,x,y,ok,alpha)
}
