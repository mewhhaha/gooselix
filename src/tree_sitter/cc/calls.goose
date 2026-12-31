// Code for functions and calls, inlined ones included.
namespace cc;
import std;
import tree_sitter.language;
import tree_sitter.opcodes;
import tree_sitter.cc.unit;
import tree_sitter.cc.types;
import tree_sitter.cc.nodes;
import tree_sitter.cc.places;
import tree_sitter.cc.emit;

// Nodes in a function that is always inlined.
const INLINE_WEIGHT = 48;
const INLINE_DEPTH = 12;

// ---- functions -----------------------------------------------------------

fn native_index(name: const u8[:]) -> i64 {
    var i = 0;
    for native in split(code::NATIVES,' ') { if native == name { return i; } i += 1; }
    -1
}

fn function_name(u: const Unit&, function: i64) -> const u8[:] { word_text(u,u.functions[function].word) }

// Queues a function for generation.
fn need(u: Unit&, function: i64) {
    if u.functions[function].entry != -1 { return; }
    let native = if u.functions[function].body < 0 { native_index(function_name(u,function)) } else { -1 };
    if native >= 0 { u.functions[function].entry = (language::NATIVE_ENTRY+native) as i32; return; }
    if u.functions[function].body < 0 { fail_undefined(u,u.functions[function].word); }
    u.functions[function].entry = -2;
    u.queue.push(function as i32);
}

fn function_address(u: Unit&, function: i64) -> i64 {
    need(u,function);
    code::FUNCTION_BASE+function
}

// Memory in the stack frame.
fn frame_space(u: Unit&, size: i64, align: i64) -> i64 {
    let offset = align_up(u.emit.frame,align);
    u.emit.frame = offset+size;
    u.emit.frame_size = max(u.emit.frame_size,u.emit.frame);
    offset
}

fn needs_memory(u: const Unit&, local: i64) -> bool {
    u.locals[local].addressed || is_aggregate(u,u.locals[local].ty)
}

fn give_home(u: Unit&, local: i64) {
    let ty: i64 = u.locals[local].ty;
    if needs_memory(u,local) {
        let offset = frame_space(u,max(size_of(u,ty),1),u.types[ty].align);
        u.homes[local] = Home { kind: IN_FRAME, value: offset, .. };
    } else { u.homes[local] = Home { kind: IN_REGISTER, register: grab(u) as i32, .. }; }
}

// `result` holds the address for a returned record.
fn give_homes(u: Unit&, function: Function, first: i64, result: i64) {
    for local in function.first_local+first..function.first_local+function.locals {
        if local == function.returned { u.homes[local] = Home { kind: AT_POINTER, register: result as i32, .. }; }
        else { give_home(u,local); }
    }
}

// The first locals are the address for a returned record, the parameters
// and the address of variable arguments.
fn argument_count(u: const Unit&, function: i64) -> i64 {
    let entry .= u.functions[function];
    entry.parameters+(if entry.result >= 0 { 1 } else { 0 })+(if entry.rest >= 0 { 1 } else { 0 })
}

fn function_code(u: Unit&, function: i64) {
    let entry = u.functions[function];
    let count = argument_count(u,function);
    u.emit = Emitter { function: function, body: function, top: count+1, frame_register: count, result_home: entry.result, .. };
    u.emit.first_label = u.label_at.len-entry.first_label;
    for _ in entry.label_total { u.label_at.push(-1); }
    let enter = u.code.len;
    put(u,code::ENTER,count);
    for i in count {
        let local: i64 = entry.first_local+i;
        let ty: i64 = u.locals[local].ty;
        if is_record(u,ty) { u.homes[local] = Home { kind: AT_POINTER, register: i as i32, .. }; }
        else if u.locals[local].addressed {
            give_home(u,local);
            store_place(u,Place { register: count, offset: u.homes[local].value, .. },ty,i);
        } else { u.homes[local] = Home { kind: IN_REGISTER, register: i as i32, .. }; }
    }
    give_homes(u,entry,count,0);
    u.functions[function].active = true;
    statement_code(u,entry.body);
    u.functions[function].active = false;
    put(u,code::RETURN,0);
    // Without a stack frame a call enters after the first instruction.
    let size = align_up(u.emit.frame_size,16);
    u.code[enter] = code::pack(code::ENTER,count,0,size);
    u.functions[function].entry = (if size > 0 { enter } else { enter+1 }) as i32;
}

// ---- calls ---------------------------------------------------------------

// A returned record goes to the address in the register `place`, or to space of its own.
recursive fn call_value(u: Unit&, node: i64, wanted: i64, place: i64 = -1) -> i64 {
    let entry = u.nodes[node];
    let callee = u.nodes[entry.a];
    if callee.op != FUNCTION_NODE {
        let method = lexer_method(u,callee);
        if method >= 0 { return lexer_call(u,entry,method,wanted); }
        return plain_call(u,entry,-1,wanted,place);
    }
    let function: i64 = callee.a;
    if u.functions[function].body < 0 {
        let name = function_name(u,function);
        if name == "__variable_arguments" { return into(u,u.homes[u.functions[u.emit.function].rest].register,wanted); }
        let native = native_index(name);
        if native < 0 { fail_undefined(u,u.functions[function].word); }
        return native_call(u,entry,native,wanted);
    }
    if can_inline(u,function,entry.value) { return inlined_call(u,entry,function,wanted,place); }
    plain_call(u,entry,function,wanted,place)
}

// Puts the next value of a window in place.
recursive fn argument(u: Unit&, node: i64) {
    let slot = u.emit.top;
    if is_record(u,type_of(u,node)) {
        // The callee owns its copy.
        let ty = type_of(u,node);
        let offset = frame_space(u,size_of(u,ty),8);
        let from = aggregate(u,node);
        u.emit.top = max(u.emit.top,slot+1);
        let copy = grab(u);
        put(u,code::ADD+code::IMMEDIATE,copy,u.emit.frame_register,offset);
        copy_bytes(u,copy,from,size_of(u,ty));
        move(u,slot,copy);
    } else { move(u,slot,value(u,node)); }
    u.emit.top = slot+1;
}

fn result_space(u: Unit&, ty: i64) {
    let offset = frame_space(u,size_of(u,ty),8);
    put(u,code::ADD+code::IMMEDIATE,grab(u),u.emit.frame_register,offset);
}

recursive fn plain_call(u: Unit&, entry: Node, function: i64, wanted: i64, place: i64) -> i64 {
    var target = -1;
    if function < 0 { target = grab(u); move(u,target,value(u,entry.a)); u.emit.top = target+1; }
    let window = u.emit.top;
    if is_record(u,entry.ty) { if place >= 0 { move(u,grab(u),place); } else { result_space(u,entry.ty); } }
    var fixed = entry.value;
    if function >= 0 { fixed = u.functions[function].parameters; }
    else {
        let ty = base_of(u,type_of(u,entry.a));
        if u.types[ty].count >= 0 { fixed = u.types[ty].count; }
    }
    let rest_size = (entry.value-fixed)*8;
    let rest = if rest_size > 0 { frame_space(u,rest_size,8) } else { 0 };
    var i: i64 = entry.b;
    var at = 0;
    while i >= 0 {
        let slot = u.emit.top;
        argument(u,i);
        if at >= fixed {
            put(u,code::STORE_64,slot,u.emit.frame_register,rest+(at-fixed)*8);
            u.emit.top = slot;
        }
        at += 1;
        i = u.nodes[i].next;
    }
    if rest_size > 0 { put(u,code::ADD+code::IMMEDIATE,grab(u),u.emit.frame_register,rest); }
    if function >= 0 {
        need(u,function);
        u.calls.push(Fixup { at: u.code.len as i32, target: function as i32 });
        put(u,code::CALL,window);
    } else { put(u,code::CALL_POINTER,window,target); }
    u.emit.top = window+1;
    into(u,window,wanted)
}

recursive fn native_call(u: Unit&, entry: Node, native: i64, wanted: i64) -> i64 {
    let window = u.emit.top;
    if native >= code::TOLOWER {
        // One register in, one out.
        // The classes of characters past ASCII are empty, so that a sign
        // makes no difference.
        let argument = u.nodes[entry.b];
        let is_class = native >= code::ISALNUM;
        let source = value(u,if is_class && argument.op == CAST_NODE && kind_of(u,type_of(u,argument.a)) == I32 { argument.a as i64 } else { entry.b });
        u.emit.top = window;
        let d = target_register(u,wanted);
        if native == code::TOLOWER || native == code::TOWLOWER { put(u,code::LOWER,d,source); return d; }
        if native == code::TOUPPER || native == code::TOWUPPER { put(u,code::UPPER,d,source); return d; }
        put(u,code::CLASSIFY,d,source,code::CLASS_BITS[(native-code::ISALNUM)%code::CLASS_BITS.len]);
        return d;
    }
    var i: i64 = entry.b;
    // The first argument can stay in its register.
    var first = window;
    if i >= 0 && !is_record(u,type_of(u,i)) {
        first = value(u,i);
        u.emit.top = window+1;
        i = u.nodes[i].next;
    }
    while i >= 0 { argument(u,i); i = u.nodes[i].next; }
    put(u,code::NATIVE,window,first,native);
    u.emit.top = window+1;
    into(u,window,wanted)
}

// ---- the lexer -----------------------------------------------------------

// Whether a callee is a method of TSLexer, as nearly every one is that is
// not a function's name. -1 if not.
fn lexer_method(u: const Unit&, callee: Node) -> i64 {
    if callee.op != MEMBER || !is_record(u,type_of(u,callee.a)) { return -1; }
    let word: i64 = u.types[type_of(u,callee.a)].word;
    if word < 0 || word_text(u,word) != "TSLexer" || callee.value < code::LEXER_METHODS { return -1; }
    (callee.value-code::LEXER_METHODS)/8
}

recursive fn lexer_call(u: Unit&, entry: Node, method: i64, wanted: i64) -> i64 {
    if entry.b < 0 { fail(u,"lexer method without its lexer"); }
    effect(u,entry.b);
    let mark = u.emit.top;
    let second: i64 = u.nodes[entry.b].next;
    if method == 0 {
        if second < 0 { fail(u,"advance without its argument"); }
        let skip, known = known_value(u,second);
        if known { put(u,code::ADVANCE,0,0,skip); } else { put(u,code::ADVANCE_IF,value(u,second)); }
        u.emit.top = mark;
        return target_register(u,wanted);
    }
    if method == 1 { put(u,code::MARK_END,0); return target_register(u,wanted); }
    // log(lexer, format, ...)
    if method == 5 {
        var i = second;
        while i >= 0 { effect(u,i); i = u.nodes[i].next; }
        return target_register(u,wanted);
    }
    let d = target_register(u,wanted);
    put(u,code::COLUMN+method-2,d);
    d
}

// ---- inlining ------------------------------------------------------------

fn can_inline(u: const Unit&, function: i64, arguments: i64) -> bool {
    let entry .= u.functions[function];
    entry.parameters == arguments && !entry.nested && entry.weight <= INLINE_WEIGHT && !entry.active && entry.rest < 0 && u.emit.depth < INLINE_DEPTH &&
        u.emit.top+entry.locals < MAX_REGISTERS/2
}

// Gives the parameters of an inlined function their values.
recursive fn bind_arguments(u: Unit&, first: i64, function: i64) {
    var node = first;
    let entry = u.functions[function];
    let start = entry.first_local+(if entry.result >= 0 { 1 } else { 0 });
    for i in entry.parameters {
        let local = start+i;
        let ty: i64 = u.locals[local].ty;
        let constant, known = known_value(u,node);
        let writable = u.locals[local].addressed || u.locals[local].writes > 0;
        if is_record(u,ty) {
            let slot = u.emit.top;
            argument(u,node);
            u.homes[local] = Home { kind: AT_POINTER, register: slot as i32, .. };
        } else if known && !writable { u.homes[local] = Home { kind: IS_CONSTANT, value: constant, .. }; }
        else if !writable { u.homes[local] = Home { kind: IN_REGISTER, register: value(u,node) as i32, .. }; }
        else if u.locals[local].addressed {
            let mark = u.emit.top;
            let from = value(u,node);
            give_home(u,local);
            store_place(u,Place { register: u.emit.frame_register, offset: u.homes[local].value, .. },ty,from);
            u.emit.top = mark;
        } else {
            let slot = u.emit.top;
            move(u,slot,value(u,node));
            u.emit.top = slot+1;
            u.homes[local] = Home { kind: IN_REGISTER, register: slot as i32, .. };
        }
        node = u.nodes[node].next;
    }
}

recursive fn inlined_call(u: Unit&, entry: Node, function: i64, wanted: i64, place: i64) -> i64 {
    let outer = u.emit;
    let target = u.functions[function];
    let returns = kind_of(u,entry.ty) != VOID;
    // Reserved first, so that it differs from every parameter.
    let result = if place >= 0 { place } else { target_register(u,if is_record(u,entry.ty) { -1 } else { wanted }) };
    let after = u.emit.top;
    if is_record(u,entry.ty) && place < 0 {
        let offset = frame_space(u,size_of(u,entry.ty),8);
        put(u,code::ADD+code::IMMEDIATE,result,u.emit.frame_register,offset);
    }
    bind_arguments(u,entry.b,function);
    if target.result >= 0 { u.homes[target.result] = Home { kind: IN_REGISTER, register: result as i32, .. }; }
    let count = argument_count(u,function);
    give_homes(u,target,count,result);
    u.emit.first_label = u.label_at.len-target.first_label;
    for _ in target.label_total { u.label_at.push(-1); }
    let label = new_code_label(u);
    u.emit.body = function;
    u.emit.result = if returns { result } else { -1 };
    u.emit.result_home = target.result;
    u.emit.return_label = label;
    u.emit.first_cleanup = u.cleanups.len;
    u.emit.depth += 1;
    u.functions[function].active = true;
    statement_code(u,target.body);
    u.functions[function].active = false;
    place_label(u,label);
    let size = u.emit.frame_size;
    let frame = if is_record(u,entry.ty) { u.emit.frame } else { outer.frame };
    u.emit = outer;
    u.emit.top = after;
    u.emit.frame = frame;
    u.emit.frame_size = size;
    if is_record(u,entry.ty) { into(u,result,wanted) } else { result }
}

// A condition that is a call of a function with nothing but `return`.
recursive fn branch_on_call(u: Unit&, node: i64, label: i64, sense: bool) -> bool {
    let entry = u.nodes[node];
    let callee = u.nodes[entry.a];
    if callee.op != FUNCTION_NODE || u.functions[callee.a].body < 0 || !can_inline(u,callee.a,entry.value) { return false; }
    let function: i64 = callee.a;
    let first: i64 = u.nodes[u.functions[function].body].a;
    if first < 0 || op_of(u,first) != RETURN || u.functions[function].locals != argument_count(u,function) { return false; }
    let outer = u.emit;
    bind_arguments(u,entry.b,function);
    u.emit.body = function;
    u.emit.depth += 1;
    u.functions[function].active = true;
    branch(u,u.nodes[first].a,label,sense);
    u.functions[function].active = false;
    let size = u.emit.frame_size;
    u.emit = outer;
    u.emit.frame_size = size;
    true
}
