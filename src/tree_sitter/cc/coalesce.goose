// Gives registers their final numbers. Those joined by a MOVE share one if
// their lives allow it, and arguments are computed where the callee has its
// parameters. The others get the least number that is free.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;

const MOST_ARGUMENTS = 256;

root struct Lives {
    // For each register the others that are live where it gets a value.
    rows: u64[>..<] = [],
    words: i64 = 0,
    number: i32[>..<] = [],     // final one by web
    slot: i32[>..<] = [],       // of an argument, -1 for others
    defined: i32[>..<] = [],    // where, in the current block
    uses: i32[>..<] = [],
    taken: u64[>..<] = [],
}

fn row(l: Lives&, web: i64) -> u64[:] { l.rows[web*l.words..(web+1)*l.words] }

fn add_conflict(l: Lives&, a: i64, b: i64) {
    set_bit(row(l, a), b);
    set_bit(row(l, b), a);
}

fn find_conflicts(f: Flow&, l: Lives&) {
    order_blocks(f);
    find_live(f);
    l.words = f.words;
    l.rows.clear();
    l.rows.resize(f.registers*f.words, 0);
    for a in f.parameters { for b in a { add_conflict(l, a, b); } }
    for here in f.ordered {
        start_back(f, here);
        let b = f.blocks[here];
        for k in (b.past-b.first) as i64 {
            let i .= f.code[b.past-1-k];
            if is_nothing(i) { continue; }
            if has_shape(i, code::DEFINES) {
                let same: i64 = if i.op == code::MOVE { i.b } else { i.a };
                each_bit(f.seen) { other => if other != i.a && other != same { add_conflict(l, i.a, other); } };
            }
            step_back(f, i);
        }
    }
}

// Arguments can be computed in place if no call comes between.
fn place_arguments(f: Flow&, l: Lives&) {
    l.slot.clear();
    l.slot.resize(f.registers, -1);
    l.uses.clear();
    l.uses.resize(f.registers, 0);
    l.defined.clear();
    l.defined.resize(f.registers, -1);
    for i in f.code { if !is_nothing(i) { each_use(i) { register => l.uses[register] += 1; }; } }
    for b in f.blocks {
        var from = b.first as i64;
        for at in b.first as i64..b.past {
            let i .= f.code[at];
            if i.op == code::ARGUMENT && l.uses[i.b] == 1 && f.definitions[i.b] == 1 && l.defined[i.b] >= from { l.slot[i.b] = i.c; }
            if i.op == code::CALL || i.op == code::CALL_POINTER { from = at+1; }
            if has_shape(i, code::DEFINES) { l.defined[i.a] = at as i32; }
        }
        // Not known in other blocks.
        for at in b.first as i64..b.past { if has_shape(f.code[at], code::DEFINES) { l.defined[f.code[at].a] = -1; } }
    }
}

fn join_moves(f: Flow&, l: Lives&) {
    f.parent.clear();
    for i in f.registers { f.parent.push(i as i32); }
    for i in f.code {
        if i.op != code::MOVE || l.slot[i.a] >= 0 || l.slot[i.b] >= 0 { continue; }
        let a = root_of(f, i.a);
        let b = root_of(f, i.b);
        if a == b || has_bit(row(l, a), b) { continue; }
        let kept = min(a, b);
        let gone = max(a, b);
        for word, at in row(l, gone) { row(l, kept)[at] |= word; }
        each_bit(row(l, gone)) { other => set_bit(row(l, other), kept); };
        f.parent[gone] = kept as i32;
    }
}

// Returns how many registers the function needs.
fn number_registers(f: Flow&, l: Lives&) -> i64 {
    var count = f.parameters;
    l.number.clear();
    l.number.resize(f.registers, -1);
    for web in f.registers {
        if root_of(f, web) != web || l.slot[web] >= 0 { continue; }
        if web < f.parameters { l.number[web] = web as i32; continue; }
        l.taken.clear();
        l.taken.resize(f.words+1, 0);
        each_bit(row(l, web)) { other =>
            let number = l.number[root_of(f, other)];
            if number >= 0 { set_bit(l.taken, number); }
        };
        var number = 0;
        while has_bit(l.taken, number) { number += 1; }
        l.number[web] = number as i32;
        count = max(count, number+1);
    }
    for web in f.registers {
        l.number[web] = if l.slot[web] >= 0 { (count+l.slot[web]) as i32 } else { l.number[root_of(f, web)] };
    }
    count
}

// Gives webs that a MOVE joins the same name.
fn merge_registers(f: Flow&, l: Lives&) {
    find_conflicts(f, l);
    place_arguments(f, l);
    join_moves(f, l);
    for &i in f.code {
        if has_shape(i, code::DEFINES) { i.a = root_of(f, i.a) as u16; }
        rename_uses(i) { register => root_of(f, register) };
    }
    count_definitions(f);
}

fn count_definitions(f: Flow&) {
    for &count, register in f.definitions { count = if register < f.parameters { 1 } else { 0 }; }
    for i in f.code { if has_shape(i, code::DEFINES) && !is_nothing(i) { f.definitions[i.a] += 1; } }
}

fn assign_registers(u: Unit&, f: Flow&, l: Lives&) {
    l.slot.resize(f.registers, -1);
    find_conflicts(f, l);
    join_moves(f, l);
    let window = number_registers(f, l);
    // Calls put their arguments behind.
    if window+MOST_ARGUMENTS > code::WINDOW { fail(u, "function is too large"); }
    for &i in f.code {
        if is_nothing(i) { i = NOTHING; continue; }
        // A SEEK reads and writes the same register.
        if has_shape(i, code::DEFINES) && !has_shape(i, code::USES_A) { i.a = l.number[i.a] as u16; }
        rename_uses(i) { register => l.number[register] };
        if i.op == code::CALL || i.op == code::CALL_POINTER { i.b = window as u16; }
        if i.op == code::ARGUMENT { i = code::Instruction { op: code::MOVE, a: (window+i.c) as u16, b: i.b, .. }; }
    }
    f.registers = window;
}
