// Code for objects in memory and registers: addresses, loads, stores.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.types;
import tree_sitter.cc.nodes;
import tree_sitter.cc.emit;
import tree_sitter.cc.calls;

struct Place {
    direct: bool = false,       // the object is the register itself
    register: i64 = -1,         // else its base address, -1 for none
    offset: i64 = 0,
    member: i64 = -1,           // a bit-field
    mixed: bool = false,        // a part of a union
}

// ---- addresses -----------------------------------------------------------

recursive fn place(u: Unit&, node: i64) -> Place {
    let entry = u.nodes[node];
    match entry.op {
        LOCAL => {
            let home = u.homes[entry.a];
            match home.kind {
                IN_REGISTER => Place { direct: true, register: home.register, .. },
                IN_FRAME => Place { register: u.emit.frame_register, offset: home.value, .. },
                AT_POINTER => Place { register: home.register, .. },
                _ => { fail(u, "object has no storage"); Place {} },
            }
        },
        GLOBAL => {
            let symbol = u.symbols[entry.a];
            if symbol.value < 0 { fail_undefined(u, symbol.word); }
            Place { offset: symbol.value, .. }
        },
        STATIC => Place { offset: entry.value, .. },
        DEREFERENCE => pointed(u, entry.a),
        MEMBER => {
            var at = if is_plain_place(u, entry.a) { place(u, entry.a) } else { Place { register: aggregate(u, entry.a), .. } };
            at.offset += entry.value;
            at.mixed = at.mixed || u.types[type_of(u, entry.a)].overlaps;
            if entry.b >= 0 && u.members[entry.b].bits > 0 { at.member = entry.b; }
            at
        },
        COMMA => { effect(u, entry.a); place(u, entry.b) },
        _ => Place { register: aggregate(u, node), .. },
    }
}

fn is_plain_place(u: const Unit&, node: i64) -> bool {
    let op = op_of(u, node);
    op >= LOCAL && op <= MEMBER
}

fn fail_undefined(u: Unit&, word: i64) {
    var what: u8[>..] = [];
    format(what, "undefined name `", word_text(u, word), "`");
    u.at = u.tokens.len-1;
    fail(u, what);
}

// What a pointer points at, with constant offsets folded in.
recursive fn pointed(u: Unit&, node: i64) -> Place {
    let address, known = known_value(u, node);
    if known && address >= 0 && fits(address, 32) { return Place { offset: address, .. }; }
    let entry = u.nodes[node];
    if is_lexer(u, entry.ty) && is_plain_place(u, node) { return Place { offset: code::LEXER_BASE, .. }; }
    if entry.op == ADDRESS_NODE && op_of(u, entry.a) != FUNCTION_NODE { return place(u, entry.a); }
    if entry.op == CAST_NODE && size_of(u, type_of(u, entry.a)) == 8 && !is_float(u, entry.a) { return pointed(u, entry.a); }
    if entry.op == ADD {
        let offset, constant = known_value(u, entry.b);
        if constant && fits(offset, 31) {
            let base = pointed(u, entry.a);
            if fits(base.offset+offset, 32) { return Place { register: base.register, offset: base.offset+offset, .. }; }
            return Place { register: value(u, node), .. };
        }
        // An index into a static table.
        let table, fixed = known_value(u, entry.a);
        if fixed && fits(table, 32) { return Place { register: value(u, entry.b), offset: table, .. }; }
    }
    Place { register: value(u, node), .. }
}

// The register that points to an aggregate value.
recursive fn aggregate(u: Unit&, node: i64) -> i64 {
    let entry = u.nodes[node];
    match entry.op {
        CALL => call_value(u, node, -1),
        ASSIGN => assignment_value(u, entry, -1, true),
        COMMA => { effect(u, entry.a); aggregate(u, entry.b) },
        STATEMENTS => statements_value(u, entry.a, -1),
        CONDITIONAL => conditional_value(u, entry, -1),
        _ => {
            let element = element_address(u, node, -1);
            if element >= 0 { element } else { base_register(u, place(u, node)) }
        },
    }
}

// Puts an aggregate value at an address. A new object is not visible to
// what computes its value, which then can be built in place.
recursive fn aggregate_at(u: Unit&, node: i64, to: i64, is_new: bool) {
    let entry = u.nodes[node];
    if entry.op == CALL && is_new { let _ = call_value(u, node, -1, to); return; }
    if entry.op == COMMA && op_of(u, entry.a) == STATEMENTS && op_of(u, entry.b) == LOCAL {
        let parts: i64 = u.nodes[entry.a].a;
        if is_new || is_constant_object(u, parts) {
            let temporary: i64 = u.nodes[entry.b].a;
            let home = u.homes[temporary];
            u.homes[temporary] = Home { kind: AT_POINTER, register: to as i32, .. };
            statement_code(u, parts);
            u.homes[temporary] = home;
            return;
        }
    }
    copy_bytes(u, to, aggregate(u, node), size_of(u, entry.ty));
}

fn base_register(u: Unit&, at: Place) -> i64 {
    if at.register >= 0 && at.offset == 0 { return at.register; }
    let d = grab(u);
    if at.register < 0 { set_register(u, d, at.offset); }
    else { put_constant(u, code::ADD, d, at.register, at.offset); }
    d
}

// More than an instruction can say.
const LARGE = 1 << 16;

fn copy_bytes(u: Unit&, to: i64, from: i64, size: i64) {
    if to == from || size <= 0 { return; }
    if size < LARGE { put(u, code::COPY, to, from, size); return; }
    let count = grab(u);
    set_register(u, count, size);
    put(u, code::NATIVE, count, to, from, code::MEMMOVE, count);
}

recursive fn clear_place(u: Unit&, node: i64) {
    let size = size_of(u, type_of(u, node));
    if size <= 0 { return; }
    let at = base_register(u, place(u, node));
    if size < LARGE { put(u, code::CLEAR, at, 0, size); return; }
    let zero = grab(u);
    set_register(u, zero, 0);
    let count = grab(u);
    set_register(u, count, size);
    put(u, code::NATIVE, count, at, zero, code::MEMSET, count);
}

// ---- loads and stores ----------------------------------------------------

fn load_operation(kind: i64) -> i64 {
    match kind {
        I8 => code::LOAD_S8, BOOL, U8 => code::LOAD_U8, I16 => code::LOAD_S16, U16 => code::LOAD_U16,
        I32 => code::LOAD_S32, U32 => code::LOAD_U32, _ => code::LOAD_64,
    }
}

fn store_operation(size: i64) -> i64 {
    match size { 1 => code::STORE_8, 2 => code::STORE_16, 4 => code::STORE_32, _ => code::STORE_64 }
}

// What an access through a type may share memory with: anything for 0,
// all pointers for ANY_POINTER, else only the same number. This is the rule
// of C that optimizing compilers rely on.
const ANY_POINTER = 5;

fn access_class(u: const Unit&, ty: i64) -> i64 {
    match kind_of(u, ty) {
        I16, U16 => 1, I32, U32 => 2, I64, U64 => 3, F32, F64 => 4,
        POINTER => if base_of(u, ty) == VOID { ANY_POINTER } else { ANY_POINTER+1+ty },
        _ => 0,
    }
}

// Loads and stores have the class in `target` until finish.goose drops it.
fn put_memory(u: Unit&, operation: i64, register: i64, at: Place, class: i64) {
    let is_fixed = at.register < 0;
    let absolute = if operation >= code::STORE { code::STORE_AT-code::STORE } else { code::LOAD_AT-code::LOAD };
    put(u, if is_fixed { operation+absolute } else { operation }, register, max(at.register, 0), 0, at.offset, if at.mixed { 0 } else { class });
}

fn load_place(u: Unit&, at: Place, ty: i64, wanted: i64) -> i64 {
    if at.direct { return into(u, at.register, wanted); }
    let d = target_register(u, wanted);
    let kind = kind_of(u, ty);
    if kind == F32 { put(u, code::LOAD_F32, d, base_register(u, at)); u.emit.top = max(d+1, u.emit.top-1); return d; }
    put_memory(u, load_operation(kind), d, at, if at.member >= 0 { 0 } else { access_class(u, ty) });
    if at.member >= 0 {
        let field = u.members[at.member];
        let unused = 64-field.bits;
        put_constant(u, code::SHL, d, d, unused-field.shift);
        put_constant(u, if is_unsigned_kind(kind) { code::SHR_U } else { code::SHR_S }, d, d, unused);
    }
    d
}

// The sum of a pointer and an index in the address of a place, and the
// constant offset beside it. -1 if there is no index. `mixed` tells
// whether the place is a part of a union.
fn element_sum(u: const Unit&, node: i64, mixed: bool&) -> i64, i64 {
    var offset = 0;
    var i = node;
    var is_address = false;
    loop {
        let entry = u.nodes[i];
        match entry.op {
            MEMBER => {
                if entry.b >= 0 && u.members[entry.b].bits > 0 { return -1, 0; }
                offset += entry.value;
                mixed = mixed || u.types[type_of(u, entry.a)].overlaps;
            },
            DEREFERENCE => { is_address = true; },
            ADDRESS_NODE => { is_address = false; },
            CAST_NODE => { if !is_address || !is_pointer(u, type_of(u, entry.a)) { return -1, 0; } },
            ADD => {
                let step, constant = known_value(u, entry.b);
                if !constant { return i, offset; }
                offset += step;
            },
            _ => { return -1, 0; },
        }
        i = entry.a;
    }
}

// Loads base[index].member in one instruction, or returns -1 without any
// if a node is something else.
recursive fn load_element(u: Unit&, node: i64, wanted: i64) -> i64 {
    if kind_of(u, type_of(u, node)) == F32 { return -1; }
    let operation = load_operation(kind_of(u, type_of(u, node)))-code::LOAD_S8;
    element(u, node, operation+code::TABLE, operation+code::INDEX, wanted)
}

// The address of such an element, or of any sum with a multiple.
recursive fn element_address(u: Unit&, node: i64, wanted: i64) -> i64 {
    var mixed = false;
    let at, _ = element_sum(u, node, mixed);
    if at < 0 || op_of(u, u.nodes[at].b) != MUL { return -1; }
    element(u, node, code::ADDRESS_TABLE, code::ADDRESS_INDEX, wanted)
}

recursive fn element(u: Unit&, node: i64, table_operation: i64, index_operation: i64, wanted: i64) -> i64 {
    var mixed = false;
    let at, offset = element_sum(u, node, mixed);
    if at < 0 { return -1; }
    let sum = u.nodes[at];
    var index: i64 = sum.b;
    var size = 1;
    let factor, scaled = if op_of(u, index) == MUL { known_value(u, u.nodes[index].b) } else { known_value(u, index) };
    if scaled && factor > 0 && factor < 256 { size = factor; index = u.nodes[index].a; }
    let table, static = known_value(u, sum.a);
    if static && (table+offset < 0 || !fits(table+offset, 32)) { return -1; }
    let class = if mixed || table_operation == code::ADDRESS_TABLE { 0 } else { access_class(u, type_of(u, node)) };
    let mark = u.emit.top;
    if static {
        let source = value(u, index);
        u.emit.top = mark;
        let d = target_register(u, wanted);
        put(u, table_operation, d, source, 0, table+offset, class, size);
        return d;
    }
    var base = pointed(u, sum.a);
    base.offset += offset;
    if base.register < 0 || !fits(base.offset, 32) { base = Place { register: base_register(u, base), .. }; }
    let source = value(u, index);
    u.emit.top = mark;
    let d = target_register(u, wanted);
    put(u, index_operation, d, base.register, source, base.offset, class, size);
    d
}

recursive fn load(u: Unit&, node: i64, wanted: i64) -> i64 {
    let element = load_element(u, node, wanted);
    if element >= 0 { return element; }
    let mark = u.emit.top;
    let at = place(u, node);
    if !at.direct { u.emit.top = mark; }
    load_place(u, at, type_of(u, node), wanted)
}

fn store_place(u: Unit&, at: Place, ty: i64, register: i64) {
    if at.direct { move(u, at.register, register); return; }
    let kind = kind_of(u, ty);
    let mark = u.emit.top;
    if kind == F32 { put(u, code::STORE_F32, register, base_register(u, at)); }
    else if at.member >= 0 { store_field(u, at, ty, register); }
    else { put_memory(u, store_operation(size_of(u, ty)), register, at, access_class(u, ty)); }
    u.emit.top = mark;
}

fn store_field(u: Unit&, at: Place, ty: i64, register: i64) {
    let field = u.members[at.member];
    let ones = if field.bits == 64 { -1 } else { (1 << field.bits)-1 };
    let whole = grab(u);
    let part = grab(u);
    let mask = grab(u);
    put_memory(u, code::LOAD_64-(if size_of(u, ty) == 8 { 0 } else if size_of(u, ty) == 4 { 1 } else if size_of(u, ty) == 2 { 3 } else { 5 }), whole, at, 0);
    set_register(u, mask, ~(ones << field.shift));
    put(u, code::AND, whole, whole, mask);
    set_register(u, mask, ones);
    put(u, code::AND, part, register, mask);
    put_constant(u, code::SHL, part, part, field.shift);
    put(u, code::OR, whole, whole, part);
    put_memory(u, store_operation(size_of(u, ty)), whole, at, 0);
}

// A store drops the upper bits, so a cast that only drops them is not
// needed before it.
fn stored_value(u: const Unit&, node: i64, size: i64) -> i64 {
    var i = node;
    while op_of(u, i) == CAST_NODE {
        let inner: i64 = u.nodes[i].a;
        let to = type_of(u, i);
        let from = type_of(u, inner);
        if !is_integer(u, to) || !is_integer(u, from) || size_of(u, to) < size || size_of(u, from) < size { break; }
        i = inner;
    }
    i
}

recursive fn assignment_value(u: Unit&, entry: Node, wanted: i64, used: bool) -> i64 {
    let at = place(u, entry.a);
    if is_aggregate(u, entry.ty) {
        let to = base_register(u, at);
        aggregate_at(u, entry.b, to, entry.value == 1);
        return into(u, to, wanted);
    }
    if at.direct {
        let _ = value(u, entry.b, at.register);
        return if used { into(u, at.register, wanted) } else { at.register };
    }
    // The assignment has the value that the object gets.
    let exact = used || at.member >= 0 || is_float_kind(kind_of(u, entry.ty));
    let from = value(u, if exact { entry.b } else { stored_value(u, entry.b, size_of(u, entry.ty)) });
    store_place(u, at, entry.ty, from);
    if used && at.member >= 0 { return load_place(u, at, entry.ty, wanted); }
    if used { into(u, from, wanted) } else { from }
}

recursive fn update_value(u: Unit&, entry: Node, wanted: i64, used: bool) -> i64 {
    let outer = u.emit.old;
    let at = place(u, entry.a);
    let keeps_old = used && entry.value == 1;
    if at.direct {
        var result = at.register;
        if keeps_old { result = target_register(u, wanted); move(u, result, at.register); }
        u.emit.old = at.register;
        let mark = u.emit.top;
        let _ = value(u, entry.b, at.register);
        u.emit.top = mark;
        u.emit.old = outer;
        return if used && !keeps_old { into(u, result, wanted) } else { result };
    }
    let old = load_place(u, at, entry.ty, -1);
    u.emit.old = old;
    let exact = (used && !keeps_old) || at.member >= 0 || is_float_kind(kind_of(u, entry.ty));
    let from = value(u, if exact { entry.b } else { stored_value(u, entry.b, size_of(u, entry.ty)) });
    u.emit.old = outer;
    store_place(u, at, entry.ty, from);
    into(u, if keeps_old { old } else { from }, if used { wanted } else { -1 })
}
