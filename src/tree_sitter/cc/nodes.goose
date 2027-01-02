// The syntax tree. Operands already have the conversions of C applied, so
// an operation works on values of its own type.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;

enum Op {
    // Values
    Number,             // value
    Float,              // value: bits of an f64
    Function,           // a: function
    Address,            // a: place
    Cast,               // a
    Negate, Complement, Not,
    Comma,              // a, then b
    Assign,             // place a = b, a new object if value is 1
    Update,             // place a = b, where Old in b is its previous
                        // value and also the result if value is 1
    Old,
    Call,               // a: callee, b: first argument, linked by next
    Conditional,        // a ? b : c
    AndAlso, OrElse,
    Statements,         // a: block whose last expression is the value
    VariableArguments,
    Method,             // a: address of the object, b: function; or
                        // value 1 and b: pointer to a method. Only for
                        // a call, which replaces it
    List,               // value: token of a `{...}` as an argument, which is
                        // replaced once its type is known
    // Binary operations
    Add, Sub, Mul, Div, Mod, ShiftLeft, ShiftRight, BitAnd, BitOr, BitXor,
    Equal, Different, Less, LessEqual,
    // Places
    Local,              // a: local
    Global,             // a: symbol
    Static,             // value: address
    Dereference,        // a: pointer
    Member,             // a: record, b: member or -1, value: offset
    // Statements
    Block,              // a: first statement, linked by next
    Expression,         // a
    If,                 // a, b, c
    Loop,               // a: condition, b: body, c: step
    Do,                 // a: condition, b: body
    Switch,             // a: value, b: body, c: first case in value order
    Case,               // value, a: label slot
    Break, Continue,
    Return,             // a
    Goto,               // a: label
    Label,              // a: label
    Zero,               // a: place
    Empty,
    Cleanup,            // a runs at the end of the block, or b: a local
                        // tells whether it does
}

fn is_comparison(op: Op) -> bool { match op { Equal, Different, Less, LessEqual => true, _ => false } }

fn is_arithmetic(op: Op) -> bool {
    match op { Add, Sub, Mul, Div, Mod, ShiftLeft, ShiftRight, BitAnd, BitOr, BitXor => true, _ => false }
}

fn has_floats(op: Op) -> bool { match op { Add, Sub, Mul, Div => true, _ => is_comparison(op) } }

fn is_plain_place(op: Op) -> bool { match op { Local, Global, Static, Dereference, Member => true, _ => false } }

fn is_statement(op: Op) -> bool {
    match op {
        Block, Expression, If, Loop, Do, Switch, Case, Break, Continue, Return, Goto, Label, Zero, Empty, Cleanup => true,
        _ => false,
    }
}

fn add_node(u: Unit&, node: Node) -> i64 {
    u.nodes.push(node);
    u.nodes[u.nodes.len-1].at = u.at;
    u.nodes.len-1
}

fn new_node(u: Unit&, op: Op, ty: i64, a: i64 = -1, b: i64 = -1, c: i64 = -1, value: i64 = 0) -> i64 {
    add_node(u, Node { op: op, ty: ty, a: a, b: b, c: c, value: value, .. })
}

fn number(u: Unit&, value: i64, ty: i64 = I32) -> i64 { new_node(u, Op.Number, ty, -1, -1, -1, wrapped(kind_of(u, ty), value)) }

fn type_of(u: const Unit&, node: i64) -> i64 { u.nodes[node].ty }
fn op_of(u: const Unit&, node: i64) -> Op { u.nodes[node].op }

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

fn is_number(u: const Unit&, node: i64) -> bool { op_of(u, node) == Op.Number }
recursive fn is_place(u: const Unit&, node: i64) -> bool {
    let op = op_of(u, node);
    is_plain_place(op) || (op == Op.Comma && is_place(u, u.nodes[node].b)) ||
        ((op == Op.Call || op == Op.Conditional || op == Op.Assign || op == Op.Statements) && is_record(u, type_of(u, node)))
}

// ---- conversions ---------------------------------------------------------

recursive fn address_of(u: Unit&, node: i64) -> i64 {
    let entry = u.nodes[node];
    if entry.op == Op.Dereference { return cast(u, entry.a, pointer_to(u, entry.ty)); }
    if entry.op == Op.Comma {
        let address = address_of(u, entry.b);
        return new_node(u, Op.Comma, type_of(u, address), entry.a, address);
    }
    if !is_place(u, node) && entry.op != Op.Function { fail(u, "cannot take the address of a value"); }
    if entry.op == Op.Local { u.locals[entry.a].addressed = true; }
    if entry.op == Op.Member && entry.b >= 0 && u.members[entry.b].bits > 0 { fail(u, "cannot take the address of a bit-field"); }
    new_node(u, Op.Address, pointer_to(u, entry.ty), node)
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
    if to == VOID { return new_node(u, Op.Cast, ty, node); }
    if to == RECORD || from == RECORD { fail_conversion(u, type_of(u, node), ty); }
    if from == VOID { fail(u, "void value used"); }
    if op_of(u, node) == Op.Number {
        if !is_float_kind(to) { return number(u, u.nodes[node].value, ty); }
        let value = u.nodes[node].value;
        let real: f64 = if from == U64 { value as! u64 } else { value };
        return new_node(u, Op.Float, ty, -1, -1, -1, float_bits(to, real));
    }
    if op_of(u, node) == Op.Float && is_float_kind(to) {
        return new_node(u, Op.Float, ty, -1, -1, -1, float_bits(to, float_of(u.nodes[node].value)));
    }
    if to == BOOL { return binary(u, Op.Different, node, zero_of(u, type_of(u, node))); }
    new_node(u, Op.Cast, ty, node)
}

fn zero_of(u: Unit&, ty: i64) -> i64 {
    if is_float_kind(kind_of(u, ty)) { return new_node(u, Op.Float, ty); }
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

fn fold(u: Unit&, op: Op, kind: i64, a: i64, b: i64) -> i64, bool {
    let unsigned = is_unsigned_kind(kind);
    let count = b & (if kind >= I64 { 63 } else { 31 });
    match op {
        Add => { return a+b, true; },
        Sub => { return a-b, true; },
        Mul => { return a*b, true; },
        Div, Mod => {
            if b == 0 || (b == -1 && !unsigned && a < 0 && a == 0-a) { return 0, false; }
            if unsigned {
                let x = a as! u64;
                let y = b as! u64;
                return (if op == Op.Div { x/y } else { x%y }) as! i64, true;
            }
            return if op == Op.Div { a/b } else { rem(a, b) }, true;
        },
        ShiftLeft => { return a << count, true; },
        ShiftRight => { return if unsigned { ((a as! u64) >> count) as! i64 } else { a >> count }, true; },
        BitAnd => { return a & b, true; },
        BitOr => { return a | b, true; },
        BitXor => { return a ^ b, true; },
        Equal => { return if a == b { 1 } else { 0 }, true; },
        Different => { return if a != b { 1 } else { 0 }, true; },
        Less => {
            let less = if unsigned { (a as! u64) < (b as! u64) } else { a < b };
            return if less { 1 } else { 0 }, true;
        },
        LessEqual => {
            let less = if unsigned { (a as! u64) <= (b as! u64) } else { a <= b };
            return if less { 1 } else { 0 }, true;
        },
        _ => { return 0, false; },
    }
}

// Both operands have the same type, except for the count of a shift.
fn operation(u: Unit&, op: Op, ty: i64, a: i64, b: i64) -> i64 {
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
    operation(u, Op.Mul, type_of(u, wide), wide, number(u, size, type_of(u, wide)))
}

recursive fn binary(u: Unit&, op: Op, left: i64, right: i64) -> i64 {
    var a = decay(u, left);
    var b = decay(u, right);
    let x = type_of(u, a);
    let y = type_of(u, b);
    if !is_scalar(u, x) || !is_scalar(u, y) { fail(u, "invalid operands"); }
    if op == Op.Add && is_pointer(u, y) && is_integer(u, x) { return binary(u, op, b, a); }
    if (op == Op.Add || op == Op.Sub) && is_pointer(u, x) && is_integer(u, y) {
        return new_node(u, op, x, a, scaled(u, b, x));
    }
    if op == Op.Sub && is_pointer(u, x) && is_pointer(u, y) {
        let bytes = new_node(u, Op.Sub, I64, cast(u, a, I64), cast(u, b, I64));
        return operation(u, Op.Div, I64, bytes, number(u, max(size_of(u, base_of(u, x)), 1), I64));
    }
    if op == Op.ShiftLeft || op == Op.ShiftRight {
        let ty = promoted(u, x);
        if !is_integer(u, x) || !is_integer(u, y) { fail(u, "invalid operands"); }
        return operation(u, op, ty, cast(u, a, ty), cast(u, b, promoted(u, y)));
    }
    let compares = is_comparison(op);
    if is_pointer(u, x) || is_pointer(u, y) {
        if !compares { fail(u, "invalid operands"); }
        return operation(u, op, I32, cast(u, a, U64), cast(u, b, U64));
    }
    let ty = common_type(u, x, y);
    if is_float_kind(kind_of(u, ty)) && !has_floats(op) { fail(u, "invalid operands"); }
    a = cast(u, a, ty);
    b = cast(u, b, ty);
    operation(u, op, if compares { I32 } else { ty }, a, b)
}

recursive fn negate(u: Unit&, node: i64) -> i64 {
    let ty = promoted(u, type_of(u, node));
    if !is_arithmetic(u, ty) { fail(u, "invalid operand"); }
    let value = cast(u, node, ty);
    if is_number(u, value) { return number(u, -u.nodes[value].value, ty); }
    if op_of(u, value) == Op.Float { return new_node(u, Op.Float, ty, -1, -1, -1, float_bits(F64, -float_of(u.nodes[value].value))); }
    new_node(u, Op.Negate, ty, value)
}

fn complement_of(u: Unit&, node: i64) -> i64 {
    let ty = promoted(u, type_of(u, node));
    if !is_integer(u, ty) { fail(u, "invalid operand"); }
    let value = cast(u, node, ty);
    if is_number(u, value) { return number(u, ~u.nodes[value].value, ty); }
    new_node(u, Op.Complement, ty, value)
}

fn not_of(u: Unit&, node: i64) -> i64 {
    let value = condition(u, node);
    if is_number(u, value) { return number(u, if u.nodes[value].value == 0 { 1 } else { 0 }); }
    new_node(u, Op.Not, I32, value)
}

fn check_writable(u: Unit&, place: i64) {
    if !is_place(u, place) { fail(u, "cannot assign to a value"); }
    if op_of(u, place) == Op.Local { u.locals[u.nodes[place].a].writes += 1; }
}

fn assign(u: Unit&, place: i64, value: i64) -> i64 {
    check_writable(u, place);
    let ty = type_of(u, place);
    if kind_of(u, ty) == ARRAY { fail(u, "cannot assign to an array"); }
    new_node(u, Op.Assign, ty, place, convert(u, value, ty))
}

// place = place op value, evaluating the place once.
fn update(u: Unit&, op: Op, place: i64, value: i64, keeps_old: bool) -> i64 {
    check_writable(u, place);
    let ty = type_of(u, place);
    let old = new_node(u, Op.Old, ty);
    let result = cast(u, binary(u, op, old, value), ty);
    new_node(u, Op.Update, ty, place, result, -1, if keeps_old { 1 } else { 0 })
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
        if kind_of(u, base_of(u, x)) == VOID && u.nodes[a].op != Op.Number { ty = x; }
        else if kind_of(u, base_of(u, x)) == VOID { ty = y; }
    }
    else if is_pointer(u, y) { ty = y; }
    else if is_record(u, x) || is_record(u, y) {
        if x != y { fail_conversion(u, y, x); }
        return new_node(u, Op.Conditional, x, condition(u, test), a, b);
    }
    if kind_of(u, x) == VOID || kind_of(u, y) == VOID { ty = VOID; }
    a = cast(u, a, ty);
    b = cast(u, b, ty);
    let value = condition(u, test);
    if is_number(u, value) { return if u.nodes[value].value != 0 { a } else { b }; }
    new_node(u, Op.Conditional, ty, value, a, b)
}

fn dereference(u: Unit&, node: i64) -> i64 {
    let pointer = decay(u, node);
    if !is_pointer(u, type_of(u, pointer)) { fail(u, "expected a pointer"); }
    let ty = base_of(u, type_of(u, pointer));
    let inner = u.nodes[pointer];
    if inner.op == Op.Address && type_of(u, inner.a) == ty { return inner.a; }
    new_node(u, Op.Dereference, ty, pointer)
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
    if op_of(u, base) == Op.Member { offset += u.nodes[base].value; base = u.nodes[base].a; }
    let node = new_node(u, Op.Member, member.ty, base, found.member, -1, offset);
    if kind_of(u, member.ty) == REFERENCE {
        u.nodes[node].ty = pointer_to(u, base_of(u, member.ty));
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
    if entry.op == Op.Number { return entry.value, true; }
    if entry.op == Op.Float { return entry.value, true; }
    if entry.op == Op.Address {
        let address, known = constant_address(u, entry.a, reads);
        return address, known;
    }
    if entry.op == Op.Cast {
        let value, known = constant_value(u, entry.a, reads);
        let to = kind_of(u, entry.ty);
        let from = kind_of(u, type_of(u, entry.a));
        if is_float_kind(from) != is_float_kind(to) { return 0, false; }
        return wrapped(to, value), known;
    }
    if is_arithmetic(entry.op) || is_comparison(entry.op) {
        let a, first = constant_value(u, entry.a, reads);
        let b, second = constant_value(u, entry.b, reads);
        if !first || !second || is_float_kind(kind_of(u, entry.ty)) { return 0, false; }
        let value, known = fold(u, entry.op, kind_of(u, type_of(u, entry.a)), a, b);
        return wrapped(kind_of(u, entry.ty), value), known;
    }
    if entry.op == Op.Conditional {
        let test, known = constant_value(u, entry.a, reads);
        if !known { return 0, false; }
        let value, usable = constant_value(u, if test != 0 { entry.b } else { entry.c }, reads);
        return value, usable;
    }
    if entry.op == Op.Not {
        let value, known = constant_value(u, entry.a, reads);
        return if value == 0 { 1 } else { 0 }, known;
    }
    if entry.op == Op.AndAlso || entry.op == Op.OrElse {
        let a, first = constant_value(u, entry.a, reads);
        let b, second = constant_value(u, entry.b, reads);
        let value = if entry.op == Op.AndAlso { a != 0 && b != 0 } else { a != 0 || b != 0 };
        return if value { 1 } else { 0 }, first && second;
    }
    // A const object of static storage, as C++ and extensions allow.
    if reads && (entry.op == Op.Global || entry.op == Op.Static || entry.op == Op.Member) && is_integer(u, entry.ty) {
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
    if entry.op == Op.Global { return u.symbols[entry.a].value, u.symbols[entry.a].value > 0; }
    if entry.op == Op.Static { return entry.value, true; }
    if entry.op == Op.Function {
        u.functions[entry.a].needed = true;
        return code::FUNCTION_BASE+entry.a, true;
    }
    if entry.op == Op.Dereference {
        let value, known = constant_value(u, entry.a, reads);
        return value, known;
    }
    if entry.op == Op.Member {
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
