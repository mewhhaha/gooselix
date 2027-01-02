// Initializers of static objects write bytes into the image. Those of
// automatic objects become assignments after the object is cleared.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;
import tree_sitter.cc.nodes;
import tree_sitter.cc.expression;
import tree_sitter.cc.declaration;
import tree_sitter.cc.statement;
import tree_sitter.cc.classes;
import tree_sitter.cc.objects;

const MAX_DATA = 1 << 26;

fn allocate(u: Unit&, size: i64, align: i64) -> i64 {
    while u.data.len & (align-1) != 0 { u.data.push(0); }
    let at = u.data.len;
    if at+size > MAX_DATA { fail(u, "static data is too large"); }
    u.data.resize(at+size, 0);
    code::DATA_BASE+at
}

struct Target {
    local: i64 = -1,        // or static at `address`
    address: i64 = 0,
    counting: bool = false, // only looks for the length of an array
    count: i64 = 0,
    compound: i64 = -1,     // the statements for what is not constant
    last: i64 = -1,
    // From here on the object is still zero, and needs no more of them.
    cleared: i64 = 0x7fffffff,
}

fn add_statement(u: Unit&, target: Target&, node: i64) {
    if target.last < 0 { u.nodes[target.compound].a = node; } else { u.nodes[target.last].next = node; }
    target.last = node;
}

// The length of an array that its initializer determines.
recursive fn completed(u: Unit&, ty: i64) -> i64 {
    if kind_of(u, ty) != ARRAY || u.types[ty].count >= 0 { return ty; }
    let start = u.at;
    let data = u.data.len;
    var target = Target { counting: true, .. };
    initialize(u, target, ty, 0);
    u.at = start;
    u.data.resize(data, 0);
    array_of(u, base_of(u, ty), target.count)
}

recursive fn static_object(u: Unit&, declared: i64) -> i64, i64 {
    let ty = completed(u, declared);
    if !u.types[ty].complete { fail(u, "object has an incomplete type"); }
    let address = allocate(u, size_of(u, ty), u.types[ty].align);
    initialized_object(u, ty, address);
    return address, ty;
}

// C++ also has static objects that need code. Each gets a function that
// runs before the scanner is created.
recursive fn initialized_object(u: Unit&, ty: i64, address: i64) {
    var target = Target { address: address, .. };
    if !u.cplusplus { initialize(u, target, ty, 0); return; }
    let first = u.parameters.len;
    let kind = new_type(u, Type { kind: FUNCTION, size: 1, base: VOID, count: 0, first: first, .. });
    u.functions.push(Function { word: KW_STATIC, ty: kind, .. });
    let function = u.functions.len-1;
    let outer = begin_function(u, function, kind);
    let mark = u.temporaries.len;
    target.compound = new_node(u, Op.Block, VOID);
    if !at(u, '(') && !is_object(u, ty) { let _ = accept(u, '='); initialize(u, target, ty, 0); }
    else {
        let place = new_node(u, Op.Static, ty, -1, -1, -1, address);
        let bare = !at(u, '(') && !at(u, '{') && !is_punctuator(u.tokens[u.at-1], '=') && !at(u, '=');
        add_statement(u, target, if bare { default_object(u, place) } else { initialized(u, place) });
    }
    end_function(u, function, finish(u, mark, target.compound), outer);
    if target.last >= 0 { u.startup.push(function); }
}

recursive fn local_initializer(u: Unit&, declared: i64, local: i64) -> i64, i64 {
    let ty = completed(u, declared);
    u.locals[local].ty = ty;
    let compound = new_node(u, Op.Block, VOID);
    var target = Target { local: local, compound: compound, .. };
    if (is_record(u, ty) || kind_of(u, ty) == ARRAY) && (at(u, '{') || token(u).kind == TokenKind.Text) {
        let place = new_node(u, Op.Local, ty, local);
        add_statement(u, target, new_node(u, Op.Zero, VOID, place));
        target.cleared = 0;
    }
    initialize(u, target, ty, 0);
    copy_constants(u, compound, ty, local);
    return compound, ty;
}

const COPIED_STORES = 4;

// Replaces the stores of an initializer with one copy of a static object if
// it has only constants.
fn copy_constants(u: Unit&, compound: i64, ty: i64, local: i64) {
    var count = 0;
    var i = u.nodes[compound].a;
    while i >= 0 {
        if op_of(u, i) != Op.Zero {
            if !is_constant_store(u, i) { return; }
            count += 1;
        }
        i = u.nodes[i].next;
    }
    if count < COPIED_STORES { return; }
    let address = allocate(u, size_of(u, ty), u.types[ty].align);
    i = u.nodes[compound].a;
    while i >= 0 {
        if op_of(u, i) != Op.Zero {
            let assignment = u.nodes[u.nodes[i].a];
            let part = u.nodes[assignment.a];
            let constant, _ = constant_value(u, assignment.b, false);
            write_constant(u, address+(if part.op == Op.Member { part.value } else { 0 }), assignment.ty, constant);
        }
        i = u.nodes[i].next;
    }
    note_constant(u, address, size_of(u, ty));
    let copy = new_node(u, Op.Assign, ty, new_node(u, Op.Local, ty, local), new_node(u, Op.Static, ty, -1, -1, -1, address));
    u.nodes[compound].a = new_node(u, Op.Expression, VOID, copy);
}

// Whether an initializer has only constants.
fn is_constant_object(u: Unit&, compound: i64) -> bool {
    if op_of(u, compound) != Op.Block { return false; }
    var i = u.nodes[compound].a;
    while i >= 0 {
        if op_of(u, i) != Op.Zero && !is_constant_store(u, i) && !is_static_copy(u, i) { return false; }
        i = u.nodes[i].next;
    }
    true
}

fn is_static_copy(u: const Unit&, statement: i64) -> bool {
    if op_of(u, statement) != Op.Expression || op_of(u, u.nodes[statement].a) != Op.Assign { return false; }
    let assignment = u.nodes[u.nodes[statement].a];
    !is_scalar(u, assignment.ty) && op_of(u, assignment.b) == Op.Static
}

// Whether a statement stores a number in a whole part of a local.
fn is_constant_store(u: Unit&, statement: i64) -> bool {
    if op_of(u, statement) != Op.Expression || op_of(u, u.nodes[statement].a) != Op.Assign { return false; }
    let assignment = u.nodes[u.nodes[statement].a];
    let part = u.nodes[assignment.a];
    if !is_scalar(u, assignment.ty) || (part.op == Op.Member && part.b >= 0 && u.members[part.b].bits > 0) { return false; }
    let _, known = constant_value(u, assignment.b, false);
    known
}

fn write_constant(u: Unit&, address: i64, ty: i64, constant: i64) {
    let bits = if kind_of(u, ty) == F32 { bits_of_f32(float_of(constant) as f32) as i64 } else { constant };
    for i in size_of(u, ty) { u.data[address-code::DATA_BASE+i] = (bits >> (i*8)) as! u8; }
}

// The part of the object at an offset.
fn target_place(u: Unit&, target: const Target&, ty: i64, offset: i64, member: i64) -> i64 {
    if target.local < 0 { return new_node(u, Op.Static, ty, -1, -1, -1, target.address+offset); }
    let whole = new_node(u, Op.Local, u.locals[target.local].ty, target.local);
    if type_of(u, whole) == ty && offset == 0 && member < 0 { whole } else { new_node(u, Op.Member, ty, whole, member, -1, offset) }
}

fn store(u: Unit&, target: Target&, ty: i64, offset: i64, value: i64, member: i64 = -1) {
    if target.counting { return; }
    let converted = convert(u, value, ty);
    if target.local >= 0 {
        if offset >= target.cleared && !is_record(u, ty) {
            let constant, known = constant_value(u, converted, false);
            if known && constant == 0 { return; }
        }
        target.cleared = max(target.cleared, offset+size_of(u, ty));
        let assignment = assign(u, target_place(u, target, ty, offset, member), converted);
        u.nodes[assignment].value = 1;
        add_statement(u, target, new_node(u, Op.Expression, VOID, assignment));
        return;
    }
    if is_record(u, ty) {
        // A constant record can only be a copy of a compound literal.
        let from, known = constant_address(u, if op_of(u, converted) == Op.Comma { u.nodes[converted].b } else { converted });
        if !known { store_later(u, target, ty, offset, converted); return; }
        move_object(u, from, target.address+offset, size_of(u, ty));
        return;
    }
    let constant, known = constant_value(u, converted);
    if !known { store_later(u, target, ty, offset, converted); return; }
    if member >= 0 && u.members[member].bits > 0 {
        let at = target.address+offset-code::DATA_BASE;
        let field = u.members[member];
        let mask = ((1 as u64 << field.bits)-1) as! i64;
        for i in size_of(u, ty) { u.data[at+i] |= (((constant & mask) << field.shift) >> (i*8)) as! u8; }
        return;
    }
    write_constant(u, target.address+offset, ty, constant);
}

fn store_later(u: Unit&, target: Target&, ty: i64, offset: i64, value: i64) {
    if target.compound < 0 { fail(u, "initializer is not constant"); }
    add_statement(u, target, wrap_expression(u, assign(u, target_place(u, target, ty, offset, -1), value)));
}

extern fn bits_of_f32(v: f32) -> u32 = "gs_f32_to_bits";

fn is_text(u: const Unit&, ty: i64) -> bool {
    kind_of(u, ty) == ARRAY && is_integer(u, base_of(u, ty)) && token(u).kind == TokenKind.Text &&
        is_wide(spelling(u, token(u))) == (size_of(u, base_of(u, ty)) > 1)
}

recursive fn initialize(u: Unit&, target: Target&, ty: i64, offset: i64, member: i64 = -1) {
    if is_text(u, ty) { initialize_text(u, target, ty, offset); return; }
    if u.cplusplus && (is_reference(u, ty) || (is_object(u, ty) && !(at(u, '{') && find_method(u, ty, CONSTRUCTOR) < 0))) {
        let make = initialized(u, target_place(u, target, ty, offset, member));
        if !target.counting { add_statement(u, target, make); }
        return;
    }
    if at(u, '{') { initialize_braced(u, target, ty, offset, member); return; }
    let kind = kind_of(u, ty);
    if kind == RECORD {
        // Either a value of the whole record or its first member.
        let start = u.at;
        let value = assignment(u);
        if type_of(u, value) == ty { store(u, target, ty, offset, value); return; }
        u.at = start;
        initialize_members(u, target, ty, offset, false);
    } else if kind == ARRAY { initialize_elements(u, target, ty, offset, false); }
    else { store(u, target, ty, offset, assignment(u), member); }
}

fn initialize_text(u: Unit&, target: Target&, ty: i64, offset: i64) {
    let literal = string_literal(u);
    let count = u.types[type_of(u, literal)].count;
    if target.counting { target.count = max(target.count, count); return; }
    let size = min(size_of(u, ty), size_of(u, type_of(u, literal)));
    let from = u.nodes[literal].value;
    if target.local < 0 { move_object(u, from, target.address+offset, size); return; }
    // Copy as a record of bytes.
    let bytes = array_of(u, I8, size);
    let whole = new_node(u, Op.Local, u.locals[target.local].ty, target.local);
    let place = new_node(u, Op.Member, bytes, whole, -1, -1, offset);
    let source = new_node(u, Op.Static, bytes, -1, -1, -1, from);
    target.cleared = max(target.cleared, offset+size);
    add_statement(u, target, new_node(u, Op.Expression, VOID, new_node(u, Op.Assign, bytes, place, source)));
}

recursive fn initialize_braced(u: Unit&, target: Target&, ty: i64, offset: i64, member: i64) {
    expect(u, '{');
    if is_text(u, ty) { initialize_text(u, target, ty, offset); let _ = accept(u, ','); }
    else if is_record(u, ty) { initialize_members(u, target, ty, offset, true); }
    else if kind_of(u, ty) == ARRAY { initialize_elements(u, target, ty, offset, true); }
    else if !at(u, '}') { initialize(u, target, ty, offset, member); let _ = accept(u, ','); }
    expect(u, '}');
}

// Without braces of its own an aggregate takes what it needs and leaves
// the comma after it.
fn at_list_end(u: const Unit&) -> bool {
    at(u, '}') || (at(u, ',') && is_punctuator(ahead(u, 1), '}')) || !at(u, ',')
}

recursive fn initialize_elements(u: Unit&, target: Target&, ty: i64, offset: i64, braced: bool) {
    let element = base_of(u, ty);
    let size = size_of(u, element);
    let count = u.types[ty].count;
    var index = 0;
    var first = true;
    while !at(u, '}') {
        if !first {
            if at_list_end(u) { let _ = braced && accept(u, ','); break; }
            if !braced && index >= count && count >= 0 { break; }
            u.at += 1;
        }
        first = false;
        var last = index;
        if braced && at(u, '[') {
            u.at += 1;
            index = integer_constant(u, ternary(u));
            last = if accept(u, ELLIPSIS) { integer_constant(u, ternary(u)) } else { index };
            expect(u, ']');
        }
        if index < 0 || last < index || (count >= 0 && last >= count) || last >= MAX_DATA { fail(u, "array index out of range"); }
        let start = u.at;
        for i in index..last+1 {
            u.at = start;
            initialize_designated(u, target, element, offset+i*size);
        }
        index = last+1;
        if target.counting && offset == 0 && braced { target.count = max(target.count, index); }
    }
}

// Follows the rest of a designator, then reads its value.
recursive fn initialize_designated(u: Unit&, target: Target&, first: i64, start: i64) {
    var ty = first;
    var offset = start;
    var member = -1;
    loop {
        if at(u, '[') && kind_of(u, ty) == ARRAY {
            u.at += 1;
            let index = integer_constant(u, ternary(u));
            let count = u.types[ty].count;
            if index < 0 || (if count >= 0 { index >= count } else { index >= MAX_DATA }) { fail(u, "array index out of range"); }
            expect(u, ']');
            ty = base_of(u, ty);
            offset += index*size_of(u, ty);
        } else if at(u, '.') && is_record(u, ty) {
            u.at += 1;
            let found = find_member(u, ty, member_name(u));
            if found.member < 0 { fail(u, "no such member"); }
            member = found.member;
            ty = u.members[member].ty;
            offset += found.offset;
        } else { break; }
    }
    let _ = accept(u, '=');
    initialize(u, target, ty, offset, member);
}

recursive fn initialize_members(u: Unit&, target: Target&, ty: i64, offset: i64, braced: bool) {
    let overlaps = u.types[ty].overlaps;
    var next = u.types[ty].first;
    var first = true;
    while !at(u, '}') {
        if !first {
            if at_list_end(u) { let _ = braced && accept(u, ','); break; }
            if next < 0 && !(braced && is_punctuator(ahead(u, 1), '.')) { break; }
            u.at += 1;
        }
        first = false;
        if braced && at(u, '.') {
            next = member_containing(u, ty, ahead(u, 1).word);
            if next < 0 { fail(u, "no such member"); }
            initialize_designated(u, target, ty, offset);
        } else {
            // Unnamed bit-fields take no value.
            while next >= 0 && u.members[next].word < 0 && u.members[next].bits != 0 { next = u.members[next].next; }
            if next < 0 { fail(u, "too many initializers"); }
            let member = u.members[next];
            initialize(u, target, member.ty, offset+member.offset, next);
        }
        next = if overlaps { -1 } else { u.members[next].next };
    }
    if braced && !overlaps && u.cplusplus { initialize_rest(u, target, offset, next); }
}

// C++ members that the braces leave out can have values in the class.
recursive fn initialize_rest(u: Unit&, target: Target&, offset: i64, first: i64) {
    let past = u.at;
    var i = first;
    while i >= 0 {
        let member = u.members[i];
        if member.initial >= 0 {
            u.at = member.initial;
            let _ = accept(u, '=');
            initialize(u, target, member.ty, offset+member.offset, i);
        }
        i = member.next;
    }
    u.at = past;
}

// The direct member that is or contains the named one.
fn member_containing(u: const Unit&, ty: i64, word: i64) -> i64 {
    var i = u.types[ty].first;
    while i >= 0 {
        let member .= u.members[i];
        if member.word == word { return i; }
        if member.word < 0 && is_record(u, member.ty) && find_member(u, member.ty, word).member >= 0 { return i; }
        i = member.next;
    }
    -1
}
