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

// Nodes in a function that is always inlined, and in one with a single call.
const INLINE_WEIGHT = 100;
const SINGLE_WEIGHT = 2000;
const INLINE_DEPTH = 12;
const MOST_SEPARATE = 1 << 12;    // bytes of the frame

// ---- functions -----------------------------------------------------------

fn native_index(name: const u8[:]) -> i64 {
    var i = 0;
    for native in split(code::NATIVES, ' ') { if native == name { return i; } i += 1; }
    -1
}

fn function_name(u: const Unit&, function: i64) -> const u8[:] { word_text(u, u.functions[function].word) }

// Queues a function for generation.
fn need(u: Unit&, function: i64) {
    if u.functions[function].entry != -1 { return; }
    let native = if u.functions[function].body < 0 { native_index(function_name(u, function)) } else { -1 };
    if native >= 0 { u.functions[function].entry = (language::NATIVE_ENTRY+native) as i32; return; }
    if u.functions[function].body < 0 { fail_undefined(u, u.functions[function].word); }
    u.functions[function].entry = -2;
    u.queue.push(function as i32);
}

fn function_address(u: Unit&, function: i64) -> i64 {
    need(u, function);
    code::FUNCTION_BASE+function
}

// Memory in the stack frame for `count` values of a type.
fn frame_space(u: Unit&, ty: i64, count: i64 = 1) -> i64 {
    let size = max(size_of(u, ty)*count, 1);
    let offset = align_up(u.emit.frame, max(u.types[ty].align, 8));
    u.emit.frame = offset+size;
    u.emit.frame_size = max(u.emit.frame_size, u.emit.frame);
    u.objects.push(FrameObject { first: offset, past: offset+size, ty: if count == 1 { ty } else { -1 } });
    offset
}

fn needs_memory(u: const Unit&, local: i64) -> bool {
    u.locals[local].addressed || is_aggregate(u, u.locals[local].ty)
}

fn give_home(u: Unit&, local: i64) {
    let ty: i64 = u.locals[local].ty;
    if needs_memory(u, local) {
        let offset = frame_space(u, ty);
        u.homes[local] = Home { kind: IN_FRAME, value: offset, .. };
    } else { u.homes[local] = Home { kind: IN_REGISTER, register: grab(u) as i32, .. }; }
}

// `result` holds the address for a returned record.
fn give_homes(u: Unit&, function: Function, first: i64, result: i64) {
    for local in function.first_local+first..function.first_local+function.locals {
        if local == function.returned { u.homes[local] = Home { kind: AT_POINTER, register: result as i32, .. }; }
        else { give_home(u, local); }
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
    let count = argument_count(u, function);
    u.emit = Emitter { function: function, body: function, top: count+1, frame_register: count, result_home: entry.result, .. };
    u.emit.first_label = u.label_at.len-entry.first_label;
    for _ in entry.label_total { u.label_at.push(-1); }
    u.code.clear();
    u.tables.clear();
    u.objects.clear();
    put(u, code::ENTER, count);
    for i in count {
        let local: i64 = entry.first_local+i;
        let ty: i64 = u.locals[local].ty;
        let is_buffer = entry.has_buffer && i == 1 && !u.locals[local].addressed && u.locals[local].writes == 0;
        if is_buffer { u.homes[local] = Home { kind: IS_CONSTANT, value: code::BUFFER_BASE, .. }; }
        else if is_record(u, ty) { u.homes[local] = Home { kind: AT_POINTER, register: i as i32, .. }; }
        else if u.locals[local].addressed {
            give_home(u, local);
            store_place(u, Place { register: count, offset: u.homes[local].value, .. }, ty, i);
        } else { u.homes[local] = Home { kind: IN_REGISTER, register: i as i32, .. }; }
    }
    give_homes(u, entry, count, 0);
    u.functions[function].active = true;
    statement_code(u, entry.body);
    u.functions[function].active = false;
    put(u, code::RETURN, 0);
    u.code[0].imm = align_up(u.emit.frame_size, 16) as i32;
    u.functions[function].entry = finish_function(u, function, count, entry.has_payload) as i32;
}

// ---- calls ---------------------------------------------------------------

// A returned record goes to the address in the register `place`, or to space of its own.
recursive fn call_value(u: Unit&, node: i64, wanted: i64, place: i64 = -1) -> i64 {
    let entry = u.nodes[node];
    let callee = u.nodes[entry.a];
    if callee.op != FUNCTION_NODE {
        let method = lexer_method(u, callee);
        if method >= 0 { return lexer_call(u, entry, method, wanted); }
        return plain_call(u, entry, -1, wanted, place);
    }
    let function: i64 = callee.a;
    if u.functions[function].body < 0 {
        let name = function_name(u, function);
        if name == "__variable_arguments" { return into(u, u.homes[u.functions[u.emit.function].rest].register, wanted); }
        let native = native_index(name);
        if native < 0 { fail_undefined(u, u.functions[function].word); }
        return native_call(u, entry, native, wanted);
    }
    if can_inline(u, function, entry.value) { return inlined_call(u, entry, function, wanted, place); }
    plain_call(u, entry, function, wanted, place)
}

// The register with the value of an argument. A record is a copy that the
// callee owns.
recursive fn argument(u: Unit&, node: i64) -> i64 {
    let ty = type_of(u, node);
    if !is_record(u, ty) { return value(u, node); }
    let offset = frame_space(u, ty);
    let from = aggregate(u, node);
    let copy = grab(u);
    put_constant(u, code::ADD, copy, u.emit.frame_register, offset);
    copy_bytes(u, copy, from, size_of(u, ty));
    copy
}

fn result_space(u: Unit&, ty: i64) -> i64 {
    let offset = frame_space(u, ty);
    let d = grab(u);
    put_constant(u, code::ADD, d, u.emit.frame_register, offset);
    d
}

recursive fn plain_call(u: Unit&, entry: Node, function: i64, wanted: i64, place: i64) -> i64 {
    let mark = u.emit.top;
    let pointer = if function < 0 { value(u, entry.a) } else { -1 };
    let first = u.arguments.len;
    if is_record(u, entry.ty) { u.arguments.push((if place >= 0 { place } else { result_space(u, entry.ty) }) as i32); }
    var fixed = entry.value;
    if function >= 0 { fixed = u.functions[function].parameters; }
    else {
        let ty = base_of(u, type_of(u, entry.a));
        if u.types[ty].count >= 0 { fixed = u.types[ty].count; }
    }
    let rest_count = entry.value-fixed;
    let rest = if rest_count > 0 { frame_space(u, I64, rest_count) } else { 0 };
    var i: i64 = entry.b;
    var at = 0;
    while i >= 0 {
        let register = argument(u, i);
        if at >= fixed { put(u, code::STORE_64, register, u.emit.frame_register, 0, rest+(at-fixed)*8); }
        else { u.arguments.push(register as i32); }
        at += 1;
        i = u.nodes[i].next;
    }
    if rest_count > 0 {
        let d = grab(u);
        put_constant(u, code::ADD, d, u.emit.frame_register, rest);
        u.arguments.push(d as i32);
    }
    for register, slot in u.arguments[first..] { put(u, code::ARGUMENT, 0, register, slot); }
    if u.arguments.len-first > MOST_ARGUMENTS { fail(u, "too many arguments"); }
    u.arguments.pop_n(u.arguments.len-first);
    u.emit.top = mark;
    let d = target_register(u, wanted);
    if function >= 0 {
        need(u, function);
        put(u, code::CALL, d, 0, 0, 0, function);
    } else { put(u, code::CALL_POINTER, d, 0, pointer); }
    d
}

recursive fn native_call(u: Unit&, entry: Node, native: i64, wanted: i64) -> i64 {
    let window = u.emit.top;
    if native >= code::TOLOWER {
        // One register in, one out.
        // The classes of characters past ASCII are empty, so that a sign
        // makes no difference.
        let argument = u.nodes[entry.b];
        let is_class = native >= code::ISALNUM;
        let source = value(u, if is_class && argument.op == CAST_NODE && kind_of(u, type_of(u, argument.a)) == I32 { argument.a as i64 } else { entry.b });
        u.emit.top = window;
        let d = target_register(u, wanted);
        if native == code::TOLOWER || native == code::TOWLOWER { put(u, code::LOWER, d, source); return d; }
        if native == code::TOUPPER || native == code::TOWUPPER { put(u, code::UPPER, d, source); return d; }
        put(u, code::CLASSIFY, d, source, 0, code::CLASS_BITS[(native-code::ISALNUM)%code::CLASS_BITS.len]);
        return d;
    }
    let known = known_native(u, entry, native, wanted);
    if known >= 0 { return known; }
    var registers = [0, 0, 0];
    var i: i64 = entry.b;
    for &register, at in registers {
        // Missing ones have the value of the last.
        if i < 0 { if at > 0 { register = registers[at-1]; } continue; }
        register = argument(u, i);
        i = u.nodes[i].next;
    }
    u.emit.top = window;
    let d = target_register(u, wanted);
    put(u, code::NATIVE, d, registers[0], registers[1], native, registers[2]);
    d
}

// memcpy and memset of a constant size need no call. Returns -1 for others.
recursive fn known_native(u: Unit&, entry: Node, native: i64, wanted: i64) -> i64 {
    if (native != code::MEMCPY && native != code::MEMSET) || entry.value != 3 { return -1; }
    let second: i64 = u.nodes[entry.b].next;
    let size, constant = known_value(u, u.nodes[second].next);
    let byte, cleared = known_value(u, second);
    if !constant || size < 0 || size >= LARGE || (native == code::MEMSET && (!cleared || byte & 0xff != 0)) { return -1; }
    let to = value(u, entry.b);
    if native == code::MEMSET { if size > 0 { put(u, code::CLEAR, to, 0, size); } }
    else { copy_bytes(u, to, value(u, second), size); }
    into(u, to, wanted)
}

// ---- the lexer -----------------------------------------------------------

// Whether a callee is a method of TSLexer, as nearly every one is that is
// not a function's name. -1 if not.
fn lexer_method(u: const Unit&, callee: Node) -> i64 {
    if callee.op != MEMBER || !is_record(u, type_of(u, callee.a)) { return -1; }
    let word: i64 = u.types[type_of(u, callee.a)].word;
    if word < 0 || word_text(u, word) != "TSLexer" || callee.value < code::LEXER_METHODS { return -1; }
    (callee.value-code::LEXER_METHODS)/8
}

recursive fn lexer_call(u: Unit&, entry: Node, method: i64, wanted: i64) -> i64 {
    if entry.b < 0 { fail(u, "lexer method without its lexer"); }
    effect(u, entry.b);
    let mark = u.emit.top;
    let second: i64 = u.nodes[entry.b].next;
    if method == 0 {
        if second < 0 { fail(u, "advance without its argument"); }
        let skip, known = known_value(u, second);
        if known { put(u, code::ADVANCE, 0, 0, 0, skip); } else { put(u, code::ADVANCE_IF, value(u, second)); }
        u.emit.top = mark;
        return target_register(u, wanted);
    }
    if method == 1 { put(u, code::MARK_END, 0); return target_register(u, wanted); }
    // log(lexer, format, ...)
    if method == 5 {
        var i = second;
        while i >= 0 { effect(u, i); i = u.nodes[i].next; }
        return target_register(u, wanted);
    }
    let d = target_register(u, wanted);
    put(u, code::COLUMN+method-2, d);
    d
}

// ---- inlining ------------------------------------------------------------

fn can_inline(u: const Unit&, function: i64, arguments: i64) -> bool {
    let entry .= u.functions[function];
    entry.parameters == arguments && !entry.nested && !entry.searches && entry.weight <= (if entry.calls == 1 { SINGLE_WEIGHT } else { INLINE_WEIGHT }) && !entry.active && entry.rest < 0 && u.emit.depth < INLINE_DEPTH &&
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
        let constant, known = known_value(u, node);
        let writable = u.locals[local].addressed || u.locals[local].writes > 0;
        if is_record(u, ty) {
            u.homes[local] = Home { kind: AT_POINTER, register: argument(u, node) as i32, .. };
        } else if known && !writable { u.homes[local] = Home { kind: IS_CONSTANT, value: constant, .. }; }
        else if !writable { u.homes[local] = Home { kind: IN_REGISTER, register: value(u, node) as i32, .. }; }
        else if u.locals[local].addressed {
            let mark = u.emit.top;
            let from = value(u, node);
            give_home(u, local);
            store_place(u, Place { register: u.emit.frame_register, offset: u.homes[local].value, .. }, ty, from);
            u.emit.top = mark;
        } else {
            let slot = u.emit.top;
            move(u, slot, value(u, node));
            u.emit.top = slot+1;
            u.homes[local] = Home { kind: IN_REGISTER, register: slot as i32, .. };
        }
        node = u.nodes[node].next;
    }
}

recursive fn inlined_call(u: Unit&, entry: Node, function: i64, wanted: i64, place: i64) -> i64 {
    let outer = u.emit;
    let target = u.functions[function];
    let returns = kind_of(u, entry.ty) != VOID;
    // Reserved first, so that it differs from every parameter.
    let result = if place >= 0 { place } else { target_register(u, if is_record(u, entry.ty) { -1 } else { wanted }) };
    let after = u.emit.top;
    if is_record(u, entry.ty) && place < 0 {
        let offset = frame_space(u, entry.ty);
        put_constant(u, code::ADD, result, u.emit.frame_register, offset);
    }
    bind_arguments(u, entry.b, function);
    if target.result >= 0 { u.homes[target.result] = Home { kind: IN_REGISTER, register: result as i32, .. }; }
    let count = argument_count(u, function);
    give_homes(u, target, count, result);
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
    statement_code(u, target.body);
    u.functions[function].active = false;
    place_label(u, label);
    let size = u.emit.frame_size;
    // Variables that do not share memory are more likely to get registers.
    let frame = if is_record(u, entry.ty) || u.emit.frame < MOST_SEPARATE { u.emit.frame } else { outer.frame };
    u.emit = outer;
    u.emit.top = after;
    u.emit.frame = frame;
    u.emit.frame_size = size;
    if is_record(u, entry.ty) { into(u, result, wanted) } else { result }
}

// A condition that is a call of a function with nothing but `return`.
recursive fn branch_on_call(u: Unit&, node: i64, label: i64, sense: bool) -> bool {
    let entry = u.nodes[node];
    let callee = u.nodes[entry.a];
    if callee.op != FUNCTION_NODE || u.functions[callee.a].body < 0 || !can_inline(u, callee.a, entry.value) { return false; }
    let function: i64 = callee.a;
    let first: i64 = u.nodes[u.functions[function].body].a;
    if first < 0 || op_of(u, first) != RETURN || u.functions[function].locals != argument_count(u, function) { return false; }
    let outer = u.emit;
    bind_arguments(u, entry.b, function);
    u.emit.body = function;
    u.emit.depth += 1;
    u.functions[function].active = true;
    branch(u, u.nodes[first].a, label, sense);
    u.functions[function].active = false;
    let size = u.emit.frame_size;
    u.emit = outer;
    u.emit.frame_size = size;
    true
}
