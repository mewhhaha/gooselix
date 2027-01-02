// Finds the functions that only say something about one character, such as
// whether a table lists it, and computes what they say about the characters
// of ASCII. The machine then does not have to run them for those.
//
// A trial runs a function here, for one character. It fails as soon as the
// function does anything whose outcome could differ from one call to the
// next: it may use its argument, objects that are declared to be constant,
// and what it has written to its own frame before.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;
import tree_sitter.cc.memory;
import tree_sitter.cc.numbering;
import tree_sitter.cc.tests;

const TRIAL_STEPS = 1 << 12;
const TRIAL_CALLS = 8;
const TRIAL_REGISTERS = 1 << 10;    // of all calls
const TRIAL_FRAME = 1 << 12;

// A function that may be of this kind. `place` is its first instruction,
// which is left free.
struct Candidate { function: i32, place: i32, parameter: i32 }

root struct Trial {
    registers: i64[>..<] = [],
    known: bool[>..<] = [],
    frame: u8[>..<] = [],
    written: bool[>..<] = [],
    top: i64 = 0,           // end of the frames in use
    steps: i64 = 0,
}

fn note_constant(u: Unit&, address: i64, size: i64) { u.constant_data.push(Extent { first: address, past: address+size }); }

fn is_constant_data(u: const Unit&, at: i64, size: i64) -> bool {
    for extent in u.constant_data { if at >= extent.first && at+size <= extent.past { return true; } }
    false
}

// The only parameter that a function reads, or -1. Needs what is live.
fn single_parameter(f: Flow&) -> i64 {
    var single = -1;
    for i in f.parameters {
        if !has_bit(live_at(f, 0), i) { continue; }
        if single >= 0 { return -1; }
        single = i;
    }
    single
}

// Puts the answers in front of the functions that have them, and lets calls
// ask for one first.
fn give_answers(u: Unit&) {
    var t = Trial {};
    t.registers.resize(TRIAL_REGISTERS, 0);
    t.known.resize(TRIAL_REGISTERS, false);
    t.frame.resize(TRIAL_FRAME, 0);
    t.written.resize(TRIAL_FRAME, false);
    for c in u.candidates {
        let set, ok = answers(u, t, c);
        if !ok { continue; }
        u.output[c.place] = code::Instruction { op: code::ANSWER, a: c.parameter as! u16, imm: set_constants(u, set) as i32, .. };
        u.functions[c.function].entry = c.place;
    }
    for &i in u.output {
        if i.op != code::CALL { continue; }
        let entry .= u.output[u.functions[i.target].entry];
        if entry.op == code::ANSWER && entry.a < 2 { i.op = code::ASK; }
    }
}

fn answers(u: const Unit&, t: Trial&, c: Candidate) -> u64[2], bool {
    var set: u64[2] = [0, 0];
    for ch in CHARACTERS {
        t.steps = TRIAL_STEPS;
        t.top = 0;
        fill(t.known[..], false);
        t.registers[c.parameter] = ch;
        t.known[c.parameter] = true;
        let result, ok = trial(u, t, c.place as i64+1, 0, 0);
        if !ok || result < 0 || result > 1 { return set, false; }
        set[ch/64] |= (result as! u64) << (ch & 63);
    }
    return set, true;
}

fn failed_trial() -> i64, bool { return 0, false; }

// Runs the function at `entry` with its registers from `window` on.
recursive fn trial(u: const Unit&, t: Trial&, entry: i64, window: i64, depth: i64) -> i64, bool {
    let frame = t.top;
    var pc = entry;
    loop {
        let i .= u.output[pc];
        pc += 1;
        // It has no effect but to save time.
        if i.op == code::BATCH || (i.op >= code::SEEK && i.op < code::PAST_SEEK) { continue; }
        t.steps -= 1;
        if t.steps < 0 || !knows_operands(t, i, window) { return failed_trial(); }
        let a = t.registers[window+(i.a & (TRIAL_REGISTERS/2-1))];
        match i.op {
            code::RETURN => { t.top = frame; return a, true; },
            code::RETURN_CONSTANT => { t.top = frame; return i.imm, true; },
            code::ANSWER => {
                if a >= 0 && a < CHARACTERS { t.top = frame; return if has_character(u, i.imm, a) { 1 } else { 0 }, true; }
                continue;
            },
            code::JUMP => { pc = i.target; continue; },
            code::SWITCH => { pc = u.output_tables[i.target+min((a-i.imm) as! u64, i.b) as i64]; continue; },
            code::CALL => {
                let next = window+i.b;
                let entry: i64 = u.functions[i.target].entry;
                if depth == TRIAL_CALLS || entry <= 0 || next >= TRIAL_REGISTERS/2 { return failed_trial(); }
                move_register(t, next, window+i.c);
                move_register(t, next+1, window+i.imm);
                let result, ok = trial(u, t, entry, next, depth+1);
                if !ok { return failed_trial(); }
                for k in next..TRIAL_REGISTERS { t.known[k] = false; }
                set_register(t, window+i.a, result);
                continue;
            },
            _ => {},
        }
        if is_constant_test(i.op) { if is_taken(u, i, a) { pc = i.target; } continue; }
        if i.op >= code::JUMP_EQ && i.op < code::JUMP_EQ_I {
            if compares_so(i.op, a, t.registers[window+i.b]) { pc = i.target; }
            continue;
        }
        if has_shape(i, code::WRITES) { if !trial_store(u, t, i, window, a) { return failed_trial(); } continue; }
        let value, ok = trial_value(u, t, i, window);
        if !ok || !has_shape(i, code::DEFINES) { return failed_trial(); }
        set_register(t, window+i.a, value);
        if has_shape(i, code::JUMPS) && jumps_with(i, value, t.registers[window+i.c]) { pc = i.target; }
    }
}

fn set_register(t: Trial&, register: i64, value: i64) {
    t.registers[register] = value;
    t.known[register] = true;
}

fn move_register(t: Trial&, to: i64, from: i64) {
    t.registers[to] = t.registers[from];
    t.known[to] = t.known[from];
}

fn knows_operands(t: const Trial&, i: const code::Instruction&, window: i64) -> bool {
    if max(i.a, max(i.b, i.c)) >= TRIAL_REGISTERS/2 && i.op != code::COPY && i.op != code::CLEAR { return false; }
    var all = true;
    each_use(i) { register => all = all && register < TRIAL_REGISTERS/2 && t.known[window+register]; };
    all
}

fn compares_so(op: i64, a: i64, b: i64) -> bool {
    match op {
        code::JUMP_EQ => a == b, code::JUMP_NE => a != b,
        code::JUMP_LT_S => a < b, code::JUMP_LE_S => a <= b,
        code::JUMP_LT_U => (a as! u64) < (b as! u64), _ => (a as! u64) <= (b as! u64),
    }
}

// Whether the second half of a combined instruction jumps with its result.
fn jumps_with(i: const code::Instruction&, value: i64, c: i64) -> bool {
    let k: i64 = i.imm;
    match i.op {
        code::LOAD_JUMP..code::LOAD_S8_NE, code::INDEX_JUMP..code::INDEX_S8_NE => value == k,
        code::LOAD_S8_NE..code::INDEX_JUMP, code::INDEX_S8_NE..code::STEP_S32 => value != k,
        code::STEP_S32, code::STEP_U16 => value < c,
        code::STEP_U32, code::STEP_64 => (value as! u64) < (c as! u64),
        code::STEP_S32_I, code::STEP_U16_I => value < k,
        code::STEP_U32_I, code::STEP_64_I => (value as! u64) < (k as! u64),
        code::STEP_U32_GE_I => (value as! u64) >= (k as! u64),
        _ => (value as! u64) <= (c as! u64),
    }
}

// What an instruction puts into its register a.
fn trial_value(u: const Unit&, t: Trial&, i: const code::Instruction&, window: i64) -> i64, bool {
    let b = t.registers[window+i.b];
    let c = t.registers[window+i.c];
    let op: i64 = i.op;
    if op >= code::ADD && op < code::PAST_REGISTERS { return evaluate(op, b, c); }
    if op >= code::SUB_I && op <= code::SUB_U32_I { return evaluate(op-code::IMMEDIATE, i.imm, b); }
    if op >= code::ADD_I && op <= code::MOD_U_I { return evaluate(op-code::IMMEDIATE, b, i.imm); }
    if op >= code::SIGN_8 && op <= code::ZERO_32 { return extended(op, b), true; }
    if op >= code::LOAD_JUMP && op < code::INDEX_JUMP { return trial_load(u, t, (op-code::LOAD_JUMP)%7, b+i.c); }
    if op >= code::INDEX_JUMP && op < code::STEP_S32 { return trial_load(u, t, (op-code::INDEX_JUMP)%7, b+c*i.size); }
    if is_load(op) {
        let at = [b, 0, b*i.size, b+c*i.size][load_group(op)]+i.imm;
        return trial_load(u, t, (op-code::LOAD)%7, at);
    }
    match op {
        code::MOVE => { return b, true; },
        code::SET => { return i.imm, true; },
        code::SET_WIDE => { return u.constants[i.imm], true; },
        code::ADD_S16_I => { return (b+i.imm) as! i16, true; },
        code::ADD_U16_I => { return (b+i.imm) & 0xffff, true; },
        code::ADDRESS_TABLE => { return b*i.size+i.imm, true; },
        code::ADDRESS_INDEX => { return b+c*i.size+i.imm, true; },
        code::STEP_S32, code::STEP_S32_I => { return (b+i.size) as! i32, true; },
        code::STEP_U16, code::STEP_U16_I => { return (b+i.size) & 0xffff, true; },
        code::STEP_64, code::STEP_64_I => { return b+i.size, true; },
        code::STEP_U32, code::STEP_U32_I, code::STEP_U32_GE_I, code::STEP_U32_LE => { return (b+i.size) & 0xffffffff, true; },
        code::CLASSIFY => { return code::classes(b) & i.imm, true; },
        code::ENTER => {
            let first = t.top;
            if i.imm > TRIAL_FRAME-first { return failed_trial(); }
            t.top += i.imm;
            for k in first..t.top { t.written[k] = false; }
            return code::STACK_BASE+first, true;
        },
        _ => { return failed_trial(); },
    }
}

fn trial_byte(u: const Unit&, t: const Trial&, at: i64) -> i64, bool {
    let k = at-code::STACK_BASE;
    if k >= 0 && k < t.top { return t.frame[k], t.written[k]; }
    if !is_constant_data(u, at, 1) { return failed_trial(); }
    return u.data[at-code::DATA_BASE], true;
}

// `kind` counts from signed 8 bits to 64.
fn trial_load(u: const Unit&, t: const Trial&, kind: i64, at: i64) -> i64, bool {
    var value = 0;
    for k in 1 << (kind >> 1) {
        let byte, ok = trial_byte(u, t, at+k);
        if !ok { return failed_trial(); }
        value |= byte << (k*8);
    }
    return if kind == 6 { value } else { extended([code::SIGN_8, code::ZERO_8, code::SIGN_16, code::ZERO_16, code::SIGN_32, code::ZERO_32][kind], value) }, true;
}

// Only to the frame of the function.
fn trial_store(u: const Unit&, t: Trial&, i: const code::Instruction&, window: i64, a: i64) -> bool {
    let b = t.registers[window+(i.b & (TRIAL_REGISTERS/2-1))];
    if i.op == code::COPY || i.op == code::CLEAR {
        for k in i.c {
            var byte = 0;
            var ok = true;
            if i.op == code::COPY { byte, ok = trial_byte(u, t, b+i.target+k); }
            if !ok || !trial_put(t, a+i.imm+k, byte) { return false; }
        }
        return true;
    }
    if i.op >= code::BUMP || !(is_store(i.op) || i.op >= code::STORE_CONSTANT) { return false; }
    let is_constant = i.op >= code::STORE_CONSTANT;
    let value: i64 = if is_constant { i.target } else { a };
    let is_indexed = i.op >= code::STORE_INDEX && !is_constant;
    let base = if i.op >= code::STORE_AT && i.op < code::STORE_INDEX { 0 } else { b };
    let at = base+i.imm+(if is_indexed { t.registers[window+i.c]*i.size } else { 0 });
    for k in width_of(i.op) { if !trial_put(t, at+k, (value >> (k*8)) & 255) { return false; } }
    true
}

fn trial_put(t: Trial&, at: i64, byte: i64) -> bool {
    let k = at-code::STACK_BASE;
    if k < 0 || k >= t.top { return false; }
    t.frame[k] = byte as! u8;
    t.written[k] = true;
    true
}
