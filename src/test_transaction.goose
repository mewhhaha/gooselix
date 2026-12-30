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
    branching();
    print("transaction and history tests passed");
}
