// The syntax tree. Operands already have the conversions of C applied, so
// an operation works on values of its own type.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;

// Values
const NUMBER_NODE = 1;      // value
const FLOAT_NODE = 2;       // value: bits of an f64
const FUNCTION_NODE = 3;    // a: function
const ADDRESS_NODE = 4;     // a: place
const CAST_NODE = 5;        // a
const NEGATE = 6;
const COMPLEMENT = 7;
const NOT = 8;
const COMMA = 9;            // a, then b
const ASSIGN = 10;          // place a = b, a new object if value is 1
const UPDATE = 11;          // place a = b, where OLD in b is its previous
                            // value and also the result if value is 1
const OLD = 12;
const CALL = 13;            // a: callee, b: first argument, linked by next
const CONDITIONAL = 14;     // a ? b : c
const AND_ALSO = 15;
const OR_ELSE = 16;
const STATEMENTS = 17;      // a: block whose last expression is the value
const VARIABLE_ARGUMENTS = 18;
const METHOD_NODE = 19;     // a: address of the object, b: function; or
                            // value 1 and b: pointer to a method. Only for
                            // a call, which replaces it
// Binary operations
const ADD = 20;
const SUB = 21;
const MUL = 22;
const DIV = 23;
const MOD = 24;
const SHL = 25;
const SHR = 26;
const BIT_AND = 27;
const BIT_OR = 28;
const BIT_XOR = 29;
const EQ = 30;
const NE = 31;
const LT = 32;
const LE = 33;
// `{...}` as an argument, replaced once its type is known
const LIST_NODE = 34;       // value: token
// Places
const LOCAL = 40;           // a: local
const GLOBAL = 41;          // a: symbol
const STATIC = 42;          // value: address
const DEREFERENCE = 43;     // a: pointer
const MEMBER = 44;          // a: record, b: member or -1, value: offset
// Statements
const BLOCK = 50;           // a: first statement, linked by next
const EXPRESSION = 51;      // a
const IF = 52;              // a, b, c
const LOOP = 53;            // a: condition, b: body, c: step
const DO = 54;              // a: condition, b: body
const SWITCH = 55;          // a: value, b: body, c: first case in value order
const CASE = 56;            // value, a: label slot
const BREAK = 57;
const CONTINUE = 58;
const RETURN = 59;          // a
const GOTO = 60;            // a: label
const LABEL = 61;           // a: label
const ZERO = 62;            // a: place
const EMPTY = 63;
const CLEANUP = 64;         // a runs at the end of the block, or b: a local
                            // tells whether it does

fn add_node(u: Unit&, node: Node) -> i64 {
    u.nodes.push(node);
    u.nodes[u.nodes.len-1].at = u.at as i32;
    u.nodes.len-1
}

fn new_node(u: Unit&, op: i64, ty: i64, a: i64 = -1, b: i64 = -1, c: i64 = -1, value: i64 = 0) -> i64 {
    add_node(u, Node { op: op as i32, ty: ty as i32, a: a as i32, b: b as i32, c: c as i32, value: value, .. })
}

fn number(u: Unit&, value: i64, ty: i64 = I32) -> i64 { new_node(u, NUMBER_NODE, ty, -1, -1, -1, wrapped(kind_of(u, ty), value)) }

fn type_of(u: const Unit&, node: i64) -> i64 { u.nodes[node].ty }
fn op_of(u: const Unit&, node: i64) -> i64 { u.nodes[node].op }

// The value as a register holds it: extended to 64 bits from its type.
fn wrapped(kind: i64, value: i64) -> i64 {
    match kind {
        BOOL => if value != 0 { 1 } else { 0 },
        I8 => value as! i8, U8 => value & 0xff,
        I16 => value as! i16, U16 => value & 0xffff,
        I32 => value as! i32, U32 => value & 0xffffffff,
        _ => value,
    }
}

fn is_number(u: const Unit&, node: i64) -> bool { op_of(u, node) == NUMBER_NODE }
recursive fn is_place(u: const Unit&, node: i64) -> bool {
    let op = op_of(u, node);
    (op >= LOCAL && op <= MEMBER) || (op == COMMA && is_place(u, u.nodes[node].b)) ||
        ((op == CALL || op == CONDITIONAL || op == ASSIGN || op == STATEMENTS) && is_record(u, type_of(u, node)))
}

// ---- conversions ---------------------------------------------------------

recursive fn address_of(u: Unit&, node: i64) -> i64 {
    let entry = u.nodes[node];
    if entry.op == DEREFERENCE { return cast(u, entry.a, pointer_to(u, entry.ty)); }
    if entry.op == COMMA {
        let address = address_of(u, entry.b);
        return new_node(u, COMMA, type_of(u, address), entry.a, address);
    }
    if !is_place(u, node) && entry.op != FUNCTION_NODE { fail(u, "cannot take the address of a value"); }
    if entry.op == LOCAL { u.locals[entry.a].addressed = true; }
    if entry.op == MEMBER && entry.b >= 0 && u.members[entry.b].bits > 0 { fail(u, "cannot take the address of a bit-field"); }
    new_node(u, ADDRESS_NODE, pointer_to(u, entry.ty), node)
}

// Arrays and functions turn into pointers.
recursive fn decay(u: Unit&, node: i64) -> i64 {
    let ty = type_of(u, node);
    match kind_of(u, ty) {
        ARRAY => {
            let address = address_of(u, node);
            cast(u, address, pointer_to(u, base_of(u, ty)))
        },
        FUNCTION => address_of(u, node),
        _ => node,
    }
}

recursive fn cast(u: Unit&, node: i64, ty: i64) -> i64 {
    let from = kind_of(u, type_of(u, node));
    let to = kind_of(u, ty);
    if type_of(u, node) == ty { return node; }
    if to == VOID { return new_node(u, CAST_NODE, ty, node); }
    if to == RECORD || from == RECORD { fail_conversion(u, type_of(u, node), ty); }
    if from == VOID { fail(u, "void value used"); }
    if op_of(u, node) == NUMBER_NODE {
        if !is_float_kind(to) { return number(u, u.nodes[node].value, ty); }
        let value = u.nodes[node].value;
        let real: f64 = if from == U64 { value as! u64 } else { value };
        return new_node(u, FLOAT_NODE, ty, -1, -1, -1, float_bits(to, real));
    }
    if op_of(u, node) == FLOAT_NODE && is_float_kind(to) {
        return new_node(u, FLOAT_NODE, ty, -1, -1, -1, float_bits(to, float_of(u.nodes[node].value)));
    }
    if to == BOOL { return binary(u, NE, node, zero_of(u, type_of(u, node))); }
    new_node(u, CAST_NODE, ty, node)
}

fn zero_of(u: Unit&, ty: i64) -> i64 {
    if is_float_kind(kind_of(u, ty)) { return new_node(u, FLOAT_NODE, ty); }
    number(u, 0, ty)
}

extern fn bits_of_f64(v: f64) -> u64 = "gs_f64_to_bits";
extern fn f64_of_bits(v: u64) -> f64 = "gs_f64_from_bits";

fn float_of(bits: i64) -> f64 { f64_of_bits(bits as! u64) }
fn float_bits(kind: i64, value: f64) -> i64 {
    let rounded: f64 = if kind == F32 { value as f32 } else { value };
    bits_of_f64(rounded) as! i64
}

fn fail_conversion(u: Unit&, from: i64, to: i64) {
    var what: u8[>..] = [];
    what.append("cannot convert ");
    type_name(u, from, what);
    what.append(" to ");
    type_name(u, to, what);
    fail(u, what);
}

// Converts as an assignment does. C allows more pointer conversions than
// this rejects none of; compilers only warn about them.
recursive fn convert(u: Unit&, node: i64, ty: i64) -> i64 {
    let value = decay(u, node);
    if is_record(u, ty) {
        if type_of(u, value) != ty { fail_conversion(u, type_of(u, value), ty); }
        return value;
    }
    cast(u, value, ty)
}

fn condition(u: Unit&, node: i64) -> i64 {
    let value = decay(u, node);
    if !is_scalar(u, type_of(u, value)) { fail(u, "expected a scalar condition"); }
    value
}

// ---- operations ----------------------------------------------------------

fn fold(u: Unit&, op: i64, kind: i64, a: i64, b: i64) -> i64, bool {
    let unsigned = is_unsigned_kind(kind);
    let count = b & (if kind >= I64 { 63 } else { 31 });
    match op {
        ADD => { return a+b, true; },
        SUB => { return a-b, true; },
        MUL => { return a*b, true; },
        DIV, MOD => {
            if b == 0 || (b == -1 && !unsigned && a < 0 && a == 0-a) { return 0, false; }
            if unsigned {
                let x = a as! u64;
                let y = b as! u64;
                return (if op == DIV { x/y } else { x%y }) as! i64, true;
            }
            return if op == DIV { a/b } else { rem(a, b) }, true;
        },
        SHL => { return a << count, true; },
        SHR => { return if unsigned { ((a as! u64) >> count) as! i64 } else { a >> count }, true; },
        BIT_AND => { return a & b, true; },
        BIT_OR => { return a | b, true; },
        BIT_XOR => { return a ^ b, true; },
        EQ => { return if a == b { 1 } else { 0 }, true; },
        NE => { return if a != b { 1 } else { 0 }, true; },
        LT => {
            let less = if unsigned { (a as! u64) < (b as! u64) } else { a < b };
            return if less { 1 } else { 0 }, true;
        },
        LE => {
            let less = if unsigned { (a as! u64) <= (b as! u64) } else { a <= b };
            return if less { 1 } else { 0 }, true;
        },
        _ => { return 0, false; },
    }
}

// Both operands have the same type, except for the count of a shift.
fn operation(u: Unit&, op: i64, ty: i64, a: i64, b: i64) -> i64 {
    if is_number(u, a) && is_number(u, b) {
        let value, known = fold(u, op, kind_of(u, type_of(u, a)), u.nodes[a].value, u.nodes[b].value);
        if known { return number(u, value, ty); }
    }
    new_node(u, op, ty, a, b)
}

recursive fn scaled(u: Unit&, index: i64, pointer: i64) -> i64 {
    let base = base_of(u, pointer);
    let size = if kind_of(u, base) == FUNCTION { 1 } else { max(size_of(u, base), 1) };
    if !u.types[base].complete { fail(u, "arithmetic on a pointer to an incomplete type"); }
    let wide = cast(u, index, if kind_of(u, type_of(u, index)) == U64 { U64 } else { I64 });
    if size == 1 { return wide; }
    operation(u, MUL, type_of(u, wide), wide, number(u, size, type_of(u, wide)))
}

recursive fn binary(u: Unit&, op: i64, left: i64, right: i64) -> i64 {
    var a = decay(u, left);
    var b = decay(u, right);
    let x = type_of(u, a);
    let y = type_of(u, b);
    if !is_scalar(u, x) || !is_scalar(u, y) { fail(u, "invalid operands"); }
    if op == ADD && is_pointer(u, y) && is_integer(u, x) { return binary(u, op, b, a); }
    if (op == ADD || op == SUB) && is_pointer(u, x) && is_integer(u, y) {
        return new_node(u, op, x, a, scaled(u, b, x));
    }
    if op == SUB && is_pointer(u, x) && is_pointer(u, y) {
        let bytes = new_node(u, SUB, I64, cast(u, a, I64), cast(u, b, I64));
        return operation(u, DIV, I64, bytes, number(u, max(size_of(u, base_of(u, x)), 1), I64));
    }
    if op == SHL || op == SHR {
        let ty = promoted(u, x);
        if !is_integer(u, x) || !is_integer(u, y) { fail(u, "invalid operands"); }
        return operation(u, op, ty, cast(u, a, ty), cast(u, b, promoted(u, y)));
    }
    let compares = op >= EQ;
    if is_pointer(u, x) || is_pointer(u, y) {
        if !compares { fail(u, "invalid operands"); }
        return operation(u, op, I32, cast(u, a, U64), cast(u, b, U64));
    }
    let ty = common_type(u, x, y);
    if is_float_kind(kind_of(u, ty)) && op >= MOD && !compares { fail(u, "invalid operands"); }
    a = cast(u, a, ty);
    b = cast(u, b, ty);
    operation(u, op, if compares { I32 } else { ty }, a, b)
}

recursive fn negate(u: Unit&, node: i64) -> i64 {
    let ty = promoted(u, type_of(u, node));
    if !is_arithmetic(u, ty) { fail(u, "invalid operand"); }
    let value = cast(u, node, ty);
    if is_number(u, value) { return number(u, -u.nodes[value].value, ty); }
    if op_of(u, value) == FLOAT_NODE { return new_node(u, FLOAT_NODE, ty, -1, -1, -1, float_bits(F64, -float_of(u.nodes[value].value))); }
    new_node(u, NEGATE, ty, value)
}

fn complement_of(u: Unit&, node: i64) -> i64 {
    let ty = promoted(u, type_of(u, node));
    if !is_integer(u, ty) { fail(u, "invalid operand"); }
    let value = cast(u, node, ty);
    if is_number(u, value) { return number(u, ~u.nodes[value].value, ty); }
    new_node(u, COMPLEMENT, ty, value)
}

fn not_of(u: Unit&, node: i64) -> i64 {
    let value = condition(u, node);
    if is_number(u, value) { return number(u, if u.nodes[value].value == 0 { 1 } else { 0 }); }
    new_node(u, NOT, I32, value)
}

fn check_writable(u: Unit&, place: i64) {
    if !is_place(u, place) { fail(u, "cannot assign to a value"); }
    if op_of(u, place) == LOCAL { u.locals[u.nodes[place].a].writes += 1; }
}

fn assign(u: Unit&, place: i64, value: i64) -> i64 {
    check_writable(u, place);
    let ty = type_of(u, place);
    if kind_of(u, ty) == ARRAY { fail(u, "cannot assign to an array"); }
    new_node(u, ASSIGN, ty, place, convert(u, value, ty))
}

// place = place op value, evaluating the place once.
fn update(u: Unit&, op: i64, place: i64, value: i64, keeps_old: bool) -> i64 {
    check_writable(u, place);
    let ty = type_of(u, place);
    let old = new_node(u, OLD, ty);
    let result = cast(u, binary(u, op, old, value), ty);
    new_node(u, UPDATE, ty, place, result, -1, if keeps_old { 1 } else { 0 })
}

fn conditional(u: Unit&, test: i64, yes: i64, no: i64) -> i64 {
    var a = decay(u, yes);
    var b = decay(u, no);
    let x = type_of(u, a);
    let y = type_of(u, b);
    var ty = x;
    if is_arithmetic(u, x) && is_arithmetic(u, y) { ty = common_type(u, x, y); }
    else if is_pointer(u, x) && is_pointer(u, y) {
        // A null pointer constant and void * take the other type.
        if kind_of(u, base_of(u, x)) == VOID && u.nodes[a].op != NUMBER_NODE { ty = x; }
        else if kind_of(u, base_of(u, x)) == VOID { ty = y; }
    }
    else if is_pointer(u, y) { ty = y; }
    else if is_record(u, x) || is_record(u, y) {
        if x != y { fail_conversion(u, y, x); }
        return new_node(u, CONDITIONAL, x, condition(u, test), a, b);
    }
    if kind_of(u, x) == VOID || kind_of(u, y) == VOID { ty = VOID; }
    a = cast(u, a, ty);
    b = cast(u, b, ty);
    let value = condition(u, test);
    if is_number(u, value) { return if u.nodes[value].value != 0 { a } else { b }; }
    new_node(u, CONDITIONAL, ty, value, a, b)
}

fn dereference(u: Unit&, node: i64) -> i64 {
    let pointer = decay(u, node);
    if !is_pointer(u, type_of(u, pointer)) { fail(u, "expected a pointer"); }
    let ty = base_of(u, type_of(u, pointer));
    let inner = u.nodes[pointer];
    if inner.op == ADDRESS_NODE && type_of(u, inner.a) == ty { return inner.a; }
    new_node(u, DEREFERENCE, ty, pointer)
}

fn select(u: Unit&, record: i64, word: i64) -> i64 {
    let ty = type_of(u, record);
    if !is_record(u, ty) { fail(u, "expected a structure"); }
    let found = find_member(u, ty, word);
    if found.member < 0 { fail(u, "no such member"); }
    select_member(u, record, found)
}

fn select_member(u: Unit&, record: i64, found: Found) -> i64 {
    let member = u.members[found.member];
    var base = record;
    var offset = found.offset;
    // Nested members need one address only.
    if op_of(u, base) == MEMBER { offset += u.nodes[base].value; base = u.nodes[base].a; }
    let node = new_node(u, MEMBER, member.ty, base, found.member, -1, offset);
    if kind_of(u, member.ty) == REFERENCE {
        u.nodes[node].ty = pointer_to(u, base_of(u, member.ty)) as i32;
        return dereference(u, node);
    }
    node
}

// ---- constants -----------------------------------------------------------

// The value of a static initializer: a number or an address in the image.
// With `reads` also what an object in the image has at first, which code that
// runs later must not take for its value.
recursive fn constant_value(u: Unit&, node: i64, reads: bool = true) -> i64, bool {
    let entry = u.nodes[node];
    if entry.op == NUMBER_NODE { return entry.value, true; }
    if entry.op == FLOAT_NODE { return entry.value, true; }
    if entry.op == ADDRESS_NODE {
        let address, known = constant_address(u, entry.a, reads);
        return address, known;
    }
    if entry.op == CAST_NODE {
        let value, known = constant_value(u, entry.a, reads);
        let to = kind_of(u, entry.ty);
        let from = kind_of(u, type_of(u, entry.a));
        if is_float_kind(from) != is_float_kind(to) { return 0, false; }
        return wrapped(to, value), known;
    }
    if entry.op >= ADD && entry.op <= LE {
        let a, first = constant_value(u, entry.a, reads);
        let b, second = constant_value(u, entry.b, reads);
        if !first || !second || is_float_kind(kind_of(u, entry.ty)) { return 0, false; }
        let value, known = fold(u, entry.op, kind_of(u, type_of(u, entry.a)), a, b);
        return wrapped(kind_of(u, entry.ty), value), known;
    }
    if entry.op == CONDITIONAL {
        let test, known = constant_value(u, entry.a, reads);
        if !known { return 0, false; }
        let value, usable = constant_value(u, if test != 0 { entry.b } else { entry.c }, reads);
        return value, usable;
    }
    if entry.op == NOT {
        let value, known = constant_value(u, entry.a, reads);
        return if value == 0 { 1 } else { 0 }, known;
    }
    if entry.op == AND_ALSO || entry.op == OR_ELSE {
        let a, first = constant_value(u, entry.a, reads);
        let b, second = constant_value(u, entry.b, reads);
        let value = if entry.op == AND_ALSO { a != 0 && b != 0 } else { a != 0 || b != 0 };
        return if value { 1 } else { 0 }, first && second;
    }
    // A const object of static storage, as C++ and extensions allow.
    if reads && (entry.op == GLOBAL || entry.op == STATIC || entry.op == MEMBER) && is_integer(u, entry.ty) {
        let address, known = constant_address(u, node, reads);
        if !known || address < code::DATA_BASE || address-code::DATA_BASE+size_of(u, entry.ty) > u.data.len { return 0, false; }
        var value = 0;
        for i in size_of(u, entry.ty) { value |= (u.data[address-code::DATA_BASE+i] as i64) << (i*8); }
        return wrapped(kind_of(u, entry.ty), value), true;
    }
    return 0, false;
}

recursive fn constant_address(u: Unit&, node: i64, reads: bool = true) -> i64, bool {
    let entry = u.nodes[node];
    if entry.op == GLOBAL { return u.symbols[entry.a].value, u.symbols[entry.a].value > 0; }
    if entry.op == STATIC { return entry.value, true; }
    if entry.op == FUNCTION_NODE {
        u.functions[entry.a].needed = true;
        return code::FUNCTION_BASE+(entry.a as i64), true;
    }
    if entry.op == DEREFERENCE {
        let value, known = constant_value(u, entry.a, reads);
        return value, known;
    }
    if entry.op == MEMBER {
        let base, known = constant_address(u, entry.a, reads);
        return base+entry.value, known;
    }
    return 0, false;
}

fn integer_constant(u: Unit&, node: i64) -> i64 {
    let value, known = constant_value(u, decay(u, node));
    if !known || !is_integer(u, type_of(u, node)) { fail(u, "expected an integer constant"); }
    value
}
