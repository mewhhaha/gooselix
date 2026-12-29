import std;
import core.line_ending;
import core.line_index;
import core.transaction;

fn naive_row(text: const u8[:], pos: i64) -> i64 {
    var row = 0;
    for ch in text[..clamp(pos,0,text.len)] { if ch == '\n' { row += 1; } }
    return row;
}

fn verify(text: const u8[:], revision: i64, seed: rng&) {
    let count = naive_row(text,text.len)+1;
    assert(hx::line_count(text) == count);
    assert(hx::line_count(text,revision) == count);
    assert(hx::line_number(text,text.len+10,revision) == count-1);
    assert(hx::line_pos(text,count,revision) == text.len);
    assert(hx::line_pos(text,-1,revision) == 0);
    var past = 0;
    for item,i in hx::line_boundaries {
        assert(item.past > past && item.past <= text.len);
        if i+1 < hx::line_boundaries.len { assert(item.past-past >= hx::LINE_CHUNK/2); }
        assert(item.past-past <= hx::LINE_CHUNK*2);
        assert(item.rows == naive_row(text,item.past));
        past = item.past;
    }
    assert(past == text.len);
    for _ in 12 {
        let p = rand_int(seed,text.len+1);
        let row = naive_row(text,p);
        assert(hx::line_number(text,p,revision) == row);
        assert(hx::line_number(text,p) == row);
        assert(hx::line_pos(text,row,revision) == hx::line_start(text,p));
        assert(hx::line_pos(text,row) == hx::line_start(text,p));
    }
}

fn main() {
    var seed = rng { s: 58954 };
    var text: u8[>..] = [];
    var t = hx::Transaction {};
    var insert: u8[>..] = [];
    var rev = 1;
    hx::index_lines(text,rev);
    verify(text,rev,seed);
    for step in 1000 {
        hx::reset(t);
        if step % 100 == 99 { hx::delete(t,0,text.len); }
        else {
            var end = 0;
            let n = if step % 2 == 0 { 1 } else { rand_int(seed,9)+1 };
            for _ in n {
                var a = end+rand_int(seed,text.len-end+1);
                if step % 5 == 0 { a = text.len; }
                else if step % 7 == 0 && hx::line_boundaries.len > 0 {
                    a = max(end,hx::line_boundaries[rand_int(seed,hx::line_boundaries.len)].past);
                }
                let b = a + rand_int(seed,min(5000,text.len-a)+1);
                insert.clear();
                let len = if text.len < 5000 { rand_int(seed,10000) } else { rand_int(seed,400) };
                for _ in len {
                    let byte = rand_int(seed,256);
                    insert.push(if step % 13 == 0 || byte % 19 == 0 { '\n' } else { byte as u8 });
                }
                hx::change(t,a,b,insert);
                end = b;
                if end == text.len { break; }
            }
        }
        assert(hx::prepare(t,text.len));
        hx::apply_text(text,t);
        if step % 17 == 0 { hx::invalidate_lines(); }
        hx::update_lines(text,t,rev,rev+1);
        rev += 1;
        verify(text,rev,seed);
    }
    hx::index_lines("a\nb\n",rev+1);
    assert(hx::line_count("abcd",rev+2) == 1 && hx::line_count("abcd") == 1);
    hx::invalidate_lines();
    assert(hx::line_count("abcd",rev+1) == 1);
    print("1000 randomized revisioned line index edits passed");
}
