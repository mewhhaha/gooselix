// The code of a function as blocks, for the passes that improve it:
// numbering.goose, promote.goose, coalesce.goose and fuse.goose.
//
// Blocks follow each other in the order of the code. One that does not end
// with a jump goes on to the next. Jumps and tables have the number of a
// block as their target. A MOVE of a register to itself stands for an
// instruction that was removed.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;

const MOST_WEBS = 0xe000;       // registers from here on have a special use

struct Block {
    first: i32 = 0,             // in `code`
    past: i32 = 0,
    first_before: i32 = 0,      // the blocks before it, in `before`
    past_before: i32 = 0,
    order: i32 = -1,            // place in `ordered`, -1 if it cannot be reached
    dominator: i32 = -1,        // the last block that every way here passes
    child: i32 = -1,            // the first block that has this one as its dominator
    sibling: i32 = -1,
    first_live: i32 = 0,        // in `live_webs`
    past_live: i32 = 0,
    is_loop: bool = false,      // a later block goes back to it
    visit: i32 = 0,
}

struct LiveWeb { register: i32, node: i32 }

root struct Flow {
    code: code::Instruction[>..<] = [],
    blocks: Block[>..<] = [],
    tables: i32[>..<] = [],
    parameters: i64 = 0,        // these registers have a value from the start
    registers: i64 = 0,
    has_payload: bool = false,  // the first one, which points at the scanner
    // Variables in the stack frame, and what promote.goose knows of them.
    objects: FrameObject[>..<] = [],
    uses: u8[>..<] = [],
    knows_escapes: bool = false,

    before: i32[>..<] = [],
    ordered: i32[>..<] = [],    // blocks, each one after its dominator
    stack: i32[>..<] = [],

    // Bits by register, in rows of `words`.
    words: i64 = 0,
    live: u64[>..<] = [],       // at the start of each block
    seen: u64[>..<] = [],       // one row
    written: u64[>..<] = [],
    sunk: Early[>..<] = [],     // instructions that go to other blocks

    definitions: i32[>..<] = [],    // number of them by register
    parent: i32[>..<] = [],
    live_webs: LiveWeb[>..<] = [],
    now: i32[>..<] = [],
    names: i32[>..<] = [],

    // Where a pass that moves code puts it.
    next_code: code::Instruction[>..<] = [],
    next_blocks: Block[>..<] = [],
    next_tables: i32[>..<] = [],
    in_chain: bool[>..<] = [],
    renumbered: i32[>..<] = [],
}

let NOTHING: code::Instruction = code::Instruction { op: code::MOVE, .. };

fn is_nothing(i: const code::Instruction&) -> bool { i.op == code::MOVE && i.a == i.b }

fn has_shape(i: const code::Instruction&, flags: i64) -> bool { code::shape(i.op) & flags != 0 }

fn each_use<F>(i: const code::Instruction&) {
    let shape = code::shape(i.op);
    if shape & code::USES_A != 0 { F(i.a); }
    if shape & code::USES_B != 0 { F(i.b); }
    if shape & code::USES_C != 0 { F(i.c); }
    if shape & code::USES_TARGET != 0 { F(i.target); }
}

// Replaces each register that is read.
fn rename_uses<F>(i: code::Instruction&) {
    let shape = code::shape(i.op);
    if shape & code::USES_A != 0 { i.a = F(i.a) as u16; }
    if shape & code::USES_B != 0 { i.b = F(i.b) as u16; }
    if shape & code::USES_C != 0 { i.c = F(i.c) as u16; }
    if shape & code::USES_TARGET != 0 { i.target = F(i.target) as i32; }
}

fn each_target<F>(f: const Flow&, i: const code::Instruction&) {
    if has_shape(i, code::JUMPS) { F(i.target); }
    if i.op == code::SWITCH { for k in i.b as i64+1 { F(f.tables[i.target+k]); } }
}

// Whether the block goes on to the next one.
fn falls_through(f: const Flow&, here: i64) -> bool {
    let b .= f.blocks[here];
    b.past == b.first || !has_shape(f.code[b.past-1], code::ENDS)
}

fn each_successor<F>(f: const Flow&, here: i64) {
    let b .= f.blocks[here];
    if b.past > b.first { each_target(f, f.code[b.past-1]) { target => F(target); }; }
    if falls_through(f, here) { F(here+1); }
}

// ---- blocks --------------------------------------------------------------

fn open_flow(u: Unit&, f: Flow&) {
    f.code.clear();
    f.code.append(u.code);
    f.tables.clear();
    f.blocks.clear();
    // The block that starts at each instruction.
    f.renumbered.clear();
    f.renumbered.resize(u.code.len+1, -1);
    f.renumbered[0] = 0;
    for i, at in f.code {
        if has_shape(i, code::JUMPS|code::ENDS) { f.renumbered[at+1] = 0; }
        if has_shape(i, code::JUMPS) { f.renumbered[label_place(u, i.target)] = 0; }
    }
    for label in u.tables { f.renumbered[label_place(u, label)] = 0; }
    for &number, at in f.renumbered[..u.code.len] {
        if number < 0 { continue; }
        number = f.blocks.len as i32;
        if at > 0 { f.blocks[f.blocks.len-1].past = at as i32; }
        f.blocks.push(Block { first: at as i32, past: u.code.len as i32, .. });
    }
    for &i in f.code { if has_shape(i, code::JUMPS) { i.target = f.renumbered[label_place(u, i.target)]; } }
    for label in u.tables { f.tables.push(f.renumbered[label_place(u, label)]); }
    f.registers = f.parameters;
    for i in f.code {
        if has_shape(i, code::DEFINES) { f.registers = max(f.registers, i.a+1); }
        each_use(i) { register => f.registers = max(f.registers, register+1); };
    }
}

fn label_place(u: Unit&, label: i64) -> i64 {
    if u.label_at[label] < 0 { fail(u, "jump into code that is not there"); }
    u.label_at[label]
}

// ---- moving code ---------------------------------------------------------

fn begin_move(f: Flow&) {
    f.next_code.clear();
    f.next_blocks.clear();
    f.next_tables.clear();
}

fn begin_block(f: Flow&) { f.next_blocks.push(Block { first: f.next_code.len as i32, .. }); }

fn end_block(f: Flow&) { f.next_blocks[f.next_blocks.len-1].past = f.next_code.len as i32; }

// Keeps the numbers of blocks.
fn emit_copy(f: Flow&, i: code::Instruction) {
    if is_nothing(i) { return; }
    var out = i;
    if i.op == code::SWITCH {
        out.target = f.next_tables.len as i32;
        for k in i.b as i64+1 { f.next_tables.push(f.tables[i.target+k]); }
    }
    f.next_code.push(out);
}

fn end_move(f: Flow&) {
    f.code.clear();
    f.code.append(f.next_code);
    f.blocks.clear();
    f.blocks.append(f.next_blocks);
    f.tables.clear();
    f.tables.append(f.next_tables);
}

// ---- simpler jumps -------------------------------------------------------

// Follows jumps to jumps, but not around a circle of them.
fn final_block(f: const Flow&, here: i64) -> i32 {
    var target = here;
    for _ in 8 {
        let b .= f.blocks[target];
        if b.past == b.first { target += 1; continue; }
        if f.code[b.first].op != code::JUMP { break; }
        target = f.code[b.first].target;
    }
    target as i32
}

// The jump for the opposite condition, or -1.
fn opposite(op: i64) -> i64 {
    match op {
        code::JUMP_EQ => code::JUMP_NE, code::JUMP_NE => code::JUMP_EQ,
        code::JUMP_EQ_I => code::JUMP_NE_I, code::JUMP_NE_I => code::JUMP_EQ_I,
        code::JUMP_LT_S_I => code::JUMP_GE_S_I, code::JUMP_GE_S_I => code::JUMP_LT_S_I,
        code::JUMP_LT_U_I => code::JUMP_GE_U_I, code::JUMP_GE_U_I => code::JUMP_LT_U_I,
        code::JUMP_LT_S, code::JUMP_LE_S, code::JUMP_LT_U, code::JUMP_LE_U => -2,
        _ => -1,
    }
}

fn invert(i: code::Instruction&) -> bool {
    let op = opposite(i.op);
    if op == -1 { return false; }
    if op >= 0 { i.op = op as! u8; return true; }
    // not a < b is b <= a.
    i.op = (match i.op {
        code::JUMP_LT_S => code::JUMP_LE_S, code::JUMP_LE_S => code::JUMP_LT_S,
        code::JUMP_LT_U => code::JUMP_LE_U, _ => code::JUMP_LT_U,
    }) as! u8;
    swap(i.a, i.b);
    true
}

fn thread_jumps(f: Flow&) {
    for here in f.blocks.len {
        let b = f.blocks[here];
        if b.past == b.first { continue; }
        let i .= f.code[b.past-1];
        if has_shape(i, code::JUMPS) { i.target = final_block(f, i.target); }
        if i.op == code::SWITCH { for k in i.b as i64+1 { f.tables[i.target+k] = final_block(f, f.tables[i.target+k]); } }
    }
}

// Sets `renumbered` to 0 for the blocks that jumps go to, to -1 for others.
fn mark_targets(f: Flow&) {
    f.renumbered.clear();
    f.renumbered.resize(f.blocks.len, -1);
    for here in f.ordered {
        let b .= f.blocks[here];
        if b.past > b.first { each_target(f, f.code[b.past-1]) { target => f.renumbered[target] = 0; }; }
    }
}

// Turns a jump over a jump into one.
fn invert_jumps(f: Flow&) {
    for here in f.ordered {
        let b = f.blocks[here];
        if b.past == b.first || here+2 >= f.blocks.len { continue; }
        let i .= f.code[b.past-1];
        let next = f.blocks[here+1];
        if !has_shape(i, code::JUMPS) || has_shape(i, code::ENDS) || i.target != here+2 || f.renumbered[here+1] >= 0 { continue; }
        if next.past != next.first+1 || f.code[next.first].op != code::JUMP || !invert(i) { continue; }
        i.target = f.code[next.first].target;
        f.code[next.first] = NOTHING;
    }
}

// Drops code that cannot be reached and joins blocks that need not be apart.
fn tidy(f: Flow&) {
    // Removed instructions must not hide that a block is empty.
    begin_move(f);
    for here in f.blocks.len {
        begin_block(f);
        for at in f.blocks[here].first as i64..f.blocks[here].past { emit_copy(f, f.code[at]); }
        end_block(f);
    }
    end_move(f);
    thread_jumps(f);
    order_blocks(f);
    mark_targets(f);
    invert_jumps(f);
    for here in f.ordered {
        let b .= f.blocks[here];
        if b.past == b.first { continue; }
        let i .= f.code[b.past-1];
        // To the next block, a jump is not needed.
        if has_shape(i, code::JUMPS) && !has_shape(i, code::DEFINES) && follows(f, here, i.target) { i = NOTHING; }
    }
    mark_targets(f);
    begin_move(f);
    for here in f.blocks.len {
        let b = f.blocks[here];
        if b.order < 0 { continue; }
        let is_joined = f.renumbered[here] < 0 && f.next_blocks.len > 0;
        if !is_joined || ends_with_jump(f) { begin_block(f); }
        f.renumbered[here] = (f.next_blocks.len-1) as i32;
        for at in b.first as i64..b.past { emit_copy(f, f.code[at]); }
        end_block(f);
    }
    for &i in f.next_code { if has_shape(i, code::JUMPS) { i.target = f.renumbered[i.target]; } }
    for &target in f.next_tables { target = f.renumbered[target]; }
    end_move(f);
}

fn ends_with_jump(f: const Flow&) -> bool {
    f.next_code.len > 0 && f.next_blocks[f.next_blocks.len-1].past > f.next_blocks[f.next_blocks.len-1].first &&
        has_shape(f.next_code[f.next_code.len-1], code::JUMPS|code::ENDS)
}

// Whether the code of `target` is the next that remains after `block`.
fn follows(f: const Flow&, here: i64, target: i64) -> bool {
    var next = here+1;
    while next < target && f.blocks[next].order < 0 { next += 1; }
    next == target
}

// Puts a copy of a short block that ends with a jump in place of a jump to
// it. A loop then needs one jump for each time around, and the copy may
// know the outcome of its test.
const SHORT = 6;

fn is_short(f: const Flow&, here: i64) -> bool {
    let b .= f.blocks[here];
    if b.past-b.first > SHORT || b.past == b.first { return false; }
    let last .= f.code[b.past-1];
    last.op == code::RETURN || (has_shape(last, code::JUMPS) && last.op != code::JUMP)
}

fn copy_short_blocks(f: Flow&) {
    f.renumbered.clear();
    f.renumbered.resize(f.blocks.len, -1);
    begin_move(f);
    for here in f.blocks.len {
        f.renumbered[here] = f.next_blocks.len as i32;
        begin_block(f);
        let b = f.blocks[here];
        for at in b.first as i64..b.past { emit_copy(f, f.code[at]); }
        if b.past > b.first && f.code[b.past-1].op == code::JUMP {
            let target: i64 = f.code[b.past-1].target;
            if target != here && is_short(f, target) {
                let _ = f.next_code.pop();
                for at in f.blocks[target].first as i64..f.blocks[target].past { emit_copy(f, f.code[at]); }
                if falls_through(f, target) {
                    end_block(f);
                    begin_block(f);
                    emit_copy(f, code::Instruction { op: code::JUMP, target: (target+1) as i32, .. });
                }
            }
        }
        end_block(f);
    }
    for &i in f.next_code { if has_shape(i, code::JUMPS) { i.target = f.renumbered[i.target]; } }
    for &target in f.next_tables { target = f.renumbered[target]; }
    end_move(f);
}

// An instruction at the start of a loop that can come before it.
struct Early { here: i32, instruction: code::Instruction }

// Puts instructions in front of loops. Those in the loop then find their
// value and go away. Needs the dominators.
fn add_early(f: Flow&, list: const Early[>..<]&) {
    if list.len == 0 { return; }
    // The block in front by the block that starts the loop.
    f.names.clear();
    f.names.resize(f.blocks.len, -1);
    for early in list { f.names[early.here] = 0; }
    f.renumbered.clear();
    f.renumbered.resize(f.blocks.len, -1);
    f.now.clear();              // the old number of each new block
    begin_move(f);
    for here in f.blocks.len {
        if f.names[here] == 0 { add_front(f, here, list); }
        f.renumbered[here] = f.next_blocks.len as i32;
        begin_block(f);
        f.now.push(here as i32);
        for at in f.blocks[here].first as i64..f.blocks[here].past { emit_copy(f, f.code[at]); }
        end_block(f);
    }
    for b, at in f.next_blocks {
        if b.past == b.first { continue; }
        let i .= f.next_code[b.past-1];
        let from: i64 = f.now[at];
        if has_shape(i, code::JUMPS) { i.target = entrance(f, from, i.target); }
        if i.op == code::SWITCH { for k in i.b as i64+1 { f.next_tables[i.target+k] = entrance(f, from, f.next_tables[i.target+k]); } }
    }
    end_move(f);
}

fn add_front(f: Flow&, here: i64, list: const Early[>..<]&) {
    // The loop itself must not run into the new block.
    if here > 0 && f.blocks[here-1].order >= 0 && falls_through(f, here-1) && dominates(f, here, here-1) {
        begin_block(f);
        f.now.push((here-1) as i32);
        emit_copy(f, code::Instruction { op: code::JUMP, target: here as i32, .. });
        end_block(f);
    }
    f.names[here] = f.next_blocks.len as i32;
    begin_block(f);
    f.now.push(here as i32);
    for early in list {
        if early.here != here { continue; }
        var i = early.instruction;
        i.a = f.registers as u16;
        f.registers += 1;
        emit_copy(f, i);
    }
    end_block(f);
}

// The new number of the target of a jump from the old block `from`.
fn entrance(f: const Flow&, from: i64, target: i64) -> i32 {
    let is_inside = f.blocks[from].order < 0 || dominates(f, target, from);
    if f.names[target] >= 0 && !is_inside { f.names[target] } else { f.renumbered[target] }
}

// ---- order and dominators ------------------------------------------------

// Fills `ordered`, `order` and `before`.
fn order_blocks(f: Flow&) {
    f.ordered.clear();
    for &b in f.blocks { b.order = -1; }
    // Depth first. A negative entry leaves a block.
    f.stack.clear();
    f.stack.push(0);
    while f.stack.len > 0 {
        let here: i64 = f.stack.pop();
        if here < 0 { f.ordered.push((-here-1) as i32); continue; }
        if f.blocks[here].order >= 0 { continue; }
        f.blocks[here].order = 0;
        f.stack.push((-here-1) as i32);
        each_successor(f, here) { next => if f.blocks[next].order < 0 { f.stack.push(next as i32); } };
    }
    let count = f.ordered.len;
    for i in count/2 { swap(f.ordered[i], f.ordered[count-1-i]); }
    for here, i in f.ordered { f.blocks[here].order = i as i32; }
}

fn list_before(f: Flow&) {
    for &b in f.blocks { b.past_before = 0; }
    for here in f.ordered { each_successor(f, here) { next => f.blocks[next].past_before += 1; }; }
    var at: i32 = 0;
    for &b in f.blocks {
        b.first_before = at;
        at += b.past_before;
        b.past_before = b.first_before;
    }
    f.before.clear();
    f.before.resize(at, 0);
    for here in f.ordered {
        each_successor(f, here) { next =>
            f.before[f.blocks[next].past_before] = here;
            f.blocks[next].past_before += 1;
        };
    }
}

// "A Simple, Fast Dominance Algorithm" by Cooper, Harvey and Kennedy.
fn find_dominators(f: Flow&) {
    order_blocks(f);
    list_before(f);
    for &b in f.blocks { b.dominator = -1; b.child = -1; b.sibling = -1; b.is_loop = false; b.visit = 0; }
    f.blocks[0].dominator = 0;
    var changed = true;
    while changed {
        changed = false;
        for here in f.ordered[1..] {
            var known: i64 = -1;
            for before in f.before[f.blocks[here].first_before..f.blocks[here].past_before] {
                if f.blocks[before].dominator < 0 { continue; }
                known = if known < 0 { before } else { common_dominator(f, known, before) };
            }
            if f.blocks[here].dominator != known { f.blocks[here].dominator = known as i32; changed = true; }
        }
    }
    for i in f.ordered.len-1 {
        let here = f.ordered[f.ordered.len-1-i];
        let above .= f.blocks[f.blocks[here].dominator];
        f.blocks[here].sibling = above.child;
        above.child = here;
    }
    for here in f.ordered {
        each_successor(f, here) { next => if dominates(f, next, here) { f.blocks[next].is_loop = true; } };
    }
}

fn dominates(f: const Flow&, above: i64, here: i64) -> bool {
    var i = here;
    while f.blocks[i].order > f.blocks[above].order { i = f.blocks[i].dominator; }
    i == above
}

fn common_dominator(f: const Flow&, a: i64, b: i64) -> i64 {
    var x = a;
    var y = b;
    while x != y {
        while f.blocks[x].order > f.blocks[y].order { x = f.blocks[x].dominator; }
        while f.blocks[y].order > f.blocks[x].order { y = f.blocks[y].dominator; }
    }
    x
}

// ---- liveness ------------------------------------------------------------

fn has_bit(bits: const u64[:], at: i64) -> bool { (bits[at >> 6] >> (at & 63)) & 1 != 0 }
fn set_bit(bits: u64[:], at: i64) { bits[at >> 6] |= (1 as u64) << (at & 63); }
fn clear_bit(bits: u64[:], at: i64) { bits[at >> 6] &= ~((1 as u64) << (at & 63)); }

fn each_bit<F>(bits: const u64[:]) {
    for word, at in bits {
        var rest = word;
        while rest != 0 {
            F(at*64+ctz(rest));
            rest &= rest-1;
        }
    }
}

fn live_at(f: Flow&, here: i64) -> u64[:] { f.live[here*f.words..(here+1)*f.words] }

// Steps `seen` back over an instruction.
fn step_back(f: Flow&, i: const code::Instruction&) {
    if has_shape(i, code::DEFINES) { clear_bit(f.seen, i.a); }
    each_use(i) { register => set_bit(f.seen, register); };
}

// Sets `seen` to what is live at the end of a block.
fn start_back(f: Flow&, here: i64) {
    f.seen.clear();
    f.seen.resize(f.words, 0);
    each_successor(f, here) { next => for word, at in live_at(f, next) { f.seen[at] |= word; } };
}

// Needs the order of the blocks.
fn find_live(f: Flow&) {
    f.words = (f.registers+63)/64;
    f.live.clear();
    f.live.resize(f.blocks.len*f.words, 0);
    var changed = true;
    while changed {
        changed = false;
        for k in f.ordered.len {
            let here: i64 = f.ordered[f.ordered.len-1-k];
            start_back(f, here);
            let b = f.blocks[here];
            for i in (b.past-b.first) as i64 { step_back(f, f.code[b.past-1-i]); }
            let row = live_at(f, here);
            if row != f.seen[..] { row.move_from(f.seen); changed = true; }
        }
    }
}

// Removes instructions whose result nobody reads.
fn remove_dead(f: Flow&) {
    order_blocks(f);
    find_live(f);
    for here in f.ordered {
        start_back(f, here);
        let b = f.blocks[here];
        for k in (b.past-b.first) as i64 {
            let i .= f.code[b.past-1-k];
            if has_shape(i, code::DEFINES) && !has_shape(i, code::WRITES|code::JUMPS) && !has_bit(f.seen, i.a) { i = NOTHING; }
            else if !is_nothing(i) { step_back(f, i); }
        }
    }
}

// ---- webs ----------------------------------------------------------------

fn root_of(f: Flow&, node: i64) -> i64 {
    var i = node;
    while f.parent[i] != i { f.parent[i] = f.parent[f.parent[i]]; i = f.parent[i]; }
    i
}

fn unite(f: Flow&, a: i64, b: i64) {
    let x = root_of(f, a);
    let y = root_of(f, b);
    // Smaller nodes stay roots, so that parameters keep their numbers.
    if x < y { f.parent[y] = x as i32; } else { f.parent[x] = y as i32; }
}

fn new_web_node(f: Flow&) -> i32 {
    f.parent.push(f.parent.len as i32);
    (f.parent.len-1) as i32
}

// Gives every value of a register that others do not flow together with a
// register of its own. Then most of them have a single definition.
fn split_registers(u: Unit&, f: Flow&) {
    order_blocks(f);
    find_live(f);
    f.parent.clear();
    f.live_webs.clear();
    for _ in f.parameters { let _ = new_web_node(f); }
    for here in f.ordered {
        f.blocks[here].first_live = f.live_webs.len as i32;
        for word in f.words {
            var rest = f.live[here*f.words+word];
            while rest != 0 {
                let register = word*64+ctz(rest);
                rest &= rest-1;
                let node = if here == 0 && register < f.parameters { register as i32 } else { new_web_node(f) };
                f.live_webs.push(LiveWeb { register: register as i32, node: node });
            }
        }
        f.blocks[here].past_live = f.live_webs.len as i32;
    }
    f.now.clear();
    f.now.resize(f.registers, -1);
    f.names.clear();
    f.names.resize(f.code.len*5, -1);
    for here in f.ordered { name_block(f, here); }
    // Number the webs.
    f.renumbered.clear();
    f.renumbered.resize(f.parent.len, -1);
    f.definitions.clear();
    f.definitions.resize(f.parameters, 1);
    f.registers = f.parameters;
    for i in f.parameters { f.renumbered[i] = i as i32; }
    for i, at in f.code {
        if f.names[at*5] >= 0 { f.code[at].a = web_number(f, f.names[at*5]) as u16; f.definitions[f.code[at].a] += 1; }
        var k = 0;
        rename_uses(f.code[at]) { _ => k += 1; web_number(f, f.names[at*5+k]) };
    }
    // What is live at the start without being a parameter has no value yet.
    for web in f.live_webs[f.blocks[0].first_live..f.blocks[0].past_live] {
        if web.register >= f.parameters { f.definitions[web_number(f, web.node)] += 1; }
    }
    if f.registers >= MOST_WEBS { fail(u, "function is too large"); }
}

fn web_number(f: Flow&, node: i64) -> i64 {
    let root = root_of(f, node);
    if f.renumbered[root] < 0 {
        f.renumbered[root] = f.registers as i32;
        f.registers += 1;
        f.definitions.push(0);
    }
    f.renumbered[root]
}

// Finds the node of each register that an instruction names.
fn name_block(f: Flow&, here: i64) {
    let b = f.blocks[here];
    for web in f.live_webs[b.first_live..b.past_live] { f.now[web.register] = web.node; }
    for at in b.first as i64..b.past {
        var k = 0;
        each_use(f.code[at]) { register => k += 1; f.names[at*5+k] = f.now[register]; };
        if has_shape(f.code[at], code::DEFINES) {
            let node = new_web_node(f);
            f.now[f.code[at].a] = node;
            f.names[at*5] = node;
        }
    }
    each_successor(f, here) { next =>
        for web in f.live_webs[f.blocks[next].first_live..f.blocks[next].past_live] { unite(f, web.node, f.now[web.register]); }
    };
}
