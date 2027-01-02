// Single-precision sin/cos for CSS LCh hues. Coefficients and range
// reduction adapted from Arm optimized-routines, math/sincosf.h and
// math/sincosf_data.c at 5ae4cb7a23ba9d7e1de580deb2c890d555e00639.
// Copyright (c) 2018-2026, Arm Limited. MIT, see LICENSE-Arm.
namespace css;
import std;
import math;
import binary;

// Overlapping 32-bit windows into 4/pi, eight new bits per entry.
const INV_PIO4: u64[24] = [
    0xa2,       0xa2f9,     0xa2f983,   0xa2f9836e,
    0xf9836e4e, 0x836e4e44, 0x6e4e4415, 0x4e441529,
    0x441529fc, 0x1529fc27, 0x29fc2757, 0xfc2757d1,
    0x2757d1f5, 0x57d1f534, 0xd1f534dd, 0xf534ddc0,
    0x34ddc0db, 0xddc0db62, 0xc0db6295, 0xdb629599,
    0x6295993c, 0x95993c43, 0x993c4390, 0x3c439041
];

// The residual lies within +/-pi/4. The quadrant tells us which
// polynomial gives each axis and what sign to apply.
fn reduced_angle(radians: f32) -> f64, i64 {
    let x: f64 = radians;
    if x > -120.0 && x < 120.0 {
        let n = floor(x*(2.0/PI)+0.5);
        return x-n*(PI/2.0), (n as i64)&3;
    }
    // A large f32 can lose the entire fraction during subtraction.
    // Keep 62 fraction bits of the product modulo four quadrants.
    let bits = binary::bits_of_f32(radians) as u64;
    let at = ((bits >> 26)&15) as i64;
    let value = ((bits&0x7fffff)|0x800000) << ((bits >> 23)&7);
    let hi = value*INV_PIO4[at];
    let mid = value*INV_PIO4[at+4];
    let lo = value*INV_PIO4[at+8];
    let fixed = ((hi << 32)|(lo >> 32))+mid;
    let n = (fixed+0x2000000000000000) >> 62;
    let rest = (fixed-(n << 62)) as! i64;
    let angle = rest*(PI/9223372036854775808.0);
    if x < 0.0 { return -angle, (-(n as i64))&3; }
    return angle, n as i64;
}

fn sincos(radians: f32) -> f32, f32 {
    if !is_finite(radians) { return radians-radians, radians-radians; }
    let x, q = reduced_angle(radians);
    let x2 = x*x;
    let x3 = x2*x;
    let x4 = x2*x2;
    let s = (x - x3*0.16666654943701084)
            + x3*x2*(0.008332178146138854 - x2*0.00019517298981385725);
    let c = (1.0 - x2*0.49999999725108224 + x4*0.041666623324344516)
            + x4*x2*(-0.001388676379437604 + x2*0.000024390450703564542);
    if q == 1 { return c as f32, (-s) as f32; }
    if q == 2 { return (-s) as f32, (-c) as f32; }
    if q == 3 { return (-c) as f32, s as f32; }
    return s as f32, c as f32;
}
