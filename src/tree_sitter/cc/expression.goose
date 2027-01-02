// Parses expressions into typed nodes.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;
import tree_sitter.cc.symbols;
import tree_sitter.cc.nodes;
import tree_sitter.cc.declaration;
import tree_sitter.cc.initializer;
import tree_sitter.cc.statement;
import tree_sitter.cc.classes;
import tree_sitter.cc.objects;
import tree_sitter.cc.overloads;
import tree_sitter.cc.templates;
import tree_sitter.cc.cplusplus;
import tree_sitter.cc.lambda;

// ---- token cursor --------------------------------------------------------

fn token(u: const Unit&) -> Token { u.tokens[u.at] }
fn ahead(u: const Unit&, by: i64) -> Token { u.tokens[min(u.at+by, u.tokens.len-1)] }
fn at(u: const Unit&, word: i64) -> bool { is_punctuator(u.tokens[u.at], word) }
fn at_name(u: const Unit&, word: i64) -> bool { is_name(u.tokens[u.at], word) }

fn accept(u: Unit&, word: i64) -> bool {
    if !at(u, word) { return false; }
    u.at += 1;
    true
}

fn accept_name(u: Unit&, word: i64) -> bool {
    if !at_name(u, word) { return false; }
    u.at += 1;
    true
}

fn expect(u: Unit&, word: i64) {
    if accept(u, word) { return; }
    var what: u8[>..] = [];
    what.append("expected `");
    var rest = word;
    while rest != 0 { what.push((rest & 255) as u8); rest >>= 8; }
    what.push('`');
    fail(u, what);
}

// Later words are reserved in C++ only, or special to the preprocessor.
fn is_keyword(u: const Unit&, word: i64) -> bool {
    if u.cplusplus { return word < KW_DEFINED; }
    word < KW_CLASS && word != KW_BOOL_1 && word != KW_STATIC_ASSERT_1 && word != KW_THREAD_LOCAL_1
}

fn is_identifier(u: const Unit&, token: Token) -> bool { token.kind == TokenKind.Name && !is_keyword(u, token.word) }

fn identifier(u: Unit&) -> i64 {
    let name = token(u);
    if !is_identifier(u, name) { fail(u, "expected a name"); }
    u.at += 1;
    name.word
}

// ---- operators -----------------------------------------------------------

recursive fn expression(u: Unit&) -> i64 {
    var value = assignment(u);
    while accept(u, ',') {
        let next = assignment(u);
        value = new_node(u, Op.Comma, type_of(u, next), value, next);
    }
    value
}

// The operation that an assignment like `+=` includes.
fn assignment_operator(word: i64) -> Op, bool {
    match word {
        ADD_ASSIGN => { return Op.Add, true; },
        SUB_ASSIGN => { return Op.Sub, true; },
        MUL_ASSIGN => { return Op.Mul, true; },
        DIV_ASSIGN => { return Op.Div, true; },
        MOD_ASSIGN => { return Op.Mod, true; },
        AND_ASSIGN => { return Op.BitAnd, true; },
        OR_ASSIGN => { return Op.BitOr, true; },
        XOR_ASSIGN => { return Op.BitXor, true; },
        SHL_ASSIGN => { return Op.ShiftLeft, true; },
        SHR_ASSIGN => { return Op.ShiftRight, true; },
        _ => { return Op.Assign, false; },
    }
}

recursive fn assignment(u: Unit&) -> i64 {
    let left = ternary(u);
    let next = token(u);
    if next.kind != TokenKind.Punctuator { return left; }
    if next.word == '=' {
        u.at += 1;
        if has_object(u, left) { let value = argument_value(u); return assigned(u, left, value); }
        return assign(u, left, assignment(u));
    }
    let op, known = assignment_operator(next.word);
    if !known { return left; }
    u.at += 1;
    if has_object(u, left) { let value = argument_value(u); return object_operator(u, next.word, left, value); }
    update(u, op, left, assignment(u), false)
}

recursive fn ternary(u: Unit&) -> i64 {
    let test = binary_expression(u, 2);
    if !accept(u, '?') { return test; }
    // GNU C uses the test itself for a missing second operand.
    if accept(u, ':') {
        let ty = type_of(u, decay(u, test));
        let held = new_node(u, Op.Local, ty, new_local(u, ty));
        let store = assign(u, held, test);
        let result = conditional(u, held, held, ternary(u));
        return new_node(u, Op.Comma, type_of(u, result), store, result);
    }
    u.choices += 1;
    let yes = expression(u);
    expect(u, ':');
    let no = assignment(u);
    u.choices -= 1;
    if has_object(u, yes) || has_object(u, no) { return object_choice(u, test, yes, no); }
    conditional(u, test, yes, no)
}

fn binary_operator(word: i64) -> Op {
    match word {
        '|' => Op.BitOr, '^' => Op.BitXor, '&' => Op.BitAnd, EQUAL => Op.Equal, NOT_EQUAL => Op.Different,
        '<', '>' => Op.Less, LESS_EQUAL, GREATER_EQUAL => Op.LessEqual,
        SHIFT_LEFT => Op.ShiftLeft, SHIFT_RIGHT => Op.ShiftRight,
        '+' => Op.Add, '-' => Op.Sub, '*' => Op.Mul, '/' => Op.Div, _ => Op.Mod,
    }
}

// Levels are those of `precedence`. A loop reads operators of one level so
// that long chains need no deep recursion.
recursive fn binary_expression(u: Unit&, least: i64) -> i64 {
    var left = unary(u);
    loop {
        let next = token(u);
        let strength = precedence(next);
        if strength < least { return left; }
        u.at += 1;
        let chooses = next.word == AND_AND || next.word == OR_OR;
        if chooses { u.choices += 1; }
        let right = binary_expression(u, strength+1);
        if chooses { u.choices -= 1; }
        left = join(u, next.word, left, right);
    }
}

fn join(u: Unit&, word: i64, left: i64, right: i64) -> i64 {
    if has_object(u, left) || has_object(u, right) { return object_operator(u, word, left, right); }
    if word == AND_AND || word == OR_OR {
        let a = condition(u, left);
        let b = condition(u, right);
        if is_number(u, a) {
            let truth = u.nodes[a].value != 0;
            if truth != (word == AND_AND) { return number(u, if truth { 1 } else { 0 }); }
            return binary(u, Op.Different, b, zero_of(u, type_of(u, b)));
        }
        return new_node(u, if word == AND_AND { Op.AndAlso } else { Op.OrElse }, I32, a, b);
    }
    let op = binary_operator(word);
    if word == '>' || word == GREATER_EQUAL { return binary(u, op, right, left); }
    binary(u, op, left, right)
}

fn at_type(u: const Unit&) -> bool { starts_type_at(u, u.at) }

fn is_prefix(word: i64) -> bool {
    match word { '-', '+', '!', '~', '*', '&', INCREMENT, DECREMENT => true, _ => false }
}

recursive fn prefix(u: Unit&, word: i64, value: i64) -> i64 {
    if has_object(u, value) && word != '&' { return unary_operator(u, word, value); }
    match word {
        '-' => negate(u, decay(u, value)),
        '+' => { let plain = decay(u, value); cast(u, plain, promoted(u, type_of(u, plain))) },
        '!' => not_of(u, value),
        '~' => complement_of(u, decay(u, value)),
        '*' => dereference(u, value),
        '&' => address_of(u, value),
        _ => update(u, if word == INCREMENT { Op.Add } else { Op.Sub }, value, number(u, 1), false),
    }
}

recursive fn unary(u: Unit&) -> i64 {
    let first = token(u);
    if first.kind == TokenKind.Punctuator {
        if is_prefix(first.word) {
            u.at += 1;
            if u.cplusplus && first.word == '&' && at_method_name(u) { return method_address(u); }
            return prefix(u, first.word, unary(u));
        }
        if first.word == '(' && starts_type_at(u, u.at+1) { u.at += 1; return cast_expression(u); }
    }
    if first.kind == TokenKind.Name {
        if first.word == KW_SIZEOF { u.at += 1; return number(u, size_of(u, operand_type(u)), U64); }
        if first.word == KW_ALIGNOF || first.word == KW_ALIGNOF_1 {
            u.at += 1;
            let ty = operand_type(u);
            return number(u, u.types[ty].align, U64);
        }
        if first.word == KW_EXTENSION { u.at += 1; return unary(u); }
    }
    postfix(u, primary(u))
}

// Past the parenthesis: a cast or a compound literal.
recursive fn cast_expression(u: Unit&) -> i64 {
    let ty = type_name_here(u);
    expect(u, ')');
    if at(u, '{') { return postfix(u, compound_literal(u, ty)); }
    if class_index(u, ty) >= 0 { return cast_object(u, unary(u), ty); }
    let value = decay(u, unary(u));
    if is_record(u, ty) && type_of(u, value) == ty { return value; }
    cast(u, value, ty)
}

recursive fn compound_literal(u: Unit&, declared: i64) -> i64 {
    if u.scope == 0 {
        let address, ty = static_object(u, declared);
        return new_node(u, Op.Static, ty, -1, -1, -1, address);
    }
    let local = new_local(u, declared);
    let compound, ty = local_initializer(u, declared, local);
    let place = new_node(u, Op.Local, ty, local);
    new_node(u, Op.Comma, ty, new_node(u, Op.Statements, VOID, compound), place)
}

// The operand of sizeof: a type in parentheses or an expression that is
// not evaluated.
recursive fn operand_type(u: Unit&) -> i64 {
    if at(u, '(') && starts_type_at(u, u.at+1) {
        u.at += 1;
        let ty = type_name_here(u);
        expect(u, ')');
        if !at(u, '{') { return measured(u, ty); }
        return measured(u, type_of(u, compound_literal(u, ty)));
    }
    let mark = u.temporaries.len;
    let ty = type_of(u, unary(u));
    u.temporaries.pop_n(u.temporaries.len-mark);
    measured(u, ty)
}

fn measured(u: Unit&, ty: i64) -> i64 {
    if !u.types[ty].complete { fail(u, "size of an incomplete type"); }
    ty
}

recursive fn postfix(u: Unit&, start: i64) -> i64 {
    var value = start;
    loop {
        let next = token(u);
        if next.kind != TokenKind.Punctuator { return value; }
        match next.word {
            '[' => {
                u.at += 1;
                let index = expression(u);
                expect(u, ']');
                if has_object(u, value) { value = object_operator(u, INDEX_OPERATOR, value, index); continue; }
                value = dereference(u, binary(u, Op.Add, value, index));
            },
            '(' => { u.at += 1; value = if u.cplusplus { object_call_expression(u, value) } else { call(u, value) }; },
            '.' => {
                u.at += 1;
                if u.cplusplus { value = if accept(u, '*') { method_pointer(u, value) } else { object_member(u, value) }; }
                else { value = select(u, value, member_name(u)); }
            },
            ARROW => {
                u.at += 1;
                if u.cplusplus {
                    value = pointed_object(u, value);
                    value = if accept(u, '*') { method_pointer(u, value) } else { object_member(u, value) };
                } else { value = select(u, dereference(u, value), member_name(u)); }
            },
            INCREMENT, DECREMENT => {
                u.at += 1;
                value = if has_object(u, value) { postfix_operator(u, next.word, value) }
                    else { update(u, if next.word == INCREMENT { Op.Add } else { Op.Sub }, value, number(u, 1), true) };
            },
            _ => { return value; },
        }
    }
}

fn member_name(u: Unit&) -> i64 {
    // A member may have the name of a C++ keyword in C.
    let name = token(u);
    if name.kind != TokenKind.Name { fail(u, "expected a member name"); }
    u.at += 1;
    name.word
}

// ---- calls ---------------------------------------------------------------

fn default_promotion(u: Unit&, value: i64) -> i64 {
    let ty = type_of(u, value);
    if kind_of(u, ty) == F32 { return cast(u, value, F64); }
    if is_integer(u, ty) { return cast(u, value, promoted(u, ty)); }
    value
}

recursive fn call(u: Unit&, callee: i64) -> i64 {
    var target = callee;
    var ty = type_of(u, target);
    if is_pointer(u, ty) { ty = base_of(u, ty); }
    if kind_of(u, ty) != FUNCTION { fail(u, "expected a function"); }
    let count = u.types[ty].count;
    var first = -1;
    var last = -1;
    var arguments = 0;
    while !accept(u, ')') {
        if arguments > 0 { expect(u, ','); }
        var value = assignment(u);
        if arguments < count { value = convert(u, value, u.parameters[u.types[ty].first+arguments*PARAMETER]); }
        else {
            if count >= 0 && !u.types[ty].variadic { fail(u, "too many arguments"); }
            value = default_promotion(u, decay(u, value));
        }
        // An argument may be a node that something else links to already.
        if u.nodes[value].next >= 0 { value = new_node(u, Op.Comma, type_of(u, value), number(u, 0), value); }
        if last < 0 { first = value; } else { u.nodes[last].next = value; }
        last = value;
        arguments += 1;
    }
    if arguments < count { fail(u, "too few arguments"); }
    finish_call(u, target, ty, first, arguments)
}

fn finish_call(u: Unit&, target: i64, ty: i64, first: i64, arguments: i64) -> i64 {
    var callee = target;
    if op_of(u, callee) == Op.Dereference && kind_of(u, type_of(u, callee)) == FUNCTION { callee = u.nodes[callee].a; }
    completed_call(u, new_node(u, Op.Call, base_of(u, ty), callee, first, -1, arguments))
}

// ---- primary expressions -------------------------------------------------

recursive fn primary(u: Unit&) -> i64 {
    let first = token(u);
    u.at += 1;
    match first.kind {
        Number => { return literal_number(u, first); },
        Character => { return number(u, character_value(u, first)); },
        Text => { u.at -= 1; return string_literal(u); },
        Name => { return named_value(u, first); },
        Punctuator => {
            if first.word == '(' {
                if at(u, '{') { return statement_expression(u); }
                let value = expression(u);
                expect(u, ')');
                return value;
            }
            if first.word == '[' && u.cplusplus { return lambda(u); }
        },
        _ => {},
    }
    u.at -= 1;
    fail(u, "expected an expression");
    0
}

recursive fn statement_expression(u: Unit&) -> i64 {
    let body = compound(u);
    expect(u, ')');
    var last = u.nodes[body].a;
    while last >= 0 && u.nodes[last].next >= 0 { last = u.nodes[last].next; }
    let ty = if last >= 0 && op_of(u, last) == Op.Expression { type_of(u, u.nodes[last].a) } else { VOID };
    new_node(u, Op.Statements, ty, body)
}

recursive fn named_value(u: Unit&, name: Token) -> i64 {
    if name.word == KW_FUNC || name.word == KW_FUNCTION || name.word == KW_PRETTY_FUNCTION {
        let function = u.functions[u.current].word;
        return static_string(u, word_text(u, function));
    }
    if name.word == KW_GENERIC { return generic_selection(u); }
    if u.cplusplus {
        let value = object_value(u, name);
        if value >= 0 { return value; }
    }
    if is_keyword(u, name.word) { u.at -= 1; fail(u, "unexpected word"); }
    let index = lookup_token(u, name);
    if index < 0 { return builtin(u, name); }
    symbol_value(u, index)
}

fn symbol_value(u: Unit&, index: i64) -> i64 {
    let symbol = u.symbols[index];
    match symbol.kind {
        Local => {
            if u.current >= 0 && symbol.value < u.functions[u.current].first_local { fail(u, "a variable of another function"); }
            let node = new_node(u, Op.Local, symbol.ty, symbol.value);
            if kind_of(u, symbol.ty) != REFERENCE { return node; }
            u.nodes[node].ty = pointer_to(u, base_of(u, symbol.ty));
            dereference(u, node)
        },
        Global => new_node(u, Op.Global, symbol.ty, index),
        Function => new_node(u, Op.Function, symbol.ty, symbol.value),
        Constant => number(u, symbol.value, symbol.ty),
        Capture => captured_value(u, symbol),
        _ => { u.at -= 1; fail(u, "unexpected type name"); 0 },
    }
}

// The few GNU C functions that need no declaration.
recursive fn builtin(u: Unit&, name: Token) -> i64 {
    if !at(u, '(') { u.at -= 1; fail(u, "undeclared name"); }
    u.at += 1;
    match name.word {
        KW_BUILTIN_EXPECT => {
            let value = assignment(u);
            expect(u, ',');
            let _ = assignment(u);
            expect(u, ')');
            return cast(u, decay(u, value), I64);
        },
        KW_BUILTIN_CONSTANT_P => {
            let value = assignment(u);
            expect(u, ')');
            return number(u, if is_number(u, value) { 1 } else { 0 });
        },
        KW_BUILTIN_OFFSETOF => {
            let ty = type_name_here(u);
            expect(u, ',');
            var place = new_node(u, Op.Dereference, ty, number(u, 0, pointer_to(u, ty)));
            place = postfix(u, select(u, place, member_name(u)));
            expect(u, ')');
            return cast(u, address_of(u, place), U64);
        },
        _ => {},
    }
    // __builtin_memcpy and the like are the library functions. Traps and
    // unreachable code stop the scanner.
    let word = spelling(u, name);
    if starts_with(word, "__builtin_") {
        let stops = name.word == KW_BUILTIN_TRAP || name.word == KW_BUILTIN_UNREACHABLE;
        let index = find_function(u, if stops { "abort" } else { word["__builtin_".len..] });
        if index >= 0 { return call(u, new_node(u, Op.Function, u.functions[index].ty, index)); }
    }
    u.at -= 2;
    fail(u, "undeclared function");
    0
}

recursive fn generic_selection(u: Unit&) -> i64 {
    expect(u, '(');
    let ty = type_of(u, decay(u, assignment(u)));
    var chosen = -1;
    var fallback = -1;
    while accept(u, ',') {
        let otherwise = accept_name(u, KW_DEFAULT);
        let candidate = if otherwise { -1 } else { type_name_here(u) };
        expect(u, ':');
        let value = assignment(u);
        if otherwise { fallback = value; }
        else if chosen < 0 && same_type(u, candidate, ty) { chosen = value; }
    }
    expect(u, ')');
    if chosen < 0 { chosen = fallback; }
    if chosen < 0 { fail(u, "no matching type"); }
    chosen
}

recursive fn same_type(u: const Unit&, a: i64, b: i64) -> bool {
    if a == b { return true; }
    let x .= u.types[a];
    let y .= u.types[b];
    x.kind == y.kind && x.kind != RECORD && x.count == y.count &&
        (x.kind < POINTER || same_type(u, x.base, y.base))
}

// ---- literals ------------------------------------------------------------

fn literal_number(u: Unit&, token: Token) -> i64 {
    let text = spelling(u, token);
    let hexadecimal = text.len > 1 && text[0] == '0' && text[1]|32 == 'x';
    var real = false;
    for ch in text { if ch == '.' || (!hexadecimal && ch|32 == 'e') || ch|32 == 'p' { real = true; } }
    if real {
        let single = text[text.len-1]|32 == 'f';
        let digits = if single || text[text.len-1]|32 == 'l' { text[..text.len-1] } else { text };
        let value, ok = parse_flt(digits);
        if !ok { fail_at(u, token, "unsupported floating constant"); }
        let ty = if single { F32 } else { F64 };
        return new_node(u, Op.Float, ty, -1, -1, -1, float_bits(ty, value));
    }
    let value = integer_text(text);
    var unsigned = false;
    var long = false;
    var i = text.len-1;
    while i > 0 && (text[i]|32 == 'u' || text[i]|32 == 'l') {
        if text[i]|32 == 'u' { unsigned = true; } else { long = true; }
        i -= 1;
    }
    let decimal = text[0] != '0' || text.len == 1;
    var ty = U64;
    if !long && !unsigned && value >= 0 && value <= 0x7fffffff { ty = I32; }
    else if !long && (unsigned || !decimal) && value >= 0 && value <= 0xffffffff { ty = U32; }
    else if !unsigned && value >= 0 { ty = I64; }
    number(u, value, ty)
}

// Adjacent literals form one string.
fn string_literal(u: Unit&) -> i64 {
    var wide = false;
    var i = u.at;
    while u.tokens[i].kind == TokenKind.Text { check_closed(u, u.tokens[i]); if is_wide(spelling(u, u.tokens[i])) { wide = true; } i += 1; }
    let element = if wide { string_element(u, token(u)) } else { I8 };
    let address = allocate(u, 0, 8);
    let size = size_of(u, element);
    var units = 0;
    while token(u).kind == TokenKind.Text {
        units += string_bytes(u, token(u), element);
        u.at += 1;
    }
    for _ in size { u.data.push(0); }
    let ty = array_of(u, element, units+1);
    note_constant(u, address, size_of(u, ty));
    new_node(u, Op.Static, ty, -1, -1, -1, address)
}

fn string_element(u: const Unit&, token: Token) -> i64 {
    let first = spelling(u, token)[0];
    if first == 'L' { I32 } else if first == 'U' { U32 } else { U16 }
}

// Appends the units of one literal to the image and returns their count.
fn string_bytes(u: Unit&, token: Token, element: i64) -> i64 {
    let size = size_of(u, element);
    var text: u8[>..] = [];
    text.append(spelling(u, token));
    var units = 0;
    each_unit(text[..], size > 1) { value, universal =>
        if size == 1 && universal {
            let before = u.data.len;
            push_utf8(u.data, value);
            units += u.data.len-before;
        } else {
            for i in size { u.data.push((value >> (i*8)) as! u8); }
            units += 1;
        }
    };
    units
}

fn static_string(u: Unit&, text: const u8[:]) -> i64 {
    let address = allocate(u, 0, 8);
    u.data.append(text);
    u.data.push(0);
    new_node(u, Op.Static, array_of(u, I8, text.len+1), -1, -1, -1, address)
}
