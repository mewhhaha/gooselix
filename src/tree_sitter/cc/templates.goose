// C++ templates and names of types. Parsing the tokens of a template once
// for each set of arguments makes its instances.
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
import tree_sitter.cc.overloads;

// ---- names of types ------------------------------------------------------

// The class template of this name, also inside the class, where the name
// alone means the instance.
fn find_template(u: const Unit&, token: Token) -> i64 {
    var i = lookup_token(u, token);
    while i >= 0 && u.symbols[i].kind == SymbolKind.Type { i = u.symbols[i].previous; }
    if i < 0 || u.symbols[i].kind != SymbolKind.Template || u.templates[u.symbols[i].value].function { return -1; }
    u.symbols[i].value
}

// The token after `<...>`.
fn past_angles(u: const Unit&, start: i64) -> i64 {
    var depth = 0;
    var at = start;
    while at < u.tokens.len-1 {
        let t = u.tokens[at];
        if is_punctuator(t, '<') { depth += 1; }
        if is_punctuator(t, '>') { depth -= 1; }
        if is_punctuator(t, SHIFT_RIGHT) { depth -= 2; }
        if is_punctuator(t, ';') { break; }
        at += 1;
        if depth <= 0 { break; }
    }
    at
}

fn follows(u: const Unit&, at: i64, word: i64) -> bool { at < u.tokens.len && is_punctuator(u.tokens[at], word) }

// Whether a declaration or a type name starts at a token, rather than an
// expression like T(x), T{} or T::constant.
fn starts_type_at(u: const Unit&, at: i64) -> bool {
    let t = u.tokens[min(at, u.tokens.len-1)];
    if !starts_type(u, t) { return false; }
    if !u.cplusplus { return true; }
    let word = t.word;
    var next = at+1;
    if is_type_word(u, word) {
        let is_plain = (word >= KW_VOID && word <= KW_BOOL_1) || word == KW_WCHAR_T || word == KW_AUTO;
        return !is_plain || !is_made(u, next);
    }
    let symbol = lookup_token(u, t);
    var ty: i64 = if u.symbols[symbol].kind == SymbolKind.Type { u.symbols[symbol].ty } else { -1 };
    if follows(u, next, '<') { next = past_angles(u, next); ty = -1; }
    while follows(u, next, SCOPE) && u.tokens[next+1].kind == TokenKind.Name {
        if ty >= 0 {
            let nested = find_nested(u, ty, u.tokens[next+1].word);
            if nested < 0 || u.nested[nested].kind != SymbolKind.Type { return false; }
            ty = u.nested[nested].ty;
        }
        next += 2;
    }
    !follows(u, next, SCOPE) && !is_made(u, next)
}

// Whether brackets after a type make a value of it.
fn is_made(u: const Unit&, at: i64) -> bool {
    follows(u, at, '{') || (follows(u, at, '(') && !follows(u, at+1, '*') && !follows(u, at+1, '&') &&
        !(follows(u, at+2, SCOPE) && follows(u, at+3, '*')))
}

// Reads `name<...>::name`. The type of an enumeration is just an integer,
// so `u.enumeration` tells it apart.
recursive fn named_type(u: Unit&) -> i64 {
    let name = token(u);
    let template = if is_punctuator(ahead(u, 1), '<') { find_template(u, name) } else { -1 };
    u.at += 1;
    var ty = 0;
    u.enumeration = -1;
    if template >= 0 { ty = template_type(u, template); }
    else {
        let symbol = lookup_token(u, name);
        if symbol < 0 || u.symbols[symbol].kind != SymbolKind.Type { u.at -= 1; fail(u, "expected a type"); }
        ty = u.symbols[symbol].ty;
        u.enumeration = u.symbols[symbol].value-1;
    }
    while at(u, SCOPE) && ahead(u, 1).kind == TokenKind.Name {
        let nested = find_nested(u, ty, ahead(u, 1).word);
        if nested < 0 || u.nested[nested].kind != SymbolKind.Type { break; }
        ty = u.nested[nested].ty;
        u.enumeration = u.nested[nested].value-1;
        u.at += 2;
    }
    ty
}

// ---- declarations --------------------------------------------------------

const ABOVE_SHIFTS = 10;        // see `precedence`
const TEMPLATE_PARAMETER = 3;   // values in `template_words` for each one

fn template_declaration(u: Unit&) {
    u.at += 1;
    expect(u, '<');
    let first = u.template_words.len;
    while !accept_angle(u) {
        if u.template_words.len > first { expect(u, ','); }
        var word = -1;
        let is_constant = !at_name(u, KW_TYPENAME) && !at_name(u, KW_CLASS);
        if is_constant { let base = specifiers(u); word = declarator(u, base.ty).word; }
        else { u.at += 1; if is_identifier(u, token(u)) { word = identifier(u); } }
        var default = -1;
        if accept(u, '=') { default = u.at; skip_default(u); }
        for value in [word, if is_constant { 1 } else { 0 }, default] { u.template_words.push(value); }
    }
    let count = (u.template_words.len-first)/TEMPLATE_PARAMETER;
    if count == 0 { fail(u, "template specializations are not supported"); }
    let start = u.at;
    let is_class = at_name(u, KW_CLASS) || at_name(u, KW_STRUCT);
    if is_class { u.at += 1; }
    else {
        while !is_punctuator(ahead(u, 1), '(') { u.at += 1; if token(u).kind == TokenKind.End { fail(u, "unsupported template"); } }
    }
    let word = identifier(u);
    let known = lookup(u, word);
    skip_until(u, '{', ';');
    let is_defined = at(u, '{');
    if is_defined { skip_braces(u); }
    if is_class || !is_defined { expect(u, ';'); }
    // The definition replaces a declaration before it.
    if known >= 0 && u.symbols[known].kind == SymbolKind.Template {
        if is_defined { u.templates[u.symbols[known].value].at = start; u.templates[u.symbols[known].value].first_parameter = first; }
        return;
    }
    let _ = declare(u, SymbolKind.Template, word, VOID, u.templates.len);
    u.templates.push(Template { word: word, at: start, first_parameter: first, parameters: count, function: !is_class });
}

fn skip_default(u: Unit&) {
    while !at(u, ',') && !at(u, '>') {
        if token(u).kind == TokenKind.End { fail(u, "unbalanced brackets"); }
        u.at = if at(u, '<') { past_angles(u, u.at) } else { u.at+1 };
    }
}

// The end of template arguments, which can be half of a `>>`.
fn accept_angle(u: Unit&) -> bool {
    if accept(u, '>') { return true; }
    if !at(u, SHIFT_RIGHT) { return false; }
    if u.split == u.at { u.split = -1; u.at += 1; } else { u.split = u.at; }
    true
}

// ---- arguments -----------------------------------------------------------

// Reads arguments past `<` into `bindings` and gives the first one's
// index. Function templates may leave some for deduction.
recursive fn template_arguments(u: Unit&, template: i64, all: bool) -> i64 {
    let entry = u.templates[template];
    var given: Binding[..32] = [];
    while !accept_angle(u) {
        if given.len > 0 { expect(u, ','); }
        if given.len == entry.parameters || given.len == 32 { fail(u, "too many template arguments"); }
        given.push(template_argument(u, entry, given.len));
    }
    let past = u.at;
    enter_scope(u);
    for i in given.len..(if all { entry.parameters } else { 0 }) {
        // A default can name the parameters before it.
        for &known in given {
            let _ = declare(u, if known.constant { SymbolKind.Constant } else { SymbolKind.Type }, known.word, known.ty, known.value);
        }
        let default = u.template_words[entry.first_parameter+i*TEMPLATE_PARAMETER+2];
        if default < 0 { fail(u, "too few template arguments"); }
        u.at = default;
        given.push(template_argument(u, entry, i));
    }
    leave_scope(u);
    u.at = past;
    let first = u.bindings.len;
    u.bindings.append(given);
    first
}

recursive fn template_argument(u: Unit&, template: Template, index: i64) -> Binding {
    let at: i64 = template.first_parameter+index*TEMPLATE_PARAMETER;
    let word = u.template_words[at];
    if u.template_words[at+1] == 0 { return Binding { word: word, ty: type_name_here(u), .. }; }
    // Above the comparisons, so that `>` ends it.
    let value = binary_expression(u, ABOVE_SHIFTS);
    Binding { word: word, ty: type_of(u, value), value: integer_constant(u, value), constant: true }
}

fn same_bindings(u: const Unit&, a: i64, b: i64, count: i64) -> bool {
    for i in count {
        let x = u.bindings[a+i];
        let y = u.bindings[b+i];
        if x.constant != y.constant || x.value != y.value || (!x.constant && !same_type(u, x.ty, y.ty)) { return false; }
    }
    true
}

fn find_instance(u: const Unit&, template: i64, first: i64) -> i64 {
    for entry in u.instances {
        if entry.template == template && same_bindings(u, entry.first_binding, first, u.templates[template].parameters) {
            return entry.result;
        }
    }
    -1
}

// ---- instances -----------------------------------------------------------

// A template can name another instance of itself without end.
const MAX_INSTANCES = 1024;

fn add_instance(u: Unit&, template: i64, first: i64, result: i64) {
    if u.instances.len == MAX_INSTANCES { fail(u, "too many template instances"); }
    u.instances.push(Instance { template: template, first_binding: first, result: result });
}

recursive fn template_type(u: Unit&, template: i64) -> i64 {
    expect(u, '<');
    let first = template_arguments(u, template, true);
    let known = find_instance(u, template, first);
    if known >= 0 { return known; }
    let entry = u.templates[template];
    let ty = new_type(u, Type { kind: RECORD, word: entry.word, complete: false, .. });
    add_instance(u, template, first, ty);
    let class = new_class(u, ty, entry.word);
    u.classes[class].first_binding = first;
    u.classes[class].bindings = entry.parameters;
    let past = u.at;
    let split = u.split;
    u.at = entry.at+2;
    if at(u, ';') { u.at = past; fail(u, "template is not defined"); }
    class_body(u, ty, class, false, false);
    u.at = past;
    u.split = split;
    ty
}

// Finds what the parameters stand for by comparing types of parameters
// and arguments.
recursive fn deduce(u: Unit&, pattern: i64, from: i64, first: i64) {
    let kind = kind_of(u, pattern);
    if kind == REFERENCE { deduce(u, base_of(u, pattern), from, first); return; }
    if kind == POINTER {
        let pointer = decayed(u, from);
        if is_pointer(u, pointer) { deduce(u, base_of(u, pattern), base_of(u, pointer), first); }
        return;
    }
    if kind != DEPENDENT { return; }
    let index: i64 = first+u.types[pattern].count;
    if kind_of(u, u.bindings[index].ty) == DEPENDENT { u.bindings[index].ty = decayed(u, from); }
}

// Reads the declaration of a function template with these arguments.
recursive fn template_signature(u: Unit&, template: i64, first: i64) -> Declared {
    let entry = u.templates[template];
    enter_scope(u);
    declare_bindings(u, first, entry.parameters);
    u.at = entry.at;
    let base = specifiers(u);
    let declared = declarator(u, base.ty);
    leave_scope(u);
    if kind_of(u, declared.ty) != FUNCTION { fail(u, "unsupported template"); }
    declared
}

// A call of a function template past its name.
recursive fn template_call(u: Unit&, template: i64) -> i64 {
    let entry = u.templates[template];
    let first = if accept(u, '<') { template_arguments(u, template, false) } else { u.bindings.len };
    for i in u.bindings.len-first..entry.parameters {
        let unknown = new_type(u, Type { kind: DEPENDENT, count: i, .. });
        let word = u.template_words[entry.first_parameter+i*TEMPLATE_PARAMETER];
        u.bindings.push(Binding { word: word, ty: unknown, .. });
    }
    expect(u, '(');
    let mark = u.arguments.len;
    read_arguments(u, ')');
    let past = u.at;
    let signature = template_signature(u, template, first).ty;
    let pattern = u.types[signature];
    for i in min(u.arguments.len-mark, pattern.count) {
        let from = type_of(u, u.arguments[mark+i]);
        deduce(u, u.parameters[pattern.first+i*PARAMETER], from, first);
    }
    u.at = past;
    for i in entry.parameters { if kind_of(u, u.bindings[first+i].ty) == DEPENDENT { fail(u, "cannot deduce a template argument"); } }
    let function = template_function(u, template, first);
    u.at = past;
    overloaded_call(u, function, -1, mark)
}

recursive fn template_function(u: Unit&, template: i64, first: i64) -> i64 {
    let known = find_instance(u, template, first);
    if known >= 0 { return known; }
    let entry = u.templates[template];
    let ty = template_signature(u, template, first).ty;
    if !at(u, '{') { fail(u, "template is not defined"); }
    u.functions.push(Function { word: entry.word, ty: ty, body_at: u.at, first_binding: first, bindings: entry.parameters, .. });
    let function = u.functions.len-1;
    add_instance(u, template, first, function);
    function
}
