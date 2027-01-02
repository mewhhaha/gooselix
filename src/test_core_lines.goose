import std;
import core.chars;
import core.diff;
import core.line_ending;
import core.line_index;
import core.transaction;
import core.graphemes;
import core.position;
import core.selection;
import stdx.bytes;

fn naive_row(text: const u8[:], pos: i64) -> i64 {
    var row = 0;
    for ch in text[..clamp(pos, 0, text.len)] { if ch == '\n' { row += 1; } }
    return row;
}

// Exercise all alignments, including CRLF spanning two machine words
// and arbitrary bytes with the high bit set on either side of an LF.
fn verify_edges(text: const u8[:], pos: i64) {
    let at = clamp(pos, 0, text.len);
    var before = at;
    while before > 0 && text[before-1] != '\n' { before -= 1; }
    var after = at;
    while after < text.len && text[after] != '\n' { after += 1; }
    let crlf = after > 0 && after < text.len && text[after-1] == '\r';
    assert(hx::line_start(text, pos) == before);
    assert(hx::next_lf(text, pos) == after);
    assert(hx::next_line(text, pos) == min(after+1, text.len));
    assert(hx::line_end(text, pos) == (if crlf { after-1 } else { after }));
    if at == 0 { assert(hx::auto_detect_line_ending(text) == (if crlf { "\r\n" } else { "\n" })); }
}

fn boundary_tests() {
    var text: u8[>..] = [];
    for leading in 17 {
        text.clear();
        text.resize(leading, 0x8a);
        text.append("\r\n\xff\n\n\n\x01\x00\n\x8a\r\n\nabcdefghijk\n\r");
        for size in text.len+1 {
            for gap in size+4 { verify_edges(text[..size], gap-1); }
        }
    }
}

fn verify(text: const u8[:], revision: i64, seed: rng&) {
    let count = naive_row(text, text.len)+1;
    assert(hx::line_count(text) == count);
    assert(hx::line_count(text, revision) == count);
    assert(hx::line_number(text, text.len+10, revision) == count-1);
    assert(hx::line_pos(text, count, revision) == text.len);
    assert(hx::line_pos(text, -1, revision) == 0);
    var past = 0;
    for i in hx::line_boundaries.len {
        let item = hx::line_boundary(i);
        assert(item.past > past && item.past <= text.len);
        if i+1 < hx::line_boundaries.len { assert(item.past-past >= hx::LINE_CHUNK/2); }
        assert(item.past-past <= hx::LINE_CHUNK*2);
        assert(item.rows == naive_row(text, item.past));
        past = item.past;
    }
    assert(past == text.len);
    var line = hx::LineCursor {};
    for _ in 12 {
        let p = rand_int(seed, text.len+1);
        verify_edges(text, p);
        let changed = p < line.start || p > line.lf;
        assert(hx::seek_line(text, line, p, revision) == changed);
        assert(line.start == hx::line_start(text, p) && line.lf == hx::next_lf(text, p));
        assert(line.end == hx::line_end(text, p));
        assert(!hx::seek_line(text, line, line.end, revision));
        let row = naive_row(text, p);
        assert(hx::line_number(text, p, revision) == row);
        assert(hx::line_number(text, p) == row);
        assert(hx::line_pos(text, row, revision) == hx::line_start(text, p));
        assert(hx::line_pos(text, row) == hx::line_start(text, p));
    }
}

fn cursor_tests() {
    var text: u8[>..] = [];
    text.resize(9001, 'x');
    text.append("\r\n\r\n");
    text.resize(15731, ' ');
    text.append("\n");
    var line = hx::LineCursor {};
    for trailing in 2 {
        if trailing == 1 { text.pop_n(1); }
        hx::index_lines(text, 1+trailing);
        for revision in [-1, 1+trailing] {
            line = hx::LineCursor {};
            for gap in [0, 127, 128, 129, 4500, 8872, 8873, 8874, 9001, 9002, 9003, 9004, 9005, 11601,
                        text.len, text.len-1, 9002, 1] {
                let changed = gap < line.start || gap > line.lf;
                assert(hx::seek_line(text, line, gap, revision) == changed);
                assert(line.start == hx::line_start(text, gap));
                assert(line.lf == hx::next_lf(text, gap) && line.end == hx::line_end(text, gap));
                for other in [0, gap, 9001, 9003, text.len] {
                    let r = hx::range(gap, other);
                    let a, b = hx::line_range(text, r);
                    let x, y = hx::line_range(text, r, revision);
                    assert(a == x && b == y);
                }
            }
        }
    }
    hx::invalidate_lines();
}

fn walk(text: const u8[:], start: i64, pos: i64, visual: i64, tab: i64) -> hx::Column {
    var col = hx::Column { byte: start, .. };
    let end = hx::line_end(text, start);
    while col.byte < end {
        let next = hx::next_grapheme(text, col.byte);
        let width = hx::grapheme_width(text, col.byte, col.visual, tab);
        if next > pos || col.visual+width > visual { break; }
        if text[col.byte] != ' ' && text[col.byte] != '\t' { col.leading = false; }
        col.byte = next;
        col.visual += width;
        col.raw += 1;
    }
    return col;
}

fn checkpoint_tests(seed: rng&) {
    var text: u8[>..] = [];
    for _ in 12 {
        text.append("         \t  ");
        for _ in 100 { text.append("simple text é 👨🏾‍🚒\t🦑好🇮🇸"); }
        text.append("\r\n");
    }
    var revision = 10000;
    hx::index_lines(text, revision);
    var t = hx::Transaction {};
    for pass in 120 {
        let row = rand_int(seed, 12);
        let start = hx::line_pos(text, row, revision);
        let end = hx::line_end(text, start);
        let tab = if pass%3 == 0 { 8 } else { 4 };
        for _ in 8 {
            let at = rand_range(seed, start, end-start+1);
            let col = rand_int(seed, 4000);
            let actual = hx::column_at_byte(text, start, at, tab, revision);
            let want = walk(text, start, at, 10000000, tab);
            assert(actual == want);
            assert(hx::column_at_visual(text, start, col, tab, revision) == walk(text, start, text.len, col, tab));
            assert(hx::pos_at_visual_col(text, start, want.visual, tab, revision) == want.byte);
            assert(hx::raw_col(text, at, revision) == want.raw);
        }
        let p = hx::floor_grapheme(text, rand_range(seed, start, end-start+1));
        hx::reset(t);
        if pass%3 == 0 { hx::change(t, p, p, "́"); }
        else if p < end { hx::change(t, p, hx::next_grapheme(text, p), "\t"); }
        else { hx::change(t, p, p, "✮"); }
        assert(hx::prepare(t, text.len));
        hx::apply_text(text, t);
        hx::update_lines(text, t, revision, revision+1);
        revision += 1;
        assert(hx::column_at_byte(text, start, text.len, tab, revision) == walk(text, start, text.len, 10000000, tab));
    }
    hx::invalidate_lines();
    text.clear();
    text.resize(600000, ' ');
    text.append("\tX\r\n");
    hx::index_lines(text, revision);
    let far = hx::column_at_byte(text, 0, text.len, 4, revision);
    assert(far.raw == 600002 && far.visual == 600005 && !far.leading);
    assert(hx::column_at_byte(text, 0, 65535, 4, revision).raw == 65535);
    let tab = hx::column_at_visual(text, 0, 600003, 4, revision);
    assert(tab.raw == 600000 && tab.visual == 600000 && tab.leading);
    hx::invalidate_lines();
}

// A file that is read in parts has the same index as a complete text.
fn read_in_parts() {
    var random = rng { s: 5117 };
    for round in 64 {
        var text: u8[>..] = [];
        for _ in rand_int(random, 40000) { text.push(if rand_int(random, 20) == 0 { '\n' } else { 'a' }); }
        hx::invalidate_lines();
        var read = 0;
        while read < text.len && round%8 > 0 {
            read = min(text.len, read+1+rand_int(random, 9000));
            hx::index_start(text[..read]);
        }
        let revision = 31000+round;
        hx::index_lines(text, revision);
        verify(text, revision, random);
        assert(hx::line_count(text, revision) == hx::line_count(text));
    }
    hx::invalidate_lines();
}

// Each repeated unit is seven graphemes and twelve display cells. Jump
// back outside the dense window and verify every kind of lookup against
// those exact offsets, including points inside tabs and wide characters.
fn distant_columns() {
    let unit = "a\t漢é🙂 \t";
    let count = 262144;
    var text: u8[>..] = [];
    for _ in count { text.append(unit); }
    let revision = 23001;
    hx::index_lines(text, revision);
    let far = hx::column_at_byte(text, 0, text.len, 4, revision);
    assert(far.raw == count*7 && far.visual == count*12);
    let slot = hx::cached_column_line(0, 4, revision);
    let stride = hx::column_lines[slot].stride;
    assert(stride > hx::SAMPLE_INTERVAL);
    var random = rng { s: 84333 };
    for _ in 512 {
        let n = rand_int(random, count);
        let at = n*unit.len;
        let checkpoint = hx::lookup_column(slot, at, hx::ColumnUnit.Byte);
        assert(checkpoint.byte <= at && at-checkpoint.byte < stride+64);
        let col = hx::column_at(text, 0, n*7, hx::ColumnUnit.Raw, 4, revision);
        assert(col.byte == at && col.visual == n*12 && col.leading == (n == 0));
        for offset in unit.len {
            let expected = walk(unit, 0, offset, 100, 4);
            let got = hx::column_at_byte(text, 0, at+offset, 4, revision);
            assert(got.byte == at+expected.byte && got.raw == n*7+expected.raw);
            assert(got.visual == n*12+expected.visual);
        }
        for visual in 12 {
            let expected = walk(unit, 0, unit.len, visual, 4);
            let got = hx::column_at_visual(text, 0, n*12+visual, 4, revision);
            assert(got.byte == at+expected.byte && got.raw == n*7+expected.raw);
        }
    }
    let cut = hx::column_samples[slot*hx::COLUMN_SAMPLES+91].byte;
    var t = hx::Transaction {};
    hx::change(t, cut, cut, "́");
    assert(hx::prepare(t, text.len));
    hx::apply_text(text, t);
    hx::update_lines(text, t, revision, revision+1);
    assert(hx::column_lines[slot].samples == 91);
    assert(hx::column_at_byte(text, 0, text.len, 4, revision+1) == walk(text, 0, text.len, 10000000, 4));
    hx::invalidate_lines();
}

// Verify every logical boundary in a large index against one scalar scan.
// Alternate local and distant edits with batches that force a rebuild.
fn shifted_chunks() {
    var seed = rng { s: 708253 };
    var text: u8[>..] = [];
    for _ in 16384 { text.append("0123456789ab\nXYZ0123456789ABCD\r\n"); }
    var revision = 5000;
    hx::index_lines(text, revision);
    var t = hx::Transaction {};
    var starts: i64[>..] = [];
    let values = ["", "q", "β", "🐈", "\n", "\r", "\r\n", "a\n\rb", "x\r\ny\nz"];
    for step in 192 {
        hx::reset(t);
        let chunks = hx::line_boundaries.len;
        let old = hx::line_boundaries[chunks/2];
        if step%12 == 0 {
            hx::change(t, 1, 1, "\na");
            hx::change(t, 7, 7, "z");
            hx::change(t, text.len-1, text.len, "b\nc");
        } else if step%12 == 10 {
            let at = hx::line_boundary(chunks/2).past;
            hx::change(t, at-20, at+27, "\n");
        } else if step%12 == 11 {
            for i in 150 {
                let at = hx::line_boundary(i).past-3;
                hx::change(t, at, at+2, values[rand_int(seed, values.len)]);
            }
        } else {
            for i in chunks {
                if rand_int(seed, 12) != 0 { continue; }
                let start = hx::before_chunk(i).past;
                let end = hx::line_boundary(i).past;
                let at = min(end, start+rand_int(seed, 128));
                hx::change(t, at, min(end, at+rand_int(seed, 7)), values[rand_int(seed, values.len)]);
            }
        }
        assert(hx::prepare(t, text.len));
        hx::apply_text(text, t);
        hx::update_lines(text, t, revision, revision+1);
        revision++;
        if step%12 == 0 { assert(hx::line_boundaries[chunks/2] == old); }
        var past = 0;
        var rows = 0;
        starts.clear();
        starts.push(0);
        for i in hx::line_boundaries.len {
            let point = hx::line_boundary(i);
            assert(point.past > past && point.past-past <= 2*hx::LINE_CHUNK);
            if i+1 < hx::line_boundaries.len { assert(point.past-past >= hx::LINE_CHUNK/2); }
            for j in past..point.past {
                if text[j] == '\n' { rows++; starts.push(j+1); }
            }
            assert(point.rows == rows);
            assert(hx::line_number(text, point.past, revision) == rows);
            assert(hx::chunk_at_byte(point.past-1) == i && hx::chunk_at_byte(point.past) == i+1);
            past = point.past;
        }
        assert(past == text.len && hx::line_count(text, revision) == starts.len);
        for _ in 128 {
            let row = rand_int(seed, starts.len);
            assert(hx::line_pos(text, row, revision) == starts[row]);
            assert(hx::line_number(text, starts[row], revision) == row);
        }
    }
    hx::invalidate_lines();
    assert(hx::line_origin == hx::LineBoundary {});
}

// Put one different byte at every place around the compared blocks.
fn equality_tests() {
    var a: u8[>..] = [];
    for i in 75 { a.push('a'+(i%23) as u8); }
    for size in a.len+1 {
        var b: u8[>..] = [];
        b.append(a[..size]);
        assert(bytes::same(a[..size], b));
        assert(size == 0 || !bytes::same(a[..size-1], b));
        for i in size {
            b[i] = '!';
            assert(bytes::equal_prefix(a[..size], b) == i && !bytes::same(a[..size], b));
            let prefix, suffix = diff::equal_edges(a[..size], b);
            assert(prefix == i && suffix == size-i-1);
            b[i] = a[i];
        }
    }
}

// Few different bytes, so that searches and orders often turn late.
fn byte_tests(seed: rng&) {
    for _ in 20000 {
        var a: u8[>..] = [];
        for _ in rand_int(seed, 40) { a.push([0, 1, 127, 128, 129, 255][rand_int(seed, 6)] as u8); }
        var b: u8[>..] = [];
        b.append(a[..rand_int(seed, a.len+1)]);
        for _ in rand_int(seed, 3) { b.push(rand_int(seed, 256) as u8); }
        assert(bytes::compare(a, b).sign() == compare(a, b).sign());
        let byte = [0, 1, 127, 128, 200][rand_int(seed, 5)] as u8;
        let start = rand_int(seed, a.len+1);
        var at = start;
        while at < a.len && a[at] != byte { at++; }
        assert(bytes::next(a, start, byte) == at);
    }
}

fn main() {
    read_in_parts();
    equality_tests();
    distant_columns();
    shifted_chunks();
    var seed = rng { s: 58954 };
    byte_tests(seed);
    boundary_tests();
    cursor_tests();
    checkpoint_tests(seed);
    var text: u8[>..] = [];
    var t = hx::Transaction {};
    var insert: u8[>..] = [];
    var rev = 1;
    hx::index_lines(text, rev);
    verify(text, rev, seed);
    for step in 1000 {
        hx::reset(t);
        if step % 100 == 99 { hx::delete(t, 0, text.len); }
        else {
            var end = 0;
            let n = if step % 2 == 0 { 1 } else { rand_int(seed, 9)+1 };
            for _ in n {
                var a = end+rand_int(seed, text.len-end+1);
                if step % 5 == 0 { a = text.len; }
                else if step % 7 == 0 && hx::line_boundaries.len > 0 {
                    a = max(end, hx::line_boundary(rand_int(seed, hx::line_boundaries.len)).past);
                }
                let b = a + rand_int(seed, min(5000, text.len-a)+1);
                insert.clear();
                let len = if text.len < 5000 { rand_int(seed, 10000) } else { rand_int(seed, 400) };
                for _ in len {
                    let byte = rand_int(seed, 256);
                    insert.push(if step % 13 == 0 || byte % 19 == 0 { '\n' } else { byte as u8 });
                }
                hx::change(t, a, b, insert);
                end = b;
                if end == text.len { break; }
            }
        }
        assert(hx::prepare(t, text.len));
        hx::apply_text(text, t);
        if step % 17 == 0 { hx::invalidate_lines(); }
        hx::update_lines(text, t, rev, rev+1);
        rev += 1;
        verify(text, rev, seed);
    }
    hx::index_lines("a\nb\n", rev+1);
    assert(hx::line_count("abcd", rev+2) == 1 && hx::line_count("abcd") == 1);
    hx::invalidate_lines();
    assert(hx::line_count("abcd", rev+1) == 1);
    print("1000 randomized and 192 large revisioned line index edits passed");
}
