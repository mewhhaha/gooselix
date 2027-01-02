// Finds values that are there already, in a walk over the tree of
// dominators. An instruction that computes one again becomes a MOVE, which
// is mostly not needed in the end, and reads the oldest register with a
// value. Constants and sums move into the instructions that use them.
//
// What a register with a single definition holds stays true below that
// definition. Others count until two ways meet. So does what is known about
// memory: the value of a place, or that it is a copy of another one.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;
import tree_sitter.cc.emit;
import tree_sitter.cc.memory;

const OPAQUE = 255;         // the operation of a value with an unknown origin

struct Value {
    op: u8 = OPAQUE,
    size: u8 = 0,
    b: i32 = -1,            // values
    c: i32 = -1,
    imm: i64 = 0,           // also the value of a constant
    home: i32 = -1,         // a register that holds it, if it still does
    next: i32 = -1,         // with the same hash
}

// A place in memory as values: base+index*size+offset.
// `class` is what access_class gives.
struct Address { base: i32 = -1, index: i32 = -1, size: i64 = 0, offset: i64 = 0, class: i32 = 0 }

const IN_VALUE = 0;
const IN_PLACE = 1;         // the same bytes are at `from`
const IS_ZERO = 2;

struct Fact {
    kind: i32,
    at: Address,
    width: i64,
    op: i32 = 0,            // the load that would give `value`
    value: i32 = -1,
    from: Address = Address {},
    known: bool = true,
}

// How to take back a change when the walk leaves a block.
const REGISTER_CHANGE = 0;
const HOME_CHANGE = 1;
const FACT_END = 2;
const HASH_ENTRY = 3;
struct Change { kind: i32, index: i32, value: i32 = 0, epoch: i32 = 0 }

const VALUE_SLOTS = 1 << 10;

root struct Numbers {
    values: Value[>..<] = [],
    slots: i32[>..] = [],
    held: i32[>..<] = [],           // value of each register
    held_epoch: i32[>..<] = [],
    epoch: i32 = 0,                 // since when values of other registers count
    epochs: i32 = 0,
    facts: Fact[>..<] = [],
    changes: Change[>..<] = [],
    frame: i32 = -1,                // the value that points at the stack frame
    payload: i32 = -1,              // the value of the scanner's payload
    region: i32[>..<] = [],         // see forget_between
    visits: i32 = 0,
    early: Early[>..<] = [],
}

fn number_values(u: Unit&, f: Flow&, n: Numbers&) {
    find_dominators(f);
    n.values.clear();
    n.slots.clear();
    n.slots.resize(VALUE_SLOTS, -1);
    n.held.clear();
    n.held.resize(f.registers, -1);
    n.held_epoch.clear();
    n.held_epoch.resize(f.registers, 0);
    n.facts.clear();
    n.changes.clear();
    n.early.clear();
    n.epoch = 0;
    n.epochs = 0;
    n.visits = 0;
    n.frame = -1;
    n.payload = -1;
    if f.has_payload && f.definitions[0] == 1 { n.payload = value_in(f, n, 0) as i32; }
    number_block(u, f, n, 0);
}

recursive fn number_block(u: Unit&, f: Flow&, n: Numbers&, here: i64) {
    let changes = n.changes.len;
    let facts = n.facts.len;
    let epoch = n.epoch;
    let b = f.blocks[here];
    if here == 0 || b.past_before-b.first_before != 1 {
        n.epochs += 1;
        n.epoch = n.epochs;
        forget_between(u, f, n, here);
        if is_loop(f, here) { find_loads(u, f, n, here); }
    }
    for at in b.first as i64..b.past { number_instruction(u, f, n, f.code[at]); }
    var child: i64 = b.child;
    while child >= 0 {
        number_block(u, f, n, child);
        child = f.blocks[child].sibling;
    }
    while n.changes.len > changes { take_back(n, n.changes.pop()); }
    n.facts.pop_n(n.facts.len-facts);
    n.epoch = epoch;
}

fn take_back(n: Numbers&, change: Change) {
    match change.kind {
        REGISTER_CHANGE => { n.held[change.index] = change.value; n.held_epoch[change.index] = change.epoch; },
        HOME_CHANGE => { n.values[change.index].home = change.value; },
        FACT_END => { n.facts[change.index].known = true; },
        _ => { n.slots[change.index] = change.value; },
    }
}

// ---- registers and values ------------------------------------------------

fn holds(f: const Flow&, n: const Numbers&, register: i64, value: i64) -> bool {
    n.held[register] == value && (f.definitions[register] <= 1 || n.held_epoch[register] == n.epoch)
}

fn hold(f: Flow&, n: Numbers&, register: i64, value: i64) {
    n.changes.push(Change { kind: REGISTER_CHANGE, index: register as i32, value: n.held[register], epoch: n.held_epoch[register] });
    n.held[register] = value as i32;
    n.held_epoch[register] = n.epoch;
    let home: i64 = n.values[value].home;
    if home >= 0 && holds(f, n, home, value) && (f.definitions[home] <= 1 || f.definitions[register] > 1) { return; }
    n.changes.push(Change { kind: HOME_CHANGE, index: value as i32, value: home as i32, .. });
    n.values[value].home = register as i32;
}

fn new_value(n: Numbers&, value: Value) -> i64 {
    n.values.push(value);
    n.values.len-1
}

fn value_in(f: Flow&, n: Numbers&, register: i64) -> i64 {
    let value: i64 = n.held[register];
    if value >= 0 && holds(f, n, register, value) { return value; }
    let fresh = new_value(n, Value {});
    hold(f, n, register, fresh);
    fresh
}

// A register that holds the value here, or -1.
fn home_of(f: const Flow&, n: const Numbers&, value: i64) -> i64 {
    if value < 0 { return -1; }
    let home: i64 = n.values[value].home;
    if home >= 0 && holds(f, n, home, value) { home } else { -1 }
}

fn constant_in(u: const Unit&, n: const Numbers&, value: i64) -> i64, bool {
    if value < 0 { return 0, false; }
    let v .= n.values[value];
    if v.op == code::SET { return v.imm, true; }
    if v.op == code::SET_WIDE { return u.constants[v.imm], true; }
    return 0, false;
}

fn slot_of(op: i64, size: i64, b: i64, c: i64, imm: i64) -> i64 {
    let hash = ((op+size*256+b*0x10001+c*0x1000193) as! u64*0x9e3779b97f4a7c15) ^ (imm as! u64*0xc2b2ae3d27d4eb4f);
    ((hash >> 40) as! i64) & (VALUE_SLOTS-1)
}

// The number of what an operation gives for these values.
fn number_of(n: Numbers&, op: i64, size: i64, b: i64, c: i64, imm: i64) -> i64 {
    let slot = slot_of(op, size, b, c, imm);
    var i: i64 = n.slots[slot];
    while i >= 0 {
        let v .= n.values[i];
        if v.op == op && v.size == size && v.b == b && v.c == c && v.imm == imm { return i; }
        i = v.next;
    }
    let value = new_value(n, Value { op: op as! u8, size: size as! u8, b: b as i32, c: c as i32, imm: imm, next: n.slots[slot], .. });
    n.changes.push(Change { kind: HASH_ENTRY, index: slot as i32, value: n.slots[slot], .. });
    n.slots[slot] = value as i32;
    value
}

// ---- instructions --------------------------------------------------------

// Makes an instruction give a value to its register.
fn set_result(f: Flow&, n: Numbers&, i: code::Instruction&, value: i64) {
    let home = home_of(f, n, value);
    if home >= 0 {
        if holds(f, n, i.a, value) { i = NOTHING; return; }
        i = code::Instruction { op: code::MOVE, a: i.a, b: home as u16, .. };
    }
    hold(f, n, i.a, value);
}

fn number_instruction(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    rename_uses(i) { register =>
        let home = home_of(f, n, value_in(f, n, register));
        if home >= 0 { home } else { register }
    };
    match i.op {
        code::MOVE => {
            let value = value_in(f, n, i.b);
            let constant, known = constant_in(u, n, value);
            if known && holds(f, n, i.a, value) { i = NOTHING; return; }
            if known { hold(f, n, i.a, value); set_constant(u, i, constant); }
            else { set_result(f, n, i, value); }
            return;
        },
        code::SET, code::SET_WIDE => {
            let value = number_of(n, i.op, 0, -1, -1, i.imm);
            // Another instruction for a constant costs no more than a MOVE.
            if holds(f, n, i.a, value) { i = NOTHING; } else { hold(f, n, i.a, value); }
            return;
        },
        code::ENTER => {
            n.frame = new_value(n, Value { op: code::ENTER, .. }) as i32;
            hold(f, n, i.a, n.frame);
            return;
        },
        code::ADVANCE, code::ADVANCE_IF, code::COLUMN => { forget_lookahead(n); },
        code::CALL, code::CALL_POINTER, code::NATIVE => { if writes_memory(i) { forget_memory(f, n); } },
        _ => {},
    }
    if has_shape(i, code::JUMPS) { number_jump(u, f, n, i); return; }
    fold(u, f, n, i);
    if i.op == code::SET || i.op == code::SET_WIDE || i.op == code::MOVE { number_simple(u, f, n, i); return; }
    if has_shape(i, code::READS|code::WRITES) && i.op < code::ENTER { number_memory(u, f, n, i); return; }
    if has_shape(i, code::PURE) {
        let b = if has_shape(i, code::USES_B) { value_in(f, n, i.b) } else { -1 };
        let c = if has_shape(i, code::USES_C) { value_in(f, n, i.c) } else { -1 };
        set_result(f, n, i, number_of(n, i.op, i.size, b, c, i.imm));
    } else if has_shape(i, code::DEFINES) {
        let is_truth = i.op == code::RANGE_START || i.op == code::AT_EOF;
        hold(f, n, i.a, new_value(n, Value { op: if is_truth { i.op } else { OPAQUE }, .. }));
    }
}

// A constant or a MOVE that an instruction has turned into.
fn number_simple(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    if i.op == code::MOVE { set_result(f, n, i, value_in(f, n, i.b)); return; }
    let value = number_of(n, i.op, 0, -1, -1, i.imm);
    if holds(f, n, i.a, value) { i = NOTHING; } else { hold(f, n, i.a, value); }
}

fn set_constant(u: Unit&, i: code::Instruction&, value: i64) {
    if fits(value, 32) { i = code::Instruction { op: code::SET, a: i.a, imm: value as i32, .. }; }
    else { i = code::Instruction { op: code::SET_WIDE, a: i.a, imm: wide_constant(u, value) as i32, .. }; }
}

fn set_move(i: code::Instruction&, from: i64) { i = code::Instruction { op: code::MOVE, a: i.a, b: from as u16, .. }; }

// ---- arithmetic ----------------------------------------------------------

fn commutes(op: i64) -> bool {
    (op >= code::ADD && op <= code::ADD_U32) || (op >= code::MUL && op <= code::MUL_U32) || (op >= code::AND && op <= code::NE)
}

// Computes an operation as the machine does. False for a fault.
fn evaluate(op: i64, b: i64, c: i64) -> i64, bool {
    let unsigned = b as! u64;
    match op {
        code::ADD => { return b+c, true; }, code::ADD_S32 => { return (b+c) as! i32, true; }, code::ADD_U32 => { return (b+c) & 0xffffffff, true; },
        code::SUB => { return b-c, true; }, code::SUB_S32 => { return (b-c) as! i32, true; }, code::SUB_U32 => { return (b-c) & 0xffffffff, true; },
        code::MUL => { return b*c, true; }, code::MUL_S32 => { return (b*c) as! i32, true; }, code::MUL_U32 => { return (b*c) & 0xffffffff, true; },
        code::SHL => { return b << (c & 63), true; },
        code::SHL_S32 => { return (b << (c & 31)) as! i32, true; },
        code::SHL_U32 => { return (b << (c & 31)) & 0xffffffff, true; },
        code::SHR_S => { return b >> (c & 63), true; },
        code::SHR_U => { return (unsigned >> (c & 63)) as! i64, true; },
        code::AND => { return b & c, true; }, code::OR => { return b | c, true; }, code::XOR => { return b ^ c, true; },
        code::EQ => { return truth(b == c), true; }, code::NE => { return truth(b != c), true; },
        code::LT_S => { return truth(b < c), true; }, code::LT_U => { return truth(unsigned < c as! u64), true; },
        code::LE_S => { return truth(b <= c), true; }, code::LE_U => { return truth(unsigned <= c as! u64), true; },
        _ => { return 0, false; },
    }
}

fn truth(value: bool) -> i64 { if value { 1 } else { 0 } }

fn extended(op: i64, value: i64) -> i64 {
    match op {
        code::SIGN_8 => value as! i8, code::SIGN_16 => value as! i16, code::SIGN_32 => value as! i32,
        code::ZERO_8 => value & 0xff, code::ZERO_16 => value & 0xffff, _ => value & 0xffffffff,
    }
}

// The least and the greatest number that a register can hold with a value.
fn range_of(u: const Unit&, n: const Numbers&, value: i64) -> i64, i64 {
    let least = -0x7fffffffffffffff-1;
    let most = 0x7fffffffffffffff;
    if value < 0 { return least, most; }
    let v .= n.values[value];
    let constant, known = constant_in(u, n, value);
    if known { return constant, constant; }
    let kind = kind_of_result(v.op);
    if kind >= 0 { let low, high = kind_range(kind); return low, high; }
    match v.op {
        code::EQ..code::DIV_S, code::EQ_I..code::DIV_S_I, code::RANGE_START, code::AT_EOF => { return 0, 1; },
        code::AND_I => { if v.imm >= 0 { return 0, v.imm; } },
        code::CLASSIFY => { return 0, 0xffff; },
        code::ADD_S32, code::SUB_S32, code::MUL_S32, code::ADD_S32_I, code::SUB_S32_I, code::MUL_S32_I => { return -0x80000000, 0x7fffffff; },
        code::ADD_U32, code::SUB_U32, code::MUL_U32, code::ADD_U32_I, code::SUB_U32_I, code::MUL_U32_I => { return 0, 0xffffffff; },
        _ => {},
    }
    return least, most;
}

// The order of the loads, which the extensions share.
fn kind_of_result(op: i64) -> i64 {
    match op {
        code::LOAD..code::STORE => (op-code::LOAD)%7,
        code::SIGN_8 => 0, code::ZERO_8 => 1, code::SIGN_16 => 2, code::ZERO_16 => 3, code::SIGN_32 => 4, code::ZERO_32 => 5,
        _ => -1,
    }
}

fn kind_range(kind: i64) -> i64, i64 {
    if kind == 6 { return -0x7fffffffffffffff-1, 0x7fffffffffffffff; }
    let bits = 8 << (kind >> 1);
    if kind & 1 != 0 { return 0, (1 << bits)-1; }
    return -(1 << (bits-1)), (1 << (bits-1))-1;
}

fn extension_of(kind: i64) -> i64 {
    match kind {
        0 => code::SIGN_8, 1 => code::ZERO_8, 2 => code::SIGN_16, 3 => code::ZERO_16, 4 => code::SIGN_32, _ => code::ZERO_32,
    }
}

fn fits_kind(u: const Unit&, n: const Numbers&, value: i64, kind: i64) -> bool {
    let low, high = range_of(u, n, value);
    let least, most = kind_range(kind);
    low >= least && high <= most
}

// Turns an operation into a simpler one where values are known.
fn fold(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    if i.op >= code::ADD && i.op < code::PAST_REGISTERS {
        let _, first = constant_in(u, n, value_in(f, n, i.b));
        if first && commutes(i.op) { swap(i.b, i.c); }
        let constant, known = constant_in(u, n, value_in(f, n, i.c));
        if known && i.op >= code::SUB && i.op <= code::SUB_U32 {
            if fits(-constant, 32) { i.op += (code::ADD_I-code::SUB) as u8; i.imm = (-constant) as i32; i.c = 0; }
        } else if known && fits(constant, 32) { i.op += code::IMMEDIATE; i.imm = constant as i32; i.c = 0; }
    }
    if i.op >= code::ADD_I && i.op <= code::MOD_U_I { fold_constant(u, f, n, i); }
    else if i.op >= code::SIGN_8 && i.op <= code::ZERO_32 {
        let value = value_in(f, n, i.b);
        let constant, known = constant_in(u, n, value);
        if known { set_constant(u, i, extended(i.op, constant)); }
        else if fits_kind(u, n, value, kind_of_result(i.op)) { set_move(i, i.b); }
    }
    else if i.op == code::ADDRESS_INDEX || i.op == code::ADDRESS_TABLE { fold_address(u, f, n, i); }
}

fn fold_constant(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    let value = value_in(f, n, i.b);
    let op = i.op as i64-code::IMMEDIATE;
    let constant, known = constant_in(u, n, value);
    if known {
        // These subtract the register.
        let subtracts = op >= code::SUB && op <= code::SUB_U32;
        let result, valid = if subtracts { evaluate(op, i.imm, constant) } else { evaluate(op, constant, i.imm) };
        if valid { set_constant(u, i, result); return; }
    }
    if i.imm == 0 && (op == code::ADD || (op == code::ADD_S32 && fits_kind(u, n, value, 4)) || (op == code::ADD_U32 && fits_kind(u, n, value, 5)) ||
                      op == code::OR || op == code::XOR || op == code::SHL || op == code::SHR_S || op == code::SHR_U) { set_move(i, i.b); return; }
    if i.imm == 1 && (op == code::MUL || op == code::DIV_S || op == code::DIV_U) { set_move(i, i.b); return; }
    let v = n.values[value];
    let low, high = range_of(u, n, value);
    if op == code::AND && i.imm >= 0 && low >= 0 && high <= i.imm && i.imm & (i.imm+1) == 0 { set_move(i, i.b); return; }
    if i.imm == 0 && op == code::NE && low >= 0 && high <= 1 { set_move(i, i.b); return; }
    // Two additions, mostly of the address of a member.
    if v.op == i.op && op == code::ADD {
        let home = home_of(f, n, v.b);
        if home >= 0 && fits(v.imm+i.imm, 32) { i.b = home as u16; i.imm = (v.imm+i.imm) as i32; }
    }
}

// ---- jumps ---------------------------------------------------------------

fn number_jump(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    if i.op >= code::JUMP_EQ && i.op <= code::JUMP_LE_U { constant_side(u, f, n, i); }
    if i.op < code::JUMP_EQ_I || i.op > code::JUMP_GE_U_I { return; }
    // A test of the result of a comparison can do the comparison.
    for _ in 4 {
        let v = n.values[value_in(f, n, i.a)];
        if tests_low_part(u, f, n, i, v) { continue; }
        if !compares(f, n, i, v) { break; }
        if i.op < code::JUMP_EQ_I { constant_side(u, f, n, i); }
        if i.op < code::JUMP_EQ_I { return; }
    }
    let low, high = range_of(u, n, value_in(f, n, i.a));
    let always, never = decided(i.op, low, high, i.imm);
    if always { i = code::Instruction { op: code::JUMP, target: i.target, .. }; }
    if never { i = NOTHING; }
}

fn decided(op: i64, low: i64, high: i64, k: i64) -> bool, bool {
    match op {
        code::JUMP_EQ_I => { return low == k && high == k, k < low || k > high; },
        code::JUMP_NE_I => { return k < low || k > high, low == k && high == k; },
        code::JUMP_LT_S_I => { return high < k, low >= k; },
        code::JUMP_GE_S_I => { return low >= k, high < k; },
        code::JUMP_LT_U_I => { return low >= 0 && high < k, low >= k || high < 0; },
        _ => { return low >= k || high < 0, low >= 0 && high < k; },
    }
}

// Compares with a constant if one side is one.
fn constant_side(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    let a, a_known = constant_in(u, n, value_in(f, n, i.a));
    let b, b_known = constant_in(u, n, value_in(f, n, i.b));
    if !a_known && !b_known { return; }
    let op: i64 = i.op;
    let unsigned = op >= code::JUMP_LT_U;
    let constant = if b_known { b } else { a };
    if !(if op <= code::JUMP_NE { fits(constant, 32) } else { is_test_constant(unsigned, constant) }) { return; }
    let shift = if unsigned { code::JUMP_LT_U_I-code::JUMP_LT_S_I } else { 0 };
    let or_equal = op == code::JUMP_LE_S || op == code::JUMP_LE_U;
    if !b_known { i.a = i.b; }
    i.b = 0;
    if op <= code::JUMP_NE { i.op = (op+(code::JUMP_EQ_I-code::JUMP_EQ)) as! u8; i.imm = constant as i32; return; }
    // a < k, or k < a which is a >= k+1.
    i.op = (shift+(if b_known { code::JUMP_LT_S_I } else { code::JUMP_GE_S_I })) as! u8;
    i.imm = (if b_known == or_equal { constant+1 } else { constant }) as i32;
}

// Leaves out an extension that makes no difference for the test.
fn tests_low_part(u: const Unit&, f: Flow&, n: Numbers&, i: code::Instruction&, v: Value) -> bool {
    if i.op > code::JUMP_NE_I || i.op < code::JUMP_EQ_I || v.op < code::SIGN_8 || v.op > code::ZERO_32 { return false; }
    let b = home_of(f, n, v.b);
    let half = 1 << (width_of(code::LOAD+kind_of_result(v.op))*8-1);
    let low, high = range_of(u, n, v.b);
    if b < 0 || i.imm < 0 || i.imm >= half || low < -half || high >= 2*half { return false; }
    i.a = b as u16;
    true
}

// Replaces the test of a truth value `v` by the comparison that made it.
fn compares(f: Flow&, n: Numbers&, i: code::Instruction&, v: Value) -> bool {
    if i.imm != 0 || i.op > code::JUMP_NE_I { return false; }
    let holds_true = i.op == code::JUMP_NE_I;
    let b = home_of(f, n, v.b);
    if b < 0 { return false; }
    if v.op >= code::EQ_I && v.op <= code::LE_U_I {
        let unsigned = v.op == code::LT_U_I || v.op == code::LE_U_I;
        let is_equality = v.op <= code::NE_I;
        if !is_equality && !is_test_constant(unsigned, v.imm) { return false; }
        i.a = b as u16;
        let or_equal = v.op == code::LE_S_I || v.op == code::LE_U_I;
        i.imm = (if or_equal { v.imm+1 } else { v.imm }) as i32;
        let op = if v.op == code::EQ_I { code::JUMP_EQ_I } else if v.op == code::NE_I { code::JUMP_NE_I }
            else if unsigned { code::JUMP_LT_U_I } else { code::JUMP_LT_S_I };
        i.op = (if holds_true { op } else { opposite(op) }) as! u8;
        return true;
    }
    if v.op < code::EQ || v.op > code::LE_U { return false; }
    let c = home_of(f, n, v.c);
    if c < 0 { return false; }
    i.a = b as u16;
    i.b = c as u16;
    i.imm = 0;
    i.op = (match v.op {
        code::EQ => code::JUMP_EQ, code::NE => code::JUMP_NE, code::LT_S => code::JUMP_LT_S,
        code::LT_U => code::JUMP_LT_U, code::LE_S => code::JUMP_LE_S, _ => code::JUMP_LE_U,
    }) as! u8;
    if !holds_true { let _ = invert(i); }
    true
}
