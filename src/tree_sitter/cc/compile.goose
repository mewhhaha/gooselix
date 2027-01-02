// Compiles an external scanner to code for the scanner machine.
namespace cc;
import std;
import tree_sitter.language;
import tree_sitter.opcodes;
import tree_sitter.scanners.ports;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.preprocess;
import tree_sitter.cc.types;
import tree_sitter.cc.symbols;
import tree_sitter.cc.nodes;
import tree_sitter.cc.expression;
import tree_sitter.cc.declaration;
import tree_sitter.cc.initializer;
import tree_sitter.cc.statement;
import tree_sitter.cc.emit;
import tree_sitter.cc.calls;
import tree_sitter.cc.finish;
import tree_sitter.cc.answers;
import tree_sitter.cc.namespaces;
import tree_sitter.cc.classes;
import tree_sitter.cc.cplusplus;

// The file scope of the unit, in `u.tokens`.
fn parse(u: Unit&, file: const u8[:], include_dir: const u8[:]) {
    u.cplusplus = !ends_with(file, ".c");
    u.include_dir.append(include_dir);
    open_words(u);
    open_types(u);
    preprocess(u, file);
    if u.cplusplus { flatten_namespaces(u); }
    while token(u).kind != TokenKind.End { external_declaration(u); }
    parse_demanded(u);
}

// A function that runs the initializers of static objects, then creates
// the scanner.
fn started(u: Unit&, create: i64) -> i64 {
    let ty = u.functions[create].ty;
    u.functions.push(Function { word: KW_STATIC, ty: ty, .. });
    let function = u.functions.len-1;
    let outer = begin_function(u, function, ty);
    var list = list_block(u);
    for step in u.startup { add_statement(u, list, wrap_expression(u, plain_call_node(u, step))); }
    add_statement(u, list, new_node(u, Op.Return, VOID, plain_call_node(u, create)));
    end_function(u, function, list.compound, outer);
    function
}

fn plain_call_node(u: Unit&, function: i64) -> i64 {
    let ty = u.functions[function].ty;
    let callee = new_node(u, Op.Function, ty, function);
    new_node(u, Op.Call, base_of(u, ty), callee, -1, -1, 0)
}

// Fills the scanner's part of `lang` with the five functions named in
// `entries`. False with a message in `u.error` if that is impossible.
fn compile(u: Unit&, file: const u8[:], include_dir: const u8[:], entries: const u8[:], lang: language::Language&) -> bool {
    parse(u, file, include_dir);
    // Instruction 0 is a trap, for functions without code.
    u.output.push(code::Instruction {});
    for name in split(entries, 0) {
        if name.len == 0 { continue; }
        var function = find_function(u, name);
        if function < 0 || u.functions[function].body < 0 { fail_missing(u, name); }
        if u.startup.len > 0 && lang.scan_entries.len == language::SCAN_CREATE { function = started(u, function); }
        need(u, function);
        lang.scan_entries.push(function as u32);
    }
    count_calls(u);
    note_entries(u, lang.scan_entries);
    u.homes.resize(u.locals.len, Home.None);
    for i in u.functions.len { if u.functions[i].needed { need(u, i); } }
    var next = 0;
    while next < u.queue.len {
        next += 1;
        function_code(u, u.queue[next-1]);
    }
    give_answers(u);
    if u.output.len > code::MAX_CODE || u.output_tables.len > code::MAX_TABLES || u.constants.len > code::MAX_CONSTANTS ||
       u.data.len+lang.external_states.len > code::MAX_DATA { fail(u, "scanner is too large"); }
    for &i in u.output { if i.op == code::CALL || i.op == code::ASK { i.target = u.functions[i.target].entry as i32; } }
    lang.scan_code.append(u.output);
    lang.scan_constants.append(u.constants);
    lang.scan_tables.append(u.output_tables);
    lang.scan_data.append(u.data);
    for &entry in lang.scan_entries { entry = u.functions[entry].entry as! u32; }
    for function in u.functions { lang.scan_functions.push(max(function.entry, 0) as! u32); }
    lang.scan_port = ports::port_of(u.digest, lang.external_token_count);
    language::renew(lang);
    true
}

fn count_calls(u: Unit&) {
    for node in u.nodes {
        if node.op == Op.Call && u.nodes[node.a].op == Op.Function { u.functions[u.nodes[node.a].a].calls += 1; }
    }
}

// What the machine passes to functions that only it calls is known.
fn note_entries(u: Unit&, entries: const u32[:]) {
    for function, which in entries {
        if u.functions[function].calls > 0 { continue; }
        u.functions[function].has_payload = which != language::SCAN_CREATE;
        u.functions[function].has_buffer = which == language::SCAN_SERIALIZE;
    }
}

fn fail_missing(u: Unit&, name: const u8[:]) {
    var what: u8[>..] = [];
    format(what, "the scanner does not define ", name);
    fail(u, what);
}
