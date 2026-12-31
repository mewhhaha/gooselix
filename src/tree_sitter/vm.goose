// Runs external scanners, which cc/ compiled to the code that opcodes.goose
// describes. Every scanner has a memory of its own: the image of its static
// data, a copy of the TSLexer structure, the arguments of a call, a stack
// and a heap. Addresses are offsets into it. A scanner that leaves this
// memory, runs on without end, divides by zero or aborts is stopped and
// marked as failed. It cannot harm anything else.
namespace scanner;
import std;
import tree_sitter.language;
import tree_sitter.lexer;
import tree_sitter.opcodes;

const BUFFER_SIZE = 1024;           // TREE_SITTER_SERIALIZATION_BUFFER_SIZE
const STACK_SIZE = 1 << 18;
const HEAP_LIMIT = 1 << 27;
const REGISTERS = 1 << 16;
const WINDOW = 1 << 12;             // the most a function can address
const CALL_DEPTH = 1 << 12;
// Jumps back and calls in one scan. A scan of a large file advances every
// few steps, so this only ends one that goes nowhere. A deadline of the
// parse ends it earlier.
const STEPS = 1 << 28;
const STEPS_PER_CHECK = 1 << 16;
// The heap grows in steps, and some of it stays mapped past the last block:
// scanners exist that read a little too far without harm.
const HEAP_STEP = 1 << 16;
const HEAP_MARGIN = 1 << 12;
// Every access is checked as if it had the greatest size.
const SLACK = 8;

root struct Scanner {
    failed: bool = false,
    memory: u8[>..] = [],
    payload: i64 = 0,
    lexer: i64 = 0,                 // addresses of the parts above the image
    states: i64 = 0,
    buffer: i64 = 0,
    stack: i64 = 0,
    heap: i64 = 0,
    top: i64 = 0,                   // end of the last block
    free: i64[64] = [0; 64],        // lists of free blocks by size class
    // What was deserialized last, and whether the scanner has written to
    // its data or its heap since then.
    restored: u8[..BUFFER_SIZE] = [],
    is_changed: bool = true,
}

// One scanner runs at a time, so they share these.
var registers: i64[REGISTERS] = [0; REGISTERS];
var return_code: i64[CALL_DEPTH] = [0; CALL_DEPTH];
var return_window: i64[CALL_DEPTH] = [0; CALL_DEPTH];
var return_stack: i64[CALL_DEPTH] = [0; CALL_DEPTH];

let CLASSES: u16[128] = character_classes();

fn character_classes() -> u16[128] {
    var table: u16[128] = [0; 128];
    for i in 128 {
        let digit = i >= '0' && i <= '9';
        let lower = i >= 'a' && i <= 'z';
        let upper = i >= 'A' && i <= 'Z';
        let graph = i > ' ' && i < 127;
        let letter = lower || upper;
        let bits = [letter || digit, letter, i == ' ' || i == '\t', i < 32 || i == 127, digit, graph, lower,
                    graph || i == ' ', graph && !letter && !digit, i == ' ' || (i >= 9 && i <= 13), upper,
                    digit || (i|32 >= 'a' && i|32 <= 'f' && letter)];
        for set, k in bits { if set { table[i] |= code::CLASS_BITS[k] as! u16; } }
    }
    return table;
}

// ---- memory --------------------------------------------------------------

inline fn get_16(memory: const u8[:], at: i64) -> i64 {
    let b = memory[at..];
    assert(b.len >= 2);
    b[0] | ((b[1] as u32) << 8)
}

inline fn get_32(memory: const u8[:], at: i64) -> u32 {
    let b = memory[at..];
    assert(b.len >= 4);
    b[0] | ((b[1] as u32) << 8) | ((b[2] as u32) << 16) | ((b[3] as u32) << 24)
}

inline fn get_64(memory: const u8[:], at: i64) -> i64 {
    let b = memory[at..];
    assert(b.len >= 8);
    (b[0] | ((b[1] as u64) << 8) | ((b[2] as u64) << 16) | ((b[3] as u64) << 24) |
        ((b[4] as u64) << 32) | ((b[5] as u64) << 40) | ((b[6] as u64) << 48) | ((b[7] as u64) << 56)) as! i64
}

inline fn set_16(memory: u8[:], at: i64, value: i64) {
    let b = memory[at..];
    assert(b.len >= 2);
    b[0] = value as! u8;
    b[1] = (value >> 8) as! u8;
}

inline fn set_32(memory: u8[:], at: i64, value: i64) {
    let b = memory[at..];
    assert(b.len >= 4);
    b[0] = value as! u8;
    b[1] = (value >> 8) as! u8;
    b[2] = (value >> 16) as! u8;
    b[3] = (value >> 24) as! u8;
}

inline fn set_64(memory: u8[:], at: i64, value: i64) {
    let b = memory[at..];
    assert(b.len >= 8);
    b[0] = value as! u8;
    b[1] = (value >> 8) as! u8;
    b[2] = (value >> 16) as! u8;
    b[3] = (value >> 24) as! u8;
    b[4] = (value >> 32) as! u8;
    b[5] = (value >> 40) as! u8;
    b[6] = (value >> 48) as! u8;
    b[7] = (value >> 56) as! u8;
}

// Whether `size` bytes at an address belong to the scanner.
fn mapped(memory: const u8[:], at: i64, size: i64) -> bool {
    size == 0 || (at >= code::DATA_BASE && size > 0 && size <= memory.len-SLACK && at <= memory.len-SLACK-size)
}

// Remember a write that lasts longer than the current call.
inline fn note_write(s: Scanner&, at: i64) {
    if at < s.lexer || at >= s.heap { s.is_changed = true; }
}

// ---- heap ----------------------------------------------------------------

// Blocks have a header of two words, the capacity and a mark. Capacities
// grow by a half and a third in turn, so that a freed block often fits. A
// scanner can write anywhere in its memory, so nothing read from there is
// used without a check.
const HEADER = 16;
const LEAST_BLOCK = 32;
const LIVE = 0x5eed;
const FREED = 0xdead;

fn size_class(size: i64) -> i64, i64 {
    var class = 0;
    var capacity = LEAST_BLOCK;
    while capacity < size {
        capacity = if class & 1 == 0 { capacity+capacity/2 } else { capacity/3*4 };
        class += 1;
    }
    return class, capacity;
}

let ZEROS: u8[4096] = [0; 4096];

fn grow(s: Scanner&, size: i64) {
    s.top = size;
    if size+HEAP_MARGIN <= s.memory.len { return; }
    let least = s.memory.len+max(HEAP_STEP,size+HEAP_MARGIN-s.memory.len);
    while s.memory.len < least { s.memory.append(ZEROS); }
}

fn is_block(s: const Scanner&, at: i64, mark: i64) -> bool {
    if at < s.heap+HEADER || at & 15 != 0 || at > s.top-LEAST_BLOCK { return false; }
    let capacity = get_64(s.memory,at-HEADER);
    get_64(s.memory,at-8) == mark && capacity >= LEAST_BLOCK && capacity <= s.top-at
}

// Zero if the heap is full, as malloc has it.
fn allocate(s: Scanner&, size: i64) -> i64 {
    if size < 0 || size > HEAP_LIMIT { return 0; }
    s.is_changed = true;
    let class, capacity = size_class(size);
    let known = s.free[class];
    if known != 0 && is_block(s,known,FREED) && get_64(s.memory,known-HEADER) >= capacity {
        s.free[class] = get_64(s.memory,known);
        set_64(s.memory,known-8,LIVE);
        return known;
    }
    let at = s.top+HEADER;
    if at+capacity > HEAP_LIMIT { return 0; }
    grow(s,at+capacity);
    set_64(s.memory,at-HEADER,capacity);
    set_64(s.memory,at-8,LIVE);
    at
}

fn release(s: Scanner&, at: i64) {
    s.is_changed = true;
    let class, _ = size_class(get_64(s.memory,at-HEADER));
    set_64(s.memory,at-8,FREED);
    set_64(s.memory,at,s.free[class]);
    s.free[class] = at;
}

fn reallocate(s: Scanner&, at: i64, size: i64) -> i64 {
    if at == 0 { return allocate(s,size); }
    let capacity = get_64(s.memory,at-HEADER);
    if size >= 0 && size <= capacity { return at; }
    let larger = allocate(s,size);
    if larger == 0 { return 0; }
    s.memory[larger..larger+capacity].move_from(s.memory[at..at+capacity]);
    release(s,at);
    larger
}

// ---- library -------------------------------------------------------------

fn text_length(memory: const u8[:], at: i64) -> i64, bool {
    if !mapped(memory,at,1) { return 0, false; }
    let end = position(memory[at..memory.len-SLACK],0);
    return end, end >= 0;
}

fn order(a: u8, b: u8) -> i64 { (a as i64)-b }

fn compare_memory(memory: const u8[:], a: i64, b: i64, size: i64) -> i64 {
    for i in size { if memory[a+i] != memory[b+i] { return order(memory[a+i],memory[b+i]); } }
    0
}

// strncmp, which strcmp calls with the greatest size.
fn compare_text(memory: const u8[:], a: i64, b: i64, size: i64) -> i64, bool {
    for i in size {
        if !mapped(memory,a+i,1) || !mapped(memory,b+i,1) { return 0, false; }
        let x = memory[a+i];
        let y = memory[b+i];
        if x != y || x == 0 { return order(x,y), true; }
    }
    return 0, true;
}

fn classify(ch: i64, bits: i64) -> i64 { if (ch as! u64) < 128 { CLASSES[ch] & bits } else { 0 } }
fn lower(ch: i64) -> i64 { if ch >= 'A' && ch <= 'Z' { ch+32 } else { ch } }
fn upper(ch: i64) -> i64 { if ch >= 'a' && ch <= 'z' { ch-32 } else { ch } }

// Runs a native function on the arguments a, b and c. False on a fault.
fn native(s: Scanner&, l: sitter::Lexer&, index: i64, a: i64, b: i64, c: i64) -> i64, bool {
    match index {
        code::MALLOC => { return allocate(s,a), true; },
        code::CALLOC => {
            if a < 0 || b < 0 || (b > 0 && a > HEAP_LIMIT/b) { return 0, true; }
            let at = allocate(s,a*b);
            if at != 0 { fill(s.memory[at..at+a*b],0); }
            return at, true;
        },
        code::REALLOC => {
            if a != 0 && !is_block(s,a,LIVE) { return 0, false; }
            return reallocate(s,a,b), true;
        },
        code::FREE => {
            if a == 0 { return 0, true; }
            if !is_block(s,a,LIVE) { return 0, false; }
            release(s,a);
            return 0, true;
        },
        code::MEMCPY, code::MEMMOVE => {
            if !mapped(s.memory,a,c) || !mapped(s.memory,b,c) { return 0, false; }
            if c > 0 { note_write(s,a); s.memory[a..a+c].move_from(s.memory[b..b+c]); }
            return a, true;
        },
        code::MEMSET => {
            if !mapped(s.memory,a,c) { return 0, false; }
            if c > 0 { note_write(s,a); fill(s.memory[a..a+c],b as! u8); }
            return a, true;
        },
        code::MEMCMP => {
            if !mapped(s.memory,a,c) || !mapped(s.memory,b,c) { return 0, false; }
            return compare_memory(s.memory,a,b,c), true;
        },
        code::MEMCHR => {
            if !mapped(s.memory,a,c) { return 0, false; }
            let at = if c > 0 { position(s.memory[a..a+c],b as! u8) } else { -1 };
            return if at < 0 { 0 } else { a+at }, true;
        },
        code::STRLEN => {
            let length, ok = text_length(s.memory,a);
            return length, ok;
        },
        code::STRCHR => {
            let length, ok = text_length(s.memory,a);
            if !ok { return 0, false; }
            let at = position(s.memory[a..a+length+1],b as! u8);
            return if at < 0 { 0 } else { a+at }, true;
        },
        code::STRCMP, code::STRNCMP => {
            let limit = if index == code::STRCMP { HEAP_LIMIT } else { min(c as! u64,HEAP_LIMIT) as i64 };
            let result, ok = compare_text(s.memory,a,b,limit);
            return result, ok;
        },
        code::TOLOWER, code::TOWLOWER => { return lower(a), true; },
        code::TOUPPER, code::TOWUPPER => { return upper(a), true; },
        code::LEXER_ADVANCE => { sitter::advance(l,b & 255 != 0); return 0, true; },
        code::LEXER_MARK_END => { sitter::mark_end(l); return 0, true; },
        code::LEXER_GET_COLUMN => { return sitter::get_column(l), true; },
        code::LEXER_RANGE_START => { return if sitter::is_at_included_range_start(l) { 1 } else { 0 }, true; },
        code::LEXER_EOF => { return if sitter::eof(l) { 1 } else { 0 }, true; },
        code::LEXER_LOG => { return 0, true; },
        _ => {
            if index < code::ISALNUM || index >= code::LEXER_ADVANCE { return 0, false; }
            return classify(a,code::CLASS_BITS[(index-code::ISALNUM)%code::CLASS_BITS.len]), true;
        },
    }
}

// ---- the machine ---------------------------------------------------------

extern fn bits_of_f64(v: f64) -> u64 = "gs_f64_to_bits";
extern fn f64_of_bits(v: u64) -> f64 = "gs_f64_from_bits";
extern fn bits_of_f32(v: f32) -> u32 = "gs_f32_to_bits";
extern fn f32_of_bits(v: u32) -> f32 = "gs_f32_from_bits";

fn real(bits: i64) -> f64 { f64_of_bits(bits as! u64) }
fn bits(value: f64) -> i64 { bits_of_f64(value) as! i64 }

fn truncated(value: f64, unsigned: bool) -> i64 {
    // What cvttsd2si gives for values without a representation.
    if !unsigned { return if value > -9.3e18 && value < 9223372036854775808.0 { value as! i64 } else { -0x7fffffffffffffff-1 }; }
    if value > -1.0 && value < 18446744073709551616.0 { (value as! u64) as! i64 } else { 0 }
}

fn flag(value: bool) -> i64 { if value { 1 } else { 0 } }

// Runs one function whose arguments are in the first registers and
// returns its result. Zero after a fault, with `failed` set.
fn run(lang: const language::Language&, s: Scanner&, l: sitter::Lexer&, entry: i64) -> i64 {
    let code = lang.scan_code[..];
    let word = s.lexer;
    var memory = s.memory[..];
    var room = (memory.len-code::DATA_BASE-SLACK) as! u64;
    var window = 0;
    var stack = s.stack;
    var depth = 0;
    var steps = STEPS;
    var pc = entry;
    loop {
        let i = code[pc];
        pc += 1;
        let a = (window+((i >> 8) & 0xfff) as i64) & (REGISTERS-1);
        let b = (window+((i >> 20) & 0xfff) as i64) & (REGISTERS-1);
        let imm = (i as! i64) >> 32;
        let r .= registers;
        let c = (window+(imm & 0xfff)) & (REGISTERS-1);
        match (i & 0xff) as i64 {
            code::MOVE => { r[a] = r[b]; },
            code::SET => { r[a] = imm; },
            code::SET_WIDE => { r[a] = code[pc] as! i64; pc += 1; },

            code::ADD => { r[a] = r[b]+r[c]; },
            code::ADD_S32 => { r[a] = (r[b]+r[c]) as! i32; },
            code::ADD_U32 => { r[a] = (r[b]+r[c]) & 0xffffffff; },
            code::SUB => { r[a] = r[b]-r[c]; },
            code::SUB_S32 => { r[a] = (r[b]-r[c]) as! i32; },
            code::SUB_U32 => { r[a] = (r[b]-r[c]) & 0xffffffff; },
            code::MUL => { r[a] = r[b]*r[c]; },
            code::MUL_S32 => { r[a] = (r[b]*r[c]) as! i32; },
            code::MUL_U32 => { r[a] = (r[b]*r[c]) & 0xffffffff; },
            code::SHL => { r[a] = r[b] << (r[c] & 63); },
            code::SHL_S32 => { r[a] = (r[b] << (r[c] & 31)) as! i32; },
            code::SHL_U32 => { r[a] = (r[b] << (r[c] & 31)) & 0xffffffff; },
            code::SHR_S => { r[a] = r[b] >> (r[c] & 63); },
            code::SHR_U => { r[a] = ((r[b] as! u64) >> (r[c] & 63)) as! i64; },
            code::AND => { r[a] = r[b] & r[c]; },
            code::OR => { r[a] = r[b] | r[c]; },
            code::XOR => { r[a] = r[b] ^ r[c]; },
            code::EQ => { r[a] = flag(r[b] == r[c]); },
            code::NE => { r[a] = flag(r[b] != r[c]); },
            code::LT_S => { r[a] = flag(r[b] < r[c]); },
            code::LT_U => { r[a] = flag((r[b] as! u64) < (r[c] as! u64)); },
            code::LE_S => { r[a] = flag(r[b] <= r[c]); },
            code::LE_U => { r[a] = flag((r[b] as! u64) <= (r[c] as! u64)); },
            code::DIV_S, code::MOD_S, code::DIV_U, code::MOD_U => {
                let result, ok = divide((i & 0xff) as i64,r[b],r[c]);
                if !ok { break; }
                r[a] = result;
            },

            code::ADD_I => { r[a] = r[b]+imm; },
            code::ADD_S32_I => { r[a] = (r[b]+imm) as! i32; },
            code::ADD_U32_I => { r[a] = (r[b]+imm) & 0xffffffff; },
            code::SUB_I => { r[a] = imm-r[b]; },
            code::SUB_S32_I => { r[a] = (imm-r[b]) as! i32; },
            code::SUB_U32_I => { r[a] = (imm-r[b]) & 0xffffffff; },
            code::MUL_I => { r[a] = r[b]*imm; },
            code::MUL_S32_I => { r[a] = (r[b]*imm) as! i32; },
            code::MUL_U32_I => { r[a] = (r[b]*imm) & 0xffffffff; },
            code::SHL_I => { r[a] = r[b] << (imm & 63); },
            code::SHL_S32_I => { r[a] = (r[b] << (imm & 31)) as! i32; },
            code::SHL_U32_I => { r[a] = (r[b] << (imm & 31)) & 0xffffffff; },
            code::SHR_S_I => { r[a] = r[b] >> (imm & 63); },
            code::SHR_U_I => { r[a] = ((r[b] as! u64) >> (imm & 63)) as! i64; },
            code::AND_I => { r[a] = r[b] & imm; },
            code::OR_I => { r[a] = r[b] | imm; },
            code::XOR_I => { r[a] = r[b] ^ imm; },
            code::EQ_I => { r[a] = flag(r[b] == imm); },
            code::NE_I => { r[a] = flag(r[b] != imm); },
            code::LT_S_I => { r[a] = flag(r[b] < imm); },
            code::LT_U_I => { r[a] = flag((r[b] as! u64) < (imm as! u64)); },
            code::LE_S_I => { r[a] = flag(r[b] <= imm); },
            code::LE_U_I => { r[a] = flag((r[b] as! u64) <= (imm as! u64)); },
            code::DIV_S_I, code::MOD_S_I, code::DIV_U_I, code::MOD_U_I => {
                let result, ok = divide((i & 0xff) as i64-code::IMMEDIATE,r[b],imm);
                if !ok { break; }
                r[a] = result;
            },

            code::SIGN_8 => { r[a] = r[b] as! i8; },
            code::SIGN_16 => { r[a] = r[b] as! i16; },
            code::SIGN_32 => { r[a] = r[b] as! i32; },
            code::ZERO_8 => { r[a] = r[b] & 0xff; },
            code::ZERO_16 => { r[a] = r[b] & 0xffff; },
            code::ZERO_32 => { r[a] = r[b] & 0xffffffff; },

            code::LOAD_S8 => { let at = r[b]+imm; if outside(at,room) { break; } r[a] = memory[at] as! i8; },
            code::LOAD_U8 => { let at = r[b]+imm; if outside(at,room) { break; } r[a] = memory[at]; },
            code::LOAD_S16 => { let at = r[b]+imm; if outside(at,room) { break; } r[a] = get_16(memory,at) as! i16; },
            code::LOAD_U16 => { let at = r[b]+imm; if outside(at,room) { break; } r[a] = get_16(memory,at); },
            code::LOAD_S32 => { let at = r[b]+imm; if outside(at,room) { break; } r[a] = get_32(memory,at) as! i32; },
            code::LOAD_U32 => { let at = r[b]+imm; if outside(at,room) { break; } r[a] = get_32(memory,at); },
            code::LOAD_64 => { let at = r[b]+imm; if outside(at,room) { break; } r[a] = get_64(memory,at); },
            code::STORE_8 => { let at = r[b]+imm; if outside(at,room) { break; } note_write(s,at); memory[at] = r[a] as! u8; },
            code::STORE_16 => { let at = r[b]+imm; if outside(at,room) { break; } note_write(s,at); set_16(memory,at,r[a]); },
            code::STORE_32 => { let at = r[b]+imm; if outside(at,room) { break; } note_write(s,at); set_32(memory,at,r[a]); },
            code::STORE_64 => { let at = r[b]+imm; if outside(at,room) { break; } note_write(s,at); set_64(memory,at,r[a]); },
            code::LOAD_S8_AT => { if outside(imm,room) { break; } r[a] = memory[imm] as! i8; },
            code::LOAD_U8_AT => { if outside(imm,room) { break; } r[a] = memory[imm]; },
            code::LOAD_S16_AT => { if outside(imm,room) { break; } r[a] = get_16(memory,imm) as! i16; },
            code::LOAD_U16_AT => { if outside(imm,room) { break; } r[a] = get_16(memory,imm); },
            code::LOAD_S32_AT => { if outside(imm,room) { break; } r[a] = get_32(memory,imm) as! i32; },
            code::LOAD_U32_AT => { if outside(imm,room) { break; } r[a] = get_32(memory,imm); },
            code::LOAD_64_AT => { if outside(imm,room) { break; } r[a] = get_64(memory,imm); },
            code::STORE_8_AT => { if outside(imm,room) { break; } note_write(s,imm); memory[imm] = r[a] as! u8; },
            code::STORE_16_AT => { if outside(imm,room) { break; } note_write(s,imm); set_16(memory,imm,r[a]); },
            code::STORE_32_AT => { if outside(imm,room) { break; } note_write(s,imm); set_32(memory,imm,r[a]); },
            code::STORE_64_AT => { if outside(imm,room) { break; } note_write(s,imm); set_64(memory,imm,r[a]); },
            code::COPY => {
                let to = r[a];
                let from = r[b];
                if !mapped(memory,to,imm) || !mapped(memory,from,imm) { break; }
                note_write(s,to);
                memory[to..to+imm].move_from(memory[from..from+imm]);
            },
            code::CLEAR => {
                let at = r[a];
                if !mapped(memory,at,imm) { break; }
                note_write(s,at);
                fill(memory[at..at+imm],0);
            },

            code::JUMP => { pc = (i >> 40) as i64; },
            code::LOOP => {
                pc = (i >> 40) as i64;
                steps -= 1;
                if is_stuck(l,steps) { break; }
            },
            code::JUMP_ZERO => { if r[a] == 0 { pc = (i >> 40) as i64; } },
            code::JUMP_NONZERO => { if r[a] != 0 { pc = (i >> 40) as i64; } },
            code::JUMP_EQ => { if r[a] == r[b] { pc = (i >> 40) as i64; } },
            code::JUMP_NE => { if r[a] != r[b] { pc = (i >> 40) as i64; } },
            code::JUMP_LT_S => { if r[a] < r[b] { pc = (i >> 40) as i64; } },
            code::JUMP_LT_U => { if (r[a] as! u64) < (r[b] as! u64) { pc = (i >> 40) as i64; } },
            code::JUMP_LE_S => { if r[a] <= r[b] { pc = (i >> 40) as i64; } },
            code::JUMP_LE_U => { if (r[a] as! u64) <= (r[b] as! u64) { pc = (i >> 40) as i64; } },
            code::JUMP_EQ_I => { if r[a] == short(i) { pc = (i >> 40) as i64; } },
            code::JUMP_NE_I => { if r[a] != short(i) { pc = (i >> 40) as i64; } },
            code::JUMP_LT_S_I => { if r[a] < short(i) { pc = (i >> 40) as i64; } },
            code::JUMP_LT_U_I => { if (r[a] as! u64) < (short(i) as! u64) { pc = (i >> 40) as i64; } },
            code::JUMP_LE_S_I => { if r[a] <= short(i) { pc = (i >> 40) as i64; } },
            code::JUMP_LE_U_I => { if (r[a] as! u64) <= (short(i) as! u64) { pc = (i >> 40) as i64; } },
            code::JUMP_GT_S_I => { if r[a] > short(i) { pc = (i >> 40) as i64; } },
            code::JUMP_GT_U_I => { if (r[a] as! u64) > (short(i) as! u64) { pc = (i >> 40) as i64; } },
            code::JUMP_GE_S_I => { if r[a] >= short(i) { pc = (i >> 40) as i64; } },
            code::JUMP_GE_U_I => { if (r[a] as! u64) >= (short(i) as! u64) { pc = (i >> 40) as i64; } },
            code::SWITCH => {
                let index = (r[a]-(code[pc] as! i64)) as! u64;
                let slot = min(index,imm as! u64) as i64;
                pc = (code[pc+1+slot] >> 40) as i64;
            },

            code::ENTER => {
                r[a] = stack;
                stack += imm;
                if stack > s.stack+STACK_SIZE { break; }
            },
            code::CALL, code::CALL_POINTER => {
                var target = imm;
                if i & 0xff == code::CALL_POINTER {
                    target = function_entry(lang,r[b]);
                    if target < 0 {
                        let result, ok = native(s,l,-target-1,r[a],r[(a+1) & (REGISTERS-1)],r[(a+2) & (REGISTERS-1)]);
                        if !ok { break; }
                        memory = s.memory[..];
                        room = (memory.len-code::DATA_BASE-SLACK) as! u64;
                        set_32(memory,word+code::LOOKAHEAD,l.lookahead);
                        r[a] = result;
                        continue;
                    }
                }
                steps -= 1;
                if is_stuck(l,steps) || depth == CALL_DEPTH || a > REGISTERS-2*WINDOW { break; }
                return_code[depth] = pc;
                return_window[depth] = window;
                return_stack[depth] = stack;
                depth += 1;
                window = a;
                pc = target;
            },
            code::NATIVE => {
                let result, ok = native(s,l,imm,r[a],r[(a+1) & (REGISTERS-1)],r[(a+2) & (REGISTERS-1)]);
                if !ok { break; }
                memory = s.memory[..];
                room = (memory.len-code::DATA_BASE-SLACK) as! u64;
                r[a] = result;
            },
            code::RETURN => {
                let result = r[a];
                r[window] = result;
                if depth == 0 { return result; }
                depth -= 1;
                pc = return_code[depth];
                window = return_window[depth];
                stack = return_stack[depth];
            },
            code::CLASSIFY => { r[a] = classify(r[b],imm); },
            code::LOWER => { r[a] = lower(r[b]); },
            code::UPPER => { r[a] = upper(r[b]); },

            code::ADVANCE => {
                sitter::advance(l,imm != 0);
                set_32(memory,word+code::LOOKAHEAD,l.lookahead);
            },
            code::ADVANCE_IF => {
                sitter::advance(l,r[a] != 0);
                set_32(memory,word+code::LOOKAHEAD,l.lookahead);
            },
            code::MARK_END => { sitter::mark_end(l); },
            code::COLUMN => {
                r[a] = sitter::get_column(l);
                set_32(memory,word+code::LOOKAHEAD,l.lookahead);
            },
            code::RANGE_START => { r[a] = flag(sitter::is_at_included_range_start(l)); },
            code::AT_EOF => { r[a] = flag(sitter::eof(l)); },

            code::FLOAT_ADD => { r[a] = bits(real(r[b])+real(r[c])); },
            code::FLOAT_SUB => { r[a] = bits(real(r[b])-real(r[c])); },
            code::FLOAT_MUL => { r[a] = bits(real(r[b])*real(r[c])); },
            code::FLOAT_DIV => { r[a] = bits(real(r[b])/real(r[c])); },
            code::FLOAT_EQ => { r[a] = flag(real(r[b]) == real(r[c])); },
            code::FLOAT_LT => { r[a] = flag(real(r[b]) < real(r[c])); },
            code::FLOAT_LE => { r[a] = flag(real(r[b]) <= real(r[c])); },
            code::FLOAT_ROUND => { let single: f32 = real(r[b]) as f32; r[a] = bits(single); },
            code::FLOAT_OF_S => { r[a] = bits(r[b]); },
            code::FLOAT_OF_U => { r[a] = bits(r[b] as! u64); },
            code::FLOAT_TO_S => { r[a] = truncated(real(r[b]),false); },
            code::FLOAT_TO_U => { r[a] = truncated(real(r[b]),true); },
            code::LOAD_F32 => {
                if outside(r[b],room) { break; }
                r[a] = bits(f32_of_bits(get_32(memory,r[b])));
            },
            code::STORE_F32 => {
                if outside(r[b],room) { break; }
                note_write(s,r[b]);
                set_32(memory,r[b],bits_of_f32(real(r[a]) as f32));
            },
            _ => { break; },
        }
    }
    s.failed = true;
    0
}

inline fn is_stuck(l: sitter::Lexer&, steps: i64) -> bool {
    steps & (STEPS_PER_CHECK-1) == 0 && (steps == 0 || sitter::source_expired(l.source))
}

inline fn outside(at: i64, room: u64) -> bool { ((at-code::DATA_BASE) as! u64) >= room }

// The immediate of a jump.
inline fn short(i: u64) -> i64 { ((i << 24) as! i64) >> 44 }

fn divide(operation: i64, a: i64, b: i64) -> i64, bool {
    if b == 0 { return 0, false; }
    match operation {
        code::DIV_U => { return ((a as! u64)/(b as! u64)) as! i64, true; },
        code::MOD_U => { return ((a as! u64)%(b as! u64)) as! i64, true; },
        _ => {
            if b == -1 && a == -0x7fffffffffffffff-1 { return 0, false; }
            return if operation == code::DIV_S { a/b } else { a-a/b*b }, true;
        },
    }
}

// Where the function behind a pointer starts. Native ones are -1-index.
fn function_entry(lang: const language::Language&, pointer: i64) -> i64 {
    if pointer >= code::NATIVE_BASE && pointer < code::NATIVE_BASE+code::NATIVE_COUNT { return code::NATIVE_BASE-pointer-1; }
    let index = pointer-code::FUNCTION_BASE;
    // Instruction 0 is a trap.
    if index < 0 || index >= lang.scan_functions.len { return 0; }
    let entry: i64 = lang.scan_functions[index];
    if entry >= language::NATIVE_ENTRY { language::NATIVE_ENTRY-entry-1 } else { entry }
}

// ---- entry points --------------------------------------------------------

// Runs an entry point that reads no source.
fn call(lang: const language::Language&, s: Scanner&, which: i64) -> i64 {
    let none: const u8[:] = "";
    var source = sitter::Source { head: none, tail: none, .. };
    let ranges = [sitter::Range { start_byte: 0, end_byte: 0xffffffff, .. }];
    var l = sitter::Lexer { source: source, ranges: ranges[..], chunk: none, .. };
    run(lang,s,l,lang.scan_entries[which])
}

fn create(lang: const language::Language&, s: Scanner&) {
    s.failed = false;
    s.payload = 0;
    if lang.scan_entries.len == 0 { return; }
    s.free = [0; 64];
    s.memory.clear();
    s.memory.resize(code::DATA_BASE,0);
    s.memory.append(lang.scan_data);
    s.lexer = (s.memory.len+15) & ~15;
    s.states = s.lexer+code::LEXER_SIZE;
    s.buffer = (s.states+lang.external_states.len+15) & ~15;
    s.stack = s.buffer+BUFFER_SIZE;
    s.heap = s.stack+STACK_SIZE;
    s.memory.resize(s.heap,0);
    grow(s,s.heap);
    s.memory[s.states..s.states+lang.external_states.len].move_from(lang.external_states);
    for i in 6 { set_64(s.memory,s.lexer+code::LEXER_METHODS+i*8,code::NATIVE_BASE+code::LEXER_ADVANCE+i); }
    s.is_changed = true;
    s.payload = call(lang,s,language::SCAN_CREATE);
}

fn destroy(lang: const language::Language&, s: Scanner&) {
    if lang.scan_entries.len == 0 || s.failed { return; }
    registers[0] = s.payload;
    let _ = call(lang,s,language::SCAN_DESTROY);
    s.memory.clear();
}

// `state` is an external lex state, a row of flags in external_states. A
// scanner sees the whole table, since some read past the end of a row.
fn scan(lang: const language::Language&, s: Scanner&, l: sitter::Lexer&, state: i64) -> bool {
    if lang.scan_entries.len == 0 || s.failed { return false; }
    set_32(s.memory,s.lexer+code::LOOKAHEAD,l.lookahead);
    set_16(s.memory,s.lexer+code::RESULT_SYMBOL,l.result_symbol);
    registers[0] = s.payload;
    registers[1] = s.lexer;
    registers[2] = s.states+state*lang.external_token_count;
    let found = run(lang,s,l,lang.scan_entries[language::SCAN_SCAN]);
    if s.failed { return false; }
    l.result_symbol = get_16(s.memory,s.lexer+code::RESULT_SYMBOL);
    found & 255 != 0
}

// Writes the state to `out`, which has room for BUFFER_SIZE bytes, and
// returns its length.
fn serialize(lang: const language::Language&, s: Scanner&, out: u8[:]) -> i64 {
    if lang.scan_entries.len == 0 || s.failed { return 0; }
    registers[0] = s.payload;
    registers[1] = s.buffer;
    let length = call(lang,s,language::SCAN_SERIALIZE) & 0xffffffff;
    if s.failed || length > BUFFER_SIZE { s.failed = true; return 0; }
    out[..length].move_from(s.memory[s.buffer..s.buffer+length]);
    length
}

// Most scans find nothing and leave the scanner as it was. The next one then
// starts from the same state, and there is nothing to do.
fn deserialize(lang: const language::Language&, s: Scanner&, bytes: const u8[:]) {
    if lang.scan_entries.len == 0 || s.failed || (!s.is_changed && s.restored == bytes) { return; }
    let length = min(bytes.len,BUFFER_SIZE);
    s.restored.clear();
    s.restored.append(bytes[..length]);
    s.memory[s.buffer..s.buffer+length].move_from(bytes[..length]);
    registers[0] = s.payload;
    registers[1] = if length > 0 { s.buffer } else { 0 };
    registers[2] = length;
    let _ = call(lang,s,language::SCAN_DESERIALIZE);
    s.is_changed = false;
}
