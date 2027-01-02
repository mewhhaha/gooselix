// C++ calls: which function of a name fits the arguments, and operators
// that classes define.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;
import tree_sitter.cc.symbols;
import tree_sitter.cc.nodes;
import tree_sitter.cc.expression;
import tree_sitter.cc.declaration;
import tree_sitter.cc.classes;
import tree_sitter.cc.objects;
import tree_sitter.cc.templates;

// ---- conversions ---------------------------------------------------------

const IMPOSSIBLE = 1000;    // the cost of an argument that does not fit
const CONSTRUCTED = 20;     // of one that a constructor converts

fn is_null(u: const Unit&, node: i64) -> bool {
    var i = node;
    while op_of(u, i) == CAST_NODE { i = u.nodes[i].a; }
    is_number(u, i) && u.nodes[i].value == 0
}

fn pointer_cost(u: const Unit&, node: i64, from: i64, to: i64) -> i64 {
    if is_integer(u, from) { return if is_null(u, node) { 4 } else { IMPOSSIBLE }; }
    if !is_pointer(u, from) { return IMPOSSIBLE; }
    let a = base_of(u, from);
    let b = base_of(u, to);
    if same_type(u, a, b) { return 0; }
    if b == VOID || derives_from(u, a, b) || is_null(u, node) { return 3; }
    IMPOSSIBLE
}

// How far an argument is from a parameter's type.
recursive fn conversion_cost(u: Unit&, node: i64, to: i64) -> i64 {
    if op_of(u, node) == LIST_NODE { return if is_record(u, if is_reference(u, to) { base_of(u, to) } else { to }) { CONSTRUCTED } else { 6 }; }
    if is_reference(u, to) {
        let base = base_of(u, to);
        if same_type(u, type_of(u, node), base) { return 0; }
        return conversion_cost(u, node, base)+1;
    }
    let from = decayed(u, type_of(u, node));
    if same_type(u, from, to) { return 0; }
    if is_record(u, to) {
        if derives_from(u, from, to) { return 3; }
        return if converts(u, node, to) { CONSTRUCTED } else { IMPOSSIBLE };
    }
    if is_pointer(u, to) { return pointer_cost(u, node, from, to); }
    if !is_scalar(u, from) || !is_scalar(u, to) { return IMPOSSIBLE; }
    if is_pointer(u, from) { return if to == BOOL { 5 } else { IMPOSSIBLE }; }
    if promoted(u, from) == to || (from == F32 && to == F64) { 1 } else { 2 }
}

// Whether a constructor of the class takes the value.
recursive fn converts(u: Unit&, node: i64, ty: i64) -> bool {
    var i = find_method(u, ty, CONSTRUCTOR);
    while i >= 0 {
        let kind = u.types[u.functions[i].ty];
        let least = required(u, kind);
        if kind.count >= 2 && least <= 2 {
            let parameter: i64 = u.parameters[kind.first+PARAMETER];
            let target = if is_reference(u, parameter) { base_of(u, parameter) } else { parameter };
            if target != ty && conversion_cost(u, node, target) < CONSTRUCTED { return true; }
        }
        i = u.functions[i].overload;
    }
    false
}

// The number of parameters without a default.
fn required(u: const Unit&, kind: Type) -> i64 {
    var count: i64 = max(kind.count, 0);
    while count > 0 && u.parameters[kind.first+(count-1)*PARAMETER+2] >= 0 { count -= 1; }
    count
}

// ---- calls ---------------------------------------------------------------

fn is_method(u: const Unit&, function: i64) -> bool { u.functions[function].owner >= 0 && !u.functions[function].is_static }

// The cost of a call with the arguments above `mark`, -1 if their number
// does not fit.
recursive fn call_cost(u: Unit&, function: i64, mark: i64) -> i64 {
    let kind = u.types[u.functions[function].ty];
    let skipped = if is_method(u, function) { 1 } else { 0 };
    let count = u.arguments.len-mark+skipped;
    if kind.count >= 0 && (count < required(u, kind) || (count > kind.count && !kind.variadic)) { return -1; }
    var cost = 0;
    for i in skipped..min(count, max(kind.count, 0)) {
        let argument: i64 = u.arguments[mark+i-skipped];
        let parameter: i64 = u.parameters[kind.first+i*PARAMETER];
        cost += conversion_cost(u, argument, parameter);
    }
    if count > kind.count { cost += 10; }
    cost
}

// The function among the overloads of `first` that fits best.
recursive fn chosen(u: Unit&, first: i64, mark: i64) -> i64 {
    var best = -1;
    var least = -1;
    var i = first;
    while i >= 0 {
        let cost = call_cost(u, i, mark);
        if cost >= 0 && (best < 0 || cost < least) { best = i; least = cost; }
        i = u.functions[i].overload;
    }
    best
}

// Calls a function by name with the arguments above `mark`. `object` is
// the address for a method.
recursive fn overloaded_call(u: Unit&, first: i64, object: i64, mark: i64) -> i64 {
    let function = chosen(u, first, mark);
    if function < 0 { fail(u, "no function takes these arguments"); }
    if is_method(u, function) && object < 0 { fail(u, "method called without an object"); }
    demand(u, function);
    let ty: i64 = u.functions[function].ty;
    let callee = new_node(u, FUNCTION_NODE, ty, function);
    known_call(u, callee, ty, if is_method(u, function) { object } else { -1 }, mark)
}

fn link_argument(u: Unit&, first: i64&, last: i64&, node: i64) {
    // A node may be linked already where a default argument is reused.
    let value = if u.nodes[node].next >= 0 { new_node(u, COMMA, type_of(u, node), number(u, 0), node) } else { node };
    if last < 0 { first = value; } else { u.nodes[last].next = value as i32; }
    last = value;
}

recursive fn known_call(u: Unit&, callee: i64, ty: i64, object: i64, mark: i64) -> i64 {
    let kind = u.types[ty];
    let given = u.arguments.len-mark;
    var first = -1;
    var last = -1;
    var count = 0;
    if object >= 0 && kind.count == 0 { fail(u, "expected a method"); }
    if object >= 0 { link_argument(u, first, last, cast(u, object, u.parameters[kind.first])); count = 1; }
    for i in given {
        let node: i64 = u.arguments[mark+i];
        var value = 0;
        if count < kind.count { value = passed_value(u, node, u.parameters[kind.first+count*PARAMETER]); }
        else if kind.count < 0 || kind.variadic { value = default_promotion(u, decay(u, node)); }
        else { fail(u, "too many arguments"); }
        link_argument(u, first, last, value);
        count += 1;
    }
    while count < kind.count {
        let default: i64 = u.parameters[kind.first+count*PARAMETER+2];
        if default < 0 { fail(u, "too few arguments"); }
        let past = u.at;
        u.at = default;
        let node = argument_value(u);
        u.at = past;
        link_argument(u, first, last, passed_value(u, node, u.parameters[kind.first+count*PARAMETER]));
        count += 1;
    }
    u.arguments.pop_n(u.arguments.len-mark);
    finish_call(u, callee, ty, first, count)
}

// `callee(...)` past the opening parenthesis.
recursive fn object_call_expression(u: Unit&, callee: i64) -> i64 {
    let entry = u.nodes[callee];
    let mark = u.arguments.len;
    read_arguments(u, ')');
    if entry.op == METHOD_NODE {
        if entry.value == 0 { return overloaded_call(u, entry.b, entry.a, mark); }
        // A pointer to a method.
        let ty = base_of(u, type_of(u, entry.b));
        return known_call(u, dereference(u, entry.b), ty, entry.a, mark);
    }
    if entry.op == FUNCTION_NODE { return overloaded_call(u, entry.a, -1, mark); }
    if is_record(u, entry.ty) {
        let method = find_method(u, entry.ty, operator_word(u, CALL_OPERATOR));
        if method < 0 { fail(u, "expected a function"); }
        return overloaded_call(u, method, address_of(u, callee), mark);
    }
    var ty: i64 = entry.ty;
    if is_pointer(u, ty) { ty = base_of(u, ty); }
    if kind_of(u, ty) != FUNCTION { fail(u, "expected a function"); }
    known_call(u, callee, ty, -1, mark)
}

// ---- members -------------------------------------------------------------

// `object.name`, where the name can also be a method or a destructor.
recursive fn object_member(u: Unit&, object: i64) -> i64 {
    let ty = type_of(u, object);
    if accept(u, '~') {
        u.at += 1;
        expect(u, '(');
        expect(u, ')');
        return if needs_destruction(u, ty) { destruction(u, object) } else { cast(u, number(u, 0), VOID) };
    }
    var word: i64 = 0;
    if accept_name(u, KW_OPERATOR) { word = operator_name(u); } else { word = member_name(u); }
    if !is_record(u, ty) { fail(u, "expected a structure"); }
    if find_member(u, ty, word).member >= 0 { return select(u, object, word); }
    let method = find_method(u, ty, word);
    if method >= 0 { return new_node(u, METHOD_NODE, VOID, address_of(u, object), method); }
    let nested = find_nested(u, ty, word);
    if nested >= 0 { return nested_value(u, nested); }
    if word_text(u, word) == "emplace_back" { return emplaced(u, object); }
    u.at -= 1;
    fail(u, "no such member");
    0
}

// Constructs the element here and pushes it, which only differs in the
// number of moves.
recursive fn emplaced(u: Unit&, object: i64) -> i64 {
    let push = find_method(u, type_of(u, object), intern_name(u, "push_back"));
    if push < 0 { fail(u, "no such member"); }
    let element: i64 = u.parameters[u.types[u.functions[push].ty].first+PARAMETER];
    let mark = u.arguments.len;
    expect(u, '(');
    read_arguments(u, ')');
    let value = made(u, base_of(u, element), mark);
    u.arguments.push(value as i32);
    overloaded_call(u, push, address_of(u, object), mark)
}

fn nested_value(u: Unit&, index: i64) -> i64 {
    let nested = u.nested[index];
    match nested.kind {
        CONSTANT_SYMBOL => number(u, nested.value, nested.ty),
        GLOBAL_SYMBOL => new_node(u, STATIC, nested.ty, -1, -1, -1, nested.value),
        _ => { fail(u, "unexpected type name"); 0 },
    }
}

// The object behind `value->`.
recursive fn pointed_object(u: Unit&, value: i64) -> i64 {
    if !has_object(u, value) { return dereference(u, value); }
    dereference(u, unary_operator(u, ARROW, value))
}

// ---- operators -----------------------------------------------------------

const CALL_OPERATOR = 0x2928;
const INDEX_OPERATOR = 0x5d5b;

fn has_object(u: const Unit&, node: i64) -> bool { u.cplusplus && is_record(u, type_of(u, node)) }

// The name of the method for a punctuator, like `operator==`.
fn operator_word(u: Unit&, operator: i64) -> i64 {
    var name: u8[>..] = [];
    name.append("operator");
    var rest = operator;
    while rest != 0 { name.push((rest & 255) as u8); rest >>= 8; }
    let slot = find_word(u, name, name_hash(name));
    if u.word_slots[slot] >= 0 { return u.word_slots[slot]; }
    intern_name(u, name)
}

// Past `operator`: the characters up to the parameters.
fn operator_name(u: Unit&) -> i64 {
    let first = token(u);
    if first.kind != PUNCTUATION { fail(u, "conversion operators are not supported"); }
    u.at += 1;
    if first.word == '(' { expect(u, ')'); return operator_word(u, CALL_OPERATOR); }
    if first.word == '[' { expect(u, ']'); return operator_word(u, INDEX_OPERATOR); }
    operator_word(u, first.word)
}

fn free_operator(u: const Unit&, name: i64) -> i64 {
    let symbol = lookup(u, name);
    if symbol >= 0 && u.symbols[symbol].kind == FUNCTION_SYMBOL { u.symbols[symbol].value } else { -1 }
}

// Calls the operator that fits best, a method of `left` or a function.
// -1 if there is none.
recursive fn try_operator(u: Unit&, operator: i64, left: i64, right: i64) -> i64 {
    let name = operator_word(u, operator);
    let mark = u.arguments.len;
    let method = find_method(u, type_of(u, left), name);
    u.arguments.push(right as i32);
    let own = if method >= 0 { chosen(u, method, mark) } else { -1 };
    let own_cost = if own >= 0 { call_cost(u, own, mark) } else { IMPOSSIBLE };
    u.arguments.pop_n(1);
    let free = free_operator(u, name);
    if free >= 0 {
        u.arguments.push(left as i32);
        u.arguments.push(right as i32);
        let other = chosen(u, free, mark);
        if other >= 0 && call_cost(u, other, mark) < own_cost { return overloaded_call(u, free, -1, mark); }
        u.arguments.pop_n(2);
    }
    if own < 0 { return -1; }
    u.arguments.push(right as i32);
    overloaded_call(u, method, address_of(u, left), mark)
}

recursive fn object_operator(u: Unit&, operator: i64, left: i64, right: i64) -> i64 {
    let result = try_operator(u, operator, left, right);
    if result >= 0 { return result; }
    // The comparisons that follow from others.
    let derived = match operator {
        NOT_EQUAL => try_operator(u, EQUAL, left, right),
        '>' => try_operator(u, '<', right, left),
        LESS_EQUAL => try_operator(u, '<', right, left),
        GREATER_EQUAL => try_operator(u, '<', left, right),
        _ => -1,
    };
    if derived < 0 { fail(u, "no such operator"); }
    if operator == '>' { derived } else { not_of(u, derived) }
}

recursive fn unary_operator(u: Unit&, operator: i64, value: i64) -> i64 {
    let name = operator_word(u, operator);
    let mark = u.arguments.len;
    let method = find_method(u, type_of(u, value), name);
    if method >= 0 { return overloaded_call(u, method, address_of(u, value), mark); }
    let free = free_operator(u, name);
    if free < 0 { fail(u, "no such operator"); }
    u.arguments.push(value as i32);
    overloaded_call(u, free, -1, mark)
}

// The postfix form has an int that says nothing.
recursive fn postfix_operator(u: Unit&, operator: i64, value: i64) -> i64 {
    let mark = u.arguments.len;
    let method = find_method(u, type_of(u, value), operator_word(u, operator));
    if method < 0 { fail(u, "no such operator"); }
    let zero = number(u, 0);
    u.arguments.push(zero as i32);
    overloaded_call(u, method, address_of(u, value), mark)
}
