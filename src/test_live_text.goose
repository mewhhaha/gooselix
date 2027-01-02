// Compare the divided text of large documents with a plain array.
import core.history;
import core.line_index;
import core.live_text;
import core.selection;
import core.transaction;
import std;
import stdx.bytes;

fn rows(seed: rng&, size: i64, out: u8[>..]&) {
    out.clear();
    while out.len < size {
        let width = if rand_int(seed, 200) == 0 { rand_int(seed, 3*hx::REACH) } else { rand_int(seed, 90) };
        for i in width { out.push(('a'+(i+width)%26) as u8); }
        out.append(if rand_int(seed, 9) == 0 { "é🐈\r\n" } else { "\n" });
    }
}

// Edits at some distance from each other, near AT or anywhere.
fn random_edits(seed: rng&, source: const u8[:], text: const u8[:], at: i64, t: hx::Transaction&) {
    hx::reset(t);
    let count = if rand_int(seed, 3) == 0 { 1+rand_int(seed, 40) } else { 1 };
    let apart = [10, 3000, 100000][rand_int(seed, 3)];
    let most = [3, 3, 3, 500, 90000][rand_int(seed, 5)];
    var pos = min(at, text.len);
    for _ in count {
        let end = min(text.len, pos+(if rand_int(seed, 2) == 0 { rand_int(seed, most+1) } else { 0 }));
        let first = hx::floor_char(source, rand_int(seed, source.len-most));
        hx::change(t, pos, end, source[first..hx::floor_char(source, first+rand_int(seed, most+1))]);
        pos = end+1+rand_int(seed, apart);
        if pos > text.len { break; }
    }
    assert(hx::prepare(t, text.len));
}

fn check_pieces(d: const hx::LiveText&, text: const u8[:]) {
    assert(d.size == text.len);
    assert(bytes::same(hx::front_text(d), text[..d.front]));
    assert(d.start+d.front <= hx::slot_bytes(d.slot).len);
    if d.rest.len > 0 { assert(hx::slot_bytes(d.slot)[d.start+d.front-1] == '\n'); }
    var at = d.front;
    var past = d.start+d.front;
    for i in d.rest.len {
        let p = d.rest[d.rest.len-1-i];
        assert(p.len > 0 && p.left == d.size-at);
        assert(bytes::same(hx::piece_bytes(d, p), text[at..at+p.len]));
        if !p.spare {
            assert(p.from >= past);
            past = p.from+p.len;
        }
        at += p.len;
    }
    assert(at == text.len);
}

// Each reader keeps its first result while later lines join the front.
fn check_readers(d: hx::LiveText&, text: const u8[:], pos: i64, revision: i64) {
    let front = hx::front_text(d);
    let lines, base = hx::lines_around(d, pos);
    assert(bytes::same(lines, text[base..base+lines.len]) && (base == 0 || text[base-1] == '\n'));
    assert(base == 0 || base <= hx::line_start(text, hx::line_start(text, pos)-1));
    assert(base+lines.len >= hx::next_line(text, hx::next_line(text, pos)) || lines.len == hx::front_text(d).len);
    let row = hx::line_number(text, pos);
    assert(hx::line_number(d, pos, revision) == row);
    assert(hx::line_pos(d, row, revision) == hx::line_start(text, pos));
    let past = min(text.len, pos+700);
    assert(hx::text_between(d, pos, past) == text[pos..past]);
    if pos%3 != 0 { return; }
    let through = hx::text_through(d, pos);
    assert(through.len == text.len || (through.len > pos && through[through.len-1] == '\n'));
    assert(bytes::same(through, text[..through.len]) && bytes::same(front, text[..front.len]));
}

fn random_steps(sample: i64) {
    var seed = rng { s: (7001+sample) as u64 };
    var d = hx::LiveText { slot: 1, divide_at: sample%3*100000, .. };
    var source: u8[>..] = [];
    rows(seed, 200000, source);
    var text: u8[>..] = [];
    rows(seed, 100000+rand_int(seed, 400000), text);
    // Sometimes there is hardly any room to grow.
    hx::load_text(d, text, text.len+rand_int(seed, 3)*hx::HEAD_ROOM);
    hx::index_lines(text, 0);
    var t = hx::Transaction {};
    var h = hx::History {};
    var b = hx::new_history(h);
    var ranges: hx::Range[>..] = [hx::point(0)];
    var primary = 0;
    var old: u8[>..] = [];
    old.append(text);
    // A few places take turns, as cursors and jumps do.
    var places: i64[3] = [0, text.len/2, text.len];
    for step in 80 {
        let turn = rand_int(seed, 3);
        if rand_int(seed, 20) == 0 { places[turn] = rand_int(seed, text.len+1); }
        let at = min(places[turn], text.len);
        random_edits(seed, source, text, at, t);
        if t.edits.len == 0 { hx::change(t, at, at, "x"); let _ = hx::prepare(t, text.len); }
        hx::record(h, b, d, ranges, primary, t);
        hx::apply_text(text, t);
        hx::apply_text(d, t);
        hx::update_lines(d, t, step, step+1);
        check_pieces(d, text);
        places[turn] = at+t.edits[0].b-t.edits[0].a;
        for _ in 3 { check_readers(d, text, rand_int(seed, text.len+1), step+1); }
        check_pieces(d, text);
        if rand_int(seed, 40) == 0 { assert(bytes::same(hx::whole_text(d), text)); check_pieces(d, text); }
    }
    hx::checkpoint(h, b, ranges, primary);
    for delta in [-1, 1, -1] {
        let moved, complete = hx::travel_steps(h, b, d, ranges, primary, delta) { t, starts, before =>
            if before {
                for op, i in t.edits {
                    assert(hx::text_between(d, op.start, op.end) == h.data[starts[i]..starts[i]+op.end-op.start]);
                }
            }
        };
        assert(moved && complete);
        check_pieces(d, if delta < 0 { old } else { text });
    }
}

// Typing at one place moves only bytes near it.
fn stays_divided() {
    var d = hx::LiveText { slot: 1, .. };
    var text: u8[>..] = [];
    while text.len < 4*hx::LARGE_TEXT { text.append("0123456789abcde\n"); }
    hx::load_text(d, text, 2*text.len);
    var t = hx::Transaction {};
    for i in 1000 {
        for place in [text.len/4, text.len/2, text.len-2000] {
            hx::reset(t);
            hx::change(t, place+i, place+i, "x");
            assert(hx::prepare(t, d.size));
            hx::apply_text(text, t);
            hx::apply_text(d, t);
        }
    }
    check_pieces(d, text);
    assert(d.front < text.len/4+4*hx::REACH && d.rest.len < 20);
    // At the start the free bytes before the text take them.
    hx::load_text(d, text, 2*text.len);
    hx::reset(t);
    hx::change(t, 0, 0, "xy");
    assert(hx::prepare(t, d.size));
    hx::apply_text(text, t);
    hx::apply_text(d, t);
    assert(d.start == hx::HEAD_ROOM-2 && d.rest.len == 0);
    check_pieces(d, text);
}

fn main() {
    for sample in 30 { random_steps(sample); }
    stays_divided();
}
