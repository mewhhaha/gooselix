// Repeated inserts followed by inverse removals. Each sample starts from
// the same text and runs an already-prepared transaction, as in Helix.
import std;
import os;
import core.transaction;
import core.line_ending;
import core.line_index;
import core.graphemes;
import core.position;
import core.movement;
import core.selection;
import core.search;
import core.wrap;

fn time_edit(text: u8[>..]&, at: i64, cursors: i64, count: i64, sum: i64&, indexed: bool) -> i64 {
    var add = hx::Transaction {};
    var remove = hx::Transaction {};
    for i in cursors {
        let start = at + text.len * i / cursors;
        hx::change(add, start, start, "y");
        hx::delete(remove, start+i, start+i+1);
    }
    assert(hx::prepare(add, text.len));
    assert(hx::prepare(remove, text.len+cursors));
    var revision = 1;
    if indexed { hx::index_lines(text, revision); }
    let before = clock_ns();
    for _ in count {
        hx::apply_text(text, add);
        if indexed { hx::update_lines(text, add, revision, revision+1); }
        sum += text.len;
        hx::apply_text(text, remove);
        if indexed { hx::update_lines(text, remove, revision+1, revision+2); revision += 2; }
    }
    let elapsed = (clock_ns()-before)/(count*2);
    hx::invalidate_lines();
    return elapsed;
}

fn bench(size: i64, count: i64, indexed: bool) {
    var text: u8[>..] = [];
    text.resize(size/80*80, 'x');
    for i in size/80 { text[i*80+79] = '\n'; }
    let n = text.len;
    var sum = 0;
    for at in [0, n/2, n] {
        let average = time_edit(text, at, 1, count, sum, indexed);
        print(n, " cursor ", at, " ns/operation ", average);
    }
    let average = time_edit(text, 0, 1000, count, sum, indexed);
    print(n, " multi ns/operation ", average);
    let revision = if indexed { 1 } else { -1 };
    hx::index_lines(text, revision);
    var before = clock_ns();
    for _ in count { sum += hx::line_count(text, revision); }
    print(n, " lines ns/count ", (clock_ns()-before)/count);
    before = clock_ns();
    for _ in count { sum += hx::line_number(text, n-1, revision); }
    print(n, " row ns/lookup ", (clock_ns()-before)/count);
    before = clock_ns();
    for _ in count { sum += hx::line_pos(text, n/80-1, revision); }
    print(n, " pos ns/lookup ", (clock_ns()-before)/count, ", checksum ", sum);
    hx::invalidate_lines();
}

fn bench_flags() {
    var text: u8[>..] = [];
    var ranges: hx::Range[>..] = [];
    var primary = 0;
    for _ in 3000 {
        ranges.push(hx::point(text.len));
        text.append("🇦");
    }
    let start = clock_ns();
    hx::ensure_invariants(text, ranges, primary);
    let aligned = clock_ns();
    let col = hx::visual_col(text, text.len, 4);
    let measured = clock_ns();
    let end = hx::offset_graphemes(text, 0, 1800);
    let front = hx::offset_graphemes(text, end, -1800);
    let moved = clock_ns();
    hx::move_ranges_horizontally(text, ranges, -1, false);
    let batched = clock_ns();
    assert(ranges[0] == hx::point(0) && ranges[1499] == hx::point(text.len-16));
    assert(ranges.len == 1500 && col == 3000 && end == text.len && front == 0);
    print("3000 RIs ns/align ", aligned-start, " ns/width ", measured-aligned, " ns/roundtrip ", moved-measured,
          " ns/move 1500 cursors ", batched-moved);
}

fn bench_search() {
    var text: u8[>..] = [];
    var err: u8[>..] = [];
    for _ in 10000 { text.append("needle 0123456789\n"); }
    var ranges: hx::Range[>..] = [hx::point(text.len)];
    var primary = 0;
    let before = clock_ns();
    assert(hx::search(text, ranges, primary, "needle", -1, false, false, true, err, "\n", 90));
    let after = clock_ns();
    for _ in 1000 {
        assert(hx::search(text, ranges, primary, "needle", -1, false, false, true, err, "\n", 90));
    }
    let elapsed = clock_ns()-after;
    assert(ranges[0].anchor == text.len-"needle 0123456789\n".len*1001);
    print("reverse search ns/first ", after-before, " ns/repeat ", elapsed/1000);
    ranges.clear();
    ranges.push(hx::point(text.len));
    let counted = clock_ns();
    assert(hx::search(text, ranges, primary, "needle", -8192, true, false, true, err, "\n", 90));
    let counted_ns = clock_ns()-counted;
    assert(ranges.len == 8193 && primary == 0);
    assert(ranges[0].anchor == text.len-"needle 0123456789\n".len*8192);
    print("8192 reverse extensions ns ", counted_ns);
}

fn bench_reflow() {
    var text: u8[>..] = [];
    var result: u8[>..] = [];
    for _ in 20000 { text.append("a "); }
    for width in [80, 500, 5000, 20000] {
        let start = clock_ns();
        for _ in 10 {
            result.clear();
            hx::reflow_hard_wrap(text, width, result);
        }
        let elapsed = clock_ns()-start;
        assert(result.len == 39999);
        print("20000 words width ", width, " ns/refill ", elapsed/10);
    }
}

fn bench_prepare(size: i64, order: const u8[:]) {
    var t = hx::Transaction {};
    var state = rng { s: 987 };
    for i in size {
        let start = if order == "sorted" { i }
                    else if order == "descending" { size-1-i }
                    else { rand_int(state, size) };
        hx::change(t, 2*start, 2*start, "abc");
    }
    let before = clock_ns();
    assert(hx::prepare(t, 2*size));
    print("prepare ", size, " ", order, " ns ", clock_ns()-before, ", edits ", t.edits.len);
}

fn bench_mapping(count: i64) {
    var t = hx::Transaction {};
    var source: u8[>..] = [];
    source.resize(count*2+1, 'x');
    hx::repeat_bytes(t.data, "界", count);
    t.data.push(' ');
    hx::repeat_bytes(t.data, "ñ", count);
    hx::change_from(t, 0, source.len, 0);
    var m = hx::Mapping {};
    var sum = 0;
    let before = clock_ns();
    for pos in 1..source.len {
        sum += hx::map_endpoint(source, t, m, pos, hx::Assoc.BeforeWord);
        sum += hx::map_endpoint(source, t, m, pos, hx::Assoc.AfterWord);
        sum += hx::map_endpoint(source, t, m, pos, hx::Assoc.AfterSticky);
    }
    let elapsed = clock_ns()-before;
    assert(sum == count*(35*count+7)/2);
    print("map ", 6*count, " UTF-8 endpoints ns ", elapsed);
}

fn main() {
    bench_mapping(65536);
    for order in ["sorted", "descending", "random"] { bench_prepare(16384, order); }
    bench_flags();
    bench_reflow();
    bench_search();
    for enabled in [false, true] {
        print("Line index enabled = ", enabled);
        bench(4096, 1000, enabled);
        bench(1024*1024, 100, enabled);
        bench(8*1024*1024, 20, enabled);
    }
}
