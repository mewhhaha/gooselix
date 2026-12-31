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

const IS_TYPEDEF = 1;
const IS_EXTERN = 2;
const IS_STATIC = 4;

struct Specifiers { ty: i64, storage: i64 = 0 }

struct Declared { ty: i64, word: i64 = -1 }

// ---- specifiers ----------------------------------------------------------

fn at_assertion(u: const Unit&) -> bool {
    at_name(u,KW_STATIC_ASSERT) || (u.cplusplus && at_name(u,KW_STATIC_ASSERT_1))
}

fn is_type_word(u: const Unit&, word: i64) -> bool {
    match word {
        KW_BOOL_1, KW_WCHAR_T => u.cplusplus,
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
    if is_type_word(u,token.word) { return true; }
    let symbol = lookup(u,token.word);
    symbol >= 0 && u.symbols[symbol].kind == TYPE_SYMBOL
}

// __attribute__((...)). Only `packed` has a meaning here.
fn attributes(u: Unit&) -> bool {
    var packed = false;
    while accept_name(u,KW_ATTRIBUTE) || accept_name(u,KW_ATTRIBUTE_1) {
        let first = u.at;
        skip_parentheses(u);
        for t in u.tokens[first..u.at] {
            if t.kind == NAME && (spelling(u,t) == "packed" || spelling(u,t) == "__packed__") { packed = true; }
        }
    }
    packed
}

fn skip_parentheses(u: Unit&) {
    expect(u,'(');
    var depth = 1;
    while depth > 0 {
        let t = token(u);
        if t.kind == END { fail(u,"unbalanced parentheses"); }
        if is_punctuator(t,'(') { depth += 1; }
        if is_punctuator(t,')') { depth -= 1; }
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
        if is_type_word(u,word) {
            u.at += 1;
            match word {
                KW_TYPEDEF => { storage |= IS_TYPEDEF; },
                KW_EXTERN => { storage |= IS_EXTERN; },
                KW_STATIC => { storage |= IS_STATIC; },
                KW_ATTRIBUTE, KW_ATTRIBUTE_1, KW_ALIGNAS => { skip_parentheses(u); },
                KW_LONG => { long += 1; },
                KW_SHORT => { short = true; },
                KW_SIGNED, KW_SIGNED_1 => { signed = true; },
                KW_UNSIGNED => { unsigned = true; },
                KW_VOID => { basic = VOID; }, KW_CHAR => { basic = I8; }, KW_INT => { basic = I32; },
                KW_FLOAT => { basic = F32; }, KW_DOUBLE => { basic = F64; }, KW_BOOL, KW_BOOL_1 => { basic = BOOL; }, KW_WCHAR_T => { basic = I32; },
                KW_STRUCT => { ty = record_specifier(u,false); },
                KW_UNION => { ty = record_specifier(u,true); },
                KW_ENUM => { ty = enum_specifier(u); },
                KW_TYPEOF, KW_TYPEOF_1, KW_TYPEOF_2 => { ty = typeof_specifier(u); },
                _ => {},
            }
            continue;
        }
        let seen = ty >= 0 || basic >= 0 || long > 0 || short || signed || unsigned;
        if seen || !starts_type(u,t) { break; }
        ty = u.symbols[lookup(u,word)].ty;
        u.at += 1;
    }
    if ty < 0 { ty = basic_type(u,basic,long,short,signed,unsigned); }
    Specifiers { ty: ty, storage: storage }
}

fn basic_type(u: Unit&, basic: i64, long: i64, short: bool, signed: bool, unsigned: bool) -> i64 {
    if basic < 0 && long == 0 && !short && !signed && !unsigned { fail(u,"expected a type"); }
    if basic == VOID || basic == BOOL || basic == F32 { return basic; }
    if basic == F64 {
        if long > 0 { fail(u,"long double is not supported"); }
        return F64;
    }
    let kind = if basic == I8 { I8 } else if short { I16 } else if long > 0 { I64 } else { I32 };
    if unsigned { kind+1 } else { kind }
}

recursive fn typeof_specifier(u: Unit&) -> i64 {
    expect(u,'(');
    let ty = if starts_type(u,token(u)) { type_name_here(u) } else { type_of(u,expression(u)) };
    expect(u,')');
    ty
}

// A type name without a declared object, as in casts.
recursive fn type_name_here(u: Unit&) -> i64 {
    let base = specifiers(u);
    declarator(u,base.ty).ty
}

// ---- records and enumerations --------------------------------------------

// Finds the tag or declares it. A definition declares one in this scope.
fn tagged_type(u: Unit&, word: i64, defines: bool) -> i64 {
    if word >= 0 {
        let known: i64 = u.tag_of[word];
        if known >= 0 && (!defines || u.symbols[known].scope == u.scope) { return u.symbols[known].ty; }
    }
    let ty = new_type(u,Type { kind: RECORD, word: word as i32, complete: false, .. });
    if word >= 0 { let _ = declare(u,TAG_SYMBOL,word,ty,0); }
    ty
}

recursive fn record_specifier(u: Unit&, overlaps: bool) -> i64 {
    var packed = attributes(u);
    var word = -1;
    if is_identifier(u,token(u)) { word = identifier(u); }
    if !at(u,'{') {
        if word < 0 { fail(u,"expected a structure"); }
        return tagged_type(u,word,at(u,';'));
    }
    let ty = tagged_type(u,word,true);
    if u.types[ty].complete { fail(u,"structure is defined twice"); }
    u.at += 1;
    // Members are chained in one step at the end, since a nested record
    // adds members of its own in between.
    var first = -1;
    var last = -1;
    while !accept(u,'}') {
        if at_assertion(u) { static_assertion(u); continue; }
        let base = specifiers(u);
        // An unnamed record contributes its members.
        if accept(u,';') {
            if is_record(u,base.ty) { last = link_member(u,first,last,Member { word: -1, ty: base.ty as i32, offset: 0, .. }); }
            if first < 0 { first = last; }
            continue;
        }
        loop {
            var declared = if at(u,':') { Declared { ty: base.ty, .. } } else { declarator(u,base.ty) };
            var bits = -1;
            if accept(u,':') { bits = integer_constant(u,ternary(u)); }
            let _ = attributes(u);
            if bits < 0 && !u.types[declared.ty].complete && !(kind_of(u,declared.ty) == ARRAY && at(u,';')) {
                fail(u,"member has an incomplete type");
            }
            last = link_member(u,first,last,Member { word: declared.word as i32, ty: declared.ty as i32, offset: 0,
                                                     bits: if bits < 0 { 0 } else if bits == 0 { -1 } else { bits as i32 }, .. });
            if first < 0 { first = last; }
            if !accept(u,',') { break; }
        }
        expect(u,';');
    }
    if attributes(u) { packed = true; }
    u.types[ty].first = first as i32;
    u.types[ty].overlaps = overlaps;
    lay_out(u,ty,overlaps,packed);
    ty
}

fn link_member(u: Unit&, first: i64, last: i64, member: Member) -> i64 {
    u.members.push(member);
    let index = u.members.len-1;
    if first >= 0 { u.members[last].next = index as i32; }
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
        let width = size_of(u,member.ty)*8;
        let natural: i64 = if packed { 1 } else { u.types[member.ty].align };
        if overlaps { bits = 0; }
        if member.bits < 0 { bits = align_up(bits,width); }
        else if member.bits > 0 {
            if bits/width != (bits+member.bits-1)/width { bits = align_up(bits,width); }
            u.members[i].offset = (bits/width*(width/8)) as i32;
            u.members[i].shift = (bits%width) as i32;
            bits += member.bits;
        } else {
            bits = align_up(bits,natural*8);
            u.members[i].offset = (bits/8) as i32;
            bits += width;
        }
        if member.bits >= 0 { align = max(align,natural); }
        size = max(size,bits);
        i = member.next;
    }
    let bytes = align_up((size+7)/8,align);
    if bytes > MAX_DATA { fail(u,"structure is too large"); }
    u.types[ty].size = bytes as i32;
    u.types[ty].align = align as i32;
    u.types[ty].complete = true;
}

// Enumerations use unsigned int unless a value is negative or too large.
recursive fn enum_specifier(u: Unit&) -> i64 {
    let _ = attributes(u);
    var word = -1;
    if is_identifier(u,token(u)) { word = identifier(u); }
    if !accept(u,'{') {
        if word < 0 { fail(u,"expected an enumeration"); }
        let known: i64 = u.tag_of[word];
        // Used before its definition, as compilers permit.
        if known >= 0 { return u.symbols[known].ty; }
        return U32;
    }
    var next = 0;
    var least = 0;
    var most = 0;
    while !accept(u,'}') {
        let name = identifier(u);
        let _ = attributes(u);
        if accept(u,'=') { next = integer_constant(u,ternary(u)); }
        let ty = if next >= -0x80000000 && next <= 0x7fffffff { I32 } else if next >= 0 && next <= 0xffffffff { U32 } else { I64 };
        let _ = declare(u,CONSTANT_SYMBOL,name,ty,next);
        least = min(least,next);
        most = max(most,next);
        next += 1;
        if !accept(u,',') { expect(u,'}'); break; }
    }
    let _ = attributes(u);
    let kind = if least >= 0 && most <= 0xffffffff { U32 } else if least >= -0x80000000 && most <= 0x7fffffff { I32 } else { I64 };
    if word >= 0 { let _ = declare(u,TAG_SYMBOL,word,kind,0); }
    kind
}

recursive fn static_assertion(u: Unit&) {
    u.at += 1;
    expect(u,'(');
    if integer_constant(u,ternary(u)) == 0 { fail(u,"static assertion failed"); }
    if accept(u,',') { while token(u).kind == STRING { u.at += 1; } }
    expect(u,')');
    let _ = accept(u,';');
}

// ---- declarators ---------------------------------------------------------

// A parenthesis opens a nested declarator unless a parameter list can
// start there.
fn opens_declarator(u: const Unit&) -> bool {
    if !at(u,'(') { return false; }
    let next = ahead(u,1);
    is_punctuator(next,'*') || is_punctuator(next,'(') || is_punctuator(next,'&') ||
        (next.kind == NAME && !starts_type(u,next)) || is_name(next,KW_ATTRIBUTE)
}

recursive fn declarator(u: Unit&, base: i64) -> Declared {
    var ty = base;
    loop {
        if accept(u,'*') { ty = pointer_to(u,ty); }
        else if token(u).kind == NAME && is_qualifier(token(u).word) { u.at += 1; }
        else if at_name(u,KW_ATTRIBUTE) { let _ = attributes(u); }
        else { break; }
    }
    if opens_declarator(u) {
        // The part after the parentheses applies first.
        let inner = u.at+1;
        skip_parentheses(u);
        ty = declarator_suffix(u,ty);
        let past = u.at;
        u.at = inner;
        let result = declarator(u,ty);
        expect(u,')');
        u.at = past;
        return result;
    }
    var word = -1;
    if is_identifier(u,token(u)) { word = identifier(u); }
    Declared { ty: declarator_suffix(u,ty), word: word }
}

recursive fn declarator_suffix(u: Unit&, base: i64) -> i64 {
    if at(u,'(') { return function_suffix(u,base); }
    if accept(u,'[') {
        while token(u).kind == NAME && (is_qualifier(token(u).word) || at_name(u,KW_STATIC)) { u.at += 1; }
        var count = -1;
        if !at(u,']') {
            count = integer_constant(u,expression(u));
            if count < 0 { fail(u,"negative array length"); }
        }
        expect(u,']');
        let element = declarator_suffix(u,base);
        if !u.types[element].complete { fail(u,"array of an incomplete type"); }
        return array_of(u,element,count);
    }
    let _ = attributes(u);
    base
}

const MAX_ARGUMENTS = 64;

recursive fn function_suffix(u: Unit&, result: i64) -> i64 {
    expect(u,'(');
    var list: i32[..128] = [];
    var variadic = false;
    var count = 0;
    if at(u,')') { count = if u.cplusplus { 0 } else { -1 }; }
    else if at_name(u,KW_VOID) && is_punctuator(ahead(u,1),')') { u.at += 1; }
    else {
        loop {
            if accept(u,ELLIPSIS) { variadic = true; break; }
            let base = specifiers(u);
            let declared = declarator(u,base.ty);
            let ty = decayed(u,declared.ty);
            if count == MAX_ARGUMENTS { fail(u,"too many parameters"); }
            list.push(ty as i32);
            list.push(declared.word as i32);
            count += 1;
            if !accept(u,',') { break; }
        }
    }
    expect(u,')');
    let _ = attributes(u);
    let first = u.parameters.len;
    u.parameters.append(list);
    new_type(u,Type { kind: FUNCTION, size: 1, align: 1, base: result as i32, count: count as i32,
                      first: first as i32, variadic: variadic, .. })
}

// ---- file scope ----------------------------------------------------------

fn find_function(u: const Unit&, name: const u8[:]) -> i64 {
    let slot = find_word(u,name,name_hash(name));
    if u.word_slots[slot] < 0 { return -1; }
    let index = lookup(u,u.word_slots[slot]);
    if index < 0 || u.symbols[index].kind != FUNCTION_SYMBOL { return -1; }
    u.symbols[index].value
}

fn declare_function(u: Unit&, word: i64, ty: i64) -> i64 {
    let index = lookup(u,word);
    if index >= 0 && u.symbols[index].kind == FUNCTION_SYMBOL {
        let function = u.symbols[index].value;
        // Keep the declaration that knows the parameters.
        if u.types[ty].count >= 0 || u.types[u.functions[function].ty].count < 0 {
            u.functions[function].ty = ty as i32;
            u.symbols[index].ty = ty as i32;
        }
        return function;
    }
    u.functions.push(Function { word: word as i32, ty: ty as i32, .. });
    let function = u.functions.len-1;
    let scope = u.scope;
    u.scope = 0;
    let _ = declare(u,FUNCTION_SYMBOL,word,ty,function);
    u.scope = scope;
    function
}

fn declare_global(u: Unit&, declared: Declared, storage: i64) {
    let word = declared.word;
    var index = lookup(u,word);
    if index < 0 || u.symbols[index].kind != GLOBAL_SYMBOL || u.symbols[index].scope != u.scope {
        index = declare(u,GLOBAL_SYMBOL,word,declared.ty,-1);
    }
    var ty = declared.ty;
    if accept(u,'=') {
        let address, full = static_object(u,ty);
        // A tentative definition may already have been used as a constant.
        if u.symbols[index].value > 0 { move_object(u,address,u.symbols[index].value,size_of(u,full)); }
        else { u.symbols[index].value = address; }
        ty = full;
    } else if storage & IS_EXTERN == 0 && u.types[ty].complete && u.symbols[index].value < 0 {
        u.symbols[index].value = allocate(u,size_of(u,ty),u.types[ty].align);
    }
    if u.types[ty].complete { u.symbols[index].ty = ty as i32; }
}

fn move_object(u: Unit&, from: i64, to: i64, size: i64) {
    for i in size { u.data[to-code::DATA_BASE+i] = u.data[from-code::DATA_BASE+i]; }
}

recursive fn external_declaration(u: Unit&) {
    if accept(u,';') { return; }
    if at_assertion(u) { static_assertion(u); return; }
    if at_name(u,KW_EXTENSION) { u.at += 1; }
    if at_name(u,KW_ASM) || at_name(u,KW_ASM_1) { fail(u,"assembly is not supported"); }
    let base = specifiers(u);
    if accept(u,';') { return; }
    loop {
        let declared = declarator(u,base.ty);
        if declared.word < 0 { fail(u,"expected a declaration"); }
        if base.storage & IS_TYPEDEF != 0 { let _ = declare(u,TYPE_SYMBOL,declared.word,declared.ty,0); }
        else if kind_of(u,declared.ty) == FUNCTION {
            let function = declare_function(u,declared.word,declared.ty);
            if at(u,'{') { function_body(u,function,declared.ty); return; }
        }
        else { declare_global(u,declared,base.storage); }
        if !accept(u,',') { break; }
    }
    expect(u,';');
}

recursive fn function_body(u: Unit&, index: i64, ty: i64) {
    if u.functions[index].body >= 0 && !u.functions[index].library { fail(u,"function is defined twice"); }
    let opening = token(u);
    let outer = u.current;
    u.current = index;
    u.functions[index].ty = ty as i32;
    u.functions[index].first_local = u.locals.len as i32;
    u.functions[index].first_label = u.label_count as i32;
    u.label_words.clear();
    let before = u.nodes.len;
    enter_scope(u);
    let result: i64 = u.types[ty].base;
    if is_record(u,result) { u.functions[index].result = new_local(u,pointer_to(u,result)) as i32; }
    let count = max(u.types[ty].count,0);
    for i in count {
        let at: i64 = u.types[ty].first+i*2;
        let word: i64 = u.parameters[at+1];
        let local = new_local(u,u.parameters[at],word);
        if word >= 0 { let _ = declare(u,LOCAL_SYMBOL,word,u.parameters[at],local); }
    }
    u.functions[index].parameters = count;
    if u.types[ty].variadic { u.functions[index].rest = new_local(u,pointer_to(u,I8)) as i32; }
    let body = compound(u);
    leave_scope(u);
    for label in u.label_words { if !label.placed { fail(u,"goto to a missing label"); } }
    let function .= u.functions[index];
    function.library = !starts_with(file_name(u,opening),"/");
    function.label_total = u.label_count as i32-function.first_label;
    function.body = body as i32;
    function.locals = (u.locals.len-function.first_local) as i32;
    function.weight = (u.nodes.len-before) as i32;
    u.current = outer;
}
