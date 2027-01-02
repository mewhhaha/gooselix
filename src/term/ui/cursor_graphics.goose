// Port of helix-term/src/ui/cursor_graphics.rs. Animate the four corners
// independently, retargeting from the current deformation. Geometry and
// rasterization take an explicit nanosecond clock for deterministic tests.
namespace tui;
import std;
import math;
import view.graphics;

const MAX_FRAME_PIXELS = 262144;
const MAX_CELL_PIXELS = 512;
const FRONT_DURATION = 0.25;

struct Point { x: f64 = 0.0, y: f64 = 0.0 }
struct Quad { points: Point[4] = [Point {};4] }
struct Polygon { points: Point[..8] = [] }
struct PixelSpan { first: f64 = 0.0, past: f64 = 0.0 }

struct CursorContext {
    identity: i64 = 0,
    bounds: Rect = Rect {},
    cell_width: i64 = 0,
    cell_height: i64 = 0,
    kind: CursorShape = CursorShape.Hidden,
    duration_ms: i64 = 120,
    frame_rate: i64 = 60,
    max_distance: i64 = 40,
}

struct CursorOffset {
    top: i64 = 0, left: i64 = 0,
    part: i64 = 0, virtual_offset: i64 = 0,
}

struct CursorTarget {
    context: CursorContext = CursorContext {},
    pixels: Rect = Rect {},
    rgb: i64 = INHERIT,
    source: i64 = -1,
    offset: CursorOffset = CursorOffset {},
    paused: bool = false,
    ordinary: Style = Style {},
}

struct CursorGraphics {
    target: CursorTarget = CursorTarget {},
    from: Quad = Quad {},
    durations: i64[4] = [0;4],
    started: i64 = -1,
    next_tick: i64 = -1,
    image_id: i64 = 0,
    visible: bool = false,
    terminal_playback: bool = false,
    placement_pending: bool = false,
    compress: bool = true,
    slot: i64 = 0,
    pixels: u32[>..] = [],
}

fn ansi_level(value: i64) -> i64 { if value == 0 { 0 } else { 55 + 40 * value } }

fn color_rgb(color: i64) -> i64 {
    if color < INDEXED { return color; }
    let table: i64[16] = [0, 0x800000, 0x008000, 0x808000, 0x000080, 0x800080, 0x008080, 0xc0c0c0,
        0x808080, 0xff0000, 0x00ff00, 0xffff00, 0x0000ff, 0xff00ff, 0x00ffff, 0xffffff];
    let index = color - INDEXED;
    if index < 16 { return table[index]; }
    if index <= 231 {
        let n = index - 16;
        return ansi_level(n/36)*65536 + ansi_level(n/6%6)*256 + ansi_level(n%6);
    }
    if index <= 255 { return (8 + 10*(index-232))*0x010101; }
    INHERIT
}

fn cursor_target(opts: const Options&, bounds: Rect, x: i64, y: i64, kind: CursorShape,
                 cells: i64, color: i64) -> CursorTarget {
    let w = opts.cell_width;
    let h = opts.cell_height;
    let rgb = color_rgb(color);
    if !opts.cursor_smear || kind == CursorShape.Hidden || !inside(bounds, x, y) || rgb < 0 ||
       w <= 0 || w > MAX_CELL_PIXELS || h <= 0 || h > MAX_CELL_PIXELS { return CursorTarget {}; }
    var pixels = rect(x*w, y*h, min(clamp(cells, 1, 16), right(bounds)-x)*w, h);
    if kind == CursorShape.Bar { pixels.width = max(1, (w*15+50)/100); }
    else if kind == CursorShape.Underline {
        pixels.height = max(1, (h+5)/10);
        pixels.y += h - pixels.height;
    }
    if area(pixels) > MAX_FRAME_PIXELS { return CursorTarget {}; }
    let context = CursorContext {
        identity: opts.cursor_identity, bounds: bounds, cell_width: w, cell_height: h, kind: kind,
        duration_ms: clamp(opts.smear_duration, 16, 1000), frame_rate: clamp(opts.smear_frame_rate, 30, 240),
        max_distance: clamp(opts.smear_max_distance, 1, 256)
    };
    CursorTarget { context: context, pixels: pixels, rgb: rgb, .. }
}

fn pixel_bounds(c: CursorContext) -> Rect {
    rect(c.bounds.x*c.cell_width, c.bounds.y*c.cell_height,
         c.bounds.width*c.cell_width, c.bounds.height*c.cell_height)
}

fn quad(r: Rect) -> Quad {
    Quad { points: [
        Point { x: r.x, y: r.y },
        Point { x: right(r), y: r.y },
        Point { x: right(r), y: bottom(r) },
        Point { x: r.x, y: bottom(r) }
    ] }
}

fn quad_center(q: Quad) -> Point {
    var p = Point {};
    for c in q.points { p.x += c.x; p.y += c.y; }
    Point { x: p.x/4.0, y: p.y/4.0 }
}

fn distance(a: Point, b: Point) -> f64 {
    let dx = a.x - b.x;
    let dy = a.y - b.y;
    sqrt(dx*dx + dy*dy)
}

fn interpolate(a: Point, b: Point, fraction: f64) -> Point {
    Point { x: a.x + (b.x-a.x)*fraction, y: a.y + (b.y-a.y)*fraction }
}

fn interpolate_quad(a: Quad, b: Quad, fraction: f64) -> Quad {
    var result = Quad {};
    for i in 4 { result.points[i] = interpolate(a.points[i], b.points[i], fraction); }
    result
}

fn raster_bounds(q: Quad, bounds: Rect) -> Rect {
    var x = q.points[0].x;
    var y = q.points[0].y;
    var r = x;
    var b = y;
    for p in q.points {
        x = min(x, p.x);
        y = min(y, p.y);
        r = max(r, p.x);
        b = max(b, p.y);
    }
    let left = floor(x) as i64;
    let top = floor(y) as i64;
    return intersection(rect(left, top, (ceil(r) as i64)-left, (ceil(b) as i64)-top), bounds);
}

// Bound the entire swept box once, including transparent pixels. A very
// long diagonal jump animates only the portion close to its destination.
fn bounded_source(source: Quad, target: CursorTarget) -> Quad {
    let dest = quad(target.pixels);
    let bounds = pixel_bounds(target.context);
    let maximum: f64 = target.context.max_distance * target.context.cell_width;
    var displacement = 0.0;
    for i in 4 { displacement = max(displacement, distance(source.points[i], dest.points[i])); }
    let scale = if displacement > maximum { maximum/displacement } else { 1.0 };
    let limited = if scale == 1.0 { source } else { interpolate_quad(dest, source, scale) };
    if area(union(raster_bounds(limited, bounds), target.pixels)) <= MAX_FRAME_PIXELS { return limited; }
    var low = 0.0;
    var high = scale;
    for _ in 24 {
        let middle = (low+high)*0.5;
        let test = interpolate_quad(dest, source, middle);
        if area(union(raster_bounds(test, bounds), target.pixels)) <= MAX_FRAME_PIXELS { low = middle; }
        else { high = middle; }
    }
    interpolate_quad(dest, source, low)
}

fn corners(g: const CursorGraphics&, now: i64) -> Quad {
    var result = quad(g.target.pixels);
    if g.started < 0 { return result; }
    // Duration::as_secs_f64 rounds each operand before division.
    let elapsed = max(0, now-g.started)/1000000000.0;
    for duration, i in g.durations {
        let fraction = if duration == 0 { 1.0 } else { min(1.0, elapsed/(duration/1000000000.0)) };
        let remaining = 1.0 - fraction;
        result.points[i] = interpolate(g.from.points[i], result.points[i],
                                       1.0 - remaining*remaining*remaining);
    }
    result
}

fn animation_end(g: const CursorGraphics&) -> i64 {
    if g.started < 0 { return -1; }
    var duration = 0;
    for value in g.durations { duration = max(duration, value); }
    return g.started + duration;
}

fn start_animation(g: CursorGraphics&, source: Quad, now: i64) {
    g.from = bounded_source(source, g.target);
    let dest = quad(g.target.pixels);
    let old = quad_center(g.from);
    let center = quad_center(dest);
    var projections: f64[4] = [0.0;4];
    var extreme = 0.0;
    for p, i in dest.points {
        projections[i] = (p.x-center.x)*(center.x-old.x) + (p.y-center.y)*(center.y-old.y);
        extreme = max(extreme, abs(projections[i]));
    }
    g.started = -1;
    for p, i in dest.points {
        g.durations[i] = 0;
        if distance(g.from.points[i], p) < 0.01 { continue; }
        let alignment = if extreme > 2.220446049250313e-16 { (projections[i]/extreme+1.0)*0.5 } else { 0.0 };
        // Match Duration::mul_f64. The animation stores whole nanoseconds.
        let seconds = (g.target.context.duration_ms/1000.0)*(1.0-(1.0-FRONT_DURATION)*alignment);
        g.durations[i] = floor(seconds*1000000000.0+0.5) as i64;
        g.started = now;
    }
}

fn observe(g: CursorGraphics&, target: CursorTarget, now: i64) -> bool {
    if g.target == target { return false; }
    // Application::render distinguishes moving the document cursor from
    // scrolling the viewport beneath it. A jump can change both at once.
    let scroll = g.target.source == target.source && g.target.offset != target.offset;
    let reset = scroll || g.target.context != target.context;
    let moved = !reset && g.target.pixels != target.pixels;
    let changed = reset || moved || g.target.rgb != target.rgb || g.target.paused != target.paused;
    let source = corners(g, now);
    if reset || target.paused {
        g.started = -1;
        g.next_tick = -1;
    }
    g.target = target;
    if moved && !target.paused { start_animation(g, source, now); }
    changed
}

// Ghostty advances a prepared animation only after the placement
// reaches it. Subsequent key presses sample that clock, even when
// the transfer took longer than a nominal frame interval.
fn start_terminal_playback(g: CursorGraphics&, now: i64) {
    if !g.placement_pending { return; }
    g.placement_pending = false;
    if g.started >= 0 { g.started = now; }
}

fn cross(a: Point, b: Point, c: Point) -> f64 {
    (b.x-a.x)*(c.y-a.y) - (b.y-a.y)*(c.x-a.x)
}

// During a turn or reversal the deformed corners can cross. A monotone
// convex hull preserves one horizontal span per scanline in that case.
fn polygon(q: Quad) -> Polygon {
    var points = q.points;
    sort(points[..]) { a, b => a.x < b.x || (a.x == b.x && a.y < b.y) };
    var hull = Polygon {};
    for p in points {
        while hull.points.len >= 2 {
            let n = hull.points.len;
            if cross(hull.points[n-2], hull.points[n-1], p) > 0.0 { break; }
            hull.points.pop_n(1);
        }
        hull.points.push(p);
    }
    let lower = hull.points.len;
    for i in 3 {
        let p = points[2-i];
        while hull.points.len > lower {
            let n = hull.points.len;
            if cross(hull.points[n-2], hull.points[n-1], p) > 0.0 { break; }
            hull.points.pop_n(1);
        }
        hull.points.push(p);
    }
    hull.points.pop_n(1);
    hull
}

fn horizontal_span(poly: const Polygon&, y: f64) -> PixelSpan {
    var first = 1.0e18;
    var past = -1.0e18;
    for a, i in poly.points {
        let b = poly.points[(i+1)%poly.points.len];
        if y >= min(a.y, b.y) && y < max(a.y, b.y) {
            let x = a.x + (b.x-a.x)*(y-a.y)/(b.y-a.y);
            first = min(first, x);
            past = max(past, x);
        }
    }
    PixelSpan { first: first, past: past }
}

// Pixels occupy one little-endian RGBA word in WebAssembly memory.
// Only edge pixels need four coverage samples. The fully covered span
// between them is one constant fill, including very wide block cursors.
fn paint_edge(pixels: u32[:], spans: PixelSpan[2], origin: i64, rgb: u32, alpha: i64) -> bool {
    var painted = false;
    for &pixel, i in pixels {
        let x = origin+i;
        var coverage = 0;
        for span in spans {
            if x+0.25 >= span.first && x+0.25 < span.past { coverage += 1; }
            if x+0.75 >= span.first && x+0.75 < span.past { coverage += 1; }
        }
        if coverage == 0 { continue; }
        painted = true;
        pixel = rgb | ((((alpha*coverage+2)/4) as u32) << 24);
    }
    painted
}

fn paint_row(pixels: u32[:], spans: PixelSpan[2], origin: i64, rgb: u32, alpha: i64) -> bool {
    let left: f64 = origin;
    let right: f64 = origin + pixels.len;
    let first = clamp(floor(min(spans[0].first, spans[1].first)), left, right);
    let last = clamp(ceil(max(spans[0].past, spans[1].past)), left, right);
    if first >= last { return false; }
    let inside = clamp(ceil(max(spans[0].first, spans[1].first)-0.25), first, last);
    let past = clamp(ceil(min(spans[0].past, spans[1].past)-0.75), inside, last);
    let a = (first as i64)-origin;
    let b = (inside as i64)-origin;
    let c = (past as i64)-origin;
    let d = (last as i64)-origin;
    let color = rgb | ((alpha as u32) << 24);
    for &pixel in pixels[b..c] { pixel = color; }
    let l = a < b && paint_edge(pixels[a..b], spans, origin+a, rgb, alpha);
    let r = c < d && paint_edge(pixels[c..d], spans, origin+c, rgb, alpha);
    l || b < c || r
}

fn cursor_frame(g: CursorGraphics&, now: i64) -> Rect {
    for _ in 2 {
        let active = now < animation_end(g);
        let q = if active { corners(g, now) } else { quad(g.target.pixels) };
        let poly = polygon(q);
        let raster = raster_bounds(q, pixel_bounds(g.target.context));
        let size = area(raster);
        if size > 0 && size <= MAX_FRAME_PIXELS && poly.points.len >= 3 {
            g.pixels.clear();
            g.pixels.resize(size, 0);
            let color = g.target.rgb;
            let rgb = (((color & 255) << 16) | (color & 0xff00) | ((color >> 16) & 255)) as u32;
            let alpha = if active { 230 } else { 255 };
            var painted = false;
            for row in raster.height {
                let y = raster.y + row;
                let spans: PixelSpan[2] = [horizontal_span(poly, y + 0.25), horizontal_span(poly, y + 0.75)];
                let offset = row*raster.width;
                if paint_row(g.pixels[offset..offset+raster.width], spans, raster.x, rgb, alpha) {
                    painted = true;
                }
            }
            if painted { return raster; }
        }
        // A thin deformed frame may fit between all four sample points.
        if !active { break; }
        g.started = -1;
    }
    Rect {}
}
