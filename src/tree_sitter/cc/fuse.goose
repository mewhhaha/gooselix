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
            if !fuse_with_last(f,i) { emit_copy(f,i); }
        }
        end_block(f);
    }
    end_move(f);
}

// What told memory accesses apart has done its work.
fn clean_access(i: code::Instruction&) {
    let is_plain = (i.op >= code::LOAD && i.op < code::LOAD_AT) || (i.op >= code::STORE && i.op < code::STORE_AT) ||
        (i.op >= code::STORE_CONSTANT && i.op < code::BUMP);
    if i.op >= code::LOAD && i.op < code::STORE_CONSTANT { i.target = 0; }
    if is_plain { i.c = 0; }
}

// Whether the instruction became a part of the last one of its block.
fn fuse_with_last(f: Flow&, i: const code::Instruction&) -> bool {
    if f.next_code.len <= f.next_blocks[f.next_blocks.len-1].first { return false; }
    let last .= f.next_code[f.next_code.len-1];
    if i.op == code::RETURN && last.op == code::SET && last.a == i.a {
        last = code::Instruction { op: code::RETURN_CONSTANT, imm: last.imm, .. };
        return true;
    }
    if i.op == code::ZERO_16 && last.op == code::ADD_S32_I && last.a == i.a && i.b == i.a { last.op = code::ADD_U16_I; return true; }
    if !has_shape(i,code::JUMPS) || i.op < code::JUMP_EQ || !has_shape(last,code::DEFINES) || last.a != i.a { return false; }
    let operation = fused_test(last,i);
    if operation < 0 { return false; }
    let adds = last.op < code::LOAD;
    last.size = if adds { last.imm as! u8 } else { last.size };
    if adds { last.c = i.b; } else if last.op < code::LOAD_AT { last.c = last.imm as! u16; }
    last.op = operation as! u8;
    last.imm = i.imm;
    last.target = i.target;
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
