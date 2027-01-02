// Generates machine code from the syntax tree, see opcodes.goose.
//
// Scalar locals whose address is never taken live in registers. Above
// them, temporaries form a stack: a function here that returns a register
// leaves `top` past it if it is a temporary. Calls use the registers at
// `top` as the window of the callee. Small functions are generated in
// place of the call, so that arguments which are constants or registers
// need no code at all.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.types;
import tree_sitter.cc.nodes;
import tree_sitter.cc.places;
import tree_sitter.cc.calls;

const MAX_REGISTERS = 4000;

// ---- instructions --------------------------------------------------------

// `target` is a label here.
fn put(u: Unit&, operation: i64, a: i64, b: i64 = 0, c: i64 = 0, imm: i64 = 0, target: i64 = 0, size: i64 = 0) {
    u.code.push(code::Instruction { op: operation as u8, size: size as u8, a: a as u16, b: b as u16, c: c as u16,
                                    imm: imm as i32, target: target as i32 });
}

// With a constant as the second operand.
fn put_constant(u: Unit&, operation: i64, a: i64, b: i64, value: i64) { put(u, operation+code::IMMEDIATE, a, b, 0, value); }

// The number of a constant that needs more than 32 bits.
fn wide_constant(u: Unit&, value: i64) -> i64 {
    for known, i in u.constants { if known == value { return i; } }
    u.constants.push(value);
    u.constants.len-1
}

fn fits(value: i64, bits: i64) -> bool { value >= -(1 << (bits-1)) && value < 1 << (bits-1) }

fn grab(u: Unit&) -> i64 {
    let register = u.emit.top;
    if register >= MAX_REGISTERS { fail(u, "function is too large"); }
    u.emit.top += 1;
    register
}

// Where a result goes: the wanted register, or the first one free.
fn target_register(u: Unit&, wanted: i64) -> i64 { if wanted >= 0 { wanted } else { grab(u) } }

fn set_register(u: Unit&, register: i64, value: i64) {
    if fits(value, 32) { put(u, code::SET, register, 0, 0, value); return; }
    put(u, code::SET_WIDE, register, 0, 0, wide_constant(u, value));
}

fn move(u: Unit&, to: i64, from: i64) { if to != from { put(u, code::MOVE, to, from); } }

fn new_code_label(u: Unit&) -> i64 {
    u.label_at.push(-1);
    u.label_at.len-1
}

fn place_label(u: Unit&, label: i64) { u.label_at[label] = u.code.len; }

fn jump(u: Unit&, label: i64) { put(u, code::JUMP, 0, 0, 0, 0, label); }

fn put_jump(u: Unit&, operation: i64, a: i64, b: i64, label: i64) { put(u, operation, a, b, 0, 0, label); }

// Compares a register with a constant.
fn put_test(u: Unit&, operation: i64, a: i64, value: i64, label: i64) { put(u, operation, a, 0, 0, value, label); }

fn body_label(u: const Unit&, label: i64) -> i64 { u.emit.first_label+label }

// ---- constants -----------------------------------------------------------

// Whether a type is a pointer to the TSLexer, of which there is one.
fn is_lexer(u: const Unit&, ty: i64) -> bool { is_pointer(u, ty) && u.types[base_of(u, ty)].word == KW_TS_LEXER }

recursive fn known_value(u: const Unit&, node: i64) -> i64, bool {
    let entry = u.nodes[node];
    match entry.op {
        Number => { return entry.value, true; },
        Local => {
            if is_lexer(u, entry.ty) { return code::LEXER_BASE, true; }
            match u.homes[entry.a] { Constant home => { return home.value, true; }, _ => {} }
        },
        Cast => {
            let value, known = known_value(u, entry.a);
            let integers = is_integer(u, entry.ty) || is_pointer(u, entry.ty);
            return wrapped(kind_of(u, entry.ty), value), known && integers && !is_float_kind(kind_of(u, type_of(u, entry.a)));
        },
        Not => {
            let value, known = known_value(u, entry.a);
            return if value == 0 { 1 } else { 0 }, known;
        },
        Address => {
            let target = u.nodes[entry.a];
            if target.op == Op.Static { return target.value, true; }
            if target.op == Op.Global && u.symbols[target.a].value > 0 { return u.symbols[target.a].value, true; }
        },
        _ => {},
    }
    return 0, false;
}

// ---- values --------------------------------------------------------------

fn is_float(u: const Unit&, node: i64) -> bool { is_float_kind(kind_of(u, type_of(u, node))) }

fn is_aggregate(u: const Unit&, ty: i64) -> bool { kind_of(u, ty) == RECORD || kind_of(u, ty) == ARRAY }

// The register that holds a value. Aggregates are represented by their
// address.
recursive fn value(u: Unit&, node: i64, wanted: i64 = -1) -> i64 {
    let entry = u.nodes[node];
    if entry.op == Op.Number || entry.op == Op.Float {
        let d = target_register(u, wanted);
        set_register(u, d, entry.value);
        return d;
    }
    if is_aggregate(u, entry.ty) { return into(u, aggregate(u, node), wanted); }
    let known, constant = known_value(u, node);
    if constant {
        let d = target_register(u, wanted);
        set_register(u, d, known);
        return d;
    }
    match entry.op {
        Local, Global, Static, Dereference, Member => load(u, node, wanted),
        Function, Address => address_value(u, entry.a, node, wanted),
        Cast => conversion(u, entry, wanted),
        Negate, Complement => unary_value(u, entry, wanted),
        Comma => { effect(u, entry.a); value(u, entry.b, wanted) },
        Assign => assignment_value(u, entry, wanted, true),
        Update => update_value(u, entry, wanted, true),
        Old => into(u, u.emit.old, wanted),
        Call => call_value(u, node, wanted),
        Conditional => conditional_value(u, entry, wanted),
        Not, AndAlso, OrElse => truth_value(u, node, wanted),
        Statements => statements_value(u, entry.a, wanted),
        VariableArguments => variable_arguments(u, wanted),
        _ => {
            let sums = entry.op == Op.Add && size_of(u, entry.ty) == 8 && !is_float(u, node);
            let element = if sums { element_address(u, node, wanted) } else { -1 };
            if element >= 0 { element } else { operation_value(u, entry, wanted) }
        },
    }
}

fn into(u: Unit&, register: i64, wanted: i64) -> i64 {
    if wanted < 0 { return register; }
    move(u, wanted, register);
    wanted
}

recursive fn address_value(u: Unit&, target: i64, node: i64, wanted: i64) -> i64 {
    let function = if op_of(u, node) == Op.Function { target } else if op_of(u, target) == Op.Function { u.nodes[target].a } else { -1 };
    if function >= 0 {
        let d = target_register(u, wanted);
        set_register(u, d, function_address(u, function));
        return d;
    }
    let element = element_address(u, target, wanted);
    if element >= 0 { return element; }
    let mark = u.emit.top;
    let at = place(u, target);
    if at.register >= 0 && at.offset == 0 { return into(u, at.register, wanted); }
    u.emit.top = mark;
    let d = target_register(u, wanted);
    if at.register < 0 { set_register(u, d, at.offset); }
    else { put_constant(u, code::ADD, d, at.register, at.offset); }
    d
}

// A register can keep its bits if the new type has every value of the old.
fn contains_kind(to: i64, from: i64) -> bool {
    if to >= I64 { return true; }
    if from >= I64 { return false; }
    if to == from || from == BOOL { return true; }
    if is_unsigned_kind(from) { return to > from; }
    !is_unsigned_kind(to) && to > from
}

fn extension(kind: i64) -> i64 {
    match kind {
        I8 => code::SIGN_8, I16 => code::SIGN_16, I32 => code::SIGN_32,
        U8 => code::ZERO_8, U16 => code::ZERO_16, _ => code::ZERO_32,
    }
}

recursive fn conversion(u: Unit&, entry: Node, wanted: i64) -> i64 {
    let to = kind_of(u, entry.ty);
    let from = kind_of(u, type_of(u, entry.a));
    if to == VOID { effect(u, entry.a); return target_register(u, wanted); }
    let mark = u.emit.top;
    if is_float_kind(to) || is_float_kind(from) {
        if to == F64 && from == F32 { return value(u, entry.a, wanted); }
        let source = value(u, entry.a);
        u.emit.top = mark;
        let d = target_register(u, wanted);
        if is_float_kind(to) {
            if !is_float_kind(from) { put(u, if from == U64 { code::FLOAT_OF_U } else { code::FLOAT_OF_S }, d, source); }
            if to == F32 { put(u, code::FLOAT_ROUND, d, if is_float_kind(from) { source } else { d }); }
            return d;
        }
        put(u, if to == U64 { code::FLOAT_TO_U } else { code::FLOAT_TO_S }, d, source);
        if to < I64 { put(u, extension(to), d, d); }
        return d;
    }
    if contains_kind(to, from) { return value(u, entry.a, wanted); }
    let source = value(u, entry.a);
    u.emit.top = mark;
    let d = target_register(u, wanted);
    put(u, extension(to), d, source);
    d
}

// Variant of an operation that wraps to 32 bits.
fn sized(operation: i64, kind: i64) -> i64 {
    if kind == I32 { operation+1 } else if kind == U32 { operation+2 } else { operation }
}

recursive fn unary_value(u: Unit&, entry: Node, wanted: i64) -> i64 {
    let mark = u.emit.top;
    let source = value(u, entry.a);
    u.emit.top = mark;
    let d = target_register(u, wanted);
    let kind = kind_of(u, entry.ty);
    if is_float_kind(kind) {
        // Only the sign bit differs, also for zeros.
        let sign = grab(u);
        set_register(u, sign, -0x7fffffffffffffff-1);
        put(u, code::XOR, d, source, sign);
        u.emit.top = max(mark, d+1);
        return d;
    }
    put_constant(u, sized(code::SUB, kind), d, source, if entry.op == Op.Negate { 0 } else { -1 });
    d
}

fn machine_operation(op: Op, kind: i64) -> i64 {
    let unsigned = is_unsigned_kind(kind);
    match op {
        Add => sized(code::ADD, kind), Sub => sized(code::SUB, kind), Mul => sized(code::MUL, kind),
        ShiftLeft => sized(code::SHL, kind), ShiftRight => if unsigned { code::SHR_U } else { code::SHR_S },
        Div => if unsigned { code::DIV_U } else { code::DIV_S },
        Mod => if unsigned { code::MOD_U } else { code::MOD_S },
        BitAnd => code::AND, BitOr => code::OR, BitXor => code::XOR, Equal => code::EQ, Different => code::NE,
        Less => if unsigned { code::LT_U } else { code::LT_S }, _ => if unsigned { code::LE_U } else { code::LE_S },
    }
}

recursive fn operation_value(u: Unit&, entry: Node, wanted: i64) -> i64 {
    let kind = kind_of(u, type_of(u, entry.a));
    if is_float_kind(kind) { return float_operation(u, entry, kind, wanted); }
    var left = entry.a;
    var right = entry.b;
    var operation = machine_operation(entry.op, kind);
    let commutes = match entry.op { Add, Mul, BitAnd, BitOr, BitXor, Equal, Different => true, _ => false };
    let _, fixed = known_value(u, left);
    if fixed && commutes { left = entry.b; right = entry.a; }
    var constant, immediate = known_value(u, right);
    if immediate && entry.op == Op.Sub { operation = sized(code::ADD, kind); constant = 0-constant; }
    let mark = u.emit.top;
    let a = value(u, left);
    if immediate && fits(constant, 32) {
        u.emit.top = mark;
        // Constant offsets can turn out to be zero.
        if constant == 0 && (entry.op == Op.Add || entry.op == Op.Sub) { u.emit.top = max(mark, a+1); return into(u, a, wanted); }
        let d = target_register(u, wanted);
        put_constant(u, operation, d, a, constant);
        return narrowed_quotient(u, entry.op, kind, d);
    }
    if immediate && entry.op == Op.Sub { operation = sized(code::SUB, kind); }
    let b = value(u, right);
    u.emit.top = mark;
    let d = target_register(u, wanted);
    put(u, operation, d, a, b);
    narrowed_quotient(u, entry.op, kind, d)
}

// Only the least int divided by -1 leaves the range.
fn narrowed_quotient(u: Unit&, op: Op, kind: i64, register: i64) -> i64 {
    if op == Op.Div && kind == I32 { put(u, code::SIGN_32, register, register); }
    register
}

recursive fn float_operation(u: Unit&, entry: Node, kind: i64, wanted: i64) -> i64 {
    let mark = u.emit.top;
    let a = value(u, entry.a);
    let b = value(u, entry.b);
    u.emit.top = mark;
    let d = target_register(u, wanted);
    let operation = match entry.op {
        Add => code::FLOAT_ADD, Sub => code::FLOAT_SUB, Mul => code::FLOAT_MUL, Div => code::FLOAT_DIV,
        Equal, Different => code::FLOAT_EQ, Less => code::FLOAT_LT, _ => code::FLOAT_LE,
    };
    put(u, operation, d, a, b);
    if entry.op == Op.Different { put_constant(u, code::XOR, d, d, 1); }
    if !is_comparison(entry.op) && kind == F32 { put(u, code::FLOAT_ROUND, d, d); }
    d
}

recursive fn truth_value(u: Unit&, node: i64, wanted: i64) -> i64 {
    let d = target_register(u, wanted);
    let no = new_code_label(u);
    let end = new_code_label(u);
    branch(u, node, no, false);
    set_register(u, d, 1);
    jump(u, end);
    place_label(u, no);
    set_register(u, d, 0);
    place_label(u, end);
    d
}

recursive fn conditional_value(u: Unit&, entry: Node, wanted: i64) -> i64 {
    let test, known = known_value(u, entry.a);
    if known { return value(u, if test != 0 { entry.b } else { entry.c }, wanted); }
    let d = target_register(u, wanted);
    let mark = u.emit.top;
    let no = new_code_label(u);
    let end = new_code_label(u);
    branch(u, entry.a, no, false);
    let _ = value(u, entry.b, d);
    u.emit.top = mark;
    jump(u, end);
    place_label(u, no);
    let _ = value(u, entry.c, d);
    u.emit.top = mark;
    place_label(u, end);
    d
}

recursive fn statements_value(u: Unit&, list: i64, wanted: i64) -> i64 {
    let d = target_register(u, wanted);
    let mark = u.emit.top;
    let first = u.cleanups.len;
    var i = u.nodes[list].a;
    while i >= 0 {
        let next = u.nodes[i].next;
        if next < 0 && op_of(u, i) == Op.Expression { let _ = value(u, u.nodes[i].a, d); }
        else { statement_code(u, i); }
        u.emit.top = mark;
        i = next;
    }
    clean_up(u, first);
    u.cleanups.pop_n(u.cleanups.len-first);
    d
}

// ---- effects -------------------------------------------------------------

// Generates an expression whose value nobody needs.
recursive fn effect(u: Unit&, node: i64) {
    let entry = u.nodes[node];
    let mark = u.emit.top;
    match entry.op {
        Number, Float, Function, Local, Global, Static, Old, VariableArguments => {},
        Address, Cast, Negate, Complement, Not, Dereference, Member => { effect(u, entry.a); },
        Comma => { effect(u, entry.a); effect(u, entry.b); },
        Assign => { let _ = assignment_value(u, entry, -1, false); },
        Update => { let _ = update_value(u, entry, -1, false); },
        Conditional => { choose(u, entry.a, entry.b, entry.c) { side => effect(u, side); }; },
        AndAlso, OrElse => {
            let end = new_code_label(u);
            branch(u, entry.a, end, entry.op == Op.OrElse);
            effect(u, entry.b);
            place_label(u, end);
        },
        Statements => { statement_code(u, entry.a); },
        Call => { let _ = call_value(u, node, -1); },
        _ => { effect(u, entry.a); effect(u, entry.b); },
    }
    u.emit.top = mark;
}

// if (test) F(yes) else F(no), where either may be missing.
recursive fn choose<F>(u: Unit&, test: i64, yes: i64, no: i64) {
    let value, known = known_value(u, test);
    // A label makes the other side reachable all the same.
    if known && u.functions[u.emit.body].label_total == 0 {
        let side = if value != 0 { yes } else { no };
        if side >= 0 { F(side); }
        return;
    }
    let otherwise = new_code_label(u);
    branch(u, test, otherwise, false);
    F(yes);
    if no >= 0 {
        let end = new_code_label(u);
        jump(u, end);
        place_label(u, otherwise);
        F(no);
        place_label(u, end);
    } else { place_label(u, otherwise); }
}

// ---- conditions ----------------------------------------------------------

// Jumps if the truth of a node is `sense` and goes on otherwise.
recursive fn branch(u: Unit&, node: i64, label: i64, sense: bool) {
    let known, constant = known_value(u, node);
    if constant {
        if (known != 0) == sense { jump(u, label); }
        return;
    }
    let entry = u.nodes[node];
    let mark = u.emit.top;
    if entry.op == Op.Not { branch(u, entry.a, label, !sense); }
    else if entry.op == Op.AndAlso || entry.op == Op.OrElse {
        // The operand that decides alone has the truth `alone`.
        let alone = entry.op == Op.OrElse;
        if sense == alone {
            branch(u, entry.a, label, sense);
            branch(u, entry.b, label, sense);
        } else {
            let end = new_code_label(u);
            branch(u, entry.a, end, alone);
            branch(u, entry.b, label, sense);
            place_label(u, end);
        }
    }
    else if entry.op == Op.Comma { effect(u, entry.a); branch(u, entry.b, label, sense); }
    else if is_comparison(entry.op) && !is_float(u, entry.a) { compare(u, entry, label, sense); }
    else if entry.op == Op.Cast && !is_float(u, node) && !is_float(u, entry.a) &&
            contains_kind(kind_of(u, entry.ty), kind_of(u, type_of(u, entry.a))) { branch(u, entry.a, label, sense); }
    else if !(entry.op == Op.Call && branch_on_call(u, node, label, sense)) {
        put_test(u, if sense { code::JUMP_NE_I } else { code::JUMP_EQ_I }, value(u, node), 0, label);
    }
    u.emit.top = mark;
}

recursive fn compare(u: Unit&, entry: Node, label: i64, sense: bool) {
    let unsigned = is_unsigned_kind(kind_of(u, type_of(u, entry.a)));
    let least, on_left = known_value(u, entry.a);
    let most, on_right = known_value(u, entry.b);
    if entry.op == Op.Equal || entry.op == Op.Different {
        let equal = sense == (entry.op == Op.Equal);
        let constant = if on_left { least } else { most };
        let other = if on_left { entry.b } else { entry.a };
        if (on_left || on_right) && constant == 0 { branch(u, other, label, !equal); return; }
        if (on_left || on_right) && fits(constant, 32) {
            put_test(u, if equal { code::JUMP_EQ_I } else { code::JUMP_NE_I }, value(u, other), constant, label);
            return;
        }
        let a = value(u, entry.a);
        let b = value(u, entry.b);
        put_jump(u, if equal { code::JUMP_EQ } else { code::JUMP_NE }, a, b, label);
        return;
    }
    // not a < b is b <= a.
    let strict = (entry.op == Op.Less) == sense;
    let shift = if unsigned { code::JUMP_LT_U-code::JUMP_LT_S } else { 0 };
    // Against a constant there are only a < k and a >= k. An unsigned one
    // has no sign in 32 bits.
    if on_right && is_test_constant(unsigned, most) {
        let bound = if entry.op == Op.LessEqual { most+1 } else { most };
        put_test(u, shift+(if sense { code::JUMP_LT_S_I } else { code::JUMP_GE_S_I }), value(u, entry.a), bound, label);
        return;
    }
    if on_left && is_test_constant(unsigned, least) {
        let bound = if entry.op == Op.Less { least+1 } else { least };
        put_test(u, shift+(if sense { code::JUMP_GE_S_I } else { code::JUMP_LT_S_I }), value(u, entry.b), bound, label);
        return;
    }
    let a = value(u, entry.a);
    let b = value(u, entry.b);
    let operation = (if strict { code::JUMP_LT_S } else { code::JUMP_LE_S })+shift;
    if sense { put_jump(u, operation, a, b, label); } else { put_jump(u, operation, b, a, label); }
}

fn is_test_constant(unsigned: bool, value: i64) -> bool { value < 0x7fffffff && (value >= 0 || (!unsigned && fits(value, 32))) }

// ---- statements ----------------------------------------------------------

recursive fn statement_code(u: Unit&, node: i64) {
    let entry = u.nodes[node];
    let mark = u.emit.top;
    let frame = u.emit.frame;
    match entry.op {
        Block => {
            let first = u.cleanups.len;
            var i = entry.a;
            while i >= 0 { statement_code(u, i); i = u.nodes[i].next; }
            clean_up(u, first);
            u.cleanups.pop_n(u.cleanups.len-first);
        },
        Cleanup => { u.cleanups.push(Cleanup { node: entry.a, flag: entry.b }); },
        Expression => { effect(u, entry.a); },
        If => { choose(u, entry.a, entry.b, entry.c) { side => statement_code(u, side); }; },
        Loop => { loop_code(u, entry.a, entry.b, entry.c, true); },
        Do => { loop_code(u, entry.a, entry.b, -1, false); },
        Switch => { switch_code(u, entry); },
        Break => { clean_up(u, u.emit.loop_cleanup); jump(u, u.emit.break_label); },
        Continue => { clean_up(u, u.emit.continue_cleanup); jump(u, u.emit.continue_label); },
        Return => { return_code(u, entry.a); },
        Goto => { clean_up(u, u.emit.first_cleanup+u.label_living[entry.a]); jump(u, body_label(u, entry.a)); },
        Label => { place_label(u, body_label(u, entry.a)); },
        Zero => { clear_place(u, entry.a); },
        _ => {},
    }
    u.emit.top = mark;
    u.emit.frame = frame;
}

// Runs the cleanups above `first`, the latest one first.
recursive fn clean_up(u: Unit&, first: i64) {
    var i = u.cleanups.len;
    while i > first {
        i -= 1;
        let entry = u.cleanups[i];
        if entry.flag < 0 { effect(u, entry.node); continue; }
        let mark = u.emit.top;
        let skip = new_code_label(u);
        let flag = place(u, new_node(u, Op.Local, BOOL, entry.flag));
        put_test(u, code::JUMP_EQ_I, load_place(u, flag, BOOL, -1), 0, skip);
        u.emit.top = mark;
        effect(u, entry.node);
        place_label(u, skip);
    }
}

// Whether an expression has neither effects nor calls of functions in the
// scanner.
recursive fn is_short(u: const Unit&, node: i64) -> bool {
    let entry = u.nodes[node];
    match entry.op {
        Number, Float, Function, Local, Global, Static => true,
        Address, Cast, Negate, Complement, Not, Dereference, Member => is_short(u, entry.a),
        Call => {
            let callee = u.nodes[entry.a];
            callee.op == Op.Function && u.functions[callee.a].body < 0 &&
                native_index(function_name(u, callee.a)) >= code::TOLOWER && is_short(u, entry.b)
        },
        _ => (entry.op == Op.AndAlso || entry.op == Op.OrElse || is_arithmetic(entry.op) || is_comparison(entry.op)) &&
            is_short(u, entry.a) && is_short(u, entry.b),
    }
}

recursive fn loop_code(u: Unit&, test: i64, body: i64, step: i64, tests_first: bool) {
    let break_label = u.emit.break_label;
    let continue_label = u.emit.continue_label;
    let loop_cleanup = u.emit.loop_cleanup;
    let continue_cleanup = u.emit.continue_cleanup;
    u.emit.loop_cleanup = u.cleanups.len;
    u.emit.continue_cleanup = u.cleanups.len;
    let top = new_code_label(u);
    let end = new_code_label(u);
    let again = new_code_label(u);
    u.emit.break_label = end;
    u.emit.continue_label = again;
    // A test that is short enough to be there twice saves a jump each time.
    let twice = tests_first && test >= 0 && is_short(u, test);
    if twice { branch(u, test, end, false); }
    place_label(u, top);
    if tests_first && test >= 0 && !twice { branch(u, test, end, false); }
    statement_code(u, body);
    place_label(u, again);
    if step >= 0 { statement_code(u, step); }
    if tests_first && !twice { jump(u, top); } else { branch(u, test, top, true); }
    place_label(u, end);
    u.emit.break_label = break_label;
    u.emit.continue_label = continue_label;
    u.emit.loop_cleanup = loop_cleanup;
    u.emit.continue_cleanup = continue_cleanup;
}

recursive fn switch_code(u: Unit&, entry: Node) {
    let break_label = u.emit.break_label;
    let loop_cleanup = u.emit.loop_cleanup;
    let end = new_code_label(u);
    u.emit.break_label = end;
    u.emit.loop_cleanup = u.cleanups.len;
    let otherwise = if entry.value >= 0 { body_label(u, entry.value) } else { end };
    let first = u.cases.len;
    var i = entry.c;
    while i >= 0 {
        let case_node = u.nodes[i];
        u.cases.push(Case { low: case_node.value, high: u.nodes[case_node.b].value, label: body_label(u, case_node.a) });
        i = case_node.c;
    }
    sort(u.cases[first..]) { a, b => a.low < b.low };
    let register = value(u, entry.a);
    let unsigned = is_unsigned_kind(kind_of(u, type_of(u, entry.a)));
    dispatch(u, register, unsigned, first, u.cases.len, otherwise);
    u.cases.pop_n(u.cases.len-first);
    if entry.b >= 0 { statement_code(u, entry.b); }
    place_label(u, end);
    u.emit.break_label = break_label;
    u.emit.loop_cleanup = loop_cleanup;
}

// Jumps to the case of a value: by table where the cases are dense, else
// by comparisons.
recursive fn dispatch(u: Unit&, register: i64, unsigned: bool, first: i64, past: i64, otherwise: i64) {
    let count = past-first;
    if count == 0 { jump(u, otherwise); return; }
    let low = u.cases[first].low;
    let range = u.cases[past-1].high-low+1;
    if count >= 4 && range > 0 && range <= count*4+16 && range < 1 << 16 && fits(low, 32) {
        put(u, code::SWITCH, register, range, 0, low, u.tables.len);
        var next = low;
        for i in first..past {
            let entry = u.cases[i];
            while next < entry.low { u.tables.push(otherwise); next += 1; }
            while next <= entry.high { u.tables.push(entry.label); next += 1; }
        }
        u.tables.push(otherwise);
        return;
    }
    if count <= 3 {
        for i in first..past {
            let entry = u.cases[i];
            if entry.low == entry.high { case_jump(u, register, code::JUMP_EQ, entry.low, entry.label); continue; }
            let next = new_code_label(u);
            let shift = if unsigned { code::JUMP_LT_U-code::JUMP_LT_S } else { 0 };
            case_jump(u, register, code::JUMP_LT_S+shift, entry.low, next);
            case_jump(u, register, code::JUMP_LE_S+shift, entry.high, entry.label);
            place_label(u, next);
        }
        jump(u, otherwise);
        return;
    }
    let middle = first+count/2;
    let lower = new_code_label(u);
    case_jump(u, register, if unsigned { code::JUMP_LT_U } else { code::JUMP_LT_S }, u.cases[middle].low, lower);
    dispatch(u, register, unsigned, middle, past, otherwise);
    place_label(u, lower);
    dispatch(u, register, unsigned, first, middle, otherwise);
}

// Jumps if the register is equal to a constant, less, or not greater.
fn case_jump(u: Unit&, register: i64, operation: i64, constant: i64, label: i64) {
    let unsigned = operation == code::JUMP_LT_U || operation == code::JUMP_LE_U;
    if (operation == code::JUMP_EQ && fits(constant, 32)) || (operation != code::JUMP_EQ && is_test_constant(unsigned, constant)) {
        let test = if operation == code::JUMP_EQ { code::JUMP_EQ_I } else if unsigned { code::JUMP_LT_U_I } else { code::JUMP_LT_S_I };
        let or_equal = operation == code::JUMP_LE_S || operation == code::JUMP_LE_U;
        put_test(u, test, register, if or_equal { constant+1 } else { constant }, label);
        return;
    }
    let mark = u.emit.top;
    let other = grab(u);
    set_register(u, other, constant);
    put_jump(u, operation, register, other, label);
    u.emit.top = mark;
}

recursive fn return_code(u: Unit&, node: i64) {
    let inlined = u.emit.return_label >= 0;
    if node >= 0 && is_record(u, type_of(u, node)) {
        let to = home_place(u, u.emit.result_home).register;
        aggregate_at(u, node, to, true);
        clean_up(u, u.emit.first_cleanup);
        if !inlined { put(u, code::RETURN, to); }
    } else if node < 0 || kind_of(u, type_of(u, node)) == VOID {
        if node >= 0 { effect(u, node); }
        clean_up(u, u.emit.first_cleanup);
        if !inlined { put(u, code::RETURN, 0); }
    } else {
        let result = value(u, node, if inlined { u.emit.result } else { -1 });
        clean_up(u, u.emit.first_cleanup);
        if !inlined { put(u, code::RETURN, result); }
    }
    if inlined { jump(u, u.emit.return_label); }
}
