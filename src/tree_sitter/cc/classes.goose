// C++ classes: what they declare and the scope their methods see. A body
// of a method is parsed after the rest of the unit, and only if something
// calls it.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;
import tree_sitter.cc.symbols;
import tree_sitter.cc.nodes;
import tree_sitter.cc.expression;
import tree_sitter.cc.declaration;
import tree_sitter.cc.objects;
import tree_sitter.cc.templates;
import tree_sitter.cc.lambda;

// Names that constructors and destructors have among the methods.
const CONSTRUCTOR = KW_THIS;
const DESTRUCTOR = KW_DELETE;

fn class_index(u: const Unit&, ty: i64) -> i64 { if ty >= 0 && is_record(u, ty) { u.types[ty].class } else { -1 } }

// The first method of this name, base classes included.
recursive fn find_method(u: const Unit&, ty: i64, word: i64) -> i64 {
    let class = class_index(u, ty);
    if class < 0 { return -1; }
    var i = u.classes[class].methods;
    while i >= 0 {
        if u.methods[i].word == word { return u.methods[i].function; }
        i = u.methods[i].next;
    }
    let first = u.types[ty].first;
    if first >= 0 && u.members[first].base && word != CONSTRUCTOR && word != DESTRUCTOR {
        return find_method(u, u.members[first].ty, word);
    }
    -1
}

fn find_nested(u: const Unit&, ty: i64, word: i64) -> i64 {
    let class = class_index(u, ty);
    var i: i64 = if class < 0 { -1 } else { u.classes[class].first_nested };
    while i >= 0 && u.nested[i].word != word { i = u.nested[i].next; }
    i
}

fn add_nested(u: Unit&, class: i64, symbol: Symbol) {
    let next = u.classes[class].first_nested;
    u.classes[class].first_nested = u.nested.len;
    u.nested.push(Nested { word: symbol.word, ty: symbol.ty, kind: symbol.kind, value: symbol.value, next: next });
}

// Keeps the types, constants and static objects of a class body whose
// scope ends.
fn add_visible(u: Unit&, class: i64, first: i64) {
    for i in first..u.visible.len {
        let symbol = u.symbols[u.visible[i]];
        if symbol.kind == SymbolKind.Type || symbol.kind == SymbolKind.Constant || symbol.kind == SymbolKind.Global {
            add_nested(u, class, symbol);
        }
    }
}

fn add_method(u: Unit&, class: i64, word: i64, function: i64) {
    let index = u.methods.len;
    u.methods.push(Method { word: word, function: function, .. });
    var last = u.classes[class].methods;
    if last < 0 { u.classes[class].methods = index; return; }
    loop {
        if u.methods[last].word == word { chain_overload(u, u.methods[last].function, function); break; }
        if u.methods[last].next < 0 { u.methods[last].next = index; break; }
        last = u.methods[last].next;
    }
}

fn chain_overload(u: Unit&, first: i64, function: i64) {
    var last = first;
    while u.functions[last].overload >= 0 { last = u.functions[last].overload; }
    u.functions[last].overload = function;
}

// ---- scope ---------------------------------------------------------------

fn declare_bindings(u: Unit&, first: i64, count: i64) {
    for i in first..first+count {
        let binding = u.bindings[i];
        let _ = declare(u, if binding.constant { SymbolKind.Constant } else { SymbolKind.Type }, binding.word, binding.ty, binding.value);
    }
}

recursive fn declare_fields(u: Unit&, ty: i64) {
    var i = u.types[ty].first;
    while i >= 0 {
        let member = u.members[i];
        if member.base { declare_members(u, member.ty); }
        else if member.word < 0 && is_record(u, member.ty) { declare_fields(u, member.ty); }
        else if member.word >= 0 { let _ = declare(u, SymbolKind.Field, member.word, member.ty, i); }
        i = member.next;
    }
}

// Declares everything that a method of the class can name.
recursive fn declare_members(u: Unit&, ty: i64) {
    let class = class_index(u, ty);
    if class < 0 { declare_fields(u, ty); return; }
    let entry = u.classes[class];
    declare_bindings(u, entry.first_binding, entry.bindings);
    let _ = declare(u, SymbolKind.Type, entry.word, ty, 0);
    declare_fields(u, ty);
    var i = entry.first_nested;
    while i >= 0 {
        let nested = u.nested[i];
        let _ = declare(u, nested.kind, nested.word, nested.ty, nested.value);
        i = nested.next;
    }
    i = entry.methods;
    while i >= 0 {
        let _ = declare(u, SymbolKind.Method, u.methods[i].word, VOID, u.methods[i].function);
        i = u.methods[i].next;
    }
}

// ---- class bodies --------------------------------------------------------

fn new_class(u: Unit&, ty: i64, word: i64) -> i64 {
    u.classes.push(Class { ty: ty, word: word, .. });
    u.types[ty].class = u.classes.len-1;
    u.classes.len-1
}

// Skips to one of the characters outside of all brackets.
fn skip_until(u: Unit&, stop: i64, other: i64) {
    var depth = 0;
    loop {
        let t = token(u);
        if t.kind == TokenKind.End { fail(u, "unbalanced brackets"); }
        if t.kind == TokenKind.Punctuator {
            if depth == 0 && (t.word == stop || t.word == other) { return; }
            match t.word { '(', '[', '{' => { depth += 1; }, ')', ']', '}' => { depth -= 1; }, _ => {}, }
            if depth < 0 { return; }
        }
        u.at += 1;
    }
}

fn skip_braces(u: Unit&) {
    expect(u, '{');
    skip_until(u, '}', '}');
    expect(u, '}');
}

// The members between the braces. `last` is the field to link the next to.
recursive fn class_body(u: Unit&, ty: i64, class: i64, overlaps: bool, packed: bool) {
    enter_scope(u);
    let entry = u.classes[class];
    declare_bindings(u, entry.first_binding, entry.bindings);
    if entry.word >= 0 { let _ = declare(u, SymbolKind.Type, entry.word, ty, 0); }
    let nested = u.visible.len;
    var last = -1;
    if accept(u, ':') {
        let _ = accept_name(u, KW_PUBLIC) || accept_name(u, KW_PRIVATE) || accept_name(u, KW_PROTECTED);
        let base = specifiers(u).ty;
        if !is_record(u, base) || !u.types[base].complete { fail(u, "expected a complete class"); }
        last = link_member(u, ty, last, Member { word: -1, ty: base, offset: 0, base: true, .. });
        if at(u, ',') { fail(u, "multiple inheritance is not supported"); }
    }
    expect(u, '{');
    while !accept(u, '}') { last = class_member(u, ty, class, last); }
    u.types[ty].overlaps = overlaps;
    lay_out(u, ty, overlaps, packed || attributes(u));
    add_visible(u, class, nested);
    leave_scope(u);
}

recursive fn class_member(u: Unit&, ty: i64, class: i64, start: i64) -> i64 {
    var last = start;
    if accept(u, ';') { return last; }
    if at_assertion(u) { static_assertion(u); return last; }
    if at_name(u, KW_PUBLIC) || at_name(u, KW_PRIVATE) || at_name(u, KW_PROTECTED) { u.at += 1; expect(u, ':'); return last; }
    if at_name(u, KW_FRIEND) { skip_until(u, ';', ';'); u.at += 1; return last; }
    if at_name(u, KW_TEMPLATE) { fail(u, "member templates are not supported"); }
    if at_name(u, KW_USING) { type_alias(u); return last; }
    let before = u.at;
    while at_name(u, KW_EXPLICIT) || at_name(u, KW_INLINE) || at_name(u, KW_CONSTEXPR) { u.at += 1; }
    if at_name(u, KW_VIRTUAL) { fail(u, "virtual methods are not supported"); }
    if is_constructor(u, class) {
        u.at += 1;
        add_function(u, class, CONSTRUCTOR, function_suffix(u, VOID), false);
        return last;
    }
    if accept(u, '~') {
        u.at += 1;
        add_function(u, class, DESTRUCTOR, function_suffix(u, VOID), false);
        return last;
    }
    u.at = before;
    let base = specifiers(u);
    if accept(u, ';') {
        if is_record(u, base.ty) && u.types[base.ty].word < 0 {
            return link_member(u, ty, last, Member { word: -1, ty: base.ty, offset: 0, .. });
        }
        return last;
    }
    loop {
        let declared = if at(u, ':') { Declared { ty: base.ty, .. } } else { declarator(u, base.ty) };
        if declared.word < 0 && (!at(u, ':') || kind_of(u, declared.ty) == FUNCTION) { fail(u, "expected a name"); }
        if base.is_typedef { let _ = declare(u, SymbolKind.Type, declared.word, declared.ty, 0); }
        else if kind_of(u, declared.ty) == FUNCTION {
            add_function(u, class, declared.word, declared.ty, base.is_static);
            return last;
        } else if base.is_static || base.is_constexpr { static_member(u, declared); }
        else { last = field(u, ty, last, declared); }
        if !accept(u, ',') { break; }
    }
    expect(u, ';');
    last
}

fn is_constructor(u: const Unit&, class: i64) -> bool {
    token(u).kind == TokenKind.Name && token(u).word == u.classes[class].word && is_punctuator(ahead(u, 1), '(')
}

recursive fn field(u: Unit&, ty: i64, last: i64, declared: Declared) -> i64 {
    var member = Member { word: declared.word, ty: declared.ty, offset: 0, .. };
    if accept(u, ':') {
        if !is_integer(u, declared.ty) { fail(u, "bit-field of another type than an integer"); }
        let bits = integer_constant(u, ternary(u));
        member.bits = if bits == 0 { -1 } else { bits as! i32 };
    } else if !u.types[declared.ty].complete && !(kind_of(u, declared.ty) == ARRAY && at(u, ';')) {
        fail(u, "member has an incomplete type");
    }
    if at(u, '=') || at(u, '{') {
        member.initial = u.at;
        skip_until(u, ',', ';');
    }
    link_member(u, ty, last, member)
}

// A constant, or an object that gets its storage here.
recursive fn static_member(u: Unit&, declared: Declared) {
    var kind = SymbolKind.Global;
    var ty = declared.ty;
    var value = 0;
    if is_integer(u, ty) && accept(u, '=') { kind = SymbolKind.Constant; value = integer_constant(u, ternary(u)); }
    else if accept(u, '=') || at(u, '{') { value, ty = static_object(u, ty); }
    else { value = allocate(u, size_of(u, ty), u.types[ty].align); }
    let _ = declare(u, kind, declared.word, ty, value);
}

// `using name = type;`
recursive fn type_alias(u: Unit&) {
    u.at += 1;
    let word = identifier(u);
    expect(u, '=');
    let ty = type_name_here(u);
    expect(u, ';');
    let _ = declare(u, SymbolKind.Type, word, ty, 0);
}

// ---- methods -------------------------------------------------------------

fn method_type(u: Unit&, class: i64, ty: i64) -> i64 {
    let plain = u.types[ty];
    let this = pointer_to(u, u.classes[class].ty);
    let first = u.parameters.len;
    for value in [this, KW_THIS, -1] { u.parameters.push(value); }
    for i in plain.count*PARAMETER { let value = u.parameters[plain.first+i]; u.parameters.push(value); }
    new_type(u, Type { kind: FUNCTION, size: 1, base: plain.base, count: plain.count+1, first: first, variadic: plain.variadic, .. })
}

fn new_method(u: Unit&, class: i64, word: i64, ty: i64) -> i64 {
    u.functions.push(Function { word: word, ty: ty, owner: class, .. });
    let function = u.functions.len-1;
    add_method(u, class, word, function);
    function
}

// A method after its declarator: remembers where the body is.
fn add_function(u: Unit&, class: i64, word: i64, plain: i64, is_static: bool) {
    let ty = if is_static { plain } else { method_type(u, class, plain) };
    if accept(u, '=') {
        // `= default` is what the compiler writes anyway.
        u.at += 1;
        expect(u, ';');
        return;
    }
    let function = new_method(u, class, word, ty);
    u.functions[function].is_static = is_static;
    if accept(u, ';') { return; }
    defer_body(u, function);
}

// Skips a body with its member initializers.
fn defer_body(u: Unit&, function: i64) {
    u.functions[function].body_at = u.at;
    if accept(u, ':') {
        loop {
            while !at(u, '(') && !at(u, '{') { u.at += 1; }
            let close = if at(u, '(') { ')' } else { '}' };
            u.at += 1;
            skip_until(u, close, close);
            u.at += 1;
            if !accept(u, ',') { break; }
        }
    }
    skip_braces(u);
}

// `result Class::name(...) { ... }` outside of the class.
fn define_method(u: Unit&, class: i64, word: i64, plain: i64) {
    let ty = method_type(u, class, plain);
    var function = find_method(u, u.classes[class].ty, word);
    while function >= 0 {
        let entry = u.functions[function];
        let known = entry.ty;
        if entry.body_at < 0 && (same_parameters(u, known, ty) || (entry.is_static && same_parameters(u, known, plain))) {
            // The parameters have the names of this declaration.
            let kept = u.types[known].first;
            let shown = u.types[if entry.is_static { plain } else { ty }].first;
            for k in u.types[known].count { u.parameters[kept+k*PARAMETER+1] = u.parameters[shown+k*PARAMETER+1]; }
            defer_body(u, function);
            return;
        }
        function = entry.overload;
    }
    fail(u, "no such method in the class");
}

fn same_parameters(u: const Unit&, a: i64, b: i64) -> bool {
    let x .= u.types[a];
    let y .= u.types[b];
    if x.count != y.count { return false; }
    for i in x.count { if !same_type(u, u.parameters[x.first+i*PARAMETER], u.parameters[y.first+i*PARAMETER]) { return false; } }
    true
}

// ---- bodies --------------------------------------------------------------

// Asks for the body of a function that something refers to.
fn demand(u: Unit&, function: i64) {
    let entry .= u.functions[function];
    if (entry.body_at < 0 && entry.special == Special.None) || entry.demanded { return; }
    u.functions[function].demanded = true;
    u.demanded.push(function);
}

fn parse_demanded(u: Unit&) {
    var next = 0;
    while next < u.demanded.len {
        let function = u.demanded[next];
        next += 1;
        let entry = u.functions[function];
        if entry.special != Special.None { write_special(u, function); continue; }
        u.at = entry.body_at;
        enter_scope(u);
        declare_bindings(u, entry.first_binding, entry.bindings);
        if entry.owner >= 0 { declare_members(u, u.classes[entry.owner].ty); }
        function_body(u, function, entry.ty);
        leave_scope(u);
    }
}

// What a method's body starts with: members are constructed before a
// constructor's, and destroyed after a destructor's.
recursive fn method_prologue(u: Unit&, function: i64, list: Target&) {
    let entry = u.functions[function];
    if entry.owner < 0 || entry.is_static { return; }
    let ty = u.classes[entry.owner].ty;
    if entry.word == CONSTRUCTOR { construct_members(u, ty, list); }
    if entry.word == DESTRUCTOR { destroy_members(u, ty, list); }
}

recursive fn construct_members(u: Unit&, ty: i64, list: Target&) {
    // Where the initializer of each listed member starts.
    var listed: i64[..256] = [];
    if accept(u, ':') {
        loop {
            let word = token(u).word;
            if token(u).kind != TokenKind.Name || listed.len == 256 { fail(u, "unsupported member initializer"); }
            u.at += 1;
            if at(u, '<') { skip_until(u, '(', '{'); }
            listed.push(word);
            listed.push(u.at);
            skip_until(u, ',', '{');
            if at(u, '{') && !is_punctuator(u.tokens[u.at-1], ')') { skip_braces(u); }
            if !accept(u, ',') { break; }
        }
    }
    let body = u.at;
    var i = u.types[ty].first;
    while i >= 0 {
        let member = u.members[i];
        let word: i64 = if member.base { u.classes[class_index(u, member.ty)].word } else { member.word };
        var start = member.initial;
        for k in listed.len/2 {
            if word >= 0 && listed[k*2] == word { start = listed[k*2+1]; }
            // A delegating constructor does the whole object.
            if listed[k*2] == u.classes[class_index(u, ty)].word {
                u.at = listed[k*2+1];
                add_statement(u, list, initialized(u, this_object(u)));
                u.at = body;
                return;
            }
        }
        let place = new_node(u, Op.Member, member.ty, this_object(u), i, -1, member.offset);
        if start >= 0 {
            u.at = start;
            add_statement(u, list, initialized(u, place));
        } else if needs_construction(u, member.ty) { add_statement(u, list, default_object(u, place)); }
        i = member.next;
    }
    u.at = body;
}

fn this_object(u: Unit&) -> i64 {
    let index = lookup(u, KW_THIS);
    if !is_variable(u, index) { fail(u, "no object here"); }
    dereference(u, symbol_value(u, index))
}

recursive fn destroy_members(u: Unit&, ty: i64, list: Target&) {
    var i = u.types[ty].first;
    while i >= 0 {
        let member = u.members[i];
        if needs_destruction(u, member.ty) {
            let place = new_node(u, Op.Member, member.ty, this_object(u), i, -1, member.offset);
            add_cleanup(u, list, destruction(u, place), -1);
        }
        i = member.next;
    }
}
