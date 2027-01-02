// Finds the loops of which the machine may run many iterations at once, see
// ../batch.goose.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;

const NO_WAY = -2;

// The first block of a loop, an instruction that jumps back to it, and the way
// through it, see code::BATCH.
struct Loop { header: i32, last: i32, way: i32 }

// Puts a BATCH in front of the first block of such loops. It belongs to that
// block, so whatever enters the loop comes across it.
fn mark_batches(f: Flow&) {
    var loops: Loop[>..<] = [];
    for i, at in f.code {
        if i.op < code::STEP_S32 || i.op >= code::PAST_STEP || i.op == code::STEP_U32_GE_I || i.a != i.b { continue; }
        if is_marked(loops, i.target) { continue; }
        let way = way_back(f, f.blocks[i.target].first, i.target, 0, code::MAX_BATCH);
        if way != NO_WAY { loops.push(Loop { header: i.target, last: at as i32, way: way as i32 }); }
    }
    if loops.len == 0 { return; }
    begin_move(f);
    for b, here in f.blocks {
        begin_block(f);
        for l in loops {
            if l.header == here { f.next_code.push(code::Instruction { op: code::BATCH, imm: l.way, target: l.last, .. }); }
        }
        for at in b.first..b.past { emit_copy(f, f.code[at]); }
        end_block(f);
    }
    end_move(f);
    // Each marker in front of the last instruction has moved it.
    for at in f.code.len { if f.code[at].op == code::BATCH { f.code[at].target = moved(f, f.code[at].target); } }
}

fn is_marked(loops: const Loop[:], header: i64) -> bool {
    for l in loops { if l.header == header { return true; } }
    false
}

fn moved(f: const Flow&, old: i32) -> i32 {
    var markers: i32 = 0;
    for i, at in f.code {
        if i.op == code::BATCH { markers += 1; }
        else if at-markers == old { return at as i32; }
    }
    old
}

// Where a jump at `from` to a block goes. The end of a loop goes past the
// marker.
fn first_after_batch(f: const Flow&, block_number: i64, from: i64) -> i64 {
    let first: i64 = f.blocks[block_number].first;
    if first < f.code.len && f.code[first].op == code::BATCH && f.code[first].target == from { first+1 } else { first }
}

// The jumps to take from an instruction on to come back to the header with
// nothing on the way but what the machine can do for many iterations. SEVERAL if
// there is more than one way, or NO_WAY.
recursive fn way_back(f: const Flow&, from: i64, header: i64, jumps: i64, most: i64) -> i64 {
    var at = from;
    for k in most {
        let i .= f.code[at];
        if !code::is_regular(i.op) { return NO_WAY; }
        at += 1;
        if !has_shape(i, code::JUMPS) { continue; }
        let target: i64 = f.blocks[i.target].first;
        if i.op == code::JUMP {
            if i.target == header { return 0; }
            at = target;
            continue;
        }
        if jumps == code::MAX_BATCH_JUMPS { return NO_WAY; }
        let ahead = way_back(f, at, header, jumps+1, most-k-1);
        let aside = if ahead == code::SEVERAL { NO_WAY } else if i.target == header { 0 } else { way_back(f, target, header, jumps+1, most-k-1) };
        if aside == NO_WAY { return ahead; }
        return if ahead == NO_WAY && aside != code::SEVERAL { aside | (1 << jumps) } else { code::SEVERAL };
    }
    NO_WAY
}
