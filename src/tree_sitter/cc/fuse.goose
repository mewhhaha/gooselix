// Combines instructions that follow each other into one that does both. The
// machine spends most of its time on finding out what comes next.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;
import tree_sitter.cc.memory;

fn fuse(f: Flow&) {
    begin_move(f);
    for here in f.blocks.len {
        begin_block(f);
        for at in f.blocks[here].first as i64..f.blocks[here].past {
            var i = f.code[at];
            clean_access(i);
            if i.op == code::CALL || i.op == code::CALL_POINTER { take_arguments(f, i); }
            if extends_last(f, here, at, i) { continue; }
            if (i.op == code::ZERO_16 || i.op == code::SIGN_16) && is_last_use(f, here, at, i.b) { name_result(f, i); }
            if !fuse_with_last(f, i) { emit_copy(f, i); }
            join_last(f, here, at);
        }
        end_block(f);
    }
    end_move(f);
}

// Whether nothing reads a register after the instruction at `at`.
fn is_last_use(f: Flow&, here: i64, at: i64, register: i64) -> bool {
    for k in at+1..f.blocks[here].past {
        var is_read = false;
        each_use(f.code[k]) { used => is_read = is_read || used == register; };
        if is_read { return false; }
        if has_shape(f.code[k], code::DEFINES) && f.code[k].a == register { return true; }
    }
    var is_live = false;
    each_successor(f, here) { next => is_live = is_live || has_bit(live_at(f, next), register); };
    !is_live
}

// Combines the last two instructions, or changes the last one, after the one
// at `at` was added to them.
recursive fn join_last(f: Flow&, here: i64, at: i64) {
    let first = f.next_blocks[f.next_blocks.len-1].first as i64;
    let place = f.next_code.len-1;
    if place < first { return; }
    var last = f.next_code[place];
    if last.op == code::RAISE_64_NE && last.target == here && place == first {
        f.next_code[place].op = code::RAISE_64_UNTIL;
        f.next_code[place].target = 0;
        return;
    }
    if place == first || !join_with(f, here, at, f.next_code[place-1], last) { return; }
    f.next_code.pop();
    f.next_code[place-1] = last;
    join_last(f, here, at);
}

// Lets `last` do the work of `before` too.
fn join_with(f: Flow&, here: i64, at: i64, before: code::Instruction, last: code::Instruction&) -> bool {
    if last.op == code::TEST_64_EQ || last.op == code::TEST_64_NE {
        if before.op != code::LOAD_64 || before.a != last.a || before.b != last.b || before.a == before.b || before.imm < 0 || before.imm > 255 { return false; }
        last.op = (last.op as i64-code::TEST_64_EQ+code::PAIR_EQ) as! u8;
        last.size = before.imm as! u8;
        return true;
    }
    if last.op == code::ADVANCE {
        if before.op == code::BUMP_16 && last.imm & (code::STORES|code::COUNTS) == code::STORES && before.b == last.b && before.target == 1 &&
           before.imm >= 0 && before.imm < 1 << 16 && abs(before.imm-last.target) >= 4 {
            last.c = before.imm as! u16;
            last.imm |= code::COUNTS;
            return true;
        }
        if before.op != code::STORE_32 || last.imm & (code::STORES|code::COUNTS) != 0 { return false; }
        last = code::Instruction { op: code::ADVANCE, a: before.a, b: before.b, imm: last.imm|code::STORES, target: before.imm, .. };
        return true;
    }
    if last.op == code::STORE_64 && before.op == code::ADD_I {
        if before.a != last.a || last.a == last.b || before.imm < -128 || before.imm > 127 { return false; }
        last = code::Instruction { op: code::STORE_64_SUM, a: last.a, b: last.b, imm: last.imm, c: before.b, size: before.imm as! u8, .. };
        return true;
    }
    let is_direct = last.op >= code::STORE_AT && last.op < code::STORE_INDEX;
    if last.op < code::STORE || last.op >= code::STORE_INDEX || !is_plain_load(before) || before.a != last.a || (!is_direct && last.b == last.a) { return false; }
    let operation = resizing(before.op, width_of(last.op));
    if operation < 0 || !is_last_use(f, here, at, last.a) { return false; }
    last = code::Instruction { op: operation as! u8, a: last.b, target: last.imm, size: if is_direct { 1 } else { 0 }, b: before.b, imm: before.imm, .. };
    true
}

// The operation that stores the value of a load in another width, or -1.
fn resizing(load: i64, width: i64) -> i64 {
    let from = width_of(load);
    if width == 1 && from == 2 { return code::RESIZE_16_8; }
    if width == 1 && from == 4 { return code::RESIZE_32_8; }
    if from != 1 || width == 1 || width == 8 { return -1; }
    (if width == 2 { code::RESIZE_S8_16 } else { code::RESIZE_S8_32 })+load-code::LOAD_S8
}

// Whether the last instruction can load a value the way in which `i` extends it.
// It does so then.
fn extends_last(f: Flow&, here: i64, at: i64, i: const code::Instruction&) -> bool {
    if i.op < code::SIGN_8 || i.op >= code::LOAD || f.next_code.len <= f.next_blocks[f.next_blocks.len-1].first { return false; }
    let last .= f.next_code[f.next_code.len-1];
    let kind = [0, 2, 4, 1, 3, 5][i.op-code::SIGN_8];
    if !is_load(last.op) || last.a != i.b || width_of(last.op) != 1 << (kind >> 1) || (i.a != i.b && !is_last_use(f, here, at, i.b)) { return false; }
    last.op = ((last.op as i64-code::LOAD)/7*7+code::LOAD+kind) as! u8;
    last.a = i.a;
    true
}

// Lets the last instruction put a sum that `i` extends into the register of the
// latter at once.
fn name_result(f: Flow&, i: code::Instruction&) {
    if f.next_code.len <= f.next_blocks[f.next_blocks.len-1].first { return; }
    let last .= f.next_code[f.next_code.len-1];
    if last.op != code::ADD_S32_I || last.a != i.b { return; }
    last.a = i.a;
    i.b = i.a;
}

// What told memory accesses apart has done its work.
fn clean_access(i: code::Instruction&) {
    let is_plain = (i.op >= code::LOAD && i.op < code::LOAD_AT) || (i.op >= code::STORE && i.op < code::STORE_AT) ||
        (i.op >= code::STORE_CONSTANT && i.op < code::BUMP);
    if i.op >= code::LOAD && i.op < code::STORE_CONSTANT { i.target = 0; }
    if is_plain { i.c = 0; }
}

// Lets a call copy the first two arguments itself. What is in front of it and
// writes to the callee's window does nothing but prepare the call.
fn take_arguments(f: Flow&, call: code::Instruction&) {
    let first = f.next_blocks[f.next_blocks.len-1].first as i64;
    var from: i64[2] = [call.b, call.b+1];
    var at = f.next_code.len-1;
    while at >= first {
        let i .= f.next_code[at];
        if !has_shape(i, code::DEFINES) || has_shape(i, code::JUMPS|code::WRITES) || i.a < call.b { break; }
        let place = i.a-call.b;
        if i.op == code::MOVE && place < 2 {
            from[place] = i.b;
            for k in at..f.next_code.len-1 { f.next_code[k] = f.next_code[k+1]; }
            f.next_code.pop();
        }
        at -= 1;
    }
    if call.op == code::CALL {
        call.c = from[0] as! u16;
        call.imm = from[1] as! i32;
    } else {
        call.imm = from[0] as! i32;
        call.target = from[1] as! i32;
    }
}

// A load, or a load and an addition, whose result is stored right away.
fn fuse_store(f: Flow&, i: const code::Instruction&) -> bool {
    let last = f.next_code[f.next_code.len-1];
    if last.a != i.a || i.b == i.a { return false; }
    if is_plain_load(last) && width_of(last.op) == width_of(i.op) {
        f.next_code[f.next_code.len-1] = code::Instruction {
            op: (last.op as i64-code::LOAD+code::CARRY) as! u8,
            a: i.b, target: i.imm, b: last.b, imm: last.imm, c: last.a, ..
        };
        return true;
    }
    if f.next_code.len < f.next_blocks[f.next_blocks.len-1].first+2 { return false; }
    let load = f.next_code[f.next_code.len-2];
    if !is_plain_load(load) || load.a != i.a || last.b != i.a || load.b != i.b || load.imm != i.imm || width_of(load.op) != width_of(i.op) { return false; }
    // Sums of two short numbers need no more than 32 bits.
    let is_exact = last.op == code::ADD_I || (last.op == code::ADD_S32_I && load.op < code::LOAD_S32 && abs(last.imm) < 1 << 30);
    if !(is_exact && load.op != code::LOAD_S32 && load.op != code::LOAD_U32) &&
       !(last.op == code::ADD_S32_I && load.op == code::LOAD_S32) && !(last.op == code::ADD_U32_I && load.op == code::LOAD_U32) { return false; }
    f.next_code[f.next_code.len-2] = code::Instruction {
        op: (load.op as i64-code::LOAD+code::RAISE) as! u8, a: load.a, b: load.b, imm: load.imm, target: last.imm, ..
    };
    f.next_code.pop();
    true
}

// An advance can mark the end of the token right behind it. The end is the
// same after anything else in the block that leaves the lexer alone.
fn fuse_mark(f: Flow&) -> bool {
    let first = f.next_blocks[f.next_blocks.len-1].first as i64;
    var at = f.next_code.len-1;
    while at >= first {
        let i .= f.next_code[at];
        if i.op == code::ADVANCE { i.imm |= code::MARKS_END; return true; }
        if i.op >= code::ENTER && i.op < code::CARRY { return false; }
        at -= 1;
    }
    false
}

fn is_plain_load(i: const code::Instruction&) -> bool { i.op >= code::LOAD && i.op < code::LOAD_AT }

// Whether the instruction became a part of the last one of its block.
fn fuse_with_last(f: Flow&, i: const code::Instruction&) -> bool {
    if f.next_code.len <= f.next_blocks[f.next_blocks.len-1].first { return false; }
    if i.op == code::MARK_END { return fuse_mark(f); }
    if i.op >= code::STORE && i.op < code::STORE_AT { return fuse_store(f, i); }
    let last .= f.next_code[f.next_code.len-1];
    if i.op == code::RETURN && last.op == code::SET && last.a == i.a {
        last = code::Instruction { op: code::RETURN_CONSTANT, imm: last.imm, .. };
        return true;
    }
    if i.op == code::ZERO_16 && last.op == code::ADD_S32_I && last.a == i.a && i.b == i.a { last.op = code::ADD_U16_I; return true; }
    if i.op == code::SIGN_16 && last.op == code::ADD_S32_I && last.a == i.a && i.b == i.a { last.op = code::ADD_S16_I; return true; }
    if i.op >= code::JUMP_EQ && i.op < code::JUMP_EQ_I && fuse_test(last, i) { return true; }
    if !has_shape(i, code::JUMPS) || i.op < code::JUMP_EQ || !has_shape(last, code::DEFINES) || last.a != i.a { return false; }
    let operation = fused_test(last, i);
    if operation < 0 { return false; }
    let adds = last.op < code::LOAD;
    last.size = if adds { last.imm as! u8 } else { last.size };
    if adds { last.c = i.b; } else if last.op < code::LOAD_AT { last.c = last.imm as! u16; }
    last.op = operation as! u8;
    last.imm = i.imm;
    last.target = i.target;
    true
}

// A jump that compares a register with what was just loaded or raised.
fn fuse_test(last: code::Instruction&, i: const code::Instruction&) -> bool {
    let is_equality = i.op == code::JUMP_EQ || i.op == code::JUMP_NE;
    if i.a == i.b || last.a != i.b && !(is_equality && last.a == i.a) { return false; }
    let other = if last.a == i.b { i.a } else { i.b };
    if last.op == code::RAISE_64 && i.op == code::JUMP_NE && last.target >= -128 && last.target < 128 {
        last.op = code::RAISE_64_NE;
        last.size = last.target as! u8;
        last.c = other;
        last.target = i.target;
        return true;
    }
    let operation = if last.op == code::LOAD_64 && is_equality { if i.op == code::JUMP_EQ { code::TEST_64_EQ } else { code::TEST_64_NE } }
        else if last.op == code::LOAD_U32 && i.op == code::JUMP_LT_U { code::TEST_U32_LT }
        else if last.op == code::LOAD_U32 && i.op == code::JUMP_LE_U { code::TEST_U32_LE } else { return false; };
    last = code::Instruction { op: operation as! u8, a: other, b: last.b, c: last.a, imm: last.imm, target: i.target, .. };
    true
}

// The operation for `last` and a jump that tests its result, or -1.
fn fused_test(last: const code::Instruction&, i: const code::Instruction&) -> i64 {
    let op: i64 = last.op;
    if op == code::LOAD_S32_AT && last.imm == code::LEXER_BASE+code::LOOKAHEAD {
        return match i.op {
            code::JUMP_EQ_I => code::LOOK_EQ, code::JUMP_NE_I => code::LOOK_NE,
            code::JUMP_IN => code::LOOK_IN, code::JUMP_OUT => code::LOOK_OUT, _ => -1,
        };
    }
    if i.op == code::JUMP_EQ_I || i.op == code::JUMP_NE_I {
        let other = if i.op == code::JUMP_NE_I { 7 } else { 0 };
        if op >= code::LOAD && op < code::LOAD_AT && last.imm >= 0 && last.imm < 1 << 16 { return code::LOAD_JUMP+op-code::LOAD+other; }
        if op >= code::INDEX && op < code::STORE && last.imm == 0 { return code::INDEX_JUMP+op-code::INDEX+other; }
        return -1;
    }
    if op < code::ADD_I || op > code::ADD_U16_I || (op > code::ADD_U32_I && op < code::ADD_U16_I) || last.imm < 0 || last.imm > 255 { return -1; }
    let is_register = i.op < code::JUMP_EQ_I;
    if is_register && i.b == i.a { return -1; }
    if op == code::ADD_U32_I && i.op == code::JUMP_GE_U_I { return code::STEP_U32_GE_I; }
    if op == code::ADD_U32_I && i.op == code::JUMP_LE_U { return code::STEP_U32_LE; }
    let is_signed = i.op == code::JUMP_LT_S || i.op == code::JUMP_LT_S_I;
    let is_unsigned = i.op == code::JUMP_LT_U || i.op == code::JUMP_LT_U_I;
    let step = if op == code::ADD_S32_I && is_signed { code::STEP_S32 } else if op == code::ADD_U16_I && (is_signed || (is_unsigned && !is_register)) { code::STEP_U16 }
        else if op == code::ADD_U32_I && is_unsigned { code::STEP_U32 } else if op == code::ADD_I && is_unsigned { code::STEP_64 } else { return -1; };
    if is_register { step } else { step+code::STEP_S32_I-code::STEP_S32 }
}
