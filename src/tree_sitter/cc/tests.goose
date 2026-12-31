// Joins tests of one value with constants that decide between two ways, such
// as `c == ' ' || c == '\t'` or whether a character is a letter, into a
// jump that looks the value up in a set of the 128 characters of ASCII.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;
import tree_sitter.cc.emit;

const CHARACTERS = 128;
const MOST_TESTS = 12;

// Whether a jump that compares with a constant is taken for a value.
fn is_taken(u: const Unit&, i: const code::Instruction&, value: i64) -> bool {
    let k: i64 = i.imm;
    match i.op {
        code::JUMP_EQ_I => value == k, code::JUMP_NE_I => value != k,
        code::JUMP_LT_S_I => value < k, code::JUMP_GE_S_I => value >= k,
        code::JUMP_LT_U_I => (value as! u64) < (k as! u64), code::JUMP_GE_U_I => (value as! u64) >= (k as! u64),
        code::JUMP_IN => has_character(u,k,value), _ => !has_character(u,k,value),
    }
}

fn has_character(u: const Unit&, set: i64, value: i64) -> bool {
    value >= 0 && value < CHARACTERS && (u.constants[set+value/64] >> (value & 63)) & 1 != 0
}

fn is_constant_test(op: i64) -> bool { op >= code::JUMP_EQ_I && op <= code::JUMP_OUT }

// The value that the block ends with a test of, or -1. The test can be one of
// the character's class, if nothing else needs that.
fn tested(f: Flow&, here: i64) -> i64 {
    let b .= f.blocks[here];
    if b.past == b.first { return -1; }
    let i .= f.code[b.past-1];
    if i.op == code::SWITCH { return i.a; }
    if !is_constant_test(i.op) { return -1; }
    if !tests_class(f,here) { return i.a; }
    f.code[b.past-2].b
}

fn tests_class(f: Flow&, here: i64) -> bool {
    let b .= f.blocks[here];
    if b.past-b.first < 2 { return false; }
    let i .= f.code[b.past-1];
    let class .= f.code[b.past-2];
    class.op == code::CLASSIFY && class.a == i.a && is_constant_test(i.op) && class.a != class.b &&
        !has_bit(live_at(f,i.target),i.a) && !has_bit(live_at(f,here+1),i.a)
}

// Whether a block does nothing but to test this value.
fn only_tests(f: Flow&, here: i64, value: i64) -> bool {
    let b .= f.blocks[here];
    b.past-b.first == (if tests_class(f,here) { 2 } else { 1 }) && tested(f,here) == value
}

// Where the test at the end of a block leads for a value.
fn next_block(u: const Unit&, f: Flow&, here: i64, value: i64) -> i64 {
    let b .= f.blocks[here];
    let i .= f.code[b.past-1];
    if i.op == code::SWITCH {
        let slot = min((value-i.imm) as! u64,i.b) as i64;
        return f.tables[i.target+slot];
    }
    let subject = if tests_class(f,here) { code::classes(value) & f.code[b.past-2].imm } else { value };
    if is_taken(u,i,subject) { i.target } else { here+1 }
}

// Follows at most `most` tests.
fn way_of(u: const Unit&, f: Flow&, here: i64, register: i64, value: i64, most: i64) -> i64 {
    var at = next_block(u,f,here,value);
    for _ in most-1 {
        if !only_tests(f,at,register) { break; }
        at = next_block(u,f,at,value);
    }
    at
}

// Every value that a test on the way from a block compares with, and those
// next to it, belong to some interval on which all tests are the same.
fn list_values(f: Flow&, here: i64, register: i64, values: i64[>..<]&) {
    values.clear();
    values.push(-0x7fffffffffffffff-1);
    values.push(-1);
    values.push(CHARACTERS);
    values.push(0x7fffffffffffffff);
    f.stack.clear();
    f.stack.push(here as i32);
    var next = 0;
    while next < f.stack.len && next < 4*MOST_TESTS {
        let at: i64 = f.stack[next];
        next += 1;
        let i = f.code[f.blocks[at].past-1];
        if !tests_class(f,at) {
            for k in [-1,0,1] { note_value(values,i.imm+k); }
            if i.op == code::SWITCH { for k in i.b as i64+1 { note_value(values,i.imm+k); } }
        }
        each_successor(f,at) { to => if only_tests(f,to,register) && position(f.stack,to as i32) < 0 { f.stack.push(to as i32); } };
    }
}

fn note_value(values: i64[>..<]&, value: i64) { if value < 0 || value >= CHARACTERS { values.push(value); } }

struct Choice { inside: i64 = -1, outside: i64 = -1, set: u64[2] = [0,0] }

// The two ways after at most `most` tests, if there are not more, and the
// characters that go to the first.
fn find_choice(u: const Unit&, f: Flow&, here: i64, register: i64, most: i64, values: const i64[:]) -> Choice, bool {
    var choice = Choice {};
    for value in values {
        let way = way_of(u,f,here,register,value,most);
        if choice.outside >= 0 && way != choice.outside { return choice, false; }
        choice.outside = way;
    }
    for value in CHARACTERS {
        let way = way_of(u,f,here,register,value,most);
        if way == choice.outside { continue; }
        if choice.inside >= 0 && way != choice.inside { return choice, false; }
        choice.inside = way;
        choice.set[value/64] |= (1 as u64) << (value & 63);
    }
    return choice, choice.inside >= 0;
}

// The number of the first of two constants.
fn set_constants(u: Unit&, set: u64[2]) -> i64 {
    for i in u.constants.len-1 {
        if u.constants[i] == set[0] as! i64 && u.constants[i+1] == set[1] as! i64 { return i; }
    }
    u.constants.push(set[0] as! i64);
    u.constants.push(set[1] as! i64);
    u.constants.len-2
}

// Needs what is live. Leaves blocks behind that nothing reaches.
fn join_tests(u: Unit&, f: Flow&) {
    order_blocks(f);
    find_live(f);
    var values: i64[>..<] = [];
    f.renumbered.clear();
    begin_move(f);
    for here in f.blocks.len {
        f.renumbered.push(f.next_blocks.len as i32);
        begin_block(f);
        let b = f.blocks[here];
        let register = if b.order < 0 { -1 } else { tested(f,here) };
        let choice, found = if register < 0 { choose_nothing() } else { best_choice(u,f,here,register,values) };
        for at in b.first as i64..(if found { b.past-1 } else { b.past }) { emit_copy(f,f.code[at]); }
        if found {
            let set = set_constants(u,choice.set) as i32;
            let falls_inside = choice.inside == here+1;
            let operation = if falls_inside { code::JUMP_OUT } else { code::JUMP_IN };
            emit_copy(f,code::Instruction { op: operation as! u8, a: register as u16, imm: set, target: (if falls_inside { choice.outside } else { choice.inside }) as i32, .. });
            if !falls_inside && choice.outside != here+1 {
                end_block(f);
                begin_block(f);
                emit_copy(f,code::Instruction { op: code::JUMP, target: choice.outside as i32, .. });
            }
        }
        end_block(f);
    }
    for &i in f.next_code { if has_shape(i,code::JUMPS) { i.target = f.renumbered[i.target]; } }
    for &target in f.next_tables { target = f.renumbered[target]; }
    end_move(f);
}

fn choose_nothing() -> Choice, bool { return Choice {}, false; }

fn best_choice(u: const Unit&, f: Flow&, here: i64, register: i64, values: i64[>..<]&) -> Choice, bool {
    list_values(f,here,register,values);
    let is_long = f.stack.len > 1;
    let is_cheap = !tests_class(f,here) && f.code[f.blocks[here].past-1].op != code::SWITCH;
    if !is_long && is_cheap { return choose_nothing(); }
    for most in [MOST_TESTS,6,4,3,2,1] {
        if most == 1 && is_cheap { break; }
        let choice, found = find_choice(u,f,here,register,most,values);
        if found { return choice, true; }
    }
    return choose_nothing();
}
