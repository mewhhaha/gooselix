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
    assert(t.edits.len == text.len);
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

fn main() {
    editing();
    arena_edits();
    bounded_edits();
    in_place_edits();
    unordered_edits();
    branching();
    print("transaction and history tests passed");
}
