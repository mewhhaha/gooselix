// The life of C++ objects: construction, copies, references, temporaries
// and destruction. An object may be moved to another address as plain
// bytes, which holds for every class without pointers into itself.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;
import tree_sitter.cc.symbols;
import tree_sitter.cc.nodes;
import tree_sitter.cc.expression;
import tree_sitter.cc.declaration;
import tree_sitter.cc.initializer;
import tree_sitter.cc.statement;
import tree_sitter.cc.classes;
import tree_sitter.cc.overloads;

// ---- what a class needs --------------------------------------------------

// Whether a method has one parameter, a reference to its own class.
fn takes_same(u: const Unit&, function: i64, ty: i64) -> bool {
    let entry .= u.types[u.functions[function].ty];
    if entry.count != 2 { return false; }
    let parameter = u.parameters[entry.first+PARAMETER];
    kind_of(u, parameter) == REFERENCE && base_of(u, parameter) == ty
}

fn same_class_method(u: const Unit&, ty: i64, word: i64) -> i64 {
    var i = find_method(u, ty, word);
    while i >= 0 && !takes_same(u, i, ty) { i = u.functions[i].overload; }
    i
}

recursive fn needs_construction(u: const Unit&, ty: i64) -> bool {
    if kind_of(u, ty) == ARRAY { return needs_construction(u, base_of(u, ty)); }
    if class_index(u, ty) < 0 { return false; }
    if find_method(u, ty, CONSTRUCTOR) >= 0 { return true; }
    var i = u.types[ty].first;
    while i >= 0 {
        if u.members[i].initial >= 0 || needs_construction(u, u.members[i].ty) { return true; }
        i = u.members[i].next;
    }
    false
}

// Whether the class or a part of it has its own version of a method.
recursive fn has_part(u: const Unit&, ty: i64, word: i64) -> bool {
    if kind_of(u, ty) == ARRAY { return has_part(u, base_of(u, ty), word); }
    if class_index(u, ty) < 0 { return false; }
    let own = if word == DESTRUCTOR { find_method(u, ty, word) } else { same_class_method(u, ty, word) };
    if own >= 0 { return true; }
    var i = u.types[ty].first;
    while i >= 0 {
        if has_part(u, u.members[i].ty, word) { return true; }
        i = u.members[i].next;
    }
    false
}

fn needs_destruction(u: const Unit&, ty: i64) -> bool { has_part(u, ty, DESTRUCTOR) }
fn needs_copy(u: const Unit&, ty: i64) -> bool { has_part(u, ty, CONSTRUCTOR) }
fn needs_assignment(u: Unit&, ty: i64) -> bool { let word = operator_word(u, '='); has_part(u, ty, word) }

// Whether bytes are not enough to make one of these.
fn is_object(u: const Unit&, ty: i64) -> bool {
    class_index(u, ty) >= 0 && (needs_construction(u, ty) || needs_copy(u, ty) || needs_destruction(u, ty))
}

// How a parameter of class type is passed: by the address of an object
// that the caller creates and destroys.
fn passed(u: Unit&, ty: i64) -> i64 {
    if !needs_copy(u, ty) && !needs_destruction(u, ty) { return ty; }
    new_type(u, Type { kind: REFERENCE, size: 8, align: 8, base: ty, count: 1, .. })
}

fn is_reference(u: const Unit&, ty: i64) -> bool { kind_of(u, ty) == REFERENCE }
fn is_owned(u: const Unit&, ty: i64) -> bool { is_reference(u, ty) && u.types[ty].count == 1 }

// ---- functions that the compiler writes ----------------------------------

fn special(u: Unit&, ty: i64, which: Special) -> i64 {
    let class = class_index(u, ty);
    for entry, i in u.functions { if entry.owner == class && entry.special == which { return i; } }
    let copies = which == Special.Copy || which == Special.Assign;
    let same = reference_to(u, ty);
    let this = pointer_to(u, ty);
    let first = u.parameters.len;
    for value in [this, KW_THIS, -1, same, KW_OPERATOR, -1] { u.parameters.push(value); }
    let kind = new_type(u, Type { kind: FUNCTION, size: 1, base: if which == Special.Assign { same } else { VOID },
                                 count: if copies { 2 } else { 1 }, first: first, .. });
    u.functions.push(Function { word: KW_THIS, ty: kind, owner: class, special: which, .. });
    u.functions.len-1
}

fn write_special(u: Unit&, function: i64) {
    let entry = u.functions[function];
    let ty = u.classes[entry.owner].ty;
    let outer = begin_function(u, function, entry.ty);
    var list = list_block(u);
    match entry.special {
        Default => { construct_members(u, ty, list); },
        Destroy => { destroy_members(u, ty, list); },
        _ => { copy_members(u, ty, list, entry.special == Special.Assign); },
    }
    if entry.special == Special.Assign { add_statement(u, list, new_node(u, Op.Return, VOID, address_of(u, this_object(u)))); }
    end_function(u, function, list.compound, outer);
}

fn copy_members(u: Unit&, ty: i64, list: Target&, assigns: bool) {
    let from = symbol_value(u, lookup(u, KW_OPERATOR));
    var i = u.types[ty].first;
    while i >= 0 {
        let member = u.members[i];
        let to = own_member(u, i);
        let source = new_node(u, Op.Member, member.ty, from, i, -1, member.offset);
        if is_reference(u, member.ty) { u.nodes[to].ty = U64; u.nodes[source].ty = U64; }
        add_statement(u, list, if assigns { wrap_expression(u, assigned(u, to, source)) } else { copied(u, to, source) });
        i = member.next;
    }
}

// A member of `*this`, as the place that it occupies.
fn own_member(u: Unit&, member: i64) -> i64 {
    new_node(u, Op.Member, u.members[member].ty, this_object(u), member, -1, u.members[member].offset)
}

fn object_call(u: Unit&, function: i64, place: i64, other: i64) -> i64 {
    demand(u, function);
    let this = address_of(u, place);
    if other >= 0 { u.nodes[this].next = other; }
    let ty = u.functions[function].ty;
    let callee = new_node(u, Op.Function, ty, function);
    completed_call(u, new_node(u, Op.Call, base_of(u, ty), callee, this, -1, if other >= 0 { 2 } else { 1 }))
}

// ---- construction --------------------------------------------------------

// Constructs an object from the arguments above `mark`, which it removes,
// and gives the statement for it.
recursive fn construct(u: Unit&, place: i64, mark: i64) -> i64 {
    let ty = type_of(u, place);
    let count = u.arguments.len-mark;
    if kind_of(u, ty) == ARRAY {
        if count > 0 { fail(u, "unsupported array initializer"); }
        return each_element(u, place, false);
    }
    if class_index(u, ty) < 0 {
        let source = only_argument(u, mark, ty);
        if source < 0 { return new_node(u, Op.Zero, VOID, place); }
        return wrap_expression(u, new_node(u, Op.Assign, ty, place, passed_value(u, source, ty)));
    }
    if count == 1 {
        let source = u.arguments[mark];
        if op_of(u, source) == Op.List { u.arguments.pop_n(1); return from_list(u, place, source); }
        if derives_from(u, type_of(u, source), ty) { u.arguments.pop_n(1); return copied(u, place, source); }
    }
    let first = find_method(u, ty, CONSTRUCTOR);
    if first >= 0 { return wrap_expression(u, overloaded_call(u, first, address_of(u, place), mark)); }
    if count > 0 { fail(u, "no matching constructor"); }
    if !needs_construction(u, ty) { return new_node(u, Op.Zero, VOID, place); }
    wrap_expression(u, object_call(u, special(u, ty, Special.Default), place, -1))
}

recursive fn default_object(u: Unit&, place: i64) -> i64 {
    let mark = u.arguments.len;
    construct(u, place, mark)
}

// The value for a basic type or structure from the arguments above `mark`.
// -1 if there is none and zero is not a value.
fn only_argument(u: Unit&, mark: i64, ty: i64) -> i64 {
    let count = u.arguments.len-mark;
    if count > 1 { fail(u, "too many initializers"); }
    if count == 0 { return if is_scalar(u, ty) { zero_of(u, ty) } else { -1 }; }
    let value = u.arguments[mark];
    u.arguments.pop_n(1);
    value
}

// Constructs or destroys every element of an array.
recursive fn each_element(u: Unit&, place: i64, destroys: bool) -> i64 {
    let index = new_local(u, I64);
    let at = new_node(u, Op.Local, I64, index);
    let count = u.types[type_of(u, place)].count;
    var list = list_block(u);
    add_statement(u, list, wrap_expression(u, assign(u, at, number(u, 0, I64))));
    let element = dereference(u, binary(u, Op.Add, place, at));
    let body = if destroys { wrap_expression(u, destruction(u, element)) } else { default_object(u, element) };
    let test = binary(u, Op.Less, at, number(u, count, I64));
    let step = wrap_expression(u, update(u, Op.Add, at, number(u, 1), false));
    add_statement(u, list, new_node(u, Op.Loop, VOID, test, body, step));
    list.compound
}

// Constructs an object as a copy of a value of the same type. A temporary
// that nothing else needs moves instead.
recursive fn copied(u: Unit&, place: i64, value: i64) -> i64 {
    let ty = type_of(u, place);
    let last = u.temporaries.len-1;
    let source = u.nodes[value];
    if source.op == Op.Comma && op_of(u, source.b) == Op.Local && last >= 0 && u.temporaries[last].local == u.nodes[source.b].a {
        u.temporaries.pop_n(1);
        return wrap_expression(u, new_node(u, Op.Comma, ty, source.a, new_node(u, Op.Assign, ty, place, source.b)));
    }
    if !needs_copy(u, ty) { return wrap_expression(u, new_node(u, Op.Assign, ty, place, value)); }
    if kind_of(u, ty) == ARRAY { fail(u, "cannot copy an array of objects"); }
    let own = same_class_method(u, ty, CONSTRUCTOR);
    let function = if own >= 0 { own } else { special(u, ty, Special.Copy) };
    wrap_expression(u, object_call(u, function, place, address_of(u, value)))
}

// The expression `place = value` for objects.
recursive fn assigned(u: Unit&, place: i64, value: i64) -> i64 {
    let ty = type_of(u, place);
    if op_of(u, value) == Op.List || (is_record(u, ty) && !derives_from(u, type_of(u, value), ty)) {
        let method = find_method(u, ty, operator_word(u, '='));
        let mark = u.arguments.len;
        u.arguments.push(value);
        if method >= 0 && op_of(u, value) != Op.List { return overloaded_call(u, method, address_of(u, place), mark); }
        let object = made(u, ty, mark);
        return assigned(u, place, object);
    }
    if !needs_assignment(u, ty) { return new_node(u, Op.Assign, ty, place, value); }
    if kind_of(u, ty) == ARRAY { fail(u, "cannot assign an array of objects"); }
    let own = same_class_method(u, ty, operator_word(u, '='));
    let function = if own >= 0 { own } else { special(u, ty, Special.Assign) };
    object_call(u, function, place, address_of(u, value))
}

// ---- destruction ---------------------------------------------------------

recursive fn destruction(u: Unit&, place: i64) -> i64 {
    let ty = type_of(u, place);
    if kind_of(u, ty) == ARRAY { return new_node(u, Op.Statements, VOID, each_element(u, place, true)); }
    let own = find_method(u, ty, DESTRUCTOR);
    object_call(u, if own >= 0 { own } else { special(u, ty, Special.Destroy) }, place, -1)
}

// Runs a node at the end of the block, if the flag is set in case there is
// one.
fn add_cleanup(u: Unit&, list: Target&, node: i64, flag: i64 = -1) {
    add_statement(u, list, new_node(u, Op.Cleanup, VOID, node, flag));
    u.living += 1;
}

fn destroy_later(u: Unit&, list: Target&, local: i64, flag: i64 = -1) {
    let ty = u.locals[local].ty;
    if needs_destruction(u, ty) { add_cleanup(u, list, destruction(u, new_node(u, Op.Local, ty, local)), flag); }
}

// ---- references and temporaries ------------------------------------------

recursive fn derives_from(u: const Unit&, ty: i64, base: i64) -> bool {
    if ty == base { return true; }
    if !is_record(u, ty) || u.types[ty].first < 0 || !u.members[u.types[ty].first].base { return false; }
    derives_from(u, u.members[u.types[ty].first].ty, base)
}

// A temporary that the statement `make` initializes, as a place.
fn hold(u: Unit&, local: i64, make: i64) -> i64 {
    let ty = u.locals[local].ty;
    var ready = new_node(u, Op.Statements, VOID, make);
    if needs_destruction(u, ty) {
        var flag = -1;
        if u.choices > 0 {
            flag = new_local(u, BOOL);
            ready = new_node(u, Op.Comma, BOOL, ready, assign(u, new_node(u, Op.Local, BOOL, flag), number(u, 1, BOOL)));
        }
        u.temporaries.push(Temporary { local: local, flag: flag });
    }
    new_node(u, Op.Comma, ty, ready, new_node(u, Op.Local, ty, local))
}

// A temporary made from the arguments above `mark`.
recursive fn made(u: Unit&, ty: i64, mark: i64) -> i64 {
    let local = new_local(u, ty);
    let make = construct(u, new_node(u, Op.Local, ty, local), mark);
    hold(u, local, make)
}

// What a call gives: a reference stands for its object, and an object is
// a temporary.
fn completed_call(u: Unit&, call: i64) -> i64 {
    let ty = type_of(u, call);
    if is_reference(u, ty) {
        u.nodes[call].ty = pointer_to(u, base_of(u, ty));
        return dereference(u, call);
    }
    if !u.cplusplus || !needs_destruction(u, ty) { return call; }
    let local = new_local(u, ty);
    let make = wrap_expression(u, new_node(u, Op.Assign, ty, new_node(u, Op.Local, ty, local), call));
    hold(u, local, make)
}

// The address that a reference gets.
recursive fn bound(u: Unit&, node: i64, reference: i64) -> i64 {
    let ty = base_of(u, reference);
    let from = type_of(u, node);
    if !is_owned(u, reference) && op_of(u, node) != Op.List && is_place(u, node) && (same_type(u, from, ty) || derives_from(u, from, ty)) {
        return cast(u, address_of(u, node), pointer_to(u, ty));
    }
    let mark = u.arguments.len;
    u.arguments.push(node);
    address_of(u, made(u, ty, mark))
}

// The value that a parameter or result of this type gets.
recursive fn passed_value(u: Unit&, node: i64, ty: i64) -> i64 {
    if is_reference(u, ty) { return bound(u, node, ty); }
    let is_list = op_of(u, node) == Op.List;
    if class_index(u, ty) >= 0 && (is_list || type_of(u, node) != ty) {
        let mark = u.arguments.len;
        u.arguments.push(node);
        return made(u, ty, mark);
    }
    if is_list { return listed_value(u, node, ty); }
    convert(u, node, ty)
}

// Ends a full expression or statement: destroys the temporaries above
// `mark` after it.
fn finish(u: Unit&, mark: i64, node: i64) -> i64 {
    if u.temporaries.len == mark { return node; }
    var list = list_block(u);
    let living = u.living;
    keep_temporaries(u, mark, list);
    u.living = living;
    let is_statement = is_statement(op_of(u, node));
    let ty = if is_statement { VOID } else { type_of(u, node) };
    add_statement(u, list, if is_statement { node } else { wrap_expression(u, node) });
    if is_statement { list.compound } else { new_node(u, Op.Statements, ty, list.compound) }
}

// Lets the block destroy the temporaries above `mark`.
fn keep_temporaries(u: Unit&, mark: i64, list: Target&) {
    for i in mark..u.temporaries.len {
        let entry = u.temporaries[i];
        if entry.flag >= 0 {
            let clear = assign(u, new_node(u, Op.Local, BOOL, entry.flag), number(u, 0, BOOL));
            add_statement(u, list, wrap_expression(u, clear));
        }
        destroy_later(u, list, entry.local, entry.flag);
    }
    u.temporaries.pop_n(u.temporaries.len-mark);
}

// An expression with its temporaries, whose value outlives them.
recursive fn whole_expression(u: Unit&) -> i64 {
    let mark = u.temporaries.len;
    let value = expression(u);
    if u.temporaries.len == mark { return value; }
    let ty = type_of(u, value);
    finish(u, mark, if is_scalar(u, ty) || ty == VOID { value } else { cast(u, value, VOID) })
}

// ---- initializers --------------------------------------------------------

// Reads `(...)`, `{...}` or `= ...` and gives the statement that
// constructs the object from it.
recursive fn initialized(u: Unit&, place: i64) -> i64 {
    let mark = u.temporaries.len;
    let first = u.arguments.len;
    let ty = type_of(u, place);
    if is_reference(u, ty) { return bound_member(u, place); }
    if accept(u, '(') { read_arguments(u, ')'); }
    else {
        let _ = accept(u, '=');
        if at(u, '{') {
            let start = u.at;
            skip_braces(u);
            let past = u.at;
            let make = from_tokens(u, place, start);
            u.at = past;
            return finish(u, mark, make);
        }
        let value = assignment(u);
        u.arguments.push(value);
    }
    finish(u, mark, construct(u, place, first))
}

// Constructs from the braces at a token.
recursive fn from_tokens(u: Unit&, place: i64, start: i64) -> i64 {
    let ty = type_of(u, place);
    let first = u.arguments.len;
    u.at = start;
    if class_index(u, ty) >= 0 && find_method(u, ty, CONSTRUCTOR) >= 0 {
        let append = find_method(u, ty, KW_APPEND);
        u.at += 1;
        read_arguments(u, '}');
        if append < 0 || u.arguments.len == first { return construct(u, place, first); }
        return appended(u, place, append, first);
    }
    if is_scalar(u, ty) {
        u.at += 1;
        read_arguments(u, '}');
        return construct(u, place, first);
    }
    // Members in order: filled in an object of its own, then moved.
    let local = new_local(u, ty);
    let make, full = local_initializer(u, ty, local);
    let move = new_node(u, Op.Assign, full, place, new_node(u, Op.Local, full, local));
    wrap_expression(u, new_node(u, Op.Comma, full, new_node(u, Op.Statements, VOID, make), move))
}

// `append` takes the elements of `{a, b}` one by one.
recursive fn appended(u: Unit&, place: i64, append: i64, first: i64) -> i64 {
    var list = list_block(u);
    let past = u.arguments.len;
    add_statement(u, list, construct(u, place, past));
    for i in first..past {
        let value = u.arguments[i];
        u.arguments.push(value);
        add_statement(u, list, wrap_expression(u, overloaded_call(u, append, address_of(u, place), past)));
    }
    u.arguments.pop_n(past-first);
    list.compound
}

recursive fn from_list(u: Unit&, place: i64, node: i64) -> i64 {
    let past = u.at;
    let make = from_tokens(u, place, u.nodes[node].value);
    u.at = past;
    make
}

recursive fn listed_value(u: Unit&, node: i64, ty: i64) -> i64 {
    let local = new_local(u, ty);
    let make = from_list(u, new_node(u, Op.Local, ty, local), node);
    hold(u, local, make)
}

recursive fn bound_member(u: Unit&, place: i64) -> i64 {
    let reference = type_of(u, place);
    let _ = accept(u, '=');
    let close = if accept(u, '(') { ')' } else if accept(u, '{') { '}' } else { 0 };
    let address = bound(u, assignment(u), reference);
    if close != 0 { expect(u, close); }
    u.nodes[place].ty = type_of(u, address);
    wrap_expression(u, new_node(u, Op.Assign, type_of(u, address), place, address))
}

// Arguments up to the closing bracket, onto `u.arguments`.
recursive fn read_arguments(u: Unit&, close: i64) {
    var first = true;
    while !accept(u, close) {
        if !first { expect(u, ','); if close == '}' && accept(u, close) { break; } }
        first = false;
        let value = argument_value(u);
        u.arguments.push(value);
    }
}

// An argument may be a list in braces, whose meaning depends on the type
// that it initializes.
recursive fn argument_value(u: Unit&) -> i64 {
    if !at(u, '{') { return assignment(u); }
    let start = u.at;
    skip_braces(u);
    new_node(u, Op.List, VOID, -1, -1, -1, start)
}

// ---- variables -----------------------------------------------------------

fn is_auto(u: const Unit&, ty: i64) -> bool {
    kind_of(u, ty) == DEPENDENT || ((is_pointer(u, ty) || is_reference(u, ty)) && kind_of(u, base_of(u, ty)) == DEPENDENT)
}

// `auto` takes the type of the initializer.
fn deduced(u: Unit&, pattern: i64, value: i64) -> i64 {
    if is_reference(u, pattern) { let ty = type_of(u, value); return reference_to(u, ty); }
    type_of(u, decay(u, value))
}

recursive fn object_variable(u: Unit&, list: Target&, declared: Declared) -> i64 {
    var ty = declared.ty;
    let mark = u.temporaries.len;
    if is_auto(u, ty) || is_reference(u, ty) {
        let close = if accept(u, '(') { ')' } else if accept(u, '{') { '}' } else { expect(u, '='); 0 };
        let value = assignment(u);
        if close != 0 { expect(u, close); }
        if is_auto(u, ty) { ty = deduced(u, ty, value); }
        return known_variable(u, list, declared.word, ty, value, mark);
    }
    if is_object(u, ty) && !u.types[ty].complete {
        let start = u.at;
        let _ = accept(u, '=');
        ty = completed(u, ty);
        u.at = start;
    }
    let local = new_local(u, ty, declared.word);
    let symbol = declare(u, SymbolKind.Local, declared.word, ty, local);
    let place = new_node(u, Op.Local, ty, local);
    if at(u, '(') || (is_object(u, ty) && (at(u, '=') || at(u, '{'))) { let make = initialized(u, place); add_statement(u, list, make); }
    else if at(u, '=') || at(u, '{') {
        let _ = accept(u, '=');
        let init, full = local_initializer(u, ty, local);
        u.symbols[symbol].ty = full;
        add_statement(u, list, finish(u, mark, init));
    } else if needs_construction(u, ty) { add_statement(u, list, default_object(u, place)); }
    else { add_statement(u, list, cleared_local(u, local)); }
    if !u.types[u.locals[local].ty].complete { fail(u, "variable has an incomplete type"); }
    destroy_later(u, list, local);
    symbol
}

// A variable with the value of an expression. What a reference is bound to
// lives as long as the reference.
recursive fn known_variable(u: Unit&, list: Target&, word: i64, ty: i64, value: i64, mark: i64) -> i64 {
    let first = u.arguments.len;
    if is_reference(u, ty) {
        let address = bound(u, value, ty);
        let local = new_local(u, ty, word);
        let place = new_node(u, Op.Local, type_of(u, address), local);
        let store = assign(u, place, address);
        keep_temporaries(u, mark, list);
        add_statement(u, list, wrap_expression(u, store));
        return declare(u, SymbolKind.Local, word, ty, local);
    }
    let local = new_local(u, ty, word);
    u.arguments.push(value);
    let make = construct(u, new_node(u, Op.Local, ty, local), first);
    add_statement(u, list, finish(u, mark, make));
    destroy_later(u, list, local);
    declare(u, SymbolKind.Local, word, ty, local)
}
