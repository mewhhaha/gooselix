import core.history;
import core.transaction;
import core.selection;
import std;

fn editing() {
    var text: u8[>..] = "alpha β";
    var ranges: hx::Range[>..] = [hx::range(0,5), hx::range(8,6)];
    var primary = 1;
    var t = hx::Transaction {};
    hx::change(t,6,8,"second");
    hx::change(t,0,5,"one");
    assert(hx::prepare(t,text.len));
    assert(hx::map_pos(text,t,0,hx::Assoc.After) == 0);
    var inverse = hx::Transaction {};
    hx::invert(text,t,inverse);
    hx::apply_changes(text,ranges,primary,t);
    assert(text == "one second" && ranges[0] == hx::range(0,3) && ranges[1] == hx::range(10,4));
    hx::apply_text(text,inverse);
    assert(text == "alpha β");
    hx::reset(t);
    hx::delete(t,1,4);
    hx::delete(t,3,6);
    assert(hx::prepare(t,text.len) && t.edits.len == 1 && t.offset == -5);
    hx::apply_text(text,t);
    assert(text == "aβ");
    hx::reset(t);
    hx::change(t,1,1,"bcdef");
    hx::apply_text(text,t);
    assert(text == "abcdefβ");
    hx::reset(t);
    hx::change(t,0,1,"ABC");
    hx::change(t,0,3,"bad");
    assert(!hx::prepare(t,text.len));
}

fn bounded_edits() {
    var t = hx::Transaction {};
    t.budget = hx::EditBudget { bytes:12,history:16,edits:2,selections:4 };
    hx::change(t,0,0,"a");
    hx::change(t,1,1,"bcdefghijklm");
    assert(t.data == "a" && t.failure == hx::EditFailure.Document);
    assert(!hx::prepare(t,3));
    hx::reset(t);
    assert(!hx::edit_fits(t,4,5) && t.failure == hx::EditFailure.Selection);
    hx::reset(t);
    t.budget.history = 5;
    hx::change(t,0,1,"αβ");
    hx::change(t,1,2,"γ");
    assert(t.data == "αβ" && t.failure == hx::EditFailure.History);
    hx::reset(t);
    hx::delete(t,0,1);
    hx::delete(t,1,2);
    hx::delete(t,2,3);
    assert(t.edits.len == 2 && t.failure == hx::EditFailure.Changes && !hx::prepare(t,3));
    hx::reset(t);
    t.budget.history = 12;
    hx::repeat_bytes(t.data,"",100000000);
    hx::repeat_bytes(t.data,"_",2);
    hx::repeat_bytes(t.data,"β",5);
    hx::change_from(t,0,1,0);
    assert(hx::prepare(t,1) && t.data == "__βββββ" && t.offset == 11);
}

fn arena_edits() {
    var text: u8[>..] = "abc🌿 xyz";
    var t = hx::Transaction {};
    hx::change(t,0,1,"ABC");
    let start = t.data.len;
    t.data.append("β");
    hx::change_from(t,1,3,start);
    hx::change_from(t,7,7,t.data.len);
    assert(t.edits.len == 2 && t.offset == 2);
    hx::change_from(t,8,11,t.data.len);
    assert(t.edits.len == 3 && t.offset == -1);
    assert(hx::prepare(t,text.len) && t.edits.len == 2 && t.offset == -1);
    var inverse = hx::Transaction {};
    hx::invert(text,t,inverse);
    hx::apply_text(text,t);
    assert(text == "ABCβ🌿 ");
    hx::apply_text(text,inverse);
    assert(text == "abc🌿 xyz");

    hx::reset(t);
    t.data.append("bad");
    hx::change_from(t,1,3,0);
    hx::change_from(t,2,4,t.data.len);
    assert(!hx::prepare(t,text.len));
}

// Independently assemble the result out of place. Check both directions
// because history applies the inverse in source order without preparing it.
fn check_spans(original: const u8[:], t: Transaction&) {
    assert(hx::prepare(t,original.len));
    var expected: u8[>..] = [];
    var start = 0;
    for op in t.edits {
        expected.append(original[start..op.start]);
        expected.append(t.data[op.a..op.b]);
        start = op.end;
    }
    expected.append(original[start..]);
    assert(expected.len == original.len+t.offset);
    var inverse = hx::Transaction {};
    hx::invert(original,t,inverse);
    assert(inverse.offset == -t.offset);
    var text: u8[>..] = [];
    text.append(original);
    hx::apply_text(text,t);
    assert(text == expected);
    hx::apply_text(text,inverse);
    assert(text == original);

    // Independent start positions exercise every sign combination of
    // prefix, intermediate and tail shifts, including empty results.
    for source in [0,17,40] {
        let target = 40-source;
        text.clear();
        text.resize(max(source+original.len,target+expected.len),'#');
        text[source..source+original.len].move_from(original);
        hx::move_gaps(text,source,target,original.len,t.edits,t.data);
        assert(text[target..target+expected.len] == expected);
        hx::move_gaps(text,target,source,expected.len,inverse.edits,inverse.data);
        assert(text[source..source+original.len] == original);
    }
}

// Mix shrinking and growing spans so the cumulative byte shift crosses
// zero multiple times. Reverse entry order exercises sorting when the
// inserted bytes are stored in the opposite order to the source ranges.
fn in_place_edits() {
    var random = rng { s: 70813 };
    var t = hx::Transaction {};
    hx::change(t,0,0,"é");
    hx::change(t,0,0,"ab");
    hx::change(t,0,5,"");
    hx::change(t,9,10,"🇫🇷");
    hx::change(t,17,22,"x");
    check_spans("abcde----f-------ghijk",t);
    hx::reset(t);
    hx::change(t,4,4,"abc");
    hx::change(t,4,4,"xyz");
    hx::change(t,4,6,"");
    hx::change(t,6,6,"!");
    check_spans("012345",t);

    var text: u8[>..] = [];
    var insert: u8[>..] = [];
    for trial in 32768 {
        hx::reset(t);
        text.clear();
        let size = rand_int(random,300);
        for _ in size { text.push(('a'+rand_int(random,26)) as u8); }
        var pos = 0;
        for _ in rand_int(random,28)+1 {
            pos = min(size,pos+rand_int(random,12));
            let end = min(size,pos+rand_int(random,16));
            insert.clear();
            for _ in rand_int(random,16) { insert.push(('A'+rand_int(random,26)) as u8); }
            if trial%2 == 0 { hx::change(t,pos,end,insert); }
            else { hx::change(t,size-end,size-pos,insert); }
            pos = end;
            if end == size { break; }
            if trial%2 != 0 { pos += 1; }
        }
        check_spans(text,t);
    }
}

fn unordered_edits() {
    var t = hx::Transaction {};
    var text: u8[>..] = [];
    var expected: u8[>..] = [];
    text.resize(32768,'x');
    for i in text.len {
        let start = text.len-1-i;
        hx::change(t,start,start+1,"y");
    }
    assert(hx::prepare(t,text.len));
    // Helix sorts them first and merges them into one replacement.
    assert(t.edits.len == 1);
    hx::apply_text(text,t);
    expected.resize(32768,'y');
    assert(text == expected);

    // Every pass inserts exactly once at each gap, in a different
    // permutation. The result at each gap must preserve pass order.
    hx::reset(t);
    text.resize(4096);
    expected.clear();
    let letters = "abcdefghijklmnop";
    for pass in letters.len {
        for i in text.len {
            let at = (17*i+31*pass)%text.len;
            hx::change(t,at,at,letters[pass..pass+1]);
        }
    }
    assert(hx::prepare(t,text.len));
    var inverse = hx::Transaction {};
    hx::invert(text,t,inverse);
    for _ in text.len { expected.append(letters); expected.push('y'); }
    hx::apply_text(text,t);
    assert(text == expected);
    hx::apply_text(text,inverse);
    assert(text.len == 4096);
    for ch in text { assert(ch == 'y'); }
}

// helix-core/src/transaction.rs cached_insert_offsets_preserve_unicode_
// associations_and_unsorted_mapping. Expected positions are scalar
// ordinals in the Rust test, translated here to their UTF-8 byte gaps.
fn check_association(t: const hx::Transaction&, assoc: hx::Assoc, expected: const i64[:]) {
    let source = "abcdef ghijkl";
    let original = [2,9,0,8,7,4,13,2];
    let offsets = [0,2,4,5,6,8,10,11,15,17,18,19,20,23];
    var m = hx::Mapping {};
    for i in original.len {
        let n = hx::map_endpoint(source,t,m,original[i],assoc);
        assert(n == offsets[expected[i]]);
    }
}

fn unsorted_mapping() {
    var t = hx::Transaction {};
    hx::change(t,0,6,"αβ! γδ");
    hx::change(t,7,13,"😀ñ_ x界");
    check_association(t,hx::Assoc.Before,      [0,7,0,7,7,0,13,0]);
    check_association(t,hx::Assoc.After,       [6,13,0,13,7,6,13,6]);
    check_association(t,hx::Assoc.BeforeSticky,[0,7,0,7,7,0,13,0]);
    check_association(t,hx::Assoc.AfterSticky, [2,9,0,8,7,4,13,2]);
    check_association(t,hx::Assoc.BeforeWord,  [4,11,4,11,11,4,13,4]);
    check_association(t,hx::Assoc.AfterWord,   [2,7,2,7,7,2,13,2]);

    // Rewind onto an insertion, then into a replacement with an
    // unequal scalar count. Use committed spans from the history arena.
    hx::reset(t);
    hx::change(t,1,7,"😀ab");
    hx::change(t,8,8,"ß ");
    hx::change(t,9,15,"β!");
    let data = "##aé界##abcdef";
    let originals = [2,8,10];
    var m = hx::Mapping {};
    assert(hx::map_endpoint(data,t,m,15,hx::Assoc.AfterSticky,originals) == 15);
    assert(hx::map_endpoint(data,t,m,8,hx::Assoc.AfterWord,originals) == 10);
    assert(hx::map_endpoint(data,t,m,8,hx::Assoc.Before,originals) == 8);
    assert(hx::map_endpoint(data,t,m,12,hx::Assoc.AfterSticky,originals) == 15);
    assert(hx::map_endpoint(data,t,m,10,hx::Assoc.AfterSticky,originals) == 15);
    assert(hx::map_endpoint(data,t,m,4,hx::Assoc.AfterSticky,originals) == 6);
    assert(hx::map_endpoint(data,t,m,2,hx::Assoc.AfterSticky,originals) == 5);
    assert(hx::map_endpoint(data,t,m,4,hx::Assoc.AfterSticky,originals) == 6);
    assert(hx::map_endpoint(data,t,m,12,hx::Assoc.AfterWord,originals) == 14);
}

// Port of large_unicode_replacement_maps_many_sticky_and_word_endpoints.
fn large_unicode_replacement() {
    var t = hx::Transaction {};
    var text: u8[>..] = [];
    text.resize(20001,'x');
    hx::repeat_bytes(t.data,"界",10000);
    t.data.push(' ');
    hx::repeat_bytes(t.data,"ñ",10000);
    hx::change_from(t,0,text.len,0);
    var m = hx::Mapping {};
    for pos in 1..text.len {
        assert(hx::map_endpoint(text,t,m,pos,hx::Assoc.AfterWord) == 30000);
        assert(hx::map_endpoint(text,t,m,pos,hx::Assoc.BeforeWord) == 30001);
        assert(hx::map_endpoint(text,t,m,pos,hx::Assoc.After) == 50001);
        assert(hx::map_endpoint(text,t,m,pos,hx::Assoc.Before) == 0);
    }
    var ranges: hx::Range[>..] = [];
    for i in text.len+1 { ranges.push(hx::point(i)); }
    hx::map_ranges(text,t,ranges[..]);
    for i in text.len+1 {
        let at = if i <= 10000 { i*3 } else { 30001+2*(i-10001) };
        assert(ranges[i] == hx::point(at));
    }
    var inverse = hx::Transaction {};
    hx::invert(text,t,inverse);
    hx::map_ranges(t.data,inverse,ranges[..]);
    for i in text.len+1 { assert(ranges[i] == hx::point(i)); }
}

fn branching() {
    var text: u8[>..] = "x";
    var ranges: hx::Range[>..] = [hx::range(1,0)];
    var primary = 0;
    var h = hx::History {};
    var b = hx::new_history(h);
    for word in ["a","b","c"] {
        var t = hx::Transaction {};
        hx::change(t,0,0,word);
        hx::record(h,b,text,ranges,primary,t);
        hx::apply_changes(text,ranges,primary,t);
        hx::checkpoint(h,b,ranges,primary);
    }
    assert(text == "cbax" && hx::modified(b));
    assert(hx::travel(h,b,text,ranges,primary,-2));
    assert(text == "ax" && ranges[0] == hx::range(2,1));
    for _ in 2 {
        var t = hx::Transaction {};
        hx::change(t,0,1,"!");
        hx::record(h,b,text,ranges,primary,t);
        hx::apply_changes(text,ranges,primary,t);
    }
    hx::checkpoint(h,b,ranges,primary);
    assert(text == "!x");
    assert(hx::travel(h,b,text,ranges,primary,-1,true));
    assert(text == "cbax");
    assert(hx::travel(h,b,text,ranges,primary,1,true));
    assert(text == "!x");
    assert(hx::travel(h,b,text,ranges,primary,-2));
    assert(text == "x" && !hx::modified(b));
    assert(hx::travel(h,b,text,ranges,primary,2));
    assert(text == "!x");
    let n,duration,ok = hx::parse_undo_kind("2m 20s");
    assert(ok && duration && n == 140000000000);
}

// Model window changes using an independent assembly of the expected
// result. Include the transition to zero available space at the limit.
fn window_spans() {
    assert(hx::window_prefix(hx::LARGE_DOCUMENT-1,2*hx::LARGE_DOCUMENT) == 0);
    assert(hx::window_prefix(hx::LARGE_DOCUMENT,2*hx::LARGE_DOCUMENT) == hx::FRONT_BYTES);
    assert(hx::window_prefix(hx::LARGE_DOCUMENT,hx::LARGE_DOCUMENT+3) == 3);
    assert(hx::window_prefix(hx::LARGE_DOCUMENT,hx::LARGE_DOCUMENT) == 0);
    var seed = rng { s: 930231 };
    var storage: u8[>..] = [];
    var source: u8[>..] = [];
    var expected: u8[>..] = [];
    var insert: u8[>..] = [];
    source.resize(hx::LARGE_DOCUMENT+65536,0);
    for &byte,i in source { byte = (i%251) as u8; }
    insert.resize(2*hx::FRONT_BYTES+1,'!');
    for step in 90 {
        let start = if step < 3 { 0 } else { rand_int(seed,2*hx::FRONT_BYTES+1) };
        let room = if step%5 == 4 { 0 } else { 2*hx::FRONT_BYTES };
        let limit = source.len+room;
        var w = hx::TextWindow { start:start,limit:limit+start };
        storage.clear();
        storage.resize(start,0);
        storage.append(source);
        var t = hx::Transaction {};
        if step < 3 { hx::change(t,step*17,step*17,"ab"); }
        else {
            let at = rand_int(seed,source.len-2*insert.len);
            let add = rand_int(seed,insert.len+1);
            let erase = rand_int(seed,insert.len+1);
            hx::change(t,at,at+erase,insert[..add]);
            if step%3 == 0 { hx::change(t,source.len-3,source.len-1,"xyz"); }
        }
        assert(hx::prepare(t,source.len));
        if step%5 == 4 { w.limit = max(storage.len,source.len+t.offset); }
        else { w.limit = max(w.limit,source.len+t.offset); }
        expected.clear();
        var last = 0;
        for edit in t.edits {
            expected.append(source[last..edit.start]);
            expected.append(t.data[edit.a..edit.b]);
            last = edit.end;
        }
        expected.append(source[last..]);
        var inverse = hx::Transaction {};
        hx::invert(source,t,inverse);
        hx::apply_in_window(storage,w,t);
        assert(w.start >= 0 && w.start <= 2*hx::FRONT_BYTES && storage.len <= w.limit);
        assert(storage[w.start..] == expected);
        if step < 3 { assert(w.start == hx::FRONT_BYTES); }
        hx::apply_in_window(storage,w,inverse);
        assert(storage[w.start..] == source && storage.len <= w.limit);
    }
}

fn scattered_edits() {
    var base: u8[>..] = [];
    base.resize(hx::LARGE_DOCUMENT+4096,0);
    for &byte,i in base { byte = ('a'+i%26) as u8; }
    var storage: u8[>..] = [];
    var w = hx::TextWindow {};
    for outside in [false,true] {
        for erase in [false,true] {
            hx::load_window(storage,w,base,base.len+2*hx::FRONT_BYTES);
            var t = hx::Transaction {};
            let right = if outside { base.len-30 } else { 350 };
            let width = if erase { 4 } else { 0 };
            hx::change(t,7,7+width,"xy");
            hx::change(t,17,17+width,"z");
            hx::change(t,right,right+1,"🐈");
            let shift = if outside { 3-2*width } else { 6-2*width };
            assert(hx::prepare(t,base.len));
            var inverse = hx::Transaction {};
            hx::invert(base,t,inverse);
            hx::apply_in_window(storage,w,t);
            assert(w.start == hx::FRONT_BYTES-shift);
            assert(storage[20000..30000] == base[20000-hx::FRONT_BYTES..30000-hx::FRONT_BYTES]);
            let text = storage[w.start..];
            assert(text[7..9] == "xy" && text[19-width] == 'z');
            let at = right+3-2*width;
            assert(text[at..at+4] == "🐈");
            hx::apply_in_window(storage,w,inverse);
            assert(w.start == hx::FRONT_BYTES && storage[w.start..] == base);
        }
    }
}

fn window_history() {
    var storage: u8[>..] = [];
    storage.resize(hx::LARGE_DOCUMENT,'x');
    storage.append("\n");
    var w = hx::TextWindow { start:0,limit:storage.len+9000 };
    var h = hx::History {};
    var b = hx::new_history(h);
    var ranges: hx::Range[>..] = [hx::point(0)];
    var primary = 0;
    var at = 0;
    for unit in ["A","β","🐈","é","\r\n"] {
        var t = hx::Transaction {};
        hx::change(t,at,at,unit);
        hx::record(h,b,storage[w.start..],ranges,primary,t);
        let old = storage.len;
        hx::apply_window(storage,w,ranges,primary,t);
        if at > 0 { assert(storage.len == old); }
        assert(w.start > 0);
        at += unit.len;
    }
    hx::checkpoint(h,b,ranges,primary);
    let prefix = "Aβ🐈é\r\n";
    assert(storage[w.start..w.start+at] == prefix);
    let undo,done = hx::travel_window(h,b,storage,w,ranges,primary,-1) { src,t,before =>
        if before { assert(starts_with(src,prefix)); } else { assert(src[0] == 'x'); }
    };
    assert(undo && done && storage.len-w.start == hx::LARGE_DOCUMENT+1);
    let redo,full = hx::travel_window(h,b,storage,w,ranges,primary,1) { src,t,before => };
    assert(redo && full && storage[w.start..w.start+at] == prefix);
    assert(storage[storage.len-1] == '\n');
}

fn main() {
    editing();
    window_spans();
    scattered_edits();
    window_history();
    arena_edits();
    bounded_edits();
    in_place_edits();
    unordered_edits();
    unsorted_mapping();
    large_unicode_replacement();
    branching();
    print("transaction and history tests passed");
}
