// Expressions that only C++ has: names of members, casts, new and delete.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;
import tree_sitter.cc.symbols;
import tree_sitter.cc.nodes;
import tree_sitter.cc.expression;
import tree_sitter.cc.declaration;
import tree_sitter.cc.statement;
import tree_sitter.cc.classes;
import tree_sitter.cc.objects;
import tree_sitter.cc.overloads;
import tree_sitter.cc.templates;

// ---- names ---------------------------------------------------------------

// The value of a name with a meaning in C++ only, or -1.
recursive fn object_value(u: Unit&, name: Token) -> i64 {
    match name.word {
        KW_THIS => { return address_of(u, this_object(u)); },
        KW_TRUE => { return number(u, 1, BOOL); },
        KW_FALSE => { return number(u, 0, BOOL); },
        KW_NULLPTR => { return number(u, 0, pointer_to(u, VOID)); },
        KW_STATIC_CAST, KW_CONST_CAST, KW_REINTERPRET_CAST => { return named_cast(u); },
        KW_NEW => { return new_object(u); },
        KW_DELETE => { return deleted_object(u); },
        KW_THROW => { return thrown(u); },
        _ => {},
    }
    if is_type_word(u, name.word) {
        u.at -= 1;
        return typed_value(u, specifiers(u).ty);
    }
    let index = lookup_token(u, name);
    if index < 0 { return -1; }
    let symbol = u.symbols[index];
    match symbol.kind {
        FIELD_SYMBOL => select(u, this_object(u), name.word),
        METHOD_SYMBOL => method_value(u, symbol.value),
        TYPE_SYMBOL => qualified_value(u),
        TEMPLATE_SYMBOL => if u.templates[symbol.value].function { template_call(u, symbol.value) } else { qualified_value(u) },
        _ => -1,
    }
}

// A method named without its object.
fn method_value(u: Unit&, function: i64) -> i64 {
    if u.functions[function].is_static {
        demand(u, function);
        return new_node(u, FUNCTION_NODE, u.functions[function].ty, function);
    }
    new_node(u, METHOD_NODE, VOID, address_of(u, this_object(u)), function)
}

// At a type: T::name, T(x) or T{x}. An enumeration has its constants in a
// class of their own.
recursive fn qualified_value(u: Unit&) -> i64 {
    u.at -= 1;
    let ty = named_type(u);
    let enumeration = u.enumeration;
    if !at(u, SCOPE) { return typed_value(u, ty); }
    u.at += 1;
    let word = member_name(u);
    if enumeration >= 0 {
        var i: i64 = u.classes[enumeration].first_nested;
        while i >= 0 && u.nested[i].word != word { i = u.nested[i].next; }
        if i < 0 { u.at -= 1; fail(u, "no such constant"); }
        return nested_value(u, i);
    }
    let nested = find_nested(u, ty, word);
    if nested >= 0 { return nested_value(u, nested); }
    let method = find_method(u, ty, word);
    if method < 0 { u.at -= 1; fail(u, "no such member"); }
    method_value(u, method)
}

// ---- pointers to methods -------------------------------------------------

fn at_method_name(u: const Unit&) -> bool { is_punctuator(ahead(u, 1), SCOPE) && starts_type(u, token(u)) }

// `&Class::name`, past the ampersand.
recursive fn method_address(u: Unit&) -> i64 {
    let ty = named_type(u);
    expect(u, SCOPE);
    let word = member_name(u);
    let function = find_method(u, ty, word);
    if function < 0 {
        let nested = find_nested(u, ty, word);
        if nested < 0 { u.at -= 1; fail(u, "no such member"); }
        return address_of(u, nested_value(u, nested));
    }
    demand(u, function);
    address_of(u, new_node(u, FUNCTION_NODE, u.functions[function].ty, function))
}

// `object.*pointer`, past the star.
recursive fn method_pointer(u: Unit&, object: i64) -> i64 {
    let pointer = decay(u, unary(u));
    let ty = type_of(u, pointer);
    if !is_pointer(u, ty) || kind_of(u, base_of(u, ty)) != FUNCTION { fail(u, "expected a pointer to a method"); }
    new_node(u, METHOD_NODE, VOID, address_of(u, object), pointer, -1, 1)
}

// ---- casts ---------------------------------------------------------------

recursive fn named_cast(u: Unit&) -> i64 {
    expect(u, '<');
    let ty = type_name_here(u);
    if !accept_angle(u) { fail(u, "expected `>`"); }
    expect(u, '(');
    let value = expression(u);
    expect(u, ')');
    if is_reference(u, ty) { return dereference(u, cast(u, address_of(u, value), pointer_to(u, base_of(u, ty)))); }
    cast_object(u, value, ty)
}

recursive fn cast_object(u: Unit&, value: i64, ty: i64) -> i64 {
    if class_index(u, ty) < 0 { return cast(u, decay(u, value), ty); }
    let mark = u.arguments.len;
    u.arguments.push(value as i32);
    made(u, ty, mark)
}

// `T(...)` or `T{...}`, past the type.
recursive fn typed_value(u: Unit&, ty: i64) -> i64 {
    if at(u, '{') { return listed_value(u, argument_value(u), ty); }
    expect(u, '(');
    let mark = u.arguments.len;
    read_arguments(u, ')');
    if class_index(u, ty) >= 0 || !is_scalar(u, ty) { return made(u, ty, mark); }
    let value = only_argument(u, mark, ty);
    cast(u, decay(u, value), ty)
}

// ---- choices -------------------------------------------------------------

// `test ? yes : no` where one of them is an object.
recursive fn object_choice(u: Unit&, test: i64, yes: i64, no: i64) -> i64 {
    let x = type_of(u, yes);
    let y = type_of(u, no);
    if x == y { return conditional(u, test, yes, no); }
    u.choices += 1;
    let ty = if has_object(u, yes) { x } else { y };
    let a = if x == ty { yes } else { passed_value(u, yes, ty) };
    let b = if y == ty { no } else { passed_value(u, no, ty) };
    u.choices -= 1;
    conditional(u, test, a, b)
}

// ---- memory --------------------------------------------------------------

// A call of a native function, whether or not its header is included.
fn native(u: Unit&, name: const u8[:], result: i64, first: i64 = -1, second: i64 = -1) -> i64 {
    let count = if first < 0 { 0 } else if second < 0 { 1 } else { 2 };
    let ty = new_type(u, Type { kind: FUNCTION, size: 1, base: result as i32, count: count as i32, .. });
    let word = intern_name(u, name);
    u.functions.push(Function { word: word, ty: ty as i32, .. });
    let callee = new_node(u, FUNCTION_NODE, ty, u.functions.len-1);
    if second >= 0 { u.nodes[first].next = second as i32; }
    new_node(u, CALL, result, callee, first, -1, count)
}

// Keeps a pointer in a local, so that using it twice evaluates it once.
fn kept_pointer(u: Unit&, value: i64, list: Target&) -> i64 {
    let ty = type_of(u, value);
    let place = new_node(u, LOCAL, ty, new_local(u, ty));
    add_statement(u, list, wrap_expression(u, assign(u, place, value)));
    place
}

// `new T(...)`, `new T[n]` or `new (address) T(...)`, past `new`.
recursive fn new_object(u: Unit&) -> i64 {
    var address = -1;
    if accept(u, '(') { address = decay(u, expression(u)); expect(u, ')'); }
    var ty = specifiers(u).ty;
    while accept(u, '*') { ty = pointer_to(u, ty); }
    var list = list_block(u);
    let size = number(u, size_of(u, ty), U64);
    if accept(u, '[') {
        let count = cast(u, decay(u, expression(u)), U64);
        expect(u, ']');
        if accept(u, '(') { expect(u, ')'); }
        if needs_construction(u, ty) || address >= 0 { fail(u, "arrays of objects need a container"); }
        return cast(u, native(u, "calloc", pointer_to(u, VOID), count, size), pointer_to(u, ty));
    }
    if address < 0 { address = native(u, "malloc", pointer_to(u, VOID), size); }
    let pointer = kept_pointer(u, cast(u, address, pointer_to(u, ty)), list);
    let object = dereference(u, pointer);
    if at(u, '(') || at(u, '{') { let make = initialized(u, object); add_statement(u, list, make); }
    else if needs_construction(u, ty) { add_statement(u, list, default_object(u, object)); }
    new_node(u, COMMA, type_of(u, pointer), new_node(u, STATEMENTS, VOID, list.compound), pointer)
}

// `delete pointer` or `delete[] pointer`, past `delete`.
recursive fn deleted_object(u: Unit&) -> i64 {
    let is_array = accept(u, '[');
    if is_array { expect(u, ']'); }
    let value = decay(u, unary(u));
    if !is_pointer(u, type_of(u, value)) { fail(u, "expected a pointer"); }
    let ty = base_of(u, type_of(u, value));
    var list = list_block(u);
    let pointer = kept_pointer(u, value, list);
    if needs_destruction(u, ty) {
        if is_array { fail(u, "arrays of objects need a container"); }
        let end = wrap_expression(u, destruction(u, dereference(u, pointer)));
        add_statement(u, list, new_node(u, IF, VOID, pointer, end));
    }
    let free = native(u, "free", VOID, cast(u, pointer, pointer_to(u, VOID)));
    add_statement(u, list, wrap_expression(u, free));
    new_node(u, STATEMENTS, VOID, list.compound)
}

// Nothing catches exceptions, so that one ends the scanner.
recursive fn thrown(u: Unit&) -> i64 {
    if !at(u, ';') { let _ = expression(u); }
    native(u, "abort", VOID)
}
