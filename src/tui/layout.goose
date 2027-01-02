// Port of helix-tui/src/layout.rs. Place contiguous rectangles with whole
// cell boundaries. Fixed lengths are allocated before flexible constraints.
namespace tui;
import std;
import view.graphics;

enum Constraint {
    Length { cells: i64 },
    Percentage { value: i64 },
    Ratio { numerator: i64, denominator: i64 },
    Min { cells: i64 },
    Max { cells: i64 },
}

fn preferred_size(c: Constraint, span: i64) -> i64 {
    match c {
        Length l => clamp(l.cells, 0, span),
        Percentage p => span * clamp(p.value, 0, 100) / 100,
        Ratio r => span * clamp(r.numerator, 0, max(1, r.denominator)) / max(1, r.denominator),
        Min m => clamp(m.cells, 0, span),
        Max _ => 0,
    }
}

fn split_area(a: Rect, horizontal: bool, constraints: const Constraint[:], result: Rect[>..]&) {
    result.clear();
    let span = if horizontal { a.width } else { a.height };
    var sizes: i64[>..] = [];
    var remaining = span;
    var flex = 0;
    for c in constraints {
        let n = min(remaining, preferred_size(c, span));
        sizes.push(n);
        remaining -= n;
        match c { Min _ => { flex += 1; }, Max _ => { flex += 1; }, _ => {}, }
    }
    for c, i in constraints {
        if flex == 0 { break; }
        let amount = remaining / flex;
        var extra = 0;
        match c {
            Min _ => { extra = amount; flex -= 1; },
            Max m => { extra = min(amount, max(0, m.cells)); flex -= 1; },
            _ => {},
        }
        remaining -= extra;
        sizes[i] += extra;
    }
    var at = 0;
    for n, i in sizes {
        let size = if i + 1 == sizes.len { span - at } else { n };
        result.push(if horizontal { rect(a.x + at, a.y, size, a.height) }
            else { rect(a.x, a.y + at, a.width, size) });
        at += size;
    }
}
