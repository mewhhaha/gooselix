// Lambdas. `[captures](parameters) { ... }` is an object of a class without
// a name. Its members are the captured variables, by address or as copies,
// and its call operator has the body.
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

struct Capture { symbol: i64, copied: bool, value: i64 = -1 }

let CLOSURE: const u8[:] = "__closure";

// Past the opening bracket.
recursive fn lambda(u: Unit&) -> i64 {
    var captures: Capture[..64] = [];
    let all, copied = capture_list(u, captures);
    let signature = u.at;
    skip_until(u, '{', '{');
    skip_braces(u);
    let past = u.at;
    if all { add_used(u, captures, signature, past, copied); }
    let ty = new_type(u, Type { kind: RECORD, complete: false, .. });
    let class = new_class(u, ty, -1);
    let local = new_local(u, ty);
    let make = captured(u, captures, ty, local);
    u.at = signature;
    call_operator(u, captures, class);
    u.at = past;
    hold(u, local, make)
}

// The names in the brackets. Also whether the lambda captures whatever it
// mentions, and whether it copies that.
fn capture_list(u: Unit&, captures: Capture[..64]&) -> bool, bool {
    var all = false;
    var copied = false;
    while !accept(u, ']') {
        if at(u, '=') || (at(u, '&') && (is_punctuator(ahead(u, 1), ',') || is_punctuator(ahead(u, 1), ']'))) {
            all = true;
            copied = at(u, '=');
            u.at += 1;
        } else {
            let by_address = accept(u, '&');
            add_capture(u, captures, lookup(u, token(u).word), !by_address);
            u.at += 1;
            if at(u, '=') || at(u, '{') { fail(u, "captures with an initializer are not supported"); }
        }
        if !at(u, ']') { expect(u, ','); }
    }
    return all, copied;
}

fn is_variable(u: const Unit&, symbol: i64) -> bool {
    symbol >= 0 && (u.symbols[symbol].kind == LOCAL_SYMBOL || u.symbols[symbol].kind == CAPTURE_SYMBOL)
}

fn add_capture(u: Unit&, captures: Capture[..64]&, symbol: i64, copied: bool) {
    if !is_variable(u, symbol) { fail(u, "expected a variable to capture"); }
    for capture in captures { if capture.symbol == symbol { return; } }
    if captures.len == 64 { fail(u, "too many captures"); }
    // `this` is a pointer that nothing can change.
    captures.push(Capture { symbol: symbol, copied: copied || u.symbols[symbol].word == KW_THIS, .. });
}

// The variables that the lambda from `start` to `past` mentions. Members of
// the class around it need `this`.
fn add_used(u: Unit&, captures: Capture[..64]&, start: i64, past: i64, copied: bool) {
    for i in start..past {
        let word = u.tokens[i].word;
        if u.tokens[i].kind != NAME || is_punctuator(u.tokens[i-1], '.') || is_punctuator(u.tokens[i-1], ARROW) { continue; }
        let symbol = lookup(u, word);
        if symbol < 0 { continue; }
        if is_variable(u, symbol) { add_capture(u, captures, symbol, copied); continue; }
        let kind = u.symbols[symbol].kind;
        if (kind == FIELD_SYMBOL || kind == METHOD_SYMBOL) && is_variable(u, lookup(u, KW_THIS)) {
            add_capture(u, captures, lookup(u, KW_THIS), true);
        }
    }
}

// Lays out the class and fills in the object.
recursive fn captured(u: Unit&, captures: Capture[..64]&, ty: i64, local: i64) -> i64 {
    let word = intern_name(u, "__captured");
    var last = -1;
    for i in captures.len {
        let value = symbol_value(u, captures[i].symbol);
        let kept = if captures[i].copied { type_of(u, value) } else { pointer_to(u, type_of(u, value)) };
        captures[i].value = value;
        last = link_member(u, ty, last, Member { word: word, ty: kept as i32, offset: 0, .. });
    }
    lay_out(u, ty, false, false);
    var list = list_block(u);
    var member: i64 = u.types[ty].first;
    for capture in captures {
        let entry = u.members[member];
        let place = new_node(u, MEMBER, entry.ty, new_node(u, LOCAL, ty, local), member, -1, entry.offset);
        if capture.copied {
            let mark = u.arguments.len;
            u.arguments.push(capture.value as i32);
            add_statement(u, list, construct(u, place, mark));
        } else {
            let address = address_of(u, capture.value);
            add_statement(u, list, wrap_expression(u, assign(u, place, address)));
        }
        member = entry.next;
    }
    list.compound
}

recursive fn call_operator(u: Unit&, captures: const Capture[..64]&, class: i64) {
    let unknown = new_type(u, Type { kind: DEPENDENT, .. });
    let plain = if at(u, '(') { function_suffix(u, unknown) }
        else { new_type(u, Type { kind: FUNCTION, size: 1, base: unknown as i32, .. }) };
    let ty = method_type(u, class, plain);
    // `this` in the body is the one of the method around the lambda.
    let parameters: i64 = u.types[ty].first;
    u.parameters[parameters+1] = intern_name(u, CLOSURE);
    for i in u.types[ty].count {
        if is_auto(u, u.parameters[parameters+i*PARAMETER]) { fail(u, "lambdas with auto parameters are not supported"); }
    }
    let function = new_method(u, class, operator_word(u, CALL_OPERATOR), ty);
    enter_scope(u);
    var member: i64 = u.types[u.classes[class].ty].first;
    for capture in captures {
        let symbol = u.symbols[capture.symbol];
        let _ = declare(u, CAPTURE_SYMBOL, symbol.word, type_of(u, capture.value), member);
        member = u.members[member].next;
    }
    if kind_of(u, u.types[ty].base) == DEPENDENT {
        let result = returned_type(u, function, ty);
        u.types[ty].base = result as i32;
    }
    function_body(u, function, ty);
    leave_scope(u);
}

// Reads the body once just for the type of its first result.
recursive fn returned_type(u: Unit&, function: i64, ty: i64) -> i64 {
    let start = u.at;
    let outer = u.returned;
    u.returned = -1;
    function_body(u, function, ty);
    let found = u.returned;
    u.returned = outer;
    u.functions[function].body = -1;
    u.at = start;
    if found < 0 { VOID } else { found }
}

// The variable behind a name in a lambda.
fn captured_value(u: Unit&, symbol: Symbol) -> i64 {
    let closure = u.symbols[lookup(u, intern_name(u, CLOSURE))];
    let object = dereference(u, new_node(u, LOCAL, closure.ty, closure.value));
    let member = u.members[symbol.value];
    let place = new_node(u, MEMBER, member.ty, object, symbol.value, -1, member.offset);
    if member.ty == symbol.ty { place } else { dereference(u, place) }
}
