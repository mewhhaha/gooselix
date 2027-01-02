// What numbering.goose knows about memory. Loads that give a known value
// become a MOVE or an extension, and loads from a copy read the original.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.flow;
import tree_sitter.cc.emit;
import tree_sitter.cc.numbering;
import tree_sitter.cc.promote;

// ---- addresses -----------------------------------------------------------

// The parts of an address by register, -1 for none. If it is fixed, the
// offset is an address, and the base only an index. The field `c` of an
// instruction that does not use it says so.
struct Parts { base: i64 = -1, index: i64 = -1, size: i64 = 1, offset: i64 = 0, class: i64 = 0, is_fixed: bool = false }

fn load_group(op: i64) -> i64 { (op-code::LOAD)/7 }

fn is_load(op: i64) -> bool { op >= code::LOAD && op < code::STORE }
fn is_store(op: i64) -> bool { op >= code::STORE && op < code::STORE_CONSTANT }

// Those at b+imm.
fn is_plain_load(op: i64) -> bool { op >= code::LOAD && op < code::LOAD_AT }
fn is_plain_store(op: i64) -> bool { op >= code::STORE && op < code::STORE_AT }

// Bytes that a load or a store of one value touches.
fn width_of(op: i64) -> i64 {
    if is_load(op) { 1 << (((op-code::LOAD)%7)>>1) } else { 1 << ((op-code::STORE) & 3) }
}

fn parts_of(i: const code::Instruction&) -> Parts {
    let group = if is_load(i.op) { load_group(i.op) } else { [0, 1, 3][(i.op as i64-code::STORE)/4] };
    match group {
        0 => Parts { base: i.b, offset: i.imm, class: i.target, is_fixed: i.c != 0, .. },
        1 => Parts { offset: i.imm, class: i.target, .. },
        2 => Parts { index: i.b, size: i.size, offset: i.imm, class: i.target, .. },
        _ => Parts { base: i.b, index: i.c, size: i.size, offset: i.imm, class: i.target },
    }
}

// Writes the parts back. False if there is no instruction for them.
fn use_parts(i: code::Instruction&, p: Parts) -> bool {
    let group = if p.index < 0 { if p.base < 0 { 1 } else { 0 } } else if p.base < 0 { 2 } else { 3 };
    if is_load(i.op) { i.op = (code::LOAD+group*7+(i.op as i64-code::LOAD)%7) as! u8; }
    else {
        if group == 2 { return false; }
        i.op = (code::STORE+[0, 1, 0, 2][group]*4+((i.op as i64-code::STORE) & 3)) as! u8;
    }
    i.b = (if group == 2 { p.index } else { max(p.base, 0) }) as! u16;
    i.c = (if group == 3 { p.index } else if group == 0 && p.is_fixed { 1 } else { 0 }) as! u16;
    i.size = (if group >= 2 { p.size } else { 0 }) as! u8;
    i.imm = p.offset as i32;
    true
}

// Takes one sum, product or constant into the parts.
fn fold_base(u: Unit&, f: Flow&, n: Numbers&, p: Parts&) -> bool {
    if p.base < 0 { return false; }
    let value = value_in(f, n, p.base);
    let constant, known = constant_in(u, n, value);
    if known {
        if constant < 0 || !fits(p.offset+constant, 32) { return false; }
        p.base = -1;
        p.is_fixed = false;
        p.offset += constant;
        return true;
    }
    let v = n.values[value];
    let b = home_of(f, n, v.b);
    let c = home_of(f, n, v.c);
    // With an index the offset may lie in another variable than the pointer.
    if v.b == n.frame && n.frame >= 0 && p.index >= 0 && p.offset != 0 { return false; }
    if v.op == code::ADD_I && b >= 0 && fits(p.offset+v.imm, 32) { p.base = b; p.offset += v.imm; return true; }
    if p.index >= 0 || p.is_fixed { return false; }
    if v.op == code::ADD && b >= 0 && c >= 0 { p.base = b; p.index = c; p.size = 1; return true; }
    if v.op == code::ADDRESS_INDEX && b >= 0 && c >= 0 && fits(p.offset+v.imm, 32) {
        p = Parts { base: b, index: c, size: v.size, offset: p.offset+v.imm, class: p.class };
        return true;
    }
    if v.op == code::ADDRESS_TABLE && b >= 0 && fits(p.offset+v.imm, 32) {
        p = Parts { index: b, size: v.size, offset: p.offset+v.imm, class: p.class, .. };
        return true;
    }
    false
}

fn fold_index(u: Unit&, f: Flow&, n: Numbers&, p: Parts&) -> bool {
    if p.index < 0 { return false; }
    let value = value_in(f, n, p.index);
    let constant, known = constant_in(u, n, value);
    if known {
        if !fits(constant, 32) || !fits(p.offset+constant*p.size, 32) { return false; }
        p.offset += constant*p.size;
        p.index = -1;
        p.size = 1;
        return true;
    }
    let v = n.values[value];
    let b = home_of(f, n, v.b);
    if b < 0 { return false; }
    if v.op == code::ADD_I && fits(p.offset+v.imm*p.size, 32) && (p.base < 0 || n.frame < 0 || value_in(f, n, p.base) != n.frame) {
        p.index = b;
        p.offset += v.imm*p.size;
        return true;
    }
    let factor = if v.op == code::MUL_I { v.imm } else if v.op == code::SHL_I && v.imm >= 0 && v.imm < 8 { 1 << v.imm } else { 0 };
    if factor <= 0 || factor*p.size > 255 { return false; }
    p.index = b;
    p.size *= factor;
    true
}

fn fold_parts(u: Unit&, f: Flow&, n: Numbers&, from: Parts) -> Parts {
    var p = from;
    for _ in 8 {
        if !fold_base(u, f, n, p) && !fold_index(u, f, n, p) { break; }
        // An index alone that is not multiplied is a base.
        if p.base < 0 && p.index >= 0 && p.size == 1 { p.base = p.index; p.index = -1; p.is_fixed = true; }
    }
    p
}

// ADDRESS_INDEX and ADDRESS_TABLE.
fn fold_address(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    let whole = if i.op == code::ADDRESS_INDEX { Parts { base: i.b, index: i.c, size: i.size, offset: i.imm, .. } }
        else { Parts { index: i.b, size: i.size, offset: i.imm, .. } };
    let p = fold_parts(u, f, n, whole);
    if p.index < 0 {
        if p.base < 0 { set_constant(u, i, p.offset); }
        else if p.offset == 0 { set_move(i, p.base); }
        else { i = code::Instruction { op: code::ADD_I, a: i.a, b: p.base as u16, imm: p.offset as i32, .. }; }
        return;
    }
    i.op = (if p.base < 0 { code::ADDRESS_TABLE } else { code::ADDRESS_INDEX }) as! u8;
    i.b = (if p.base < 0 { p.index } else { p.base }) as u16;
    i.c = (if p.base < 0 { 0 } else { p.index }) as u16;
    i.size = p.size as! u8;
    i.imm = p.offset as i32;
}

fn address_of_parts(u: Unit&, f: Flow&, n: Numbers&, p: Parts) -> Address {
    if p.is_fixed { return Address { index: value_in(f, n, p.base), size: 1, offset: p.offset, class: p.class, .. }; }
    if p.base >= 0 && p.index < 0 {
        let constant, known = constant_in(u, n, value_in(f, n, p.base));
        if known { return Address { offset: p.offset+constant, class: p.class, .. }; }
    }
    Address {
        base: if p.base < 0 { -1 } else { value_in(f, n, p.base) },
        index: if p.index < 0 { -1 } else { value_in(f, n, p.index) },
        size: if p.index < 0 { 0 } else { p.size },
        offset: p.offset,
        class: p.class,
    }
}

// ---- what may be the same memory -----------------------------------------

fn same_base(a: Address, b: Address) -> bool { a.base == b.base && a.index == b.index && a.size == b.size }

fn overlap(a: i64, a_width: i64, b: i64, b_width: i64) -> bool { a < b+b_width && b < a+a_width }

// Whether only this function can reach a part of its stack frame.
fn is_private(f: const Flow&, n: const Numbers&, at: Address, width: i64) -> bool {
    if n.frame < 0 || at.base != n.frame || !f.knows_escapes { return false; }
    let object = object_at(f, at.offset);
    object >= 0 && f.uses[object] & ESCAPES == 0 && (at.index >= 0 || at.offset+width <= f.objects[object].past)
}

// Whether C allows accesses of two classes to the same memory.
fn may_share(a: i64, b: i64) -> bool {
    if a == 0 || b == 0 || a == b { return true; }
    a >= ANY_POINTER && b >= ANY_POINTER && (a == ANY_POINTER || b == ANY_POINTER)
}

fn in_buffer(at: Address) -> bool {
    // An index can start a little before it.
    at.base < 0 && at.offset > code::BUFFER_BASE-16 && at.offset < code::STACK_BASE
}

fn may_overlap(f: const Flow&, n: const Numbers&, a: Address, a_width: i64, b: Address, b_width: i64) -> bool {
    if same_base(a, b) { return overlap(a.offset, a_width, b.offset, b_width); }
    if !may_share(a.class, b.class) { return false; }
    let a_fixed = a.base < 0 && a.index < 0;
    let b_fixed = b.base < 0 && b.index < 0;
    let a_frame = n.frame >= 0 && a.base == n.frame;
    let b_frame = n.frame >= 0 && b.base == n.frame;
    // Nothing else points into the TSLexer.
    if (a_fixed && (b_frame || a.offset < code::BUFFER_BASE)) || (b_fixed && (a_frame || b.offset < code::BUFFER_BASE)) { return false; }
    if n.payload >= 0 && ((a.base == n.payload && in_buffer(b)) || (b.base == n.payload && in_buffer(a))) { return false; }
    if a_frame && b_frame {
        let first = object_at(f, a.offset);
        return first < 0 || first == object_at(f, b.offset);
    }
    !is_private(f, n, a, a_width) && !is_private(f, n, b, b_width)
}

fn end_fact(n: Numbers&, i: i64) {
    if !n.facts[i].known { return; }
    n.facts[i].known = false;
    n.changes.push(Change.Fact { index: i });
}

fn add_fact(n: Numbers&, fact: Fact) { n.facts.push(fact); }

fn forget_place(f: const Flow&, n: Numbers&, at: Address, width: i64) {
    for i in n.facts.len {
        let fact = n.facts[i];
        if !fact.known { continue; }
        let is_hit = may_overlap(f, n, fact.at, fact.width, at, width);
        if !is_hit && (fact.content != Content.Place || !may_overlap(f, n, fact.from, fact.width, at, width)) { continue; }
        end_fact(n, i);
        // What is left of cleared memory.
        if fact.content != Content.Zero || !same_base(fact.at, at) { continue; }
        var before = fact;
        before.width = at.offset-fact.at.offset;
        if before.width > 0 { add_fact(n, before); }
        var after = fact;
        after.at.offset = at.offset+width;
        after.width = fact.at.offset+fact.width-after.at.offset;
        if after.width > 0 { add_fact(n, after); }
    }
}

// For a call, which can write everywhere but to what is private.
fn forget_memory(f: const Flow&, n: Numbers&) {
    for i in n.facts.len {
        let fact = n.facts[i];
        let stays = is_private(f, n, fact.at, fact.width) &&
            (fact.content != Content.Place || is_private(f, n, fact.from, fact.width));
        if fact.known && !stays { end_fact(n, i); }
    }
}

// Pointers to the TSLexer are constants, but one to its lookahead can be in
// a register.
fn forget_lookahead(n: Numbers&) {
    for i in n.facts.len {
        let at = n.facts[i].at;
        if at.index >= 0 || (n.frame >= 0 && at.base == n.frame) { continue; }
        if n.facts[i].content == Content.Value && n.facts[i].width != 4 { continue; }
        if at.offset < (if at.base < 0 { code::LEXER_BASE+4 } else { 1 }) && at.offset+n.facts[i].width > 0 { end_fact(n, i); }
    }
}

fn writes_memory(i: const code::Instruction&) -> bool {
    i.op != code::NATIVE || i.imm == code::MEMCPY || i.imm == code::MEMMOVE || i.imm == code::MEMSET || i.imm == code::STRNCPY
}

// ---- where ways meet -----------------------------------------------------

// Blocks after which nothing is known any more.
const LARGE_REGION = 256;

// Keeps what is known at the end of the dominator, as far as no block on
// the ways from there changes it. `region` gets these blocks. In a loop they
// include the block itself.
fn forget_between(u: Unit&, f: Flow&, n: Numbers&, here: i64) {
    n.region.clear();
    if here == 0 { return; }
    n.visits += 1;
    f.blocks[f.blocks[here].dominator].visit = n.visits;
    var next = -1;
    while next < n.region.len {
        let from: i64 = if next < 0 { here } else { n.region[next] };
        for before in f.before[f.blocks[from].first_before..f.blocks[from].past_before] {
            if f.blocks[before].visit == n.visits { continue; }
            f.blocks[before].visit = n.visits;
            n.region.push(before);
        }
        next += 1;
        if n.region.len > LARGE_REGION { for i in n.facts.len { end_fact(n, i); } return; }
    }
    for before in n.region { forget_block(u, f, n, before); }
}

fn is_loop(f: const Flow&, here: i64) -> bool { f.blocks[here].is_loop }

fn forget_block(u: Unit&, f: Flow&, n: Numbers&, here: i64) {
    for at in f.blocks[here].first..f.blocks[here].past {
        let i .= f.code[at];
        if !has_shape(i, code::WRITES) { continue; }
        match i.op {
            code::ADVANCE, code::ADVANCE_IF, code::COLUMN => { forget_lookahead(n); },
            code::CALL, code::CALL_POINTER, code::NATIVE => { if writes_memory(i) { forget_memory(f, n); } },
            code::COPY, code::CLEAR => { forget_place(f, n, address_ahead(u, f, n, Parts { base: i.a, offset: i.imm, .. }), i.c); },
            code::STORE_F32 => { forget_place(f, n, address_ahead(u, f, n, Parts { base: i.b, .. }), 4); },
            _ => { forget_place(f, n, address_ahead(u, f, n, parts_of(i)), width_of(i.op)); },
        }
    }
}

// The address of an instruction that has not been numbered yet. Registers
// that may change until then have an unknown value.
fn address_ahead(u: Unit&, f: Flow&, n: Numbers&, p: Parts) -> Address {
    if p.is_fixed { return Address { index: value_ahead(f, n, p.base), size: 1, offset: p.offset, class: p.class, .. }; }
    if p.base >= 0 && p.index < 0 && is_settled(f, n, p.base) { return address_of_parts(u, f, n, p); }
    Address {
        base: if p.base < 0 { -1 } else { value_ahead(f, n, p.base) },
        index: if p.index < 0 { -1 } else { value_ahead(f, n, p.index) },
        size: if p.index < 0 { 0 } else { p.size },
        offset: p.offset,
        class: p.class,
    }
}

fn is_settled(f: const Flow&, n: const Numbers&, register: i64) -> bool { f.definitions[register] <= 1 && n.held[register] >= 0 }

fn value_ahead(f: const Flow&, n: Numbers&, register: i64) -> i64 {
    if is_settled(f, n, register) { n.held[register] } else { new_value(n, Value {}) }
}

// Lists the loads that a loop starts with and that give the same value each
// time around. The loop reaches them whenever it runs at all.
fn find_loads(u: Unit&, f: Flow&, n: Numbers&, here: i64) {
    let facts = n.facts.len;
    let changes = n.changes.len;
    for at in f.blocks[here].first..f.blocks[here].past {
        let i = f.code[at];
        if has_shape(i, code::JUMPS|code::ENDS|code::WRITES) { break; }
        if !is_load(i.op) || i.op >= code::TABLE { continue; }
        if i.op < code::LOAD_AT && !is_settled(f, n, i.b) { continue; }
        let address = address_of_parts(u, f, n, parts_of(i));
        let width = width_of(i.op);
        if find_fact(n, Content.Value, address, width) >= 0 || find_fact(n, Content.Place, address, width) >= 0 ||
            find_fact(n, Content.Zero, address, width) >= 0 {
            continue;
        }
        // It stays if the loop does not end a fact about it.
        add_fact(n, Fact { content: Content.Zero, at: address, width: width, .. });
        for other in n.region { forget_block(u, f, n, other); }
        if n.facts[facts].known && n.facts.len == facts+1 { n.early.push(Early { here: here, instruction: i }); }
        while n.changes.len > changes { take_back(n, n.changes.pop()); }
        n.facts.pop_n(n.facts.len-facts);
    }
}

// ---- loads and stores ----------------------------------------------------

// The latest fact of a kind about all of these bytes, or -1.
fn find_fact(n: const Numbers&, content: Content, at: Address, width: i64) -> i64 {
    for k in n.facts.len {
        let i = n.facts.len-1-k;
        let fact .= n.facts[i];
        if fact.known && fact.content == content && same_base(fact.at, at) && at.offset >= fact.at.offset &&
           at.offset+width <= fact.at.offset+fact.width { return i; }
    }
    -1
}

fn number_memory(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    if is_load(i.op) { number_load(u, f, n, i); return; }
    if is_store(i.op) { number_store(u, f, n, i); return; }
    if i.op == code::LOAD_F32 { hold(f, n, i.a, new_value(n, Value {})); return; }
    if i.op == code::STORE_F32 { forget_place(f, n, address_of_parts(u, f, n, Parts { base: i.b, .. }), 4); return; }
    number_copy(u, f, n, i);
}

fn number_load(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    let kind = (i.op as i64-code::LOAD)%7;
    let width = width_of(i.op);
    let _ = use_parts(i, fold_parts(u, f, n, parts_of(i)));
    var at = address_of_parts(u, f, n, parts_of(i));
    for _ in 4 {
        let copy = find_fact(n, Content.Place, at, width);
        if copy < 0 { break; }
        let from = n.facts[copy].from;
        let base = home_of(f, n, from.base);
        if from.base >= 0 && base < 0 { break; }
        let offset = from.offset+at.offset-n.facts[copy].at.offset;
        if !fits(offset, 32) || !use_parts(i, Parts { base: base, offset: offset, class: at.class, .. }) { break; }
        at = address_of_parts(u, f, n, parts_of(i));
    }
    if find_fact(n, Content.Zero, at, width) >= 0 {
        set_constant(u, i, 0);
        number_simple(u, f, n, i);
        return;
    }
    let known = find_fact(n, Content.Value, at, width);
    if known >= 0 && n.facts[known].at.offset == at.offset {
        let value = n.facts[known].value;
        let home = home_of(f, n, value);
        let constant, fixed = constant_in(u, n, value);
        if fixed {
            set_constant(u, i, if kind == 6 { constant } else { extended(extension_of(kind), constant) });
            number_simple(u, f, n, i);
            return;
        }
        if home >= 0 {
            if kind == 6 || fits_kind(u, n, value, kind) { set_result(f, n, i, value); return; }
            i = code::Instruction { op: extension_of(kind) as! u8, a: i.a, b: home as u16, .. };
            set_result(f, n, i, number_of(n, i.op, 0, value, -1, 0));
            // The next load of this kind finds the extended value.
            add_fact(n, Fact { content: Content.Value, at: at, width: width, value: n.held[i.a], .. });
            return;
        }
    }
    let value = new_value(n, Value { op: (code::LOAD+kind) as! u8, .. });
    hold(f, n, i.a, value);
    add_fact(n, Fact { content: Content.Value, at: at, width: width, value: value, .. });
}

fn number_store(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    let width = width_of(i.op);
    let _ = use_parts(i, fold_parts(u, f, n, parts_of(i)));
    let at = address_of_parts(u, f, n, parts_of(i));
    // An extension does not matter if the store drops what it adds.
    var value = value_in(f, n, i.a);
    let v = n.values[value];
    if v.op >= code::SIGN_8 && v.op <= code::ZERO_32 && width_of(code::LOAD+kind_of_result(v.op)) >= width && home_of(f, n, v.b) >= 0 {
        value = v.b;
        i.a = home_of(f, n, value) as u16;
    }
    let constant, fixed = constant_in(u, n, value);
    let known = find_fact(n, Content.Value, at, width);
    let is_there = known >= 0 && n.facts[known].value == value && n.facts[known].at.offset == at.offset;
    if is_there || (fixed && constant == 0 && find_fact(n, Content.Zero, at, width) >= 0) { i = NOTHING; return; }
    forget_place(f, n, at, width);
    add_fact(n, Fact { content: Content.Value, at: at, width: width, value: value, .. });
}

// COPY and CLEAR.
fn number_copy(u: Unit&, f: Flow&, n: Numbers&, i: code::Instruction&) {
    let width: i64 = i.c;
    let to = plain_parts(u, f, n, i.a, i.imm);
    i.a = to.base as u16;
    i.imm = to.offset as i32;
    let at = address_of_parts(u, f, n, to);
    if i.op == code::CLEAR {
        if find_fact(n, Content.Zero, at, width) >= 0 { i = NOTHING; return; }
        forget_place(f, n, at, width);
        add_fact(n, Fact { content: Content.Zero, at: at, width: width, .. });
        return;
    }
    let source = plain_parts(u, f, n, i.b, i.target);
    i.b = source.base as u16;
    i.target = source.offset as i32;
    let from = address_of_parts(u, f, n, source);
    let same = find_fact(n, Content.Place, at, width);
    if same >= 0 && same_base(n.facts[same].from, from) && n.facts[same].at.offset == at.offset &&
        n.facts[same].from.offset == from.offset {
        i = NOTHING;
        return;
    }
    // One value that a register has.
    let whole = find_fact(n, Content.Value, from, width);
    if whole >= 0 && n.facts[whole].at.offset == from.offset && home_of(f, n, n.facts[whole].value) >= 0 &&
        (width == 8 || width == 4 || width == 2 || width == 1) {
        i = code::Instruction { op: (code::STORE+ctz(width as! u64)) as! u8, a: home_of(f, n, n.facts[whole].value) as u16, b: i.a,
            imm: i.imm, .. };
        number_store(u, f, n, i);
        return;
    }
    forget_place(f, n, at, width);
    if !may_overlap(f, n, at, width, from, width) || !same_base(at, from) {
        for k in n.facts.len {
            let fact = n.facts[k];
            if !fact.known || fact.content != Content.Value || !same_base(fact.at, from) || fact.at.offset < from.offset ||
               fact.at.offset+fact.width > from.offset+width { continue; }
            var copied = fact;
            copied.at = at;
            copied.at.offset += fact.at.offset-from.offset;
            add_fact(n, copied);
        }
        add_fact(n, Fact { content: Content.Place, at: at, width: width, from: from, .. });
    }
}

// An address that has to be a register and an offset.
fn plain_parts(u: Unit&, f: Flow&, n: Numbers&, register: i64, offset: i64) -> Parts {
    var p = Parts { base: register, offset: offset, .. };
    for _ in 8 {
        let v = n.values[value_in(f, n, p.base)];
        let b = home_of(f, n, v.b);
        if v.op != code::ADD_I || b < 0 || !fits(p.offset+v.imm, 32) { break; }
        p.base = b;
        p.offset += v.imm;
    }
    p
}
