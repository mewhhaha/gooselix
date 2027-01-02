// State of one C translation unit: source text, tokens, macros, types,
// symbols, syntax tree and the code generated from it.
namespace cc;
import std;
import os;
import tree_sitter.opcodes;
import tree_sitter.cc.keywords;

// ---- tokens --------------------------------------------------------------

enum TokenKind {
    End, Name, Number, Character, Text, Punctuator,
    Placemarker,    // an empty operand of ##
}

const STARTS_LINE = 1;
const AFTER_SPACE = 2;
const FROZEN = 4;           // a macro name inside its own expansion
const QUALIFIED = 8;        // a name after `namespace::`, which is left out

// `word` is the interned name, or the characters of a punctuator with the
// first one in the low byte.
struct Token { kind: TokenKind = TokenKind.End, flags: u8 = 0, file: u16 = 0, word: i64 = 0, at: i64 = 0, len: i64 = 0, line: i64 = 0 }

struct Word { hash: u64, at: i64, len: i64 }

struct Macro {
    word: i64,
    first: i64 = 0,             // body in `pool`
    past: i64 = 0,
    parameters: i64 = -1,       // count, negative for an object-like macro
    first_parameter: i64 = 0,   // words in `parameter_words`
    variadic: bool = false,
    busy: i64 = 0,
}

// Tokens waiting to be read: an expansion in `pool` or a file.
struct Context { at: i64, past: i64, macro: i64 = -1, barrier: bool = false }

struct File { name_at: i64, name_len: i64, at: i64, past: i64, line: i64 = 1, starts_line: bool = true, once: bool = false }

struct Span { first: i64 = 0, past: i64 = 0 }

// A variable in a stack frame. The type is -1 if several share the memory.
struct FrameObject { first: i64, past: i64, ty: i64 }

struct Type {
    kind: i64,
    size: i64 = 0,
    align: i64 = 1,
    base: i64 = 0,          // element, target or result
    count: i64 = 0,         // array length, -1 while unknown
    first: i64 = -1,        // members, or parameters in `parameters`
    pointer: i64 = -1,      // the type of a pointer to this one
    word: i64 = -1,         // tag
    variadic: bool = false,
    complete: bool = true,
    class: i64 = -1,        // C++ class data
    overlaps: bool = false, // a union
}

struct Member {
    word: i64,
    ty: i64,
    offset: i64,
    bits: i64 = 0,          // -1 for an unnamed field of width 0
    shift: i64 = 0,
    next: i64 = -1,
    base: bool = false,     // the C++ base class
    initial: i64 = -1,      // token of a C++ member's own initializer
}

enum SymbolKind {
    Local,      // value: local
    Global,     // value: address, -1 before its definition
    Function,   // value: function
    Type,
    Constant,   // value
    Tag,
    Field,      // value: member of the class around this scope
    Method,     // value: function
    Template,   // value: template
    Capture,    // value: member of the lambda around this scope
}

struct Symbol {
    kind: SymbolKind,
    word: i64,
    ty: i64,
    value: i64 = 0,         // constant, local, address or function
    previous: i64 = -1,     // the symbol this one hides
    scope: i64 = 0,
}

// ---- C++ -----------------------------------------------------------------

struct Class {
    ty: i64,
    word: i64,
    methods: i64 = -1,          // first in `methods`
    first_binding: i64 = 0,     // template arguments
    bindings: i64 = 0,
    first_nested: i64 = -1,
}

struct Method { word: i64, function: i64, next: i64 = -1 }

// A name that belongs to a class: a type, a constant or a static object,
// with the kind of its symbol.
struct Nested { word: i64, ty: i64, kind: SymbolKind, value: i64 = 0, next: i64 = -1 }

// What a template parameter stands for.
struct Binding { word: i64, ty: i64, value: i64 = 0, constant: bool = false }

// `parameters` has a word, whether it is a constant, and the token of the
// default argument or -1, for each one.
struct Template { word: i64, at: i64, first_parameter: i64, parameters: i64, function: bool }

struct Instance { template: i64, first_binding: i64, result: i64 }  // a type or function

// An object without a name, which dies with the full expression.
struct Temporary { local: i64, flag: i64 }

struct Cleanup { node: i64, flag: i64 }

struct Local { ty: i64, word: i64 = -1, addressed: bool = false, writes: i64 = 0, reference: bool = false }

// Functions that a class gets from the compiler.
enum Special { None, Default, Copy, Assign, Destroy }

struct Function {
    word: i64,
    ty: i64,
    body: i64 = -1,
    first_local: i64 = 0,
    locals: i64 = 0,
    parameters: i64 = 0,
    result: i64 = -1,       // local that holds the address for a returned structure
    returned: i64 = -1,     // local of a structure that every return names, -2 if they differ
    rest: i64 = -1,         // local that points at variable arguments
    weight: i64 = 0,
    calls: i64 = 0,         // in the source
    searches: bool = false, // looks for its only argument in a loop, see answers.goose
    has_payload: bool = false,  // the machine calls it with a scanner's payload
    has_buffer: bool = false,   // and then with the serialization buffer
    entry: i64 = -1,
    needed: bool = false,
    active: bool = false,
    first_label: i64 = 0,
    label_total: i64 = 0,
    library: bool = false,  // from a system header, which users may redefine
    overload: i64 = -1,     // next function of the same name
    owner: i64 = -1,        // class of a method
    is_static: bool = false,
    body_at: i64 = -1,      // token where a body starts that waits to be parsed
    demanded: bool = false,
    special: Special = Special.None,    // if the compiler writes the body
    nested: bool = false,   // an initializer's function lies between its locals
    first_binding: i64 = 0,
    bindings: i64 = 0,
}

struct Node { op: Op, ty: i64 = 0, a: i64 = -1, b: i64 = -1, c: i64 = -1, next: i64 = -1, value: i64 = 0, at: i64 = 0 }

struct Extent { first: i64, past: i64 }

struct Label { word: i64, label: i64, placed: bool = false }

// Where the code of a function finds a local variable.
enum Home {
    None,
    Register { register: i64 },
    Frame { offset: i64 },      // in the stack frame
    Pointer { register: i64 },  // where a register points
    Constant { value: i64 },    // an argument of an inlined call
}

struct Case { low: i64, high: i64, label: i64 }

// Where the code generator is.
struct Emitter {
    function: i64 = -1,         // generated now
    body: i64 = -1,             // the function or one inlined in it
    top: i64 = 0,               // first free register
    frame_register: i64 = 0,
    frame: i64 = 0,             // bytes of the stack frame in use
    frame_size: i64 = 0,
    old: i64 = -1,              // register that OLD stands for
    result: i64 = -1,           // of an inlined function, -1 outside
    result_home: i64 = -1,      // local that points to a returned record
    return_label: i64 = -1,
    break_label: i64 = -1,
    continue_label: i64 = -1,
    first_label: i64 = 0,       // of the current body
    first_cleanup: i64 = 0,
    loop_cleanup: i64 = 0,      // what `break` leaves alone
    continue_cleanup: i64 = 0,
    depth: i64 = 0,
}

root struct Unit {
    cplusplus: bool = false,
    error: u8[>..] = [],
    include_dir: u8[>..] = [],
    source_root: u8[>..] = [],      // what includes may reach, if not empty
    digest: u64 = 0,                // of the scanner's own files, to find a port

    text: u8[>..] = [],
    files: File[>..] = [],
    open_files: i64[>..<] = [],
    words: Word[>..] = [],
    word_slots: i64[>..] = [],
    macro_of: i64[>..] = [],
    macros: Macro[>..] = [],
    parameter_words: i64[>..] = [],
    pool: Token[>..] = [],
    contexts: Context[>..<] = [],
    expanded: Token[>..<] = [],     // results that are still growing
    conditions: bool[>..<] = [],    // whether a branch was taken
    counter: i64 = 0,

    // The whole preprocessed unit and the parser's position in it.
    tokens: Token[>..] = [],
    at: i64 = 0,

    types: Type[>..] = [],
    members: Member[>..] = [],
    parameters: i64[>..] = [],
    symbols: Symbol[>..] = [],
    symbol_of: i64[>..] = [],
    tag_of: i64[>..] = [],
    visible: i64[>..<] = [],
    scope: i64 = 0,

    nodes: Node[>..] = [],
    locals: Local[>..] = [],
    functions: Function[>..] = [],
    current: i64 = -1,              // function being parsed
    label_words: Label[>..<] = [],  // named labels
    first_label_word: i64 = 0,      // of the current function in `label_words`
    label_count: i64 = 0,
    switches: i64[>..<] = [],
    data: u8[>..] = [],
    constant_data: Extent[>..] = [],        // what no code can change
    candidates: Candidate[>..] = [],        // see answers.goose
    emit: Emitter = Emitter {},

    classes: Class[>..] = [],
    methods: Method[>..] = [],
    nested: Nested[>..] = [],
    bindings: Binding[>..] = [],
    templates: Template[>..] = [],
    template_words: i64[>..] = [],
    instances: Instance[>..] = [],
    arguments: i64[>..<] = [],      // of the calls being parsed or generated
    temporaries: Temporary[>..<] = [],
    choices: i64 = 0,               // depth of code that may not run
    returned: i64 = -1,             // type of the first result of a lambda
    demanded: i64[>..] = [],        // functions with a body to parse
    startup: i64[>..] = [],         // initializers that need code
    living: i64 = 0,                // cleanups at this point of a function
    label_living: i64[>..] = [],
    enumeration: i64 = -1,          // class of the constants of the type that named_type read
    split: i64 = -1,                // a `>>` whose first half was used

    // The code of one function. Its jumps and tables have labels as targets.
    code: code::Instruction[>..<] = [],
    tables: i64[>..<] = [],
    objects: FrameObject[>..<] = [],       // variables in its stack frame
    constants: i64[>..] = [],
    // All code. Calls have the number of a function as their target.
    output: code::Instruction[>..] = [],
    output_tables: u32[>..] = [],
    homes: Home[>..] = [],          // of `locals`
    cleanups: Cleanup[>..<] = [],   // destructors to run on the way out
    label_at: i64[>..] = [],
    queue: i64[>..] = [],           // functions to generate
    cases: Case[>..<] = [],
}

// Leaves the compiler with a message that names the source position.
fn fail(u: Unit&, what: const u8[:]) {
    let at = if u.at < u.tokens.len { u.at } else { u.tokens.len-1 };
    if at >= 0 { fail_at(u, u.tokens[at], what); }
    fail_at(u, Token {}, what);
}

fn fail_at(u: Unit&, token: Token, what: const u8[:]) {
    if token.line > 0 {
        format(u.error, file_name(u, token), ":", token.line, ": ");
    }
    u.error.append(what);
    if token.len > 0 { format(u.error, " at `", spelling(u, token), "`"); }
    return false from compile;
}

fn file_name(u: const Unit&, token: Token) -> const u8[:] {
    let file .= u.files[token.file];
    u.text[file.name_at..file.name_at+file.name_len]
}

fn spelling(u: const Unit&, token: Token) -> const u8[:] { u.text[token.at..token.at+token.len] }

// ---- words ---------------------------------------------------------------

fn name_hash(name: const u8[:]) -> u64 { hash(name) }

fn find_word(u: const Unit&, name: const u8[:], hash: u64) -> i64 {
    let mask = u.word_slots.len-1;
    var slot = (hash as! i64) & mask;
    loop {
        let index: i64 = u.word_slots[slot];
        if index < 0 { return slot; }
        let word .= u.words[index];
        if word.hash == hash && word.len == name.len && u.text[word.at..word.at+word.len] == name { return slot; }
        slot = (slot+1) & mask;
    }
}

// The number of a name that is already in `text`.
fn intern(u: Unit&, at: i64, len: i64) -> i64 {
    let hash = name_hash(u.text[at..at+len]);
    let slot = find_word(u, u.text[at..at+len], hash);
    if u.word_slots[slot] >= 0 { return u.word_slots[slot]; }
    let index = u.words.len;
    u.word_slots[slot] = index;
    u.words.push(Word { hash: hash, at: at, len: len });
    u.macro_of.push(-1);
    u.symbol_of.push(-1);
    u.tag_of.push(-1);
    if u.words.len*2 > u.word_slots.len { grow_words(u); }
    index
}

fn grow_words(u: Unit&) {
    let size = u.word_slots.len*2;
    u.word_slots.clear();
    u.word_slots.resize(size, -1);
    for word, i in u.words {
        var slot = (word.hash as! i64) & (size-1);
        while u.word_slots[slot] >= 0 { slot = (slot+1) & (size-1); }
        u.word_slots[slot] = i;
    }
}

fn intern_name(u: Unit&, name: const u8[:]) -> i64 {
    let at = u.text.len;
    u.text.append(name);
    intern(u, at, name.len)
}

fn word_text(u: const Unit&, word: i64) -> const u8[:] {
    if word < 0 { return "anonymous"; }
    let entry .= u.words[word];
    u.text[entry.at..entry.at+entry.len]
}

fn open_words(u: Unit&) {
    u.word_slots.resize(1 << 12, -1);
    for keyword in split(KEYWORDS, ' ') { let _ = intern_name(u, keyword); }
    assert(u.words.len == KEYWORD_COUNT);
}
