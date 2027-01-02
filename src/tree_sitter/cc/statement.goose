// Parses the statements of a function body.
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
import tree_sitter.cc.classes;
import tree_sitter.cc.objects;
import tree_sitter.cc.overloads;

fn list_block(u: Unit&) -> Target { Target { compound: new_node(u, Op.Block, VOID), .. } }

recursive fn compound(u: Unit&) -> i64 {
    expect(u, '{');
    enter_scope(u);
    let living = u.living;
    var list = list_block(u);
    while !accept(u, '}') { block_item(u, list); }
    u.living = living;
    leave_scope(u);
    list.compound
}

recursive fn block_item(u: Unit&, list: Target&) {
    // `name:` is a label even if the name is also a type.
    let labels = is_identifier(u, token(u)) && is_punctuator(ahead(u, 1), ':');
    if at_assertion(u) { static_assertion(u); return; }
    if at_name(u, KW_USING) { type_alias(u); return; }
    if !labels && at_type(u) { local_declaration(u, list); return; }
    add_statement(u, list, statement(u));
}

// Runs an initializer once, before anything else can observe the object.
recursive fn local_declaration(u: Unit&, list: Target&) {
    let base = specifiers(u);
    if accept(u, ';') { return; }
    loop {
        let declared = declarator(u, base.ty);
        if declared.word < 0 { fail(u, "expected a declaration"); }
        if base.is_typedef { let _ = declare(u, SymbolKind.Type, declared.word, declared.ty, 0); }
        else if kind_of(u, declared.ty) == FUNCTION { let _ = declare_function(u, declared.word, declared.ty); }
        else if base.is_extern { external_object(u, declared); }
        else if base.is_static { declare_global(u, declared, base); }
        else if u.cplusplus { let _ = object_variable(u, list, declared); }
        else { local_variable(u, list, declared); }
        if !accept(u, ',') { break; }
    }
    expect(u, ';');
}

fn external_object(u: Unit&, declared: Declared) {
    let index = lookup(u, declared.word);
    if index >= 0 && u.symbols[index].kind == SymbolKind.Global { return; }
    let scope = u.scope;
    u.scope = 0;
    let _ = declare(u, SymbolKind.Global, declared.word, declared.ty, -1);
    u.scope = scope;
}

recursive fn local_variable(u: Unit&, list: Target&, declared: Declared) {
    let local = new_local(u, declared.ty, declared.word);
    // The name is in scope in its own initializer.
    let symbol = declare(u, SymbolKind.Local, declared.word, declared.ty, local);
    if accept(u, '=') {
        let init, ty = local_initializer(u, declared.ty, local);
        u.symbols[symbol].ty = ty;
        add_statement(u, list, init);
    } else {
        let zero = cleared_local(u, local);
        add_statement(u, list, zero);
    }
    if !u.types[u.locals[local].ty].complete { fail(u, "variable has an incomplete type"); }
}

// Some scanners read variables that they never set, where compilers tend to
// give zero. Only large arrays keep what the stack held.
const CLEARED_SIZE = 64;

fn cleared_local(u: Unit&, local: i64) -> i64 {
    let ty = u.locals[local].ty;
    if size_of(u, ty) > CLEARED_SIZE { return new_node(u, Op.Empty, VOID); }
    let place = new_node(u, Op.Local, ty, local);
    if !is_scalar(u, ty) { return new_node(u, Op.Zero, VOID, place); }
    wrap_expression(u, new_node(u, Op.Assign, ty, place, zero_of(u, ty)))
}

fn wrap_expression(u: Unit&, value: i64) -> i64 { new_node(u, Op.Expression, VOID, value) }

recursive fn statement(u: Unit&) -> i64 {
    let first = token(u);
    if is_punctuator(first, '{') { return compound(u); }
    if accept(u, ';') { return new_node(u, Op.Empty, VOID); }
    if first.kind == TokenKind.Name {
        if is_identifier(u, first) && is_punctuator(ahead(u, 1), ':') {
            u.at += 2;
            let label = named_label(u, first.word, true);
            return labelled(u, new_node(u, Op.Label, VOID, label));
        }
        u.at += 1;
        match first.word {
            KW_IF => { return if_statement(u); },
            KW_WHILE => { return while_statement(u); },
            KW_DO => { return do_statement(u); },
            KW_FOR => { return for_statement(u); },
            KW_SWITCH => { return switch_statement(u); },
            KW_CASE, KW_DEFAULT => { return case_statement(u, first.word == KW_DEFAULT); },
            KW_BREAK => { expect(u, ';'); return new_node(u, Op.Break, VOID); },
            KW_CONTINUE => { expect(u, ';'); return new_node(u, Op.Continue, VOID); },
            KW_RETURN => { return return_statement(u); },
            KW_GOTO => {
                let label = named_label(u, identifier(u), false);
                expect(u, ';');
                return new_node(u, Op.Goto, VOID, label);
            },
            KW_ATTRIBUTE => { u.at -= 1; let _ = attributes(u); return statement(u); },
            KW_ASM, KW_ASM_1 => { fail(u, "assembly is not supported"); },
            _ => { u.at -= 1; },
        }
    }
    let value = whole_expression(u);
    expect(u, ';');
    wrap_expression(u, value)
}

fn named_label(u: Unit&, word: i64, places: bool) -> i64 {
    for &entry in u.label_words[u.first_label_word..] {
        if entry.word != word { continue; }
        if places && entry.placed { fail(u, "label is defined twice"); }
        if places { entry.placed = true; u.label_living[entry.label] = u.living; }
        return entry.label;
    }
    let label = new_label(u);
    u.label_words.push(Label { word: word, label: label, placed: places });
    label
}

// A label and the statement after it. C23 lets a block end there.
recursive fn labelled(u: Unit&, mark: i64) -> i64 {
    var list = list_block(u);
    add_statement(u, list, mark);
    if at_type(u) { local_declaration(u, list); }
    else if !at(u, '}') { add_statement(u, list, statement(u)); }
    list.compound
}

recursive fn test_expression(u: Unit&) -> i64 { condition(u, whole_expression(u)) }

recursive fn if_statement(u: Unit&) -> i64 {
    expect(u, '(');
    if u.cplusplus && at_type(u) { return if_declaration(u); }
    let test = test_expression(u);
    expect(u, ')');
    let yes = statement(u);
    let no = if accept_name(u, KW_ELSE) { statement(u) } else { -1 };
    new_node(u, Op.If, VOID, test, yes, no)
}

// `if (T x = value)` or `if (T x = value; test)`
recursive fn if_declaration(u: Unit&) -> i64 {
    enter_scope(u);
    let living = u.living;
    var list = list_block(u);
    let base = specifiers(u);
    let declared = declarator(u, base.ty);
    let symbol = object_variable(u, list, declared);
    let test = if accept(u, ';') { test_expression(u) } else { condition(u, symbol_value(u, symbol)) };
    expect(u, ')');
    let yes = statement(u);
    let no = if accept_name(u, KW_ELSE) { statement(u) } else { -1 };
    add_statement(u, list, new_node(u, Op.If, VOID, test, yes, no));
    u.living = living;
    leave_scope(u);
    list.compound
}

recursive fn while_statement(u: Unit&) -> i64 {
    expect(u, '(');
    let test = test_expression(u);
    expect(u, ')');
    new_node(u, Op.Loop, VOID, test, statement(u))
}

recursive fn do_statement(u: Unit&) -> i64 {
    let body = statement(u);
    if !accept_name(u, KW_WHILE) { fail(u, "expected `while`"); }
    expect(u, '(');
    let test = test_expression(u);
    expect(u, ')');
    let _ = accept(u, ';');
    new_node(u, Op.Do, VOID, test, body)
}

recursive fn for_statement(u: Unit&) -> i64 {
    expect(u, '(');
    enter_scope(u);
    let living = u.living;
    var list = list_block(u);
    if u.cplusplus && at_type(u) && range_loop(u, list) { u.living = living; leave_scope(u); return list.compound; }
    if at_type(u) { local_declaration(u, list); }
    else if !accept(u, ';') { add_statement(u, list, wrap_expression(u, whole_expression(u))); expect(u, ';'); }
    let test = if at(u, ';') { -1 } else { test_expression(u) };
    expect(u, ';');
    let step = if at(u, ')') { -1 } else { wrap_expression(u, whole_expression(u)) };
    expect(u, ')');
    let body = statement(u);
    add_statement(u, list, new_node(u, Op.Loop, VOID, test, body, step));
    u.living = living;
    leave_scope(u);
    list.compound
}

// `for (T x : range)`. False without reading anything if it is another
// loop.
recursive fn range_loop(u: Unit&, list: Target&) -> bool {
    let start = u.at;
    let base = specifiers(u);
    if at(u, ';') { u.at = start; return false; }
    let declared = declarator(u, base.ty);
    if !accept(u, ':') { u.at = start; return false; }
    let mark = u.temporaries.len;
    let object = if at(u, '{') { listed_range(u, list, declared.ty) }
        else { let range = assignment(u); symbol_value(u, known_variable(u, list, -1, reference_to(u, type_of(u, range)), range, mark)) };
    expect(u, ')');
    let first, past = range_ends(u, object);
    let ty = type_of(u, first);
    let place = symbol_value(u, known_variable(u, list, -1, ty, first, mark));
    let end = symbol_value(u, known_variable(u, list, -1, ty, past, mark));
    let goes_on = if has_object(u, place) { object_operator(u, NOT_EQUAL, place, end) } else { binary(u, Op.Different, place, end) };
    let test = condition(u, goes_on);
    let step = wrap_expression(u, prefix(u, INCREMENT, place));
    var body = list_block(u);
    enter_scope(u);
    let element = prefix(u, '*', place);
    let ty = if is_auto(u, declared.ty) { deduced(u, declared.ty, element) } else { declared.ty };
    let _ = known_variable(u, body, declared.word, ty, element, mark);
    add_statement(u, body, statement(u));
    leave_scope(u);
    add_statement(u, list, new_node(u, Op.Loop, VOID, test, body.compound, step));
    true
}

// The values in the braces of `for (T x : {a, b})` make an array.
recursive fn listed_range(u: Unit&, list: Target&, declared: i64) -> i64 {
    let start = u.at;
    var ty = if is_reference(u, declared) { base_of(u, declared) } else { declared };
    if is_auto(u, ty) {
        let mark = u.temporaries.len;
        u.at += 1;
        ty = type_of(u, decay(u, assignment(u)));
        u.temporaries.pop_n(u.temporaries.len-mark);
        u.at = start;
    }
    symbol_value(u, object_variable(u, list, Declared { ty: array_of(u, ty, -1), word: -1, .. }))
}

recursive fn range_ends(u: Unit&, object: i64) -> i64, i64 {
    let ty = type_of(u, object);
    if kind_of(u, ty) == ARRAY {
        let first = decay(u, object);
        return first, binary(u, Op.Add, first, number(u, u.types[ty].count, I64));
    }
    let begin = find_method(u, ty, KW_BEGIN);
    let end = find_method(u, ty, KW_END);
    if begin < 0 || end < 0 { fail(u, "expected a range"); }
    let mark = u.arguments.len;
    let first = overloaded_call(u, begin, address_of(u, object), mark);
    let past = overloaded_call(u, end, address_of(u, object), mark);
    return first, past;
}

recursive fn switch_statement(u: Unit&) -> i64 {
    expect(u, '(');
    let operand = decay(u, whole_expression(u));
    expect(u, ')');
    let value = cast(u, operand, promoted(u, type_of(u, operand)));
    if !is_integer(u, type_of(u, value)) { fail(u, "expected an integer"); }
    // value: label of the default case.
    let node = new_node(u, Op.Switch, VOID, value, -1, -1, -1);
    u.switches.push(node);
    let body = statement(u);
    let _ = u.switches.pop();
    u.nodes[node].b = body;
    node
}

recursive fn case_statement(u: Unit&, otherwise: bool) -> i64 {
    if u.switches.len == 0 { fail(u, "case outside of a switch"); }
    let owner = u.switches[u.switches.len-1];
    let label = new_label(u);
    if otherwise { u.nodes[owner].value = label; }
    else {
        let kind = kind_of(u, type_of(u, u.nodes[owner].a));
        let low = wrapped(kind, integer_constant(u, ternary(u)));
        // GNU C ranges: b holds the last value.
        let high = if accept(u, ELLIPSIS) { wrapped(kind, integer_constant(u, ternary(u))) } else { low };
        let last = new_node(u, Op.Number, I64, -1, -1, -1, high);
        let entry = new_node(u, Op.Case, VOID, label, last, u.nodes[owner].c, low);
        u.nodes[owner].c = entry;
    }
    expect(u, ':');
    labelled(u, new_node(u, Op.Label, VOID, label))
}

recursive fn return_statement(u: Unit&) -> i64 {
    let ty = base_of(u, u.functions[u.current].ty);
    var value = -1;
    if u.cplusplus && !at(u, ';') && (is_reference(u, ty) || class_index(u, ty) >= 0) { return object_return(u, ty); }
    if kind_of(u, ty) == DEPENDENT && !at(u, ';') { note_result(u); }
    else if !at(u, ';') {
        value = whole_expression(u);
        value = if kind_of(u, ty) == VOID { cast(u, decay(u, value), VOID) } else { convert(u, value, ty) };
    }
    expect(u, ';');
    new_return(u, value)
}

// Notes which local the function returns, so that it can live where the
// caller wants the result.
fn new_return(u: Unit&, value: i64) -> i64 {
    let name = if value >= 0 && op_of(u, value) == Op.Local && is_record(u, type_of(u, value)) { u.nodes[value].a } else { -2 };
    let known = u.functions[u.current].returned;
    u.functions[u.current].returned = if known == -1 || known == name { name } else { -2 };
    new_node(u, Op.Return, VOID, value)
}

// A lambda is first read for the type of its result alone.
recursive fn note_result(u: Unit&) {
    let mark = u.temporaries.len;
    let value = decay(u, expression(u));
    u.temporaries.pop_n(u.temporaries.len-mark);
    if u.returned < 0 { u.returned = type_of(u, value); }
}

// The caller owns the object that a call returns, so that it is made apart
// from everything that ends here.
recursive fn object_return(u: Unit&, ty: i64) -> i64 {
    let mark = u.temporaries.len;
    let first = u.arguments.len;
    let node = if at(u, '{') { argument_value(u) } else { expression(u) };
    expect(u, ';');
    var list = list_block(u);
    if is_reference(u, ty) {
        let address = bound(u, node, ty);
        add_statement(u, list, new_node(u, Op.Return, VOID, finish(u, mark, address)));
        return list.compound;
    }
    let result = new_node(u, Op.Local, ty, new_local(u, ty));
    u.arguments.push(node);
    let make = construct(u, result, first);
    add_statement(u, list, finish(u, mark, make));
    add_statement(u, list, new_return(u, result));
    list.compound
}
