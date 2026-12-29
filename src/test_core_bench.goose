// Repeated inserts followed by inverse removals. Each sample starts from
// the same text and runs an already-prepared transaction, as in Helix.
import std;
import os;
import core.transaction;
import core.line_ending;
import core.line_index;

fn time_edit(text: u8[>..]&, at: i64, cursors: i64, count: i64, sum: i64&, indexed: bool) -> i64 {
    var add = hx::Transaction {};
    var remove = hx::Transaction {};
    for i in cursors {
        let start = at + text.len * i / cursors;
        hx::change(add,start,start,"y");
        hx::delete(remove,start+i,start+i+1);
    }
    assert(hx::prepare(add,text.len));
    assert(hx::prepare(remove,text.len+cursors));
    var revision = 1;
    if indexed { hx::index_lines(text,revision); }
    let before = clock_ns();
    for _ in count {
        hx::apply_text(text,add);
        if indexed { hx::update_lines(text,add,revision,revision+1); }
        sum += text.len;
        hx::apply_text(text,remove);
        if indexed { hx::update_lines(text,remove,revision+1,revision+2); revision += 2; }
    }
    let elapsed = (clock_ns()-before)/(count*2);
    hx::invalidate_lines();
    return elapsed;
}

fn bench(size: i64, count: i64, indexed: bool) {
    var text: u8[>..] = [];
    text.resize(size/80*80,'x');
    for i in size/80 { text[i*80+79] = '\n'; }
    let n = text.len;
    var sum = 0;
    for at in [0,n/2,n] {
        let average = time_edit(text,at,1,count,sum,indexed);
        print(n," cursor ",at," ns/operation ",average);
    }
    let average = time_edit(text,0,1000,count,sum,indexed);
    print(n," multi ns/operation ",average);
    let revision = if indexed { 1 } else { -1 };
    hx::index_lines(text,revision);
    var before = clock_ns();
    for _ in count { sum += hx::line_count(text,revision); }
    print(n," lines ns/count ",(clock_ns()-before)/count);
    before = clock_ns();
    for _ in count { sum += hx::line_number(text,n-1,revision); }
    print(n," row ns/lookup ",(clock_ns()-before)/count);
    before = clock_ns();
    for _ in count { sum += hx::line_pos(text,n/80-1,revision); }
    print(n," pos ns/lookup ",(clock_ns()-before)/count,", checksum ",sum);
    hx::invalidate_lines();
}

fn main() {
    for enabled in [false,true] {
        print("Line index enabled = ",enabled);
        bench(4096,1000,enabled);
        bench(1024*1024,100,enabled);
        bench(8*1024*1024,20,enabled);
    }
}
