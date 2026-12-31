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
const MEMORY = 1 << 26;             // a power of two, for cheap checks
const REGISTERS = 1 << 16;
const WINDOW = 1 << 12;             // the most a function can address
const CALL_DEPTH = 1 << 12;
// Jumps back and calls in one scan. A scan of a large file advances every
// few steps, so this only ends one that goes nowhere. It takes about as long
// as the editor allows for a parse.
const STEPS = 1 << 26;
// What the memory functions may touch in one call of the scanner.
const MAX_TOUCHED = 1 << 30;
// The heap grows in steps, and some of it stays mapped past the last block:
// scanners exist that read a little too far without harm.
const HEAP_STEP = 1 << 16;
const HEAP_MARGIN = 1 << 12;
// Every access is checked as if it had the greatest size.
const SLACK = 8;

root struct Scanner {
    failed: bool = false,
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
    // Length of the state in `buffer` that was just serialized, or -1.
    current: i64 = -1,
    // Blocks from here on are new in the running scan. MEMORY outside of one.
    fresh: i64 = MEMORY,
}

// One scanner exists at a time, so they share these. A scanner can use the
// first `room` bytes after DATA_BASE.
var memory: u8[MEMORY+SLACK] = [0; MEMORY+SLACK];
var room = 0;
var program: u64[code::MAX_CODE] = [0; code::MAX_CODE];
var registers: i64[REGISTERS] = [0; REGISTERS];
var return_code: i64[CALL_DEPTH] = [0; CALL_DEPTH];
var return_window: i64[CALL_DEPTH] = [0; CALL_DEPTH];
var return_stack: i64[CALL_DEPTH] = [0; CALL_DEPTH];
// Few instructions change these. Outside of registers they do not slow
// down the others.
var stack = 0;                      // first free address of the stack
var depth = 0;
var steps = 0;
var touched = 0;

// The data and the heap after a long state was deserialized, to be found by
// the hash of the state. Scanners rebuild a list of all open elements from it,
// and nested documents return to the same states again and again.
// An image consists of pages and shares those that are the same in the last
// one that was saved. Some scanners keep a part of the state they leave, so
// an image is only made and used in place of a scanner that already is in the
// state, which is how a successful scan ends.
struct Image {
    state: i64 = 0,                 // place in image_bytes
    state_size: i64 = 0,
    top: i64 = 0,
    free: i64[64] = [0; 64],
    pages: u32[MAX_PAGES] = [0; MAX_PAGES],
}
const IMAGES = 1 << 12;
const IMAGE_SLOTS = 1 << 15;
const LEAST_IMAGE_STATE = 64;       // shorter ones are quick to deserialize
const PAGE = 1 << 12;
const MAX_PAGES = 64;
const IMAGE_LIMIT = 1 << 25;
var images: Image[>..<] = [];
var image_slots: i32[>..<] = [];    // places in images, or -1
var image_bytes: u8[>..<] = [];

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

inline fn get_16(at: i64) -> i64 {
    let p = at & (MEMORY-1);
    memory[p] | ((memory[p+1] as u32) << 8)
}

inline fn get_32(at: i64) -> u32 {
    let p = at & (MEMORY-1);
    memory[p] | ((memory[p+1] as u32) << 8) | ((memory[p+2] as u32) << 16) | ((memory[p+3] as u32) << 24)
}

inline fn get_64(at: i64) -> i64 {
    let p = at & (MEMORY-1);
    (memory[p] | ((memory[p+1] as u64) << 8) | ((memory[p+2] as u64) << 16) | ((memory[p+3] as u64) << 24) |
        ((memory[p+4] as u64) << 32) | ((memory[p+5] as u64) << 40) | ((memory[p+6] as u64) << 48) | ((memory[p+7] as u64) << 56)) as! i64
}

inline fn set_16(at: i64, value: i64) {
    let p = at & (MEMORY-1);
    memory[p] = value as! u8;
    memory[p+1] = (value >> 8) as! u8;
}

inline fn set_32(at: i64, value: i64) {
    let p = at & (MEMORY-1);
    memory[p] = value as! u8;
    memory[p+1] = (value >> 8) as! u8;
    memory[p+2] = (value >> 16) as! u8;
    memory[p+3] = (value >> 24) as! u8;
}

inline fn set_64(at: i64, value: i64) {
    let p = at & (MEMORY-1);
    memory[p] = value as! u8;
    memory[p+1] = (value >> 8) as! u8;
    memory[p+2] = (value >> 16) as! u8;
    memory[p+3] = (value >> 24) as! u8;
    memory[p+4] = (value >> 32) as! u8;
    memory[p+5] = (value >> 40) as! u8;
    memory[p+6] = (value >> 48) as! u8;
    memory[p+7] = (value >> 56) as! u8;
}

// Whether `size` bytes at an address belong to the scanner.
inline fn word_of(bytes: const u8[:], p: i64) -> u64 {
    bytes[p] | ((bytes[p+1] as u64) << 8) | ((bytes[p+2] as u64) << 16) | ((bytes[p+3] as u64) << 24) |
        ((bytes[p+4] as u64) << 32) | ((bytes[p+5] as u64) << 40) | ((bytes[p+6] as u64) << 48) | ((bytes[p+7] as u64) << 56)
}

// Compares 8 bytes at a time.
fn is_same(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var i = 0;
    while i+8 <= a.len { if word_of(a,i) != word_of(b,i) { return false; } i += 8; }
    a[i..] == b[i..]
}

fn mapped(at: i64, size: i64) -> bool {
    size == 0 || (at >= code::DATA_BASE && size > 0 && size <= room && at-code::DATA_BASE <= room-size)
}

// Remember a write that lasts longer than the current call.
inline fn note_write(s: Scanner&, at: i64) {
    if at < s.lexer || (at >= s.heap && at < s.fresh) { s.is_changed = true; }
}

// ---- heap ----------------------------------------------------------------

// Blocks have a header of two words, the capacity and a mark. Capacities
// grow by a half and a third in turn, so that a freed block often fits. A
// scanner can write anywhere in its memory, so nothing read from there is
// used without a check.
//
// A scan puts its blocks after all others and frees them only at its end. If
// it changed nothing before them, they are gone with it, and the scanner is
// still in the state where it started.
const HEADER = 16;
const LEAST_BLOCK = 32;
const LIVE = 0x5eed;
const FREED = 0xdead;
const FRESH_SIZE = 1 << 20;

fn size_class(size: i64) -> i64, i64 {
    var class = 0;
    var capacity = LEAST_BLOCK;
    while capacity < size {
        capacity = if class & 1 == 0 { capacity+capacity/2 } else { capacity/3*4 };
        class += 1;
    }
    return class, capacity;
}

fn grow(s: Scanner&, size: i64) {
    s.top = size;
    let least = size+HEAP_MARGIN-code::DATA_BASE;
    if least > room { room = min(least+HEAP_STEP,MEMORY-SLACK-code::DATA_BASE); }
}

fn is_block(s: const Scanner&, at: i64, mark: i64) -> bool {
    if at < s.heap+HEADER || at & 15 != 0 || at > s.top-LEAST_BLOCK { return false; }
    let capacity = get_64(at-HEADER);
    get_64(at-8) == mark && capacity >= LEAST_BLOCK && capacity <= s.top-at
}

// Zero if the heap is full, as malloc has it.
fn allocate(s: Scanner&, size: i64) -> i64 {
    if size < 0 || size > MEMORY { return 0; }
    if s.top-s.fresh > FRESH_SIZE { settle(s); }
    let is_fresh = s.fresh <= s.top;
    if !is_fresh { s.is_changed = true; }
    let class, capacity = size_class(size);
    let known = s.free[class];
    if !is_fresh && known != 0 && is_block(s,known,FREED) && get_64(known-HEADER) >= capacity {
        s.free[class] = get_64(known);
        set_64(known-8,LIVE);
        return known;
    }
    let at = s.top+HEADER;
    if at+capacity > MEMORY-SLACK-HEAP_MARGIN { return 0; }
    grow(s,at+capacity);
    set_64(at-HEADER,capacity);
    set_64(at-8,LIVE);
    at
}

fn release(s: Scanner&, at: i64) {
    if at >= s.fresh { set_64(at-8,FREED); return; }
    s.is_changed = true;
    let class, _ = size_class(get_64(at-HEADER));
    set_64(at-8,FREED);
    set_64(at,s.free[class]);
    s.free[class] = at;
}

fn reallocate(s: Scanner&, at: i64, size: i64) -> i64 {
    if at == 0 { return allocate(s,size); }
    let capacity = get_64(at-HEADER);
    if size >= 0 && size <= capacity { return at; }
    let larger = allocate(s,size);
    if larger == 0 { return 0; }
    memory[larger..larger+capacity].move_from(memory[at..at+capacity]);
    release(s,at);
    larger
}

// Frees what a scan had to keep up to now.
fn settle(s: Scanner&) {
    let first = s.fresh+HEADER;
    s.fresh = MEMORY;
    s.is_changed = true;
    var top = first-HEADER;
    for_blocks(s,first) { at => if get_64(at-8) == LIVE { top = at+get_64(at-HEADER); } }
    s.top = top;
    for_blocks(s,first) { at => if get_64(at-8) == FREED { release(s,at); } }
}

fn for_blocks<F>(s: Scanner&, first: i64) {
    var at = first;
    while is_block(s,at,LIVE) || is_block(s,at,FREED) {
        let next = at+get_64(at-HEADER)+HEADER;
        F(at);
        at = next;
    }
}

// ---- library -------------------------------------------------------------

fn touch(size: i64) -> bool { touched += size; touched <= MAX_TOUCHED }

fn text_length(at: i64) -> i64, bool {
    if !mapped(at,1) { return 0, false; }
    let end = position(memory[at..code::DATA_BASE+room],0);
    return end, end >= 0 && touch(end);
}

fn order(a: u8, b: u8) -> i64 { (a as i64)-b }

fn compare_memory(a: i64, b: i64, size: i64) -> i64 {
    for i in size { if memory[a+i] != memory[b+i] { return order(memory[a+i],memory[b+i]); } }
    0
}

// strncmp, which strcmp calls with the greatest size.
fn compare_text(a: i64, b: i64, size: i64) -> i64, bool {
    for i in size {
        if !mapped(a+i,1) || !mapped(b+i,1) { return 0, false; }
        let x = memory[a+i];
        let y = memory[b+i];
        if x != y || x == 0 { return order(x,y), touch(i); }
    }
    return 0, true;
}

fn classify(ch: i64, bits: i64) -> i64 { if (ch as! u64) < 128 { CLASSES[ch] & bits } else { 0 } }
fn lower(ch: i64) -> i64 { if ch >= 'A' && ch <= 'Z' { ch+32 } else { ch } }
fn upper(ch: i64) -> i64 { if ch >= 'a' && ch <= 'z' { ch-32 } else { ch } }

// Runs a native function on the arguments a, b and c. False on a fault.
fn native(s: Scanner&, l: sitter::Lexer&, index: i64, a: i64, b: i64, c: i64) -> i64, bool {
    match index {
        // Finding the size class takes about as long as this many bytes.
        code::MALLOC => { return allocate(s,a), touch(256); },
        code::CALLOC => {
            if a < 0 || b < 0 || (b > 0 && a > MEMORY/b) { return 0, true; }
            let at = allocate(s,a*b);
            if !touch(a*b) { return 0, false; }
            if at != 0 { fill(memory[at..at+a*b],0); }
            return at, true;
        },
        code::REALLOC => {
            if a != 0 && !is_block(s,a,LIVE) { return 0, false; }
            return reallocate(s,a,b), touch(max(b,0));
        },
        code::FREE => {
            if a == 0 { return 0, true; }
            if !is_block(s,a,LIVE) { return 0, false; }
            release(s,a);
            return 0, true;
        },
        code::MEMCPY, code::MEMMOVE => {
            if !mapped(a,c) || !mapped(b,c) || !touch(c) { return 0, false; }
            if c > 0 { note_write(s,a); memory[a..a+c].move_from(memory[b..b+c]); }
            return a, true;
        },
        code::MEMSET => {
            if !mapped(a,c) || !touch(c) { return 0, false; }
            if c > 0 { note_write(s,a); fill(memory[a..a+c],b as! u8); }
            return a, true;
        },
        code::MEMCMP => {
            if !mapped(a,c) || !mapped(b,c) || !touch(c) { return 0, false; }
            return compare_memory(a,b,c), true;
        },
        code::MEMCHR => {
            if !mapped(a,c) || !touch(c) { return 0, false; }
            let at = if c > 0 { position(memory[a..a+c],b as! u8) } else { -1 };
            return if at < 0 { 0 } else { a+at }, true;
        },
        code::STRLEN => {
            let length, ok = text_length(a);
            return length, ok;
        },
        code::STRCHR => {
            let length, ok = text_length(a);
            if !ok { return 0, false; }
            let at = position(memory[a..a+length+1],b as! u8);
            return if at < 0 { 0 } else { a+at }, true;
        },
        code::STRCMP, code::STRNCMP => {
            let limit = if index == code::STRCMP { MEMORY } else { min(c as! u64,MEMORY) as i64 };
            let result, ok = compare_text(a,b,limit);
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

// The registers that an instruction names, for a window of the machine.
inline fn reg_a(i: u64, window: i64) -> i64 { (window+((i >> 8) & 0xfff) as i64) & (REGISTERS-1) }
inline fn reg_b(i: u64, window: i64) -> i64 { (window+((i >> 20) & 0xfff) as i64) & (REGISTERS-1) }
inline fn reg_c(i: u64, window: i64) -> i64 { (window+((i >> 32) & 0xfff) as i64) & (REGISTERS-1) }

// Where a jump goes. One that goes back counts, and ends in the trap if
// there were too many.
inline fn jumped(i: u64, pc: i64) -> i64 {
    let to = (i >> 40) as i64;
    if to >= pc { return to; }
    steps -= 1;
    if steps < 0 { 0 } else { to }
}

// Runs one function whose arguments are in the first registers and
// returns its result. Zero after a fault, with `failed` set.
fn run(lang: const language::Language&, s: Scanner&, l: sitter::Lexer&, entry: i64) -> i64 {
    let word = s.lexer;
    var window = 0;
    stack = s.stack;
    depth = 0;
    steps = STEPS;
    touched = 0;
    var pc = entry;
    loop {
        let i = program[pc & (code::MAX_CODE-1)];
        pc += 1;
        let imm = (i as! i64) >> 32;
        let r .= registers;
        match (i & 0xff) as i64 {
            code::MOVE => { r[reg_a(i,window)] = r[reg_b(i,window)]; },
            code::SET => { r[reg_a(i,window)] = imm; },
            code::SET_WIDE => { r[reg_a(i,window)] = program[pc & (code::MAX_CODE-1)] as! i64; pc += 1; },

            code::ADD => { r[reg_a(i,window)] = r[reg_b(i,window)]+r[reg_c(i,window)]; },
            code::ADD_S32 => { r[reg_a(i,window)] = (r[reg_b(i,window)]+r[reg_c(i,window)]) as! i32; },
            code::ADD_U32 => { r[reg_a(i,window)] = (r[reg_b(i,window)]+r[reg_c(i,window)]) & 0xffffffff; },
            code::SUB => { r[reg_a(i,window)] = r[reg_b(i,window)]-r[reg_c(i,window)]; },
            code::SUB_S32 => { r[reg_a(i,window)] = (r[reg_b(i,window)]-r[reg_c(i,window)]) as! i32; },
            code::SUB_U32 => { r[reg_a(i,window)] = (r[reg_b(i,window)]-r[reg_c(i,window)]) & 0xffffffff; },
            code::MUL => { r[reg_a(i,window)] = r[reg_b(i,window)]*r[reg_c(i,window)]; },
            code::MUL_S32 => { r[reg_a(i,window)] = (r[reg_b(i,window)]*r[reg_c(i,window)]) as! i32; },
            code::MUL_U32 => { r[reg_a(i,window)] = (r[reg_b(i,window)]*r[reg_c(i,window)]) & 0xffffffff; },
            code::SHL => { r[reg_a(i,window)] = r[reg_b(i,window)] << (r[reg_c(i,window)] & 63); },
            code::SHL_S32 => { r[reg_a(i,window)] = (r[reg_b(i,window)] << (r[reg_c(i,window)] & 31)) as! i32; },
            code::SHL_U32 => { r[reg_a(i,window)] = (r[reg_b(i,window)] << (r[reg_c(i,window)] & 31)) & 0xffffffff; },
            code::SHR_S => { r[reg_a(i,window)] = r[reg_b(i,window)] >> (r[reg_c(i,window)] & 63); },
            code::SHR_U => { r[reg_a(i,window)] = ((r[reg_b(i,window)] as! u64) >> (r[reg_c(i,window)] & 63)) as! i64; },
            code::AND => { r[reg_a(i,window)] = r[reg_b(i,window)] & r[reg_c(i,window)]; },
            code::OR => { r[reg_a(i,window)] = r[reg_b(i,window)] | r[reg_c(i,window)]; },
            code::XOR => { r[reg_a(i,window)] = r[reg_b(i,window)] ^ r[reg_c(i,window)]; },
            code::EQ => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] == r[reg_c(i,window)]); },
            code::NE => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] != r[reg_c(i,window)]); },
            code::LT_S => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] < r[reg_c(i,window)]); },
            code::LT_U => { r[reg_a(i,window)] = flag((r[reg_b(i,window)] as! u64) < (r[reg_c(i,window)] as! u64)); },
            code::LE_S => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] <= r[reg_c(i,window)]); },
            code::LE_U => { r[reg_a(i,window)] = flag((r[reg_b(i,window)] as! u64) <= (r[reg_c(i,window)] as! u64)); },
            code::DIV_S, code::MOD_S, code::DIV_U, code::MOD_U => {
                let result, ok = divide((i & 0xff) as i64,r[reg_b(i,window)],r[reg_c(i,window)]);
                if !ok { break; }
                r[reg_a(i,window)] = result;
            },

            code::ADD_I => { r[reg_a(i,window)] = r[reg_b(i,window)]+imm; },
            code::ADD_S32_I => { r[reg_a(i,window)] = (r[reg_b(i,window)]+imm) as! i32; },
            code::ADD_U32_I => { r[reg_a(i,window)] = (r[reg_b(i,window)]+imm) & 0xffffffff; },
            code::SUB_I => { r[reg_a(i,window)] = imm-r[reg_b(i,window)]; },
            code::SUB_S32_I => { r[reg_a(i,window)] = (imm-r[reg_b(i,window)]) as! i32; },
            code::SUB_U32_I => { r[reg_a(i,window)] = (imm-r[reg_b(i,window)]) & 0xffffffff; },
            code::MUL_I => { r[reg_a(i,window)] = r[reg_b(i,window)]*imm; },
            code::MUL_S32_I => { r[reg_a(i,window)] = (r[reg_b(i,window)]*imm) as! i32; },
            code::MUL_U32_I => { r[reg_a(i,window)] = (r[reg_b(i,window)]*imm) & 0xffffffff; },
            code::SHL_I => { r[reg_a(i,window)] = r[reg_b(i,window)] << (imm & 63); },
            code::SHL_S32_I => { r[reg_a(i,window)] = (r[reg_b(i,window)] << (imm & 31)) as! i32; },
            code::SHL_U32_I => { r[reg_a(i,window)] = (r[reg_b(i,window)] << (imm & 31)) & 0xffffffff; },
            code::SHR_S_I => { r[reg_a(i,window)] = r[reg_b(i,window)] >> (imm & 63); },
            code::SHR_U_I => { r[reg_a(i,window)] = ((r[reg_b(i,window)] as! u64) >> (imm & 63)) as! i64; },
            code::AND_I => { r[reg_a(i,window)] = r[reg_b(i,window)] & imm; },
            code::OR_I => { r[reg_a(i,window)] = r[reg_b(i,window)] | imm; },
            code::XOR_I => { r[reg_a(i,window)] = r[reg_b(i,window)] ^ imm; },
            code::EQ_I => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] == imm); },
            code::NE_I => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] != imm); },
            code::LT_S_I => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] < imm); },
            code::LT_U_I => { r[reg_a(i,window)] = flag((r[reg_b(i,window)] as! u64) < (imm as! u64)); },
            code::LE_S_I => { r[reg_a(i,window)] = flag(r[reg_b(i,window)] <= imm); },
            code::LE_U_I => { r[reg_a(i,window)] = flag((r[reg_b(i,window)] as! u64) <= (imm as! u64)); },
            code::DIV_S_I, code::MOD_S_I, code::DIV_U_I, code::MOD_U_I => {
                let result, ok = divide((i & 0xff) as i64-code::IMMEDIATE,r[reg_b(i,window)],imm);
                if !ok { break; }
                r[reg_a(i,window)] = result;
            },

            code::SIGN_8 => { r[reg_a(i,window)] = r[reg_b(i,window)] as! i8; },
            code::SIGN_16 => { r[reg_a(i,window)] = r[reg_b(i,window)] as! i16; },
            code::SIGN_32 => { r[reg_a(i,window)] = r[reg_b(i,window)] as! i32; },
            code::ZERO_8 => { r[reg_a(i,window)] = r[reg_b(i,window)] & 0xff; },
            code::ZERO_16 => { r[reg_a(i,window)] = r[reg_b(i,window)] & 0xffff; },
            code::ZERO_32 => { r[reg_a(i,window)] = r[reg_b(i,window)] & 0xffffffff; },

            code::LOAD_S8 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } r[reg_a(i,window)] = memory[at & (MEMORY-1)] as! i8; },
            code::LOAD_U8 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } r[reg_a(i,window)] = memory[at & (MEMORY-1)]; },
            code::LOAD_S16 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } r[reg_a(i,window)] = get_16(at) as! i16; },
            code::LOAD_U16 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } r[reg_a(i,window)] = get_16(at); },
            code::LOAD_S32 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } r[reg_a(i,window)] = get_32(at) as! i32; },
            code::LOAD_U32 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } r[reg_a(i,window)] = get_32(at); },
            code::LOAD_64 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } r[reg_a(i,window)] = get_64(at); },
            code::STORE_8 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } note_write(s,at); memory[at & (MEMORY-1)] = r[reg_a(i,window)] as! u8; },
            code::STORE_16 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } note_write(s,at); set_16(at,r[reg_a(i,window)]); },
            code::STORE_32 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } note_write(s,at); set_32(at,r[reg_a(i,window)]); },
            code::STORE_64 => { let at = r[reg_b(i,window)]+imm; if outside(at) { break; } note_write(s,at); set_64(at,r[reg_a(i,window)]); },
            code::LOAD_S8_AT => { if outside(imm) { break; } r[reg_a(i,window)] = memory[imm & (MEMORY-1)] as! i8; },
            code::LOAD_U8_AT => { if outside(imm) { break; } r[reg_a(i,window)] = memory[imm & (MEMORY-1)]; },
            code::LOAD_S16_AT => { if outside(imm) { break; } r[reg_a(i,window)] = get_16(imm) as! i16; },
            code::LOAD_U16_AT => { if outside(imm) { break; } r[reg_a(i,window)] = get_16(imm); },
            code::LOAD_S32_AT => { if outside(imm) { break; } r[reg_a(i,window)] = get_32(imm) as! i32; },
            code::LOAD_U32_AT => { if outside(imm) { break; } r[reg_a(i,window)] = get_32(imm); },
            code::LOAD_64_AT => { if outside(imm) { break; } r[reg_a(i,window)] = get_64(imm); },
            code::STORE_8_AT => { if outside(imm) { break; } note_write(s,imm); memory[imm & (MEMORY-1)] = r[reg_a(i,window)] as! u8; },
            code::STORE_16_AT => { if outside(imm) { break; } note_write(s,imm); set_16(imm,r[reg_a(i,window)]); },
            code::STORE_32_AT => { if outside(imm) { break; } note_write(s,imm); set_32(imm,r[reg_a(i,window)]); },
            code::STORE_64_AT => { if outside(imm) { break; } note_write(s,imm); set_64(imm,r[reg_a(i,window)]); },
            code::TABLE_S8 => { let at = code::table_address(i,r[reg_b(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = memory[at & (MEMORY-1)] as! i8; },
            code::TABLE_U8 => { let at = code::table_address(i,r[reg_b(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = memory[at & (MEMORY-1)]; },
            code::TABLE_S16 => { let at = code::table_address(i,r[reg_b(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_16(at) as! i16; },
            code::TABLE_U16 => { let at = code::table_address(i,r[reg_b(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_16(at); },
            code::TABLE_S32 => { let at = code::table_address(i,r[reg_b(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_32(at) as! i32; },
            code::TABLE_U32 => { let at = code::table_address(i,r[reg_b(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_32(at); },
            code::TABLE_64 => { let at = code::table_address(i,r[reg_b(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_64(at); },
            code::INDEX_S8 => { let at = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = memory[at & (MEMORY-1)] as! i8; },
            code::INDEX_U8 => { let at = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = memory[at & (MEMORY-1)]; },
            code::INDEX_S16 => { let at = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_16(at) as! i16; },
            code::INDEX_U16 => { let at = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_16(at); },
            code::INDEX_S32 => { let at = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_32(at) as! i32; },
            code::INDEX_U32 => { let at = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_32(at); },
            code::INDEX_64 => { let at = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); if outside(at) { break; } r[reg_a(i,window)] = get_64(at); },
            code::ADDRESS_TABLE => { r[reg_a(i,window)] = code::table_address(i,r[reg_b(i,window)]); },
            code::ADDRESS_INDEX => { r[reg_a(i,window)] = code::index_address(i,r[reg_b(i,window)],r[reg_c(i,window)]); },
            code::COPY => {
                let to = r[reg_a(i,window)];
                let from = r[reg_b(i,window)];
                if !mapped(to,imm) || !mapped(from,imm) { break; }
                note_write(s,to);
                memory[to..to+imm].move_from(memory[from..from+imm]);
            },
            code::CLEAR => {
                let at = r[reg_a(i,window)];
                if !mapped(at,imm) { break; }
                note_write(s,at);
                var rest = imm;
                while rest >= 8 { rest -= 8; set_64(at+rest,0); }
                while rest > 0 { rest -= 1; memory[at+rest] = 0; }
            },

            code::JUMP => { pc = jumped(i,pc); },
            code::JUMP_ZERO => { if r[reg_a(i,window)] == 0 { pc = jumped(i,pc); } },
            code::JUMP_NONZERO => { if r[reg_a(i,window)] != 0 { pc = jumped(i,pc); } },
            code::JUMP_EQ => { if r[reg_a(i,window)] == r[reg_b(i,window)] { pc = jumped(i,pc); } },
            code::JUMP_NE => { if r[reg_a(i,window)] != r[reg_b(i,window)] { pc = jumped(i,pc); } },
            code::JUMP_LT_S => { if r[reg_a(i,window)] < r[reg_b(i,window)] { pc = jumped(i,pc); } },
            code::JUMP_LT_U => { if (r[reg_a(i,window)] as! u64) < (r[reg_b(i,window)] as! u64) { pc = jumped(i,pc); } },
            code::JUMP_LE_S => { if r[reg_a(i,window)] <= r[reg_b(i,window)] { pc = jumped(i,pc); } },
            code::JUMP_LE_U => { if (r[reg_a(i,window)] as! u64) <= (r[reg_b(i,window)] as! u64) { pc = jumped(i,pc); } },
            code::JUMP_EQ_I => { if r[reg_a(i,window)] == short(i) { pc = jumped(i,pc); } },
            code::JUMP_NE_I => { if r[reg_a(i,window)] != short(i) { pc = jumped(i,pc); } },
            code::JUMP_LT_S_I => { if r[reg_a(i,window)] < short(i) { pc = jumped(i,pc); } },
            code::JUMP_LT_U_I => { if (r[reg_a(i,window)] as! u64) < (short(i) as! u64) { pc = jumped(i,pc); } },
            code::JUMP_LE_S_I => { if r[reg_a(i,window)] <= short(i) { pc = jumped(i,pc); } },
            code::JUMP_LE_U_I => { if (r[reg_a(i,window)] as! u64) <= (short(i) as! u64) { pc = jumped(i,pc); } },
            code::JUMP_GT_S_I => { if r[reg_a(i,window)] > short(i) { pc = jumped(i,pc); } },
            code::JUMP_GT_U_I => { if (r[reg_a(i,window)] as! u64) > (short(i) as! u64) { pc = jumped(i,pc); } },
            code::JUMP_GE_S_I => { if r[reg_a(i,window)] >= short(i) { pc = jumped(i,pc); } },
            code::JUMP_GE_U_I => { if (r[reg_a(i,window)] as! u64) >= (short(i) as! u64) { pc = jumped(i,pc); } },
            code::JUMP_ZERO_8 => { let at = r[reg_a(i,window)]+short(i); if outside(at) { break; } if memory[at & (MEMORY-1)] == 0 { pc = jumped(i,pc); } },
            code::JUMP_NONZERO_8 => { let at = r[reg_a(i,window)]+short(i); if outside(at) { break; } if memory[at & (MEMORY-1)] != 0 { pc = jumped(i,pc); } },
            code::JUMP_EQ_32 => { let at = r[reg_a(i,window)]; if outside(at) { break; } if get_32(at) as! i32 == short(i) { pc = jumped(i,pc); } },
            code::JUMP_NE_32 => { let at = r[reg_a(i,window)]; if outside(at) { break; } if get_32(at) as! i32 != short(i) { pc = jumped(i,pc); } },
            code::SWITCH => {
                let index = (r[reg_a(i,window)]-(program[pc & (code::MAX_CODE-1)] as! i64)) as! u64;
                let slot = min(index,imm as! u64) as i64;
                pc = jumped(program[(pc+1+slot) & (code::MAX_CODE-1)],pc);
            },

            code::ENTER => {
                r[reg_a(i,window)] = stack;
                stack += imm;
                if stack > s.stack+STACK_SIZE { break; }
            },
            code::CALL, code::CALL_POINTER => {
                var target = imm;
                if i & 0xff == code::CALL_POINTER {
                    target = function_entry(lang,r[reg_b(i,window)]);
                    if target < 0 {
                        let result, ok = native(s,l,-target-1,r[reg_a(i,window)],r[(reg_a(i,window)+1) & (REGISTERS-1)],r[(reg_a(i,window)+2) & (REGISTERS-1)]);
                        if !ok { break; }
                        set_32(word+code::LOOKAHEAD,l.lookahead);
                        r[reg_a(i,window)] = result;
                        continue;
                    }
                }
                steps -= 1;
                if steps < 0 || depth == CALL_DEPTH || reg_a(i,window) > REGISTERS-2*WINDOW { break; }
                return_code[depth] = pc;
                return_window[depth] = window;
                return_stack[depth] = stack;
                depth += 1;
                window = reg_a(i,window);
                pc = target;
            },
            code::NATIVE => {
                let result, ok = native(s,l,imm,r[reg_b(i,window)],r[(reg_a(i,window)+1) & (REGISTERS-1)],r[(reg_a(i,window)+2) & (REGISTERS-1)]);
                if !ok { break; }
                r[reg_a(i,window)] = result;
            },
            code::RETURN => {
                let result = r[reg_a(i,window)];
                r[window] = result;
                if depth == 0 { return result; }
                depth -= 1;
                pc = return_code[depth];
                window = return_window[depth];
                stack = return_stack[depth];
            },
            code::CLASSIFY => { r[reg_a(i,window)] = classify(r[reg_b(i,window)],imm); },
            code::LOWER => { r[reg_a(i,window)] = lower(r[reg_b(i,window)]); },
            code::UPPER => { r[reg_a(i,window)] = upper(r[reg_b(i,window)]); },

            code::ADVANCE => {
                sitter::advance(l,imm != 0);
                set_32(word+code::LOOKAHEAD,l.lookahead);
            },
            code::ADVANCE_IF => {
                sitter::advance(l,r[reg_a(i,window)] != 0);
                set_32(word+code::LOOKAHEAD,l.lookahead);
            },
            code::MARK_END => { sitter::mark_end(l); },
            code::COLUMN => {
                r[reg_a(i,window)] = sitter::get_column(l);
                set_32(word+code::LOOKAHEAD,l.lookahead);
            },
            code::RANGE_START => { r[reg_a(i,window)] = flag(sitter::is_at_included_range_start(l)); },
            code::AT_EOF => { r[reg_a(i,window)] = flag(sitter::eof(l)); },

            code::FLOAT_ADD => { r[reg_a(i,window)] = bits(real(r[reg_b(i,window)])+real(r[reg_c(i,window)])); },
            code::FLOAT_SUB => { r[reg_a(i,window)] = bits(real(r[reg_b(i,window)])-real(r[reg_c(i,window)])); },
            code::FLOAT_MUL => { r[reg_a(i,window)] = bits(real(r[reg_b(i,window)])*real(r[reg_c(i,window)])); },
            code::FLOAT_DIV => { r[reg_a(i,window)] = bits(real(r[reg_b(i,window)])/real(r[reg_c(i,window)])); },
            code::FLOAT_EQ => { r[reg_a(i,window)] = flag(real(r[reg_b(i,window)]) == real(r[reg_c(i,window)])); },
            code::FLOAT_LT => { r[reg_a(i,window)] = flag(real(r[reg_b(i,window)]) < real(r[reg_c(i,window)])); },
            code::FLOAT_LE => { r[reg_a(i,window)] = flag(real(r[reg_b(i,window)]) <= real(r[reg_c(i,window)])); },
            code::FLOAT_ROUND => { let single: f32 = real(r[reg_b(i,window)]) as f32; r[reg_a(i,window)] = bits(single); },
            code::FLOAT_OF_S => { r[reg_a(i,window)] = bits(r[reg_b(i,window)]); },
            code::FLOAT_OF_U => { r[reg_a(i,window)] = bits(r[reg_b(i,window)] as! u64); },
            code::FLOAT_TO_S => { r[reg_a(i,window)] = truncated(real(r[reg_b(i,window)]),false); },
            code::FLOAT_TO_U => { r[reg_a(i,window)] = truncated(real(r[reg_b(i,window)]),true); },
            code::LOAD_F32 => {
                if outside(r[reg_b(i,window)]) { break; }
                r[reg_a(i,window)] = bits(f32_of_bits(get_32(r[reg_b(i,window)])));
            },
            code::STORE_F32 => {
                if outside(r[reg_b(i,window)]) { break; }
                note_write(s,r[reg_b(i,window)]);
                set_32(r[reg_b(i,window)],bits_of_f32(real(r[reg_a(i,window)]) as f32));
            },
            _ => {
                if (i & 0xff) as i64 < code::SEEK || (i & 0xff) as i64 > code::SEEK_64 { break; }
                pc = seek(i,pc,window);
            },
        }
    }
    s.failed = true;
    0
}

inline fn outside(at: i64) -> bool { ((at-code::DATA_BASE) as! u64) >= (room as! u64) }

// Runs a loop as described at code::seeks up to the first element where it
// does not skip the rest. Returns the next instruction, which is the trap
// after a fault.
fn seek(i: u64, pc: i64, window: i64) -> i64 {
    let r .= registers;
    var kind = (i & 0xff) as i64-code::SEEK;
    let is_table = kind < code::INDEX-code::TABLE;
    if !is_table { kind -= code::INDEX-code::TABLE; }
    let index = if is_table { reg_b(i,window) } else { reg_c(i,window) };
    let size = ((i >> (if is_table { 32 } else { 44 })) & 255) as i64;
    let at = if is_table { code::table_address(i,r[index]) } else { code::index_address(i,r[reg_b(i,window)],r[index]) };
    if outside(at) { return 0; }
    // Each element is the low part of 64 bits: signed, or with a mask.
    let unused = [56,56,48,48,32,32,0][kind];
    let mask = if kind == 6 || kind & 1 == 0 { -1 } else { (1 << (64-unused))-1 };
    let skip = program[pc & (code::MAX_CODE-1)];
    let next = code::jump_target(skip);
    let test = program[(next+1) & (code::MAX_CODE-1)];
    let limit = if code::operation_of(test) < code::JUMP_EQ_I { r[reg_b(test,window)] } else { short(test) };
    let first = r[index];
    let left = if first >= 0 && limit > first { limit-first } else { 1 };
    // Elements before the end of memory.
    let count = min(left,(code::DATA_BASE+room-1-at)/max(size,1)+1);
    let least, span, sense = skipped(skip,window,reg_a(i,window));
    steps -= count;
    if steps < 0 { return 0; }
    var value = 0;
    for k in count {
        value = ((get_64(at+k*size) << unused) >> unused) & mask;
        if (((value-least) as! u64) <= span) != sense {
            r[reg_a(i,window)] = value;
            r[index] = first+k;
            return pc;
        }
    }
    if count < left { return 0; }
    let following = if code::operation_of(program[next & (code::MAX_CODE-1)]) == code::ADD_U32_I { (first+count) & 0xffffffff } else { first+count };
    r[reg_a(i,window)] = value;
    r[index] = following;
    let is_signed = code::operation_of(test) == code::JUMP_LT_S || code::operation_of(test) == code::JUMP_LT_S_I;
    let goes_on = if is_signed { following < limit } else { (following as! u64) < (limit as! u64) };
    if goes_on { pc-1 } else { next+2 }
}

// The elements that a comparison skips, as those within a distance from the
// least one, or all but those if the last result is false.
fn skipped(skip: u64, window: i64, value: i64) -> i64, u64, bool {
    let operation = code::operation_of(skip);
    let on_left = reg_a(skip,window) == value;
    let other = if operation >= code::JUMP_EQ_I { short(skip) } else { registers[if on_left { reg_b(skip,window) } else { reg_a(skip,window) }] };
    let unsigned = operation == code::JUMP_LT_U || operation == code::JUMP_LE_U || operation == code::JUMP_LT_U_I ||
        operation == code::JUMP_LE_U_I || operation == code::JUMP_GT_U_I || operation == code::JUMP_GE_U_I;
    let least = if unsigned { 0 } else { -0x7fffffffffffffff-1 };
    let to_other = other as! u64-least as! u64;
    let past_other = least as! u64-1-other as! u64;
    match operation {
        code::JUMP_EQ, code::JUMP_EQ_I => { return other, 0, true; },
        code::JUMP_NE, code::JUMP_NE_I => { return other, 0, false; },
        code::JUMP_GT_S_I, code::JUMP_GT_U_I => { return least, to_other, false; },
        code::JUMP_GE_S_I, code::JUMP_GE_U_I => { return other, past_other, true; },
        code::JUMP_LT_S, code::JUMP_LT_U, code::JUMP_LT_S_I, code::JUMP_LT_U_I => {
            return if on_left { other } else { least }, if on_left { past_other } else { to_other }, false;
        },
        _ => { return if on_left { least } else { other }, if on_left { to_other } else { past_other }, true; },
    }
}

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
    fill(memory[code::DATA_BASE..code::DATA_BASE+room+SLACK],0);
    room = 0;
    program[..lang.scan_code.len].move_from(lang.scan_code);
    memory[code::DATA_BASE..code::DATA_BASE+lang.scan_data.len].move_from(lang.scan_data);
    s.lexer = (code::DATA_BASE+lang.scan_data.len+15) & ~15;
    s.states = s.lexer+code::LEXER_SIZE;
    s.buffer = (s.states+lang.external_states.len+15) & ~15;
    s.stack = s.buffer+BUFFER_SIZE;
    s.heap = s.stack+STACK_SIZE;
    grow(s,s.heap);
    memory[s.states..s.states+lang.external_states.len].move_from(lang.external_states);
    for i in 6 { set_64(s.lexer+code::LEXER_METHODS+i*8,code::NATIVE_BASE+code::LEXER_ADVANCE+i); }
    s.is_changed = true;
    s.current = -1;
    forget_images();
    s.payload = call(lang,s,language::SCAN_CREATE);
}

fn destroy(lang: const language::Language&, s: Scanner&) {
    if lang.scan_entries.len == 0 || s.failed { return; }
    registers[0] = s.payload;
    let _ = call(lang,s,language::SCAN_DESTROY);
}

// `state` is an external lex state, a row of flags in external_states. A
// scanner sees the whole table, since some read past the end of a row.
fn scan(lang: const language::Language&, s: Scanner&, l: sitter::Lexer&, state: i64) -> bool {
    if lang.scan_entries.len == 0 || s.failed { return false; }
    s.current = -1;
    set_32(s.lexer+code::LOOKAHEAD,l.lookahead);
    set_16(s.lexer+code::RESULT_SYMBOL,l.result_symbol);
    registers[0] = s.payload;
    registers[1] = s.lexer;
    registers[2] = s.states+state*lang.external_token_count;
    s.fresh = s.top;
    let found = run(lang,s,l,lang.scan_entries[language::SCAN_SCAN]);
    if s.is_changed { settle(s); } else { s.top = s.fresh; }
    s.fresh = MEMORY;
    if s.failed { return false; }
    l.result_symbol = get_16(s.lexer+code::RESULT_SYMBOL);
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
    out[..length].move_from(memory[s.buffer..s.buffer+length]);
    s.current = length;
    length
}

// Most scans find nothing and leave the scanner as it was. The next one then
// starts from the same state, and there is nothing to do.
fn deserialize(lang: const language::Language&, s: Scanner&, bytes: const u8[:]) {
    if lang.scan_entries.len == 0 || s.failed || (!s.is_changed && is_same(s.restored,bytes)) { return; }
    let length = min(bytes.len,BUFFER_SIZE);
    let keep = length >= LEAST_IMAGE_STATE && s.current == length && is_same(memory[s.buffer..s.buffer+length],bytes[..length]);
    s.current = -1;
    s.restored.clear();
    s.restored.append(bytes[..length]);
    memory[s.buffer..s.buffer+length].move_from(bytes[..length]);
    if !keep || !load_image(s) {
        registers[0] = s.payload;
        registers[1] = if length > 0 { s.buffer } else { 0 };
        registers[2] = length;
        let _ = call(lang,s,language::SCAN_DESERIALIZE);
        if keep { save_image(s); }
    }
    s.is_changed = false;
}

fn image_slot(state: const u8[:]) -> i64 {
    var hash: u64 = 14695981039346656037;
    for byte in state { hash = (hash ^ byte)*1099511628211; }
    ((hash >> 32) as! i64) & (IMAGE_SLOTS-1)
}

fn forget_images() {
    images.clear();
    image_slots.clear();
    image_bytes.clear();
}

// Go through the pages of the data, then through those of the heap.
fn each_page<F>(s: const Scanner&, top: i64) {
    var page = 0;
    for part in [[code::DATA_BASE,s.lexer],[s.heap,top]] {
        var at = part[0];
        while at < part[1] {
            F(page,at,min(PAGE,part[1]-at));
            page += 1;
            at += PAGE;
        }
    }
}

fn save_image(s: const Scanner&) {
    let size = s.lexer-code::DATA_BASE+s.top-s.heap;
    if s.failed || size > (MAX_PAGES-2)*PAGE { return; }
    if images.len == IMAGES || image_bytes.len+size+BUFFER_SIZE > IMAGE_LIMIT { forget_images(); }
    if image_slots.len == 0 { image_slots.resize(IMAGE_SLOTS,-1); }
    let previous = if images.len > 0 { images[images.len-1] } else { Image { .. } };
    var image = Image { state: image_bytes.len, state_size: s.restored.len, top: s.top, free: s.free, .. };
    image_bytes.append(s.restored);
    each_page(s,s.top) { page, at, length =>
        let known: i64 = previous.pages[page];
        // Equal bytes are as good wherever they are.
        if known+length <= image_bytes.len && is_same(image_bytes[known..known+length],memory[at..at+length]) { image.pages[page] = known as u32; }
        else {
            image.pages[page] = image_bytes.len as u32;
            image_bytes.append(memory[at..at+length]);
        }
    }
    image_slots[image_slot(s.restored)] = images.len as i32;
    images.push(image);
}

fn load_image(s: Scanner&) -> bool {
    if images.len == 0 || image_slots[image_slot(s.restored)] < 0 { return false; }
    let image .= images[image_slots[image_slot(s.restored)]];
    if !is_same(image_bytes[image.state..image.state+image.state_size],s.restored) { return false; }
    each_page(s,image.top) { page, at, length =>
        let from: i64 = image.pages[page];
        memory[at..at+length].move_from(image_bytes[from..from+length]);
    }
    s.top = image.top;
    s.free = image.free;
    true
}
