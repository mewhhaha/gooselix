// Moves instructions to where they cost less, and finds loops that only look
// for something. Runs when registers have the names of webs for the last
// time.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;
import tree_sitter.cc.memory;

// ---- into branches -------------------------------------------------------

// Moves an instruction whose result only one of two ways needs there.
fn sink_into_branches(f: Flow&) {
    order_blocks(f);
    find_live(f);
    list_before(f);
    // What goes to the start of each block, last one first.
    f.sunk.clear();
    for k in f.ordered.len {
        let here: i64 = f.ordered[f.ordered.len-1-k];
        let b = f.blocks[here];
        if b.past == b.first { continue; }
        let last .= f.code[b.past-1];
        if !has_shape(last, code::JUMPS) || has_shape(last, code::ENDS) || last.target == here+1 { continue; }
        sink_block(f, here, last.target);
    }
    if f.sunk.len == 0 { return; }
    begin_move(f);
    for here in f.blocks.len {
        begin_block(f);
        for k in f.sunk.len { if f.sunk[f.sunk.len-1-k].here == here { emit_copy(f, f.sunk[f.sunk.len-1-k].instruction); } }
        for at in f.blocks[here].first as i64..f.blocks[here].past { emit_copy(f, f.code[at]); }
        end_block(f);
    }
    end_move(f);
}

fn has_one_before(f: const Flow&, here: i64) -> bool { f.blocks[here].past_before-f.blocks[here].first_before == 1 }

fn sink_block(f: Flow&, here: i64, target: i64) {
    let b = f.blocks[here];
    // `seen` has the registers that the rest of the block reads or writes,
    // `written` the latter.
    f.seen.clear();
    f.seen.resize(f.words, 0);
    f.written.clear();
    f.written.resize(f.words, 0);
    var writes = false;
    for k in (b.past-b.first) as i64 {
        let i .= f.code[b.past-1-k];
        if is_nothing(i) { continue; }
        let is_pure = has_shape(i, code::PURE) || (is_load(i.op) && !writes);
        if is_pure && !has_bit(f.seen, i.a) {
            let in_target = has_bit(live_at(f, target), i.a);
            let in_next = has_bit(live_at(f, here+1), i.a);
            let way = if in_target { target } else { here+1 };
            var is_free = in_target != in_next && has_one_before(f, way);
            each_use(i) { register => if has_bit(f.written, register) { is_free = false; } };
            if is_free {
                f.sunk.push(Early { here: way as i32, instruction: i });
                clear_bit(live_at(f, way), i.a);
                each_use(i) { register => set_bit(live_at(f, way), register); };
                i = NOTHING;
                continue;
            }
        }
        if has_shape(i, code::WRITES) { writes = true; }
        if has_shape(i, code::DEFINES) { set_bit(f.seen, i.a); set_bit(f.written, i.a); }
        each_use(i) { register => set_bit(f.seen, register); };
    }
}

// ---- behind the last use of an old value ---------------------------------

// In `use(i++)` a copy of the old value is needed only because the new one
// comes before the use. Moved behind it, both can have the same register.
fn delay_updates(f: Flow&) {
    order_blocks(f);
    find_live(f);
    for here in f.ordered {
        let b = f.blocks[here];
        for at in b.first as i64..b.past {
            let i .= f.code[at];
            if i.op != code::MOVE || is_nothing(i) || f.definitions[i.a] != 1 { continue; }
            delay_update(f, here, at, i.a, i.b);
        }
    }
}

// `old` is a copy of `current` that is made at `copy`.
fn delay_update(f: Flow&, here: i64, copy: i64, old: i64, current: i64) {
    let past: i64 = f.blocks[here].past;
    var update = copy+1;
    while update < past && !(has_shape(f.code[update], code::DEFINES) && f.code[update].a == current) { update += 1; }
    if update == past || !has_shape(f.code[update], code::PURE) { return; }
    start_back(f, here);
    if has_bit(f.seen, old) { return; }
    let moved = f.code[update];
    var last = update;
    for at in update+1..past {
        let i .= f.code[at];
        var reads_old = false;
        var is_fixed = false;
        each_use(i) { register => reads_old = reads_old || register == old; is_fixed = is_fixed || register == current; };
        if has_shape(i, code::DEFINES) {
            each_use(moved) { register => is_fixed = is_fixed || register == i.a; };
            is_fixed = is_fixed || i.a == current;
        }
        if is_fixed || has_shape(i, code::JUMPS|code::ENDS) { if reads_old { return; } break; }
        if reads_old { last = at; }
    }
    // The copy must have no use that stays in front of what is moved over.
    for at in last+1..past {
        each_use(f.code[at]) { register => if register == old { return; } };
    }
    if last == update { return; }
    for at in update..last { f.code[at] = f.code[at+1]; }
    f.code[last] = moved;
}

// ---- zeros ---------------------------------------------------------------

// Joins stores of zeros side by side.
fn join_zeros(f: Flow&) {
    f.now.clear();
    f.now.resize(f.registers, 0);
    for i in f.code { if i.op == code::SET && i.imm == 0 && f.definitions[i.a] == 1 { f.now[i.a] = 1; } }
    for b in f.blocks {
        for at in b.first as i64..b.past { while is_store(f.code[at].op) && f.now[f.code[at].a] == 1 && join_zero(f, at, b.past) {} }
    }
}

// Widens the store at `at` by the next one that is at its side.
fn join_zero(f: Flow&, at: i64, past: i64) -> bool {
    let i .= f.code[at];
    let width = width_of(i.op);
    if width == 8 { return false; }
    let here = parts_of(i);
    for k in at+1..past {
        let other .= f.code[k];
        if is_nothing(other) { continue; }
        if has_shape(other, code::READS|code::JUMPS|code::ENDS) || (has_shape(other, code::WRITES) && !is_store(other.op)) { return false; }
        if has_shape(other, code::DEFINES) && (other.a == here.base || other.a == here.index) { return false; }
        if !is_store(other.op) { continue; }
        let there = parts_of(other);
        let is_same_place = there.base == here.base && there.index == here.index && there.size == here.size;
        if !is_same_place || f.now[other.a] != 1 { return false; }
        if width_of(other.op) != width || abs(there.offset-here.offset) != width { continue; }
        i.op += 1;
        i.imm = min(here.offset, there.offset) as i32;
        i.target = 0;
        other = NOTHING;
        return true;
    }
    false
}

// ---- stores ---------------------------------------------------------------

// Stores of constants and additions to memory need no register.
fn simplify_stores(f: Flow&) {
    f.now.clear();
    f.now.resize(f.registers, 0);
    f.names.clear();
    f.names.resize(f.registers, -1);
    for i, at in f.code {
        each_use(i) { register => f.now[register] += 1; };
        if i.op == code::SET && f.definitions[i.a] == 1 { f.names[i.a] = at as i32; }
    }
    for &i, at in f.code {
        if i.op < code::STORE || i.op >= code::STORE_AT { continue; }
        if f.names[i.a] >= 0 {
            i.op += code::STORE_CONSTANT-code::STORE;
            i.target = f.code[f.names[i.a]].imm;
            i.a = 0;
        } else if at >= 2 { add_to_memory(f, at); }
    }
}

// Loads and adds right before a store to the same place.
fn add_to_memory(f: Flow&, at: i64) {
    let store = f.code[at];
    let add = f.code[at-1];
    let load = f.code[at-2];
    if load.op < code::LOAD || load.op >= code::LOAD_AT || load.b != store.b || load.imm != store.imm || width_of(load.op) != width_of(store.op) { return; }
    if add.op < code::ADD_I || add.op > code::ADD_U32_I || add.b != load.a || add.a != store.a || store.op == code::STORE_8 { return; }
    if f.now[load.a] != 1 || f.now[add.a] != 1 { return; }
    f.code[at] = code::Instruction { op: (code::BUMP+store.op as i64-code::STORE) as! u8, b: store.b, imm: store.imm, target: add.imm, .. };
    f.code[at-1] = NOTHING;
    f.code[at-2] = NOTHING;
}

// ---- loops that search ---------------------------------------------------

struct Search {
    top: i64,
    bottom: i64,            // the block that goes back to the top
    index: i64,
    down: bool = false,
    // Whether other blocks lead to the bottom. What the top computes is not
    // known there then, but the base of the elements can be loaded again.
    is_shared: bool = false,
    reload: code::Instruction = NOTHING,
    seek: code::Instruction = code::Instruction {},
}

// Puts a SEEK into each loop that goes over elements as long as one
// comparison says so. It is only faster: what the loop does is still there.
fn find_searches(f: Flow&) {
    order_blocks(f);
    list_before(f);
    find_live(f);
    f.sunk.clear();
    for bottom in f.ordered {
        let b = f.blocks[bottom];
        if b.past == b.first { continue; }
        let i .= f.code[b.past-1];
        if !has_shape(i, code::JUMPS) || i.op < code::JUMP_EQ || i.op > code::JUMP_GE_U_I { continue; }
        var search = Search { top: i.target, bottom: bottom, index: i.a, .. };
        if is_search(f, search) {
            f.sunk.push(Early { here: bottom, instruction: search.reload });
            f.sunk.push(Early { here: bottom, instruction: search.seek });
        }
    }
    if f.sunk.len == 0 { return; }
    begin_move(f);
    for here in f.blocks.len {
        begin_block(f);
        for at in f.blocks[here].first as i64..f.blocks[here].past {
            if at == f.blocks[here].past-1 { for found in f.sunk { if found.here == here { emit_copy(f, found.instruction); } } }
            emit_copy(f, f.code[at]);
        }
        end_block(f);
    }
    end_move(f);
}

// Each instruction of the loop.
fn each_step<F>(f: const Flow&, s: const Search&) {
    for here in [s.top, s.bottom] { for at in f.blocks[here].first as i64..f.blocks[here].past { F(at, f.code[at]); } }
}

// Where the loop sets a register, -1 if it does not, -2 for several places.
fn set_at(f: const Flow&, s: const Search&, register: i64) -> i64 {
    var place = -1;
    each_step(f, s) { at, i => if has_shape(i, code::DEFINES) && i.a == register { place = if place == -1 { at } else { -2 }; } };
    place
}

// Whether a value differs each time around, as it comes from the index.
recursive fn moves(f: const Flow&, s: const Search&, register: i64, depth: i64) -> bool {
    if register == s.index { return true; }
    let place = set_at(f, s, register);
    if place == -1 { return false; }
    if place == -2 || depth == 0 { return true; }
    var any = false;
    each_use(f.code[place]) { other => any = any || moves(f, s, other, depth-1); };
    any
}

const SEARCH_DEPTH = 4;

fn is_search(f: Flow&, s: Search&) -> bool {
    let top = f.blocks[s.top];
    if s.top == s.bottom || top.past == top.first { return false; }
    let skip = f.code[top.past-1];
    if skip.op < code::JUMP_EQ || skip.op > code::JUMP_GE_U_I { return false; }
    let is_taken = skip.target == s.bottom;
    if !is_taken && s.bottom != s.top+1 { return false; }
    // The loop must do nothing but to compute, and keep nothing but the index.
    var is_plain = true;
    each_step(f, s) { at, i =>
        let is_length = i.op == code::NATIVE && i.imm == code::STRLEN;
        if !is_nothing(i) && !has_shape(i, code::PURE|code::JUMPS) && !is_load(i.op) && !is_length { is_plain = false; }
        if has_shape(i, code::DEFINES) && !is_nothing(i) && i.a != s.index && has_bit(live_at(f, s.top), i.a) { is_plain = false; }
    };
    s.is_shared = !has_one_before(f, s.bottom);
    is_plain && has_step(f, s) && has_limit(f, s) && has_element(f, s, skip, is_taken)
}

// Whether the index goes up by one at the end, or down at the start.
fn has_step(f: const Flow&, s: Search&) -> bool {
    var steps = 0;
    var others = 0;
    var at_top = false;
    each_step(f, s) { at, i =>
        let is_change = has_shape(i, code::DEFINES) && i.a == s.index && !is_nothing(i);
        if is_change && i.b == s.index && i.op >= code::ADD_I && i.op <= code::ADD_U32_I && (i.imm == 1 || i.imm == -1) {
            steps += 1;
            s.down = i.imm < 0;
            at_top = at < f.blocks[s.top].past;
        } else if is_change && (i.b != s.index || i.op != code::ZERO_16) { others += 1; }
    };
    steps == 1 && others == 0 && at_top == s.down
}

fn has_limit(f: const Flow&, s: const Search&) -> bool {
    let test .= f.code[f.blocks[s.bottom].past-1];
    match test.op {
        code::JUMP_LT_S, code::JUMP_LT_U => !s.down && !moves(f, s, test.b, SEARCH_DEPTH) && (!s.is_shared || set_at(f, s, test.b) < 0 || set_at(f, s, test.b) >= f.blocks[s.bottom].first),
        code::JUMP_LT_S_I, code::JUMP_LT_U_I => !s.down,
        code::JUMP_GE_S_I, code::JUMP_GE_U_I => s.down,
        code::JUMP_NE_I => s.down && test.imm == 0,
        _ => false,
    }
}

fn has_element(f: Flow&, s: Search&, skip: code::Instruction, is_taken: bool) -> bool {
    let is_fixed = skip.op >= code::JUMP_EQ_I;
    let on_left = is_fixed || moves(f, s, skip.a, SEARCH_DEPTH);
    let element: i64 = if on_left { skip.a } else { skip.b };
    let other: i64 = if on_left { skip.b } else { skip.a };
    if (!is_fixed && moves(f, s, other, SEARCH_DEPTH)) || (is_fixed && (skip.imm < -(1 << 23) || skip.imm >= 1 << 23)) { return false; }
    if s.is_shared && !is_fixed && set_at(f, s, other) != -1 { return false; }
    let place = set_at(f, s, element);
    if place < 0 || place >= f.blocks[s.top].past { return false; }
    var load = f.code[place];
    var kind = 7;
    if load.op == code::NATIVE {
        let address = set_at(f, s, load.b);
        if address < 0 || address > place { return false; }
        load = f.code[address];
        if load.op != code::ADDRESS_TABLE && load.op != code::ADDRESS_INDEX { return false; }
    } else {
        if !is_load(load.op) || load_group(load.op) < 2 { return false; }
        kind = (load.op as i64-code::LOAD)%7;
    }
    let is_table = load.op == code::ADDRESS_TABLE || (is_load(load.op) && load_group(load.op) == 2);
    if (if is_table { load.b } else { load.c }) != s.index || (!is_table && moves(f, s, load.b, SEARCH_DEPTH)) { return false; }
    // Going down, the index must change before the element is read.
    if s.down && set_at(f, s, s.index) > place { return false; }
    var base = load.b;
    if s.is_shared && !is_table && set_at(f, s, base) != -1 {
        s.reload = f.code[set_at(f, s, base)];
        var is_again = is_load(s.reload.op);
        each_use(s.reload) { register => is_again = is_again && set_at(f, s, register) == -1; };
        if !is_again { return false; }
        base = f.registers as u16;
        s.reload.a = base;
        f.registers += 1;
    }
    // The registers of an instruction are in use, also for what is not.
    s.seek = code::Instruction {
        op: (code::SEEK+kind) as! u8,
        size: load.size,
        a: s.index as u16,
        b: if is_table { s.index as u16 } else { base },
        c: if is_fixed { s.index as u16 } else { other as u16 },
        imm: load.imm,
        target: (relation(skip.op, on_left, is_taken) | (if is_table { code::SEEK_WITHOUT_BASE } else { 0 }) | (if s.down { code::SEEK_DOWN } else { 0 }) |
            (if is_fixed { code::SEEK_CONSTANT | ((skip.imm as i64) << 8) } else { 0 })) as! i32,
    };
    true
}

// How an element compares with the other value for the loop to go on.
fn relation(op: i64, on_left: bool, is_taken: bool) -> i64 {
    let as_left = match op {
        code::JUMP_EQ, code::JUMP_EQ_I => code::IS_EQUAL, code::JUMP_NE, code::JUMP_NE_I => code::IS_OTHER,
        code::JUMP_LT_S, code::JUMP_LT_S_I => code::IS_LESS_S, code::JUMP_LE_S => code::IS_MOST_S,
        code::JUMP_LT_U, code::JUMP_LT_U_I => code::IS_LESS_U, code::JUMP_LE_U => code::IS_MOST_U,
        code::JUMP_GE_S_I => code::IS_LEAST_S, _ => code::IS_LEAST_U,
    };
    // a < b is b > a, and not a < b is a >= b.
    let turned = if on_left { as_left } else {
        [code::IS_EQUAL, code::IS_OTHER, code::IS_GREATER_S, code::IS_MOST_S, code::IS_LEAST_S, code::IS_LESS_S, code::IS_GREATER_U, code::IS_MOST_U, code::IS_LEAST_U, code::IS_LESS_U][as_left]
    };
    if is_taken { return turned; }
    [code::IS_OTHER, code::IS_EQUAL, code::IS_LEAST_S, code::IS_LESS_S, code::IS_GREATER_S, code::IS_MOST_S, code::IS_LEAST_U, code::IS_LESS_U, code::IS_GREATER_U, code::IS_MOST_U][turned]
}
