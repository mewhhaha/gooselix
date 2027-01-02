// Declaration specifiers, declarators and what they declare.
namespace cc;
import std;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.types;
import tree_sitter.cc.symbols;
import tree_sitter.cc.nodes;
import tree_sitter.cc.expression;
import tree_sitter.cc.initializer;
import tree_sitter.cc.statement;
import tree_sitter.cc.classes;
import tree_sitter.cc.objects;
import tree_sitter.cc.overloads;
import tree_sitter.cc.templates;

const IS_TYPEDEF = 1;
const IS_EXTERN = 2;
const IS_STATIC = 4;
const IS_CONSTEXPR = 8;
const IS_CONST = 16;

struct Specifiers { ty: i64, storage: i64 = 0 }

// `owner` is the class in `Class::name`.
struct Declared { ty: i64, word: i64 = -1, owner: i64 = -1 }

// Values in `parameters` for each one: type, name, and the token of the
// default argument or -1.
const PARAMETER = 3;

// ---- specifiers ----------------------------------------------------------

fn at_assertion(u: const Unit&) -> bool {
    at_name(u, KW_STATIC_ASSERT) || (u.cplusplus && at_name(u, KW_STATIC_ASSERT_1))
}

fn is_type_word(u: const Unit&, word: i64) -> bool {
    match word {
        KW_BOOL_1, KW_WCHAR_T, KW_CLASS, KW_TYPENAME, KW_CONSTEXPR, KW_MUTABLE, KW_DECLTYPE => u.cplusplus,
        KW_VOID, KW_CHAR, KW_SHORT, KW_INT, KW_LONG, KW_FLOAT, KW_DOUBLE, KW_SIGNED, KW_SIGNED_1, KW_UNSIGNED,
        KW_BOOL, KW_STRUCT, KW_UNION, KW_ENUM, KW_TYPEOF, KW_TYPEOF_1, KW_TYPEOF_2 => true,
        _ => is_qualifier(word) || is_storage(word),
    }
}

fn is_qualifier(word: i64) -> bool {
    match word {
        KW_CONST, KW_CONST_1, KW_VOLATILE, KW_VOLATILE_1, KW_RESTRICT, KW_RESTRICT_1, KW_RESTRICT_2,
        KW_ATOMIC => true,
        _ => false,
    }
}

fn is_storage(word: i64) -> bool {
    match word {
        KW_TYPEDEF, KW_EXTERN, KW_STATIC, KW_INLINE, KW_INLINE_1, KW_INLINE_2, KW_REGISTER, KW_AUTO, KW_NORETURN,
        KW_THREAD_LOCAL, KW_THREAD_LOCAL_1, KW_ALIGNAS, KW_ATTRIBUTE, KW_ATTRIBUTE_1, KW_EXTENSION => true,
        _ => false,
    }
}

fn starts_type(u: const Unit&, token: Token) -> bool {
    if token.kind != NAME { return false; }
    if is_type_word(u, token.word) { return true; }
    let symbol = lookup_token(u, token);
    symbol >= 0 && (u.symbols[symbol].kind == TYPE_SYMBOL || find_template(u, token) >= 0)
}

// __attribute__((...)). Only `packed` has a meaning here.
fn attributes(u: Unit&) -> bool {
    var packed = false;
    while accept_name(u, KW_ATTRIBUTE) || accept_name(u, KW_ATTRIBUTE_1) {
        let first = u.at;
        skip_parentheses(u);
        for t in u.tokens[first..u.at] {
            if t.kind == NAME && (spelling(u, t) == "packed" || spelling(u, t) == "__packed__") { packed = true; }
        }
    }
    packed
}

fn skip_parentheses(u: Unit&) {
    expect(u, '(');
    var depth = 1;
    while depth > 0 {
        let t = token(u);
        if t.kind == END { fail(u, "unbalanced parentheses"); }
        if is_punctuator(t, '(') { depth += 1; }
        if is_punctuator(t, ')') { depth -= 1; }
        u.at += 1;
    }
}

recursive fn specifiers(u: Unit&) -> Specifiers {
    var storage = 0;
    var ty = -1;
    // Basic type words, counted: long, short, signed, unsigned, other.
    var long = 0;
    var short = false;
    var signed = false;
    var unsigned = false;
    var basic = -1;
    loop {
        let t = token(u);
        if t.kind != NAME { break; }
        let word: i64 = t.word;
        if is_type_word(u, word) {
            u.at += 1;
            match word {
                KW_TYPEDEF => { storage |= IS_TYPEDEF; },
                KW_EXTERN => { storage |= IS_EXTERN; },
                KW_STATIC => { storage |= IS_STATIC; },
                KW_CONSTEXPR => { storage |= IS_CONSTEXPR; },
                KW_CONST, KW_CONST_1 => { storage |= IS_CONST; },
                KW_AUTO => { if u.cplusplus { ty = new_type(u, Type { kind: DEPENDENT, .. }); } },
                KW_TYPENAME => { ty = named_type(u); },
                KW_CLASS => { ty = record_specifier(u, false); },
                KW_ATTRIBUTE, KW_ATTRIBUTE_1, KW_ALIGNAS => { skip_parentheses(u); },
                KW_LONG => { long += 1; },
                KW_SHORT => { short = true; },
                KW_SIGNED, KW_SIGNED_1 => { signed = true; },
                KW_UNSIGNED => { unsigned = true; },
                KW_VOID => { basic = VOID; }, KW_CHAR => { basic = I8; }, KW_INT => { basic = I32; },
                KW_FLOAT => { basic = F32; }, KW_DOUBLE => { basic = F64; }, KW_BOOL, KW_BOOL_1 => { basic = BOOL; }, KW_WCHAR_T => { basic = I32; },
                KW_STRUCT => { ty = record_specifier(u, false); },
                KW_UNION => { ty = record_specifier(u, true); },
                KW_ENUM => { ty = enum_specifier(u); },
                KW_TYPEOF, KW_TYPEOF_1, KW_TYPEOF_2, KW_DECLTYPE => { ty = typeof_specifier(u); },
                _ => {},
            }
            continue;
        }
        let seen = ty >= 0 || basic >= 0 || long > 0 || short || signed || unsigned;
        if seen || !starts_type(u, t) { break; }
        ty = named_type(u);
    }
    if ty < 0 { ty = basic_type(u, basic, long, short, signed, unsigned); }
    Specifiers { ty: ty, storage: storage }
}

fn basic_type(u: Unit&, basic: i64, long: i64, short: bool, signed: bool, unsigned: bool) -> i64 {
    if basic < 0 && long == 0 && !short && !signed && !unsigned { fail(u, "expected a type"); }
    if basic == VOID || basic == BOOL || basic == F32 { return basic; }
    if basic == F64 {
        if long > 0 { fail(u, "long double is not supported"); }
        return F64;
    }
    let kind = if basic == I8 { I8 } else if short { I16 } else if long > 0 { I64 } else { I32 };
    if unsigned { kind+1 } else { kind }
}

recursive fn typeof_specifier(u: Unit&) -> i64 {
    expect(u, '(');
    let ty = if starts_type(u, token(u)) { type_name_here(u) } else { type_of(u, expression(u)) };
    expect(u, ')');
    ty
}

// A type name without a declared object, as in casts.
recursive fn type_name_here(u: Unit&) -> i64 {
    let base = specifiers(u);
    declarator(u, base.ty).ty
}

// ---- records and enumerations --------------------------------------------

// Finds the tag or declares it. A definition declares one in this scope.
fn tagged_type(u: Unit&, word: i64, defines: bool) -> i64 {
    if word >= 0 {
        let known: i64 = u.tag_of[word];
        if known >= 0 && (!defines || u.symbols[known].scope == u.scope) { return u.symbols[known].ty; }
    }
    let ty = new_type(u, Type { kind: RECORD, word: word as i32, complete: false, .. });
    if word >= 0 {
        let _ = declare(u, TAG_SYMBOL, word, ty, 0);
        if u.cplusplus { let _ = declare(u, TYPE_SYMBOL, word, ty, 0); }
    }
    ty
}

recursive fn record_specifier(u: Unit&, overlaps: bool) -> i64 {
    var packed = attributes(u);
    var word = -1;
    if is_identifier(u, token(u)) { word = identifier(u); }
    if u.cplusplus && (at(u, '{') || at(u, ':')) {
        let ty = tagged_type(u, word, true);
        if u.types[ty].complete { fail(u, "class is defined twice"); }
        let class = new_class(u, ty, word);
        class_body(u, ty, class, overlaps, packed);
        return ty;
    }
    if !at(u, '{') {
        if word < 0 { fail(u, "expected a structure"); }
        return tagged_type(u, word, at(u, ';'));
    }
    let ty = tagged_type(u, word, true);
    if u.types[ty].complete { fail(u, "structure is defined twice"); }
    u.at += 1;
    // Members are chained in one step at the end, since a nested record
    // adds members of its own in between.
    var last = -1;
    while !accept(u, '}') {
        if at_assertion(u) { static_assertion(u); continue; }
        let base = specifiers(u);
        // An unnamed record contributes its members.
        if accept(u, ';') {
            if is_record(u, base.ty) { last = link_member(u, ty, last, Member { word: -1, ty: base.ty as i32, offset: 0, .. }); }
            continue;
        }
        loop {
            var declared = if at(u, ':') { Declared { ty: base.ty, .. } } else { declarator(u, base.ty) };
            var bits = -1;
            if accept(u, ':') {
                if !is_integer(u, declared.ty) { fail(u, "bit-field of another type than an integer"); }
                bits = integer_constant(u, ternary(u));
            }
            let _ = attributes(u);
            if bits < 0 && !u.types[declared.ty].complete && !(kind_of(u, declared.ty) == ARRAY && at(u, ';')) {
                fail(u, "member has an incomplete type");
            }
            last = link_member(u, ty, last, Member { word: declared.word as i32, ty: declared.ty as i32, offset: 0,
                                                     bits: if bits < 0 { 0 } else if bits == 0 { -1 } else { bits as i32 }, .. });
            if !accept(u, ',') { break; }
        }
        expect(u, ';');
    }
    if attributes(u) { packed = true; }
    u.types[ty].overlaps = overlaps;
    lay_out(u, ty, overlaps, packed);
    ty
}

fn link_member(u: Unit&, ty: i64, last: i64, member: Member) -> i64 {
    u.members.push(member);
    let index = u.members.len-1;
    if last >= 0 { u.members[last].next = index as i32; } else { u.types[ty].first = index as i32; }
    index
}

// Offsets as the System V ABI assigns them, bit-fields included.
fn lay_out(u: Unit&, ty: i64, overlaps: bool, packed: bool) {
    var bits = 0;
    var size = 0;
    var align = 1;
    var i: i64 = u.types[ty].first;
    while i >= 0 {
        let member = u.members[i];
        let width = size_of(u, member.ty)*8;
        let natural: i64 = if packed { 1 } else { u.types[member.ty].align };
        if overlaps { bits = 0; }
        if member.bits < 0 { bits = align_up(bits, width); }
        else if member.bits > 0 {
            if bits/width != (bits+member.bits-1)/width { bits = align_up(bits, width); }
            u.members[i].offset = (bits/width*(width/8)) as i32;
            u.members[i].shift = (bits%width) as i32;
            bits += member.bits;
        } else {
            bits = align_up(bits, natural*8);
            u.members[i].offset = (bits/8) as i32;
            bits += width;
        }
        if member.bits >= 0 { align = max(align, natural); }
        size = max(size, bits);
        i = member.next;
    }
    let bytes = align_up((size+7)/8, align);
    if bytes > MAX_DATA { fail(u, "structure is too large"); }
    u.types[ty].size = bytes as i32;
    u.types[ty].align = align as i32;
    u.types[ty].complete = true;
}

// Enumerations use unsigned int unless a value is negative or too large.
recursive fn enum_specifier(u: Unit&) -> i64 {
    let _ = attributes(u);
    let scoped = u.cplusplus && (accept_name(u, KW_CLASS) || accept_name(u, KW_STRUCT));
    var word = -1;
    if is_identifier(u, token(u)) { word = identifier(u); }
    // C++ and C23 can give the type.
    let chosen = if accept(u, ':') { specifiers(u).ty } else if scoped { I32 } else { -1 };
    if !accept(u, '{') {
        if word < 0 { fail(u, "expected an enumeration"); }
        let known: i64 = u.tag_of[word];
        // Used before its definition, as compilers permit.
        if known >= 0 { return u.symbols[known].ty; }
        return if chosen >= 0 { chosen } else { U32 };
    }
    let first = u.visible.len;
    if scoped { enter_scope(u); }
    let first_symbol = u.symbols.len;
    var next = 0;
    var least = 0;
    var most = 0;
    while !accept(u, '}') {
        let name = identifier(u);
        let _ = attributes(u);
        if accept(u, '=') { next = integer_constant(u, ternary(u)); }
        let ty = if chosen >= 0 { chosen } else if next >= -0x80000000 && next <= 0x7fffffff { I32 } else if next >= 0 && next <= 0xffffffff { U32 } else { I64 };
        let _ = declare(u, CONSTANT_SYMBOL, name, ty, next);
        least = min(least, next);
        most = max(most, next);
        next += 1;
        if !accept(u, ',') { expect(u, '}'); break; }
    }
    let _ = attributes(u);
    let past_symbol = u.symbols.len;
    if scoped { leave_scope(u); }
    let kind = if chosen >= 0 { chosen } else if least >= 0 && most <= 0xffffffff { U32 } else if least >= -0x80000000 && most <= 0x7fffffff { I32 } else { I64 };
    if word < 0 { return kind; }
    let _ = declare(u, TAG_SYMBOL, word, kind, 0);
    if u.cplusplus { declare_enumeration(u, word, kind, first_symbol, past_symbol); }
    kind
}

// The name as a type, with a class for the constants of `name::constant`.
fn declare_enumeration(u: Unit&, word: i64, kind: i64, first: i64, past: i64) {
    u.classes.push(Class { ty: kind as i32, word: word as i32, .. });
    let class = u.classes.len-1;
    let _ = declare(u, TYPE_SYMBOL, word, kind, class+1);
    for i in first..past {
        let symbol = u.symbols[i];
        if symbol.kind == CONSTANT_SYMBOL { add_nested(u, class, symbol); }
    }
}

recursive fn static_assertion(u: Unit&) {
    u.at += 1;
    expect(u, '(');
    if integer_constant(u, ternary(u)) == 0 { fail(u, "static assertion failed"); }
    if accept(u, ',') { while token(u).kind == STRING { u.at += 1; } }
    expect(u, ')');
    let _ = accept(u, ';');
}

// ---- declarators ---------------------------------------------------------

// A parenthesis opens a nested declarator unless a parameter list can
// start there.
fn opens_declarator(u: const Unit&) -> bool {
    if !at(u, '(') { return false; }
    let next = ahead(u, 1);
    if at_method_pointer(u, u.at+1) { return true; }
    is_punctuator(next, '*') || is_punctuator(next, '(') || is_punctuator(next, '&') ||
        (next.kind == NAME && !starts_type(u, next)) || is_name(next, KW_ATTRIBUTE)
}

// `Class::*`, a pointer to a method.
fn at_method_pointer(u: const Unit&, at: i64) -> bool {
    u.cplusplus && follows(u, at+1, SCOPE) && follows(u, at+2, '*') && starts_type(u, u.tokens[at])
}

recursive fn declarator(u: Unit&, base: i64) -> Declared {
    var ty = base;
    loop {
        if accept(u, '*') { ty = pointer_to(u, ty); }
        else if u.cplusplus && (accept(u, '&') || accept(u, AND_AND)) { ty = reference_to(u, ty); }
        else if at_method_pointer(u, u.at) {
            let class = class_index(u, named_type(u));
            u.at += 2;
            if class < 0 || kind_of(u, ty) != FUNCTION { fail(u, "pointers to data members are not supported"); }
            ty = method_type(u, class, ty);
            ty = pointer_to(u, ty);
        }
        else if token(u).kind == NAME && is_qualifier(token(u).word) { u.at += 1; }
        else if at_name(u, KW_ATTRIBUTE) { let _ = attributes(u); }
        else { break; }
    }
    if opens_declarator(u) {
        // The part after the parentheses applies first.
        let inner = u.at+1;
        skip_parentheses(u);
        ty = declarator_suffix(u, ty);
        let past = u.at;
        u.at = inner;
        let result = declarator(u, ty);
        expect(u, ')');
        u.at = past;
        return result;
    }
    var word = -1;
    var owner = -1;
    if u.cplusplus {
        if token(u).kind == NAME && is_punctuator(ahead(u, 1), SCOPE) {
            owner = class_index(u, named_type(u));
            if owner < 0 { fail(u, "expected a class"); }
            expect(u, SCOPE);
        }
        if accept_name(u, KW_OPERATOR) { word = operator_name(u); }
        else if accept(u, '~') { u.at += 1; word = DESTRUCTOR; }
    }
    if word < 0 && is_identifier(u, token(u)) { word = identifier(u); }
    if owner >= 0 && word == u.classes[owner].word { word = CONSTRUCTOR; }
    // Parameters of a method see the names of its class.
    if owner >= 0 { enter_scope(u); declare_members(u, u.classes[owner].ty); }
    ty = declarator_suffix(u, ty);
    if owner >= 0 { leave_scope(u); }
    Declared { ty: ty, word: word, owner: owner }
}

recursive fn declarator_suffix(u: Unit&, base: i64) -> i64 {
    if at(u, '(') {
        // `T x(value)` gives x a value.
        let declares = !u.cplusplus || is_punctuator(ahead(u, 1), ')') || is_punctuator(ahead(u, 1), ELLIPSIS) || starts_type_at(u, u.at+1);
        return if declares { function_suffix(u, base) } else { base };
    }
    if accept(u, '[') {
        while token(u).kind == NAME && (is_qualifier(token(u).word) || at_name(u, KW_STATIC)) { u.at += 1; }
        var count = -1;
        if !at(u, ']') {
            count = integer_constant(u, expression(u));
            if count < 0 { fail(u, "negative array length"); }
        }
        expect(u, ']');
        let element = declarator_suffix(u, base);
        if !u.types[element].complete { fail(u, "array of an incomplete type"); }
        return array_of(u, element, count);
    }
    let _ = attributes(u);
    base
}

const MAX_ARGUMENTS = 64;

recursive fn function_suffix(u: Unit&, result: i64) -> i64 {
    expect(u, '(');
    var list: i32[..192] = [];
    var variadic = false;
    var count = 0;
    if at(u, ')') { count = if u.cplusplus { 0 } else { -1 }; }
    else if at_name(u, KW_VOID) && is_punctuator(ahead(u, 1), ')') { u.at += 1; }
    else {
        loop {
            if accept(u, ELLIPSIS) { variadic = true; break; }
            let base = specifiers(u);
            let declared = declarator(u, base.ty);
            var ty = decayed(u, declared.ty);
            if class_index(u, ty) >= 0 { ty = passed(u, ty); }
            if count == MAX_ARGUMENTS { fail(u, "too many parameters"); }
            list.push(ty as i32);
            list.push(declared.word as i32);
            var default = -1;
            if accept(u, '=') { default = u.at; skip_until(u, ',', ')'); }
            list.push(default as i32);
            count += 1;
            if !accept(u, ',') { break; }
        }
    }
    expect(u, ')');
    let _ = attributes(u);
    var returned = result;
    while u.cplusplus && (at_name(u, KW_CONST) || at_name(u, KW_NOEXCEPT) || at_name(u, KW_OVERRIDE) || at_name(u, KW_MUTABLE)) { u.at += 1; }
    if u.cplusplus && accept(u, ARROW) { returned = type_name_here(u); }
    let first = u.parameters.len;
    u.parameters.append(list);
    new_type(u, Type { kind: FUNCTION, size: 1, align: 1, base: returned as i32, count: count as i32,
                      first: first as i32, variadic: variadic, .. })
}

// ---- file scope ----------------------------------------------------------

fn find_function(u: const Unit&, name: const u8[:]) -> i64 {
    let slot = find_word(u, name, name_hash(name));
    if u.word_slots[slot] < 0 { return -1; }
    let index = lookup(u, u.word_slots[slot]);
    if index < 0 || u.symbols[index].kind != FUNCTION_SYMBOL { return -1; }
    u.symbols[index].value
}

fn declare_function(u: Unit&, word: i64, ty: i64) -> i64 {
    let index = lookup(u, word);
    if index >= 0 && u.symbols[index].kind == FUNCTION_SYMBOL {
        let function = if u.cplusplus { same_overload(u, u.symbols[index].value, ty) } else { u.symbols[index].value };
        // Keep the declaration that knows the parameters.
        if u.types[ty].count >= 0 || u.types[u.functions[function].ty].count < 0 {
            keep_defaults(u, u.functions[function].ty, ty);
            u.functions[function].ty = ty as i32;
            u.symbols[index].ty = ty as i32;
        }
        return function;
    }
    u.functions.push(Function { word: word as i32, ty: ty as i32, .. });
    let function = u.functions.len-1;
    let scope = u.scope;
    u.scope = 0;
    let _ = declare(u, FUNCTION_SYMBOL, word, ty, function);
    u.scope = scope;
    function
}

// The overload with these parameters, which is new if there is none.
fn same_overload(u: Unit&, first: i64, ty: i64) -> i64 {
    var last = first;
    loop {
        if same_parameters(u, u.functions[last].ty, ty) { return last; }
        if u.functions[last].overload < 0 { break; }
        last = u.functions[last].overload;
    }
    u.functions.push(Function { word: u.functions[first].word, ty: ty as i32, .. });
    u.functions[last].overload = (u.functions.len-1) as i32;
    u.functions.len-1
}

// A later declaration does not repeat default arguments.
fn keep_defaults(u: Unit&, known: i64, ty: i64) {
    let from: i64 = u.types[known].first;
    let to: i64 = u.types[ty].first;
    for i in min(u.types[known].count, u.types[ty].count) {
        let default = u.parameters[from+i*PARAMETER+2];
        if default >= 0 { u.parameters[to+i*PARAMETER+2] = default; }
    }
}

// `Type Class::name = value`, where the class already has the storage.
recursive fn define_member(u: Unit&, declared: Declared) {
    let nested = find_nested(u, u.classes[declared.owner].ty, declared.word);
    if nested < 0 || u.nested[nested].kind == TYPE_SYMBOL { fail(u, "no such member in the class"); }
    if u.nested[nested].kind == CONSTANT_SYMBOL || (!at(u, '=') && !at(u, '{') && !at(u, '(')) { return; }
    initialized_object(u, u.nested[nested].ty, u.nested[nested].value);
}

fn declare_global(u: Unit&, declared: Declared, storage: i64) {
    let word = declared.word;
    var index = lookup(u, word);
    if index < 0 || u.symbols[index].kind != GLOBAL_SYMBOL || u.symbols[index].scope != u.scope {
        index = declare(u, GLOBAL_SYMBOL, word, declared.ty, -1);
    }
    var ty = declared.ty;
    if u.cplusplus && storage & IS_EXTERN == 0 && (is_auto(u, ty) || is_reference(u, ty)) { fail(u, "unsupported type of a static object"); }
    let constructs = u.cplusplus && storage & IS_EXTERN == 0 && needs_construction(u, ty);
    if accept(u, '=') || constructs || (u.cplusplus && (at(u, '{') || at(u, '('))) {
        let steps = u.startup.len;
        let address, full = static_object(u, ty);
        if storage & IS_CONST != 0 && is_const_object(u, full) && u.startup.len == steps { note_constant(u, address, size_of(u, full)); }
        // A tentative definition may already have been used as a constant.
        if u.symbols[index].value > 0 { move_object(u, address, u.symbols[index].value, size_of(u, full)); }
        else { u.symbols[index].value = address; }
        ty = full;
    } else if storage & IS_EXTERN == 0 && u.types[ty].complete && u.symbols[index].value < 0 {
        u.symbols[index].value = allocate(u, size_of(u, ty), u.types[ty].align);
    }
    if u.types[ty].complete { u.symbols[index].ty = ty as i32; }
}

// Of a pointer, `const` in front describes what it points at.
fn is_const_object(u: const Unit&, ty: i64) -> bool {
    var element = ty;
    while kind_of(u, element) == ARRAY { element = base_of(u, element); }
    is_scalar(u, element) == false || is_integer(u, element)
}

fn move_object(u: Unit&, from: i64, to: i64, size: i64) {
    for i in size { u.data[to-code::DATA_BASE+i] = u.data[from-code::DATA_BASE+i]; }
}

recursive fn external_declaration(u: Unit&) {
    if accept(u, ';') { return; }
    if at_assertion(u) { static_assertion(u); return; }
    if at_name(u, KW_EXTENSION) { u.at += 1; }
    if at_name(u, KW_TEMPLATE) { template_declaration(u); return; }
    if at_name(u, KW_USING) { type_alias(u); return; }
    if at_special_method(u) { define_special(u); return; }
    if at_name(u, KW_ASM) || at_name(u, KW_ASM_1) { fail(u, "assembly is not supported"); }
    let base = specifiers(u);
    if accept(u, ';') { return; }
    loop {
        let declared = declarator(u, base.ty);
        if declared.word < 0 { fail(u, "expected a declaration"); }
        if base.storage & IS_TYPEDEF != 0 { let _ = declare(u, TYPE_SYMBOL, declared.word, declared.ty, 0); }
        else if kind_of(u, declared.ty) == FUNCTION {
            if declared.owner >= 0 { define_method(u, declared.owner, declared.word, declared.ty); return; }
            let function = declare_function(u, declared.word, declared.ty);
            if at(u, '{') { function_body(u, function, declared.ty); return; }
        }
        else if declared.owner >= 0 { define_member(u, declared); }
        else { declare_global(u, declared, base.storage); }
        if !accept(u, ',') { break; }
    }
    expect(u, ';');
}

// `Class::Class(...)` or `Class::~Class()`, which have no result type.
fn at_special_method(u: const Unit&) -> bool {
    if !u.cplusplus || token(u).kind != NAME || !is_punctuator(ahead(u, 1), SCOPE) { return false; }
    is_punctuator(ahead(u, 2), '~') || (ahead(u, 2).word == token(u).word && is_punctuator(ahead(u, 3), '('))
}

recursive fn define_special(u: Unit&) {
    let class = class_index(u, named_type(u));
    if class < 0 { fail(u, "expected a class"); }
    expect(u, SCOPE);
    let destroys = accept(u, '~');
    u.at += 1;
    enter_scope(u);
    declare_members(u, u.classes[class].ty);
    let plain = function_suffix(u, VOID);
    leave_scope(u);
    define_method(u, class, if destroys { DESTRUCTOR } else { CONSTRUCTOR }, plain);
}

// What a function that starts puts aside.
struct Outer { function: i64, living: i64, choices: i64, nodes: i64, labels: i64 }

fn begin_function(u: Unit&, index: i64, ty: i64) -> Outer {
    let outer = Outer { function: u.current, living: u.living, choices: u.choices, nodes: u.nodes.len, labels: u.first_label_word };
    if outer.function >= 0 { u.functions[outer.function].nested = true; }
    u.current = index;
    u.living = 0;
    u.choices = 0;
    u.first_label_word = u.label_words.len;
    u.functions[index].ty = ty as i32;
    u.functions[index].first_local = u.locals.len as i32;
    u.functions[index].first_label = u.label_count as i32;
    enter_scope(u);
    let result: i64 = u.types[ty].base;
    if is_record(u, result) { u.functions[index].result = new_local(u, pointer_to(u, result)) as i32; }
    let count = max(u.types[ty].count, 0);
    for i in count {
        let at: i64 = u.types[ty].first+i*PARAMETER;
        let word: i64 = u.parameters[at+1];
        let local = new_local(u, u.parameters[at], word);
        if word >= 0 { let _ = declare(u, LOCAL_SYMBOL, word, u.parameters[at], local); }
    }
    u.functions[index].parameters = count;
    if u.types[ty].variadic { u.functions[index].rest = new_local(u, pointer_to(u, I8)) as i32; }
    outer
}

fn end_function(u: Unit&, index: i64, body: i64, outer: Outer) {
    leave_scope(u);
    let function .= u.functions[index];
    function.label_total = u.label_count as i32-function.first_label;
    function.body = body as i32;
    function.locals = (u.locals.len-function.first_local) as i32;
    function.weight = (u.nodes.len-outer.nodes) as i32;
    if function.parameters == 1 && is_integer(u, u.locals[function.first_local].ty) && is_integer(u, base_of(u, function.ty)) {
        for node in u.nodes[outer.nodes..] { if node.op == LOOP { function.searches = true; } }
    }
    u.current = outer.function;
    u.living = outer.living;
    u.choices = outer.choices;
    u.label_words.pop_n(u.label_words.len-u.first_label_word);
    u.first_label_word = outer.labels;
}

recursive fn function_body(u: Unit&, index: i64, ty: i64) {
    if u.functions[index].body >= 0 && !u.functions[index].library { fail(u, "function is defined twice"); }
    let opening = token(u);
    let outer = begin_function(u, index, ty);
    let entry = u.functions[index];
    var body = 0;
    if entry.owner >= 0 && (entry.word == CONSTRUCTOR || entry.word == DESTRUCTOR) {
        var list = list_block(u);
        method_prologue(u, index, list);
        add_statement(u, list, compound(u));
        body = list.compound;
    } else { body = compound(u); }
    for label in u.label_words[u.first_label_word..] { if !label.placed { fail(u, "goto to a missing label"); } }
    end_function(u, index, body, outer);
    u.functions[index].library = !starts_with(file_name(u, opening), "/");
}
