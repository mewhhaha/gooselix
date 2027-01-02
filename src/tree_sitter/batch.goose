// Runs many iterations of a loop of a scanner at once. Scanners write a list
// of all open elements to the state of nearly every token and read it back
// for the next one, so in nested documents they do little else.
//
// The compiler puts a BATCH in front of loops that do nothing but arithmetic
// and memory accesses, see cc/batches.goose. Whether iterations can be
// combined is found out here, with the values that the loop starts with.
//
// The body is followed twice without any effect. The first time tells which way
// an iteration takes, and what it adds to each register and each fixed place
// in memory. The
// second time treats all of these as linear in the number of the iteration.
// If the body then ends with exactly what the next iteration must start with,
// that holds for all iterations by induction, as long as none of them takes
// another path, wraps around or reads what one has written. This also gives a
// first and a last address of every access, which are checked as usual.
//
// The last iteration that is known to go on is left to the machine. It gives
// every register the value that it would have.
namespace scanner;
import std;
import tree_sitter.opcodes;
import tree_sitter.vm;

const LEAST_COUNT = 32;         // of iterations that are worth it
const MOST_WAIT = 32;
const BATCH_STEP = 8;           // iterations that take the time of a step
// Of values that change, and of the change, so that no sum overflows.
const LARGEST = 1 << 40;
const LARGEST_STEP = 1 << 24;

// What a register has in iteration number n: first+n*step, or the element of
// that number if `element` is not 0 but one more than its place in the list.
struct Value { first: i64 = 0, step: i64 = 0, element: i64 = 0 }

// Memory at first+n*step that is read. Kinds are in the order of LOAD.
struct Element { first: i64, step: i64, kind: i64 }

// Memory at first+n*step that is written.
struct Column { first: i64, step: i64, width: i64, value: Value }

// A place that is the same in all iterations, with the bits it has at this
// point of the body. `before` is what it had at the start if that was read.
struct Cell { at: i64, width: i64, value: Value, before: i64 = 0, step: i64 = 0, was_read: bool = false, was_written: bool = false }

root struct Batch {
    window: i64 = 0,
    count: i64 = 0,             // iterations that are known to go on
    is_regular: bool = true,
    is_first: bool = true,      // round of the two
    path: i64 = 0,              // bit k says whether jump number k is taken
    round: i64 = 0,
    rounds: i64[code::WINDOW] = [0; code::WINDOW],  // in which a value was set
    values: Value[code::WINDOW] = [Value { .. }; code::WINDOW],
    steps: i64[code::WINDOW] = [0; code::WINDOW],
    changing: i32[>..<] = [],   // registers whose step is not 0
    read: i32[>..<] = [],       // registers that were read before they were set
    cells: Cell[>..<] = [],
    old_cells: Cell[>..<] = [], // of the first round
    elements: Element[>..<] = [],
    columns: Column[>..<] = [],
}

var batch: Batch = Batch { .. };

// Runs what can be combined of the loop at `first`. Returns the number of
// iterations.
fn run_batch(marker: code::Instruction&, first: i64) -> i64 {
    let last .= program[marker.target & (code::MAX_CODE-1)];
    let limit = batch_limit(last, window);
    let count = (limit-registers[window+last.b])/max(last.size, 1);
    if count < LEAST_COUNT || count > MEMORY { return 0; }
    batch.window = window;
    batch.count = count;
    let is_found = is_linear(batch, marker, first) && is_separate(batch);
    if is_found { finish_batch(batch, batch.count-1); }
    for register in batch.changing { batch.steps[register] = 0; }
    batch.changing.clear();
    marker.b = if is_found { 0 } else { min(marker.b*2+1, MOST_WAIT) };
    marker.c = marker.b;
    if is_found { batch.count-1 } else { 0 }
}

// Where the index of a loop stops, by the instruction at its end.
inline fn batch_limit(last: const code::Instruction&, window: i64) -> i64 {
    if last.op < code::STEP_S32_I || last.op == code::STEP_U32_LE { registers[window+last.c] } else { last.imm }
}

fn is_linear(m: Batch&, marker: const code::Instruction&, first: i64) -> bool {
    m.old_cells.clear();
    m.is_first = true;
    m.path = 0;
    if !follow(m, marker, first) { return false; }
    for register in m.read {
        let end = m.values[register];
        if end.element != 0 { return false; }
        m.steps[register] = end.first-registers[m.window+register];
        if m.steps[register] != 0 { m.changing.push(register); }
    }
    for &c in m.cells {
        if c.was_read && c.value.element != 0 { return false; }
        c.step = if c.was_read { c.value.first-c.before } else { 0 };
        m.old_cells.push(c);
    }
    m.is_first = false;
    if !follow(m, marker, first) { return false; }
    for register in m.read {
        let end .= m.values[register];
        if end.element != 0 || end.step != m.steps[register] || end.first != registers[m.window+register]+end.step { return false; }
    }
    for c in m.cells {
        if c.was_read && (c.value.element != 0 || c.value.step != c.step || c.value.first != c.before+c.step) { return false; }
    }
    true
}

// Follows one iteration until it goes back to the start of the loop.
fn follow(m: Batch&, marker: const code::Instruction&, first: i64) -> bool {
    m.round += 1;
    m.is_regular = true;
    m.read.clear();
    m.cells.clear();
    m.elements.clear();
    m.columns.clear();
    var pc = first;
    var jumps = 0;
    for _ in code::MAX_BATCH {
        let i .= program[pc & (code::MAX_CODE-1)];
        pc += 1;
        // Only saves time.
        if i.op >= code::SEEK && i.op < code::PAST_SEEK { continue; }
        var is_taken = i.op == code::JUMP;
        if !is_taken { perform(m, i); }
        if !is_taken && m.is_regular && code::shape(i.op) & code::JUMPS != 0 {
            is_taken = decide(m, i, jumps);
            if marker.imm != code::SEVERAL && is_taken != ((marker.imm >> jumps) & 1 != 0) { return false; }
            jumps += 1;
        }
        if !m.is_regular || m.count < LEAST_COUNT { return false; }
        // Some ends go back to the marker.
        if is_taken && (i.target == first || i.target == first-1) { return true; }
        if is_taken { pc = i.target; }
    }
    false
}

// ---- values --------------------------------------------------------------

fn constant(value: i64) -> Value { Value { first: value, .. } }

fn give_up(m: Batch&) -> Value { m.is_regular = false; Value { .. } }

fn value_of(m: Batch&, register: i64) -> Value {
    if m.rounds[register] != m.round {
        m.rounds[register] = m.round;
        m.values[register] = changing(m, registers[m.window+register], m.steps[register]);
        m.read.push(register as i32);
    }
    m.values[register]
}

fn changing(m: Batch&, first: i64, step: i64) -> Value {
    if step != 0 && (first < -LARGEST || first > LARGEST || step < -LARGEST_STEP || step > LARGEST_STEP) { return give_up(m); }
    Value { first: first, step: step, .. }
}

fn define(m: Batch&, register: i64, value: Value) {
    m.rounds[register] = m.round;
    m.values[register] = value;
}

// a+b*factor.
fn sum(m: Batch&, a: Value, b: Value, factor: i64) -> Value {
    if a.element != 0 || b.element != 0 { return give_up(m); }
    Value { first: a.first+b.first*factor, step: a.step+b.step*factor, .. }
}

let LEAST: i64[7] = [-128, 0, -32768, 0, -0x80000000, 0, -LARGEST];
let MOST: i64[7] = [127, 255, 32767, 65535, 0x7fffffff, 0xffffffff, LARGEST];

fn unsigned_kind(width: i64) -> i64 { match width { 1 => 1, 2 => 3, 4 => 5, _ => 6 } }
fn kind_width(kind: i64) -> i64 { 1 << (kind >> 1) }

fn extended(kind: i64, value: i64) -> i64 {
    match kind {
        0 => value as! i8, 1 => value & 0xff, 2 => value as! i16, 3 => value & 0xffff,
        4 => value as! i32, 5 => value & 0xffffffff, _ => value,
    }
}

// The value as a number of this kind. One that changes must not wrap around.
fn fit(m: Batch&, value: Value, kind: i64) -> Value {
    if value.element != 0 { return fit_element(m, value, kind); }
    let first = extended(kind, value.first);
    if value.step == 0 { return constant(first); }
    if first != value.first || first < LEAST[kind] || first > MOST[kind] || value.step < -LARGEST_STEP || value.step > LARGEST_STEP { return give_up(m); }
    let room = if value.step > 0 { MOST[kind]-first } else { first-LEAST[kind] };
    m.count = min(m.count, room/abs(value.step)+1);
    value
}

// Its low part is an element too, in the same place.
fn fit_element(m: Batch&, value: Value, kind: i64) -> Value {
    let e = m.elements[value.element-1];
    let is_wider = kind_width(kind) > kind_width(e.kind);
    if kind == e.kind || kind == 6 || (is_wider && (e.kind & 1 == 1 || kind & 1 == 0)) { return value; }
    if is_wider { return give_up(m); }
    add_element(m, e.first, e.step, kind)
}

fn add_element(m: Batch&, first: i64, step: i64, kind: i64) -> Value {
    m.elements.push(Element { first: first, step: step, kind: kind });
    Value { element: m.elements.len, .. }
}

// ---- memory --------------------------------------------------------------

fn load(m: Batch&, at: Value, kind: i64) -> Value {
    if at.element != 0 || outside(at.first, room) { return give_up(m); }
    if at.step != 0 { return add_element(m, at.first, at.step, kind); }
    let width = kind_width(kind);
    let place = cell_at(m, at.first, width);
    if !m.is_regular { return Value { .. }; }
    let c .= m.cells[place];
    if c.width == width { return fit(m, c.value, kind); }
    constant(extended(kind, c.value.first >> ((at.first-c.at)*8)))
}

// The place of the cell with these bytes in the list. One that is larger has
// a constant value.
fn cell_at(m: Batch&, at: i64, width: i64) -> i64 {
    for c, place in m.cells {
        if at >= c.at+c.width || c.at >= at+width { continue; }
        let is_same = c.at == at && c.width == width;
        let is_part = at >= c.at && at+width <= c.at+c.width && c.value.element == 0 && c.value.step == 0;
        if !is_same && !is_part { let _ = give_up(m); }
        return place;
    }
    let first = extended(unsigned_kind(width), get_64(at));
    var step = 0;
    for old in m.old_cells { if old.at == at && old.width == width { step = old.step; } }
    m.cells.push(Cell { at: at, width: width, value: changing(m, first, step), before: first, step: step, was_read: true, .. });
    m.cells.len-1
}

fn store(m: Batch&, at: Value, width: i64, value: Value) {
    if at.element != 0 || outside(at.first, room) { let _ = give_up(m); return; }
    if at.step != 0 { m.columns.push(Column { first: at.first, step: at.step, width: width, value: value }); return; }
    // What changes has to be the same number in every width.
    let bits = if value.element == 0 { fit(m, if value.step == 0 { constant(extended(unsigned_kind(width), value.first)) } else { value }, unsigned_kind(width)) } else { value };
    for &c in m.cells {
        if at.first >= c.at+c.width || c.at >= at.first+width { continue; }
        let is_part = at.first >= c.at && at.first+width <= c.at+c.width && is_constant(c.value) && is_constant(bits);
        c.was_written = true;
        if c.at == at.first && c.width == width { c.value = bits; }
        else if is_part {
            let shift = (at.first-c.at)*8;
            let mask = ((1 << (width*8))-1) << shift;
            c.value.first = (c.value.first & ~mask) | (bits.first << shift);
        } else { let _ = give_up(m); }
        return;
    }
    m.cells.push(Cell { at: at.first, width: width, value: bits, was_written: true, .. });
}

fn is_constant(value: Value) -> bool { value.element == 0 && value.step == 0 }

fn address(m: Batch&, i: const code::Instruction&) -> Value {
    let op: i64 = i.op;
    let is_load = op >= code::LOAD && op < code::STORE;
    let is_store = op >= code::STORE && op < code::STORE_CONSTANT;
    let form = if is_load { (op-code::LOAD)/7 } else if is_store { [0, 1, 3][(op-code::STORE)/4] }
        else if op >= code::LOAD_JUMP && op < code::INDEX_JUMP { 4 } else if op >= code::INDEX_JUMP && op < code::STEP_S32 { 3 } else { 0 };
    let offset = constant(if form == 4 { i.c } else if op >= code::INDEX_JUMP && op < code::STEP_S32 { 0 } else { i.imm });
    match form {
        1 => offset,
        2 => sum(m, offset, value_of(m, i.b), i.size),
        3 => sum(m, sum(m, value_of(m, i.b), offset, 1), value_of(m, i.c), i.size),
        _ => sum(m, value_of(m, i.b), offset, 1),
    }
}

// Calls F with the place and the width of each part.
fn each_part<F>(size: i64) {
    var at = 0;
    while at < size {
        let width = if size-at >= 8 { 8 } else if size-at >= 4 { 4 } else if size-at >= 2 { 2 } else { 1 };
        F(at, width);
        at += width;
    }
}

// ---- instructions --------------------------------------------------------

// Everything an instruction does but its jump. All that code::is_regular
// names is here.
fn perform(m: Batch&, i: const code::Instruction&) {
    let op: i64 = i.op;
    if op >= code::JUMP_EQ && op <= code::JUMP_GE_U_I { return; }
    if op >= code::LOAD && op < code::STORE { define(m, i.a, load(m, address(m, i), (op-code::LOAD)%7)); return; }
    if op >= code::LOAD_JUMP && op < code::STEP_S32 { define(m, i.a, load(m, address(m, i), (op-code::LOAD_JUMP)%7)); return; }
    if op >= code::STORE && op < code::STORE_CONSTANT { store(m, address(m, i), 1 << ((op-code::STORE) & 3), value_of(m, i.a)); return; }
    if op >= code::STORE_CONSTANT && op < code::BUMP { store(m, address(m, i), 1 << ((op-code::STORE) & 3), constant(i.target)); return; }
    if op >= code::STEP_S32 && op < code::PAST_STEP { define(m, i.a, fit(m, sum(m, value_of(m, i.b), constant(i.size), 1), step_kind(op))); return; }
    if op >= code::SIGN_8 && op < code::LOAD { define(m, i.a, fit(m, value_of(m, i.b), [0, 2, 4, 1, 3, 5][op-code::SIGN_8])); return; }
    if op >= code::CARRY && op < code::RAISE {
        let value = load(m, address(m, i), op-code::CARRY);
        let to = sum(m, value_of(m, i.a), constant(i.target), 1);
        define(m, i.c, value);
        store(m, to, kind_width(op-code::CARRY), value);
        return;
    }
    if (op >= code::RAISE && op < code::PAST_RAISE) || (op >= code::BUMP_16 && op < code::COPY) || op == code::RAISE_64_NE { raise(m, i); return; }
    if op >= code::RESIZE {
        let value = load(m, address(m, i), [2, 4, 0, 1, 0, 1][op-code::RESIZE]);
        store(m, sum(m, if i.size != 0 { constant(0) } else { value_of(m, i.a) }, constant(i.target), 1), [1, 1, 2, 2, 4, 4][op-code::RESIZE], value);
        return;
    }
    match op {
        code::MOVE => { define(m, i.a, value_of(m, i.b)); },
        code::SET => { define(m, i.a, constant(i.imm)); },
        code::SET_WIDE => { define(m, i.a, constant(constants[i.imm & (code::MAX_CONSTANTS-1)])); },
        code::ADD, code::ADD_S32, code::ADD_U32 => { define(m, i.a, fit(m, sum(m, value_of(m, i.b), value_of(m, i.c), 1), [6, 4, 5][op-code::ADD])); },
        code::SUB, code::SUB_S32, code::SUB_U32 => { define(m, i.a, fit(m, sum(m, value_of(m, i.b), value_of(m, i.c), -1), [6, 4, 5][op-code::SUB])); },
        code::ADD_I => { define(m, i.a, fit(m, sum(m, value_of(m, i.b), constant(i.imm), 1), 6)); },
        code::ADD_S32_I => { define(m, i.a, fit(m, sum(m, value_of(m, i.b), constant(i.imm), 1), 4)); },
        code::ADD_U32_I => { define(m, i.a, fit(m, sum(m, value_of(m, i.b), constant(i.imm), 1), 5)); },
        code::ADD_S16_I => { define(m, i.a, fit(m, sum(m, value_of(m, i.b), constant(i.imm), 1), 2)); },
        code::ADD_U16_I => { define(m, i.a, fit(m, sum(m, value_of(m, i.b), constant(i.imm), 1), 3)); },
        code::ADDRESS_TABLE => { define(m, i.a, fit(m, sum(m, constant(i.imm), value_of(m, i.b), i.size), 6)); },
        code::ADDRESS_INDEX => { define(m, i.a, fit(m, sum(m, sum(m, value_of(m, i.b), constant(i.imm), 1), value_of(m, i.c), i.size), 6)); },
        code::PAIR_EQ, code::PAIR_NE => { define(m, i.a, load(m, sum(m, value_of(m, i.b), constant(i.size), 1), 6)); define(m, i.c, load(m, address(m, i), 6)); },
        code::STORE_64_SUM => {
            let value = fit(m, sum(m, value_of(m, i.c), constant(i.size as! i8), 1), 6);
            define(m, i.a, value);
            store(m, address(m, i), 8, value);
        },
        code::TEST_64_EQ, code::TEST_64_NE => { define(m, i.c, load(m, address(m, i), 6)); },
        code::TEST_U32_LT, code::TEST_U32_LE => { define(m, i.c, load(m, address(m, i), 5)); },
        code::COPY => {
            let to = value_of(m, i.a);
            let from = value_of(m, i.b);
            each_part(i.c) { at, width => store(m, sum(m, to, constant(i.imm+at), 1), width, load(m, sum(m, from, constant(i.target+at), 1), unsigned_kind(width))); }
        },
        code::CLEAR => {
            let to = value_of(m, i.a);
            each_part(i.c) { at, width => store(m, sum(m, to, constant(i.imm+at), 1), width, constant(0)); }
        },
        _ => { let _ = give_up(m); },
    }
}

fn step_kind(op: i64) -> i64 {
    match op {
        code::STEP_S32, code::STEP_S32_I => 4,
        code::STEP_U16, code::STEP_U16_I => 3,
        code::STEP_64, code::STEP_64_I => 6,
        _ => 5,
    }
}

// Adds to a value in memory.
fn raise(m: Batch&, i: const code::Instruction&) {
    let op: i64 = i.op;
    let is_bump = op < code::COPY;
    let kind = if op == code::RAISE_64_NE { 6 } else if is_bump { [3, 5, 6][op-code::BUMP_16] } else { op-code::RAISE };
    let added: i64 = if op == code::RAISE_64_NE { i.size as! i8 } else { i.target };
    let at = address(m, i);
    let value = fit(m, sum(m, load(m, at, kind), constant(added), 1), if kind < 4 { 6 } else { kind });
    if !is_bump { define(m, i.a, value); }
    store(m, at, kind_width(kind), value);
}

// ---- tests ---------------------------------------------------------------

// Whether jump number k is taken. Limits the count to the iterations in which
// it goes the same way.
fn decide(m: Batch&, i: const code::Instruction&, k: i64) -> bool {
    let op: i64 = i.op;
    var relation = -1;
    var other = Value { .. };
    if op >= code::JUMP_EQ && op < code::JUMP_EQ_I {
        relation = [code::IS_EQUAL, code::IS_OTHER, code::IS_LESS_S, code::IS_MOST_S, code::IS_LESS_U, code::IS_MOST_U][op-code::JUMP_EQ];
        other = value_of(m, i.b);
    } else if op >= code::JUMP_EQ_I && op < code::JUMP_IN {
        relation = [code::IS_EQUAL, code::IS_OTHER, code::IS_LESS_S, code::IS_LEAST_S, code::IS_LESS_U, code::IS_LEAST_U][op-code::JUMP_EQ_I];
        other = constant(i.imm);
    } else if op >= code::LOAD_JUMP && op < code::STEP_S32 {
        relation = if (op-code::LOAD_JUMP)/7 & 1 == 0 { code::IS_EQUAL } else { code::IS_OTHER };
        other = constant(i.imm);
    } else if op >= code::STEP_S32 && op < code::PAST_STEP {
        let is_signed = op == code::STEP_S32 || op == code::STEP_U16 || op == code::STEP_S32_I || op == code::STEP_U16_I;
        relation = if is_signed { code::IS_LESS_S } else if op == code::STEP_U32_GE_I { code::IS_LEAST_U }
            else if op == code::STEP_U32_LE { code::IS_MOST_U } else { code::IS_LESS_U };
        other = if op < code::STEP_S32_I || op == code::STEP_U32_LE { value_of(m, i.c) } else { constant(i.imm) };
    } else if op >= code::TEST_64_EQ && op <= code::RAISE_64_NE {
        relation = [code::IS_EQUAL, code::IS_OTHER, code::IS_LESS_U, code::IS_MOST_U, code::IS_OTHER][op-code::TEST_64_EQ];
        other = value_of(m, i.c);
    } else if op == code::PAIR_EQ || op == code::PAIR_NE {
        relation = op-code::PAIR_EQ;
        other = value_of(m, i.c);
    } else { let _ = give_up(m); return false; }
    let value = value_of(m, i.a);
    if m.is_first {
        let is_taken = compares(relation, value.first, other.first);
        if is_taken { m.path |= 1 << k; }
        return is_taken;
    }
    let is_taken = (m.path >> k) & 1 != 0;
    // The opposite of a relation is next to it.
    m.count = min(m.count, holds(m, value, if is_taken { relation } else { relation ^ 1 }, other));
    is_taken
}

// In how many iterations a relation holds before it does not.
fn holds(m: Batch&, value: Value, relation: i64, other: Value) -> i64 {
    if value.element != 0 {
        if !is_constant(other) { return 0; }
        let e = m.elements[value.element-1];
        let least, span, sense = range_to_pass(relation, other.first);
        return pass_values(e.kind, e.first, e.step, in_memory(e.first, e.step, m.count), least, span, sense);
    }
    if other.element != 0 { return 0; }
    let a = value.first;
    let b = other.first;
    let is_unsigned = relation >= code::IS_LESS_U;
    if value.step == 0 && other.step == 0 { return if compares(relation, a, b) { m.count } else { 0 }; }
    // Large constants are left to the machine.
    if min(a, b) < -LARGEST || max(a, b) > LARGEST || (is_unsigned && min(a, b) < 0) { return 0; }
    if is_unsigned { m.count = min(while_natural(m, a, value.step), while_natural(m, b, other.step)); }
    let step = value.step-other.step;
    match relation {
        code::IS_EQUAL => if a != b { 0 } else if step == 0 { m.count } else { 1 },
        code::IS_OTHER => if a == b { 0 } else if step == 0 || (b-a)%step != 0 || (b-a)/step < 0 { m.count } else { (b-a)/step },
        code::IS_LESS_S, code::IS_LESS_U => while_natural(m, b-a-1, -step),
        code::IS_MOST_S, code::IS_MOST_U => while_natural(m, b-a, -step),
        code::IS_LEAST_S, code::IS_LEAST_U => while_natural(m, a-b, step),
        _ => while_natural(m, a-b-1, step),
    }
}

// For how many n first+n*step is not negative.
fn while_natural(m: const Batch&, first: i64, step: i64) -> i64 {
    if first < 0 { 0 } else if step >= 0 { m.count } else { first/-step+1 }
}

fn compares(relation: i64, a: i64, b: i64) -> bool {
    match relation {
        code::IS_EQUAL => a == b, code::IS_OTHER => a != b,
        code::IS_LESS_S => a < b, code::IS_LEAST_S => a >= b,
        code::IS_MOST_S => a <= b, code::IS_GREATER_S => a > b,
        code::IS_LESS_U => (a as! u64) < (b as! u64), code::IS_LEAST_U => (a as! u64) >= (b as! u64),
        code::IS_MOST_U => (a as! u64) <= (b as! u64), _ => (a as! u64) > (b as! u64),
    }
}

// ---- all iterations ------------------------------------------------------

// Whether two series of accesses share no byte.
fn is_apart(m: const Batch&, a: i64, a_step: i64, a_width: i64, b: i64, b_step: i64, b_width: i64) -> bool {
    let a_last = a+a_step*(m.count-1);
    let b_last = b+b_step*(m.count-1);
    max(a, a_last)+a_width <= min(b, b_last) || max(b, b_last)+b_width <= min(a, a_last)
}

// Whether the columns can be written one after the other: nothing that is
// read or that stays the same may be among them. Two of them may only share
// bytes in the same iteration.
fn is_separate(m: Batch&) -> bool {
    for e in m.elements { m.count = min(m.count, in_memory(e.first, e.step, m.count)); }
    for c in m.columns { m.count = min(m.count, in_memory(c.first, c.step, m.count)); }
    if m.count < LEAST_COUNT { return false; }
    for c, k in m.columns {
        for e in m.elements { if !is_apart(m, c.first, c.step, c.width, e.first, e.step, kind_width(e.kind)) { return false; } }
        for cell in m.cells { if !is_apart(m, c.first, c.step, c.width, cell.at, 0, cell.width) { return false; } }
        if c.width > abs(c.step) { return false; }
        for d in m.columns[..k] {
            let is_row = c.step == d.step && max(c.first+c.width, d.first+d.width)-min(c.first, d.first) <= abs(c.step);
            if !is_row && !is_apart(m, c.first, c.step, c.width, d.first, d.step, d.width) { return false; }
        }
    }
    // Elements that are read from a cell's place change with it.
    for e in m.elements { for cell in m.cells { if cell.was_written && !is_apart(m, e.first, e.step, kind_width(e.kind), cell.at, 0, cell.width) { return false; } } }
    true
}

fn finish_batch(m: Batch&, count: i64) {
    for c in m.columns {
        note_write(min(c.first, c.first+c.step*(count-1)));
        match c.width {
            1 => put_column(m, c, count) { at, value => memory[at & (MEMORY-1)] = value as! u8; },
            2 => put_column(m, c, count) { at, value => set_16(at, value); },
            4 => put_column(m, c, count) { at, value => set_32(at, value); },
            _ => put_column(m, c, count) { at, value => set_64(at, value); },
        }
    }
    // What is only written is written once more by the last iteration.
    for c in m.cells {
        if !c.was_written { continue; }
        note_write(c.at);
        if c.was_read && c.step != 0 {
            let value = c.before+c.step*count;
            match c.width {
                1 => { memory[c.at & (MEMORY-1)] = value as! u8; },
                2 => { set_16(c.at, value); },
                4 => { set_32(c.at, value); },
                _ => { set_64(c.at, value); },
            }
        }
    }
    for register in m.changing { registers[m.window+register] += m.steps[register]*count; }
}

inline fn put_column<F>(m: const Batch&, c: const Column&, count: i64) {
    var at = c.first;
    let step = c.step;
    if c.value.element != 0 {
        let e = m.elements[c.value.element-1];
        let from_step = e.step;
        let kind = e.kind;
        let unused = 64-8*kind_width(kind);
        let mask = if kind & 1 == 0 { -1 } else { (1 << (64-unused))-1 };
        var from = e.first;
        for _ in count {
            F(at, ((get_64(from) << unused) >> unused) & mask);
            at += step;
            from += from_step;
        }
        return;
    }
    var value = c.value.first;
    let change = c.value.step;
    for _ in count {
        F(at, value);
        at += step;
        value += change;
    }
}
