// Finds the loops of which the machine may run many iterations at once, see
// ../batch.goose. It is told which path through the loop to expect.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;

// `header` is the first block of the loop, `last` the instruction that jumps
// back, and `path` has a bit for each jump on the way.
struct Loop { header: i32, last: i32, path: i32 }

// Puts a BATCH in front of the first block of such loops. It belongs to that
// block, so whatever enters the loop comes across it.
fn mark_batches(f: Flow&) {
    var loops: Loop[>..<] = [];
    for i, at in f.code {
        if i.op < code::STEP_S32 || i.op >= code::PAST_STEP || i.a != i.b { continue; }
        if is_marked(loops,i.target) { continue; }
        let path = path_to(f,f.blocks[i.target].first,at,i.target,0,code::MAX_BATCH);
        if path >= 0 { loops.push(Loop { header: i.target, last: at as i32, path: path as i32 }); }
    }
    if loops.len == 0 { return; }
    begin_move(f);
    for b, here in f.blocks {
        begin_block(f);
        for l in loops {
            if l.header == here { f.next_code.push(code::Instruction { op: code::BATCH, imm: l.path, target: l.last, .. }); }
        }
        for at in b.first..b.past { emit_copy(f,f.code[at]); }
        end_block(f);
    }
    end_move(f);
    // Each marker in front of the last instruction has moved it.
    for at in f.code.len { if f.code[at].op == code::BATCH { f.code[at].target = moved(f,f.code[at].target); } }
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

// The jumps to take from one instruction to another, or -1 if the machine
// would have to do anything else on the way.
recursive fn path_to(f: const Flow&, from: i64, last: i64, header: i64, jumps: i64, most: i64) -> i64 {
    var at = from;
    for k in most {
        if at == last { return 0; }
        let i .= f.code[at];
        if !code::is_regular(i.op) { return -1; }
        at += 1;
        if !has_shape(i,code::JUMPS) { continue; }
        let target: i64 = f.blocks[i.target].first;
        if i.op != code::JUMP {
            if jumps == code::MAX_BATCH_JUMPS { return -1; }
            let rest = path_to(f,at,last,header,jumps+1,most-k-1);
            if rest >= 0 { return rest; }
        }
        if i.target == header { return -1; }
        if i.op != code::JUMP {
            let rest = path_to(f,target,last,header,jumps+1,most-k-1);
            return if rest >= 0 { rest | (1 << jumps) } else { -1 };
        }
        at = target;
    }
    -1
}
