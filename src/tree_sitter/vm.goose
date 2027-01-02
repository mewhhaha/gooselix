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
import tree_sitter.batch;

const MEMORY = 1 << 26;             // a power of two, for cheap checks
const REGISTERS = 1 << 16;
const CALL_DEPTH = 1 << 12;
// Jumps back and calls in one scan. A scan of a large file advances every
// few steps, so this only ends one that goes nowhere. It takes about as long
// as the editor allows for a parse.
const STEPS = 1 << 26;
const CALL_STEPS = 16;              // the time that SEEK and BATCH take to begin, in steps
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
    states: i64 = 0,                // addresses of the parts after the data
    heap: i64 = 0,
    top: i64 = 0,                   // end of the last block
    free: i64[64] = [0; 64],        // lists of free blocks by size class
    // What was deserialized last, see `is_changed`.
    restored: u8[..code::BUFFER_SIZE] = [],
    // Length of the state in the buffer that was just serialized, or -1.
    current: i64 = -1,
}

// One scanner exists at a time, so they share these. A scanner can use the
// first `room` bytes after LEXER_BASE. A program clears each `var` when it
// starts, and so takes up memory for all of it. These arrays are `let` since
// they are already zero, and only the parts in use are ever touched.
let memory: u8[MEMORY+SLACK] = [0; MEMORY+SLACK];
var room = 0;
// The code of the language with this serial number.
var loaded = 0;
let program: code::Instruction[code::MAX_CODE] = [code::Instruction {}; code::MAX_CODE];
let constants: i64[code::MAX_CONSTANTS] = [0; code::MAX_CONSTANTS];
let jump_tables: u32[code::MAX_TABLES] = [0; code::MAX_TABLES];
let functions: u32[code::MAX_FUNCTIONS] = [0; code::MAX_FUNCTIONS];
var function_count = 0;
let registers: i64[REGISTERS] = [0; REGISTERS];
let return_code: i64[CALL_DEPTH] = [0; CALL_DEPTH];
let return_window: i64[CALL_DEPTH] = [0; CALL_DEPTH];
let return_stack: i64[CALL_DEPTH] = [0; CALL_DEPTH];
var deepest = 0;                    // end of the part of the stack that was used
// Whether the scanner has written to its data or its heap since the last
// state was deserialized. Blocks that are new in the running scan do not
// count. `kept` is the size of what does, from DATA_BASE on.
var is_changed = true;
var kept = MEMORY;
// Where stores put a value first, to copy all its bytes at once.
var word_64: i64[1] = [0];
var word_32: u32[1] = [0];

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
const IMAGE_STEP = 64;              // bytes that are saved in the time of a step
const PAGE = 1 << 12;
const MAX_PAGES = 64;
const IMAGE_LIMIT = 1 << 25;
var images: Image[>..<] = [];
var image_slots: i32[>..<] = [];    // places in images, or -1
var image_bytes: u8[>..<] = [];

// ---- memory --------------------------------------------------------------

// An address is checked before it is used here. The masks spare another check.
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

// Writes the two bytes behind once more: a copy of two bytes is a call.
inline fn set_16(at: i64, value: i64) {
    let p = at & (MEMORY-1);
    word_32[0] = (get_32(at) & 0xffff0000) | ((value & 0xffff) as! u32);
    memory[p..p+4].move_from(bytes_of(word_32));
}

inline fn set_32(at: i64, value: i64) {
    let p = at & (MEMORY-1);
    word_32[0] = value as! u32;
    memory[p..p+4].move_from(bytes_of(word_32));
}

inline fn set_64(at: i64, value: i64) {
    let p = at & (MEMORY-1);
    word_64[0] = value;
    memory[p..p+8].move_from(bytes_of(word_64));
}

inline fn word_of(bytes: const u8[:], p: i64) -> u64 {
    bytes[p] | ((bytes[p+1] as u64) << 8) | ((bytes[p+2] as u64) << 16) | ((bytes[p+3] as u64) << 24) |
        ((bytes[p+4] as u64) << 32) | ((bytes[p+5] as u64) << 40) | ((bytes[p+6] as u64) << 48) | ((bytes[p+7] as u64) << 56)
}

// Compares 8 bytes at a time, or 32 that are likely to be the same.
fn is_same(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var i = 0;
    while i+32 <= a.len {
        let other = (word_of(a, i)^word_of(b, i)) | (word_of(a, i+8)^word_of(b, i+8)) | (word_of(a, i+16)^word_of(b, i+16)) | (word_of(a, i+24)^word_of(b, i+24));
        if other != 0 { return false; }
        i += 32;
    }
    while i+8 <= a.len { if word_of(a, i) != word_of(b, i) { return false; } i += 8; }
    a[i..] == b[i..]
}

// Whether `size` bytes at an address belong to the scanner.
fn mapped(at: i64, size: i64) -> bool {
    size == 0 || (at >= code::LEXER_BASE && size > 0 && size <= room && at-code::LEXER_BASE <= room-size)
}

inline fn outside(at: i64, limit: i64) -> bool { ((at-code::LEXER_BASE) as! u64) >= (limit as! u64) }

// Remember a write that lasts longer than the current call.
inline fn note_write(at: i64) {
    if ((at-code::DATA_BASE) as! u64) < (kept as! u64) { is_changed = true; }
}

// Records are mostly small.
fn copy_memory(to: i64, from: i64, size: i64) {
    if size > 64 { memory[to..to+size].move_from(memory[from..from+size]); return; }
    var at = 0;
    while at+8 <= size { set_64(to+at, get_64(from+at)); at += 8; }
    while at < size { memory[to+at] = memory[from+at]; at += 1; }
}

fn clear_memory(at: i64, size: i64) {
    var rest = size;
    while rest >= 8 { rest -= 8; set_64(at+rest, 0); }
    while rest > 0 { rest -= 1; memory[at+rest] = 0; }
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
const UNWRITTEN: u8 = 0xfe;
const FRESH_SIZE = 1 << 20;

// Where the blocks of the running scan start, or past all memory.
fn fresh() -> i64 { code::DATA_BASE+kept }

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
    let least = size+HEAP_MARGIN-code::LEXER_BASE;
    if least > room { room = min(least+HEAP_STEP, MEMORY-SLACK-code::LEXER_BASE); }
}

fn is_block(s: const Scanner&, at: i64, mark: i64) -> bool {
    if at < s.heap+HEADER || at & 15 != 0 || at > s.top-LEAST_BLOCK { return false; }
    let capacity = get_64(at-HEADER);
    get_64(at-8) == mark && capacity >= LEAST_BLOCK && capacity <= s.top-at
}

// Zero if the heap is full, as malloc has it. The bytes of a block are not
// zero, as they hardly are in C. The scanner of cmake reads its state before
// it writes it, and would take a zero there for an open bracket argument.
fn allocate(s: Scanner&, size: i64) -> i64 {
    if size < 0 || size > MEMORY { return 0; }
    if s.top-fresh() > FRESH_SIZE { settle(s); }
    let is_fresh = fresh() <= s.top;
    if !is_fresh { is_changed = true; }
    let class, capacity = size_class(size);
    let known = s.free[class];
    if !is_fresh && known != 0 && is_block(s, known, FREED) && get_64(known-HEADER) >= capacity {
        s.free[class] = get_64(known);
        set_64(known-8, LIVE);
        fill(memory[known..known+capacity], UNWRITTEN);
        return known;
    }
    let at = s.top+HEADER;
    if at+capacity > MEMORY-SLACK-HEAP_MARGIN { return 0; }
    grow(s, at+capacity);
    set_64(at-HEADER, capacity);
    set_64(at-8, LIVE);
    fill(memory[at..at+capacity], UNWRITTEN);
    at
}

fn release(s: Scanner&, at: i64) {
    if at >= fresh() { set_64(at-8, FREED); return; }
    is_changed = true;
    let class, _ = size_class(get_64(at-HEADER));
    set_64(at-8, FREED);
    set_64(at, s.free[class]);
    s.free[class] = at;
}

fn reallocate(s: Scanner&, at: i64, size: i64) -> i64 {
    if at == 0 { return allocate(s, size); }
    let capacity = get_64(at-HEADER);
    if size >= 0 && size <= capacity { return at; }
    let larger = allocate(s, size);
    if larger == 0 { return 0; }
    memory[larger..larger+capacity].move_from(memory[at..at+capacity]);
    release(s, at);
    larger
}

// Frees what a scan had to keep up to now.
fn settle(s: Scanner&) {
    let first = fresh()+HEADER;
    kept = MEMORY;
    is_changed = true;
    var top = first-HEADER;
    for_blocks(s, first) { at => if get_64(at-8) == LIVE { top = at+get_64(at-HEADER); } }
    s.top = top;
    for_blocks(s, first) { at => if get_64(at-8) == FREED { release(s, at); } }
}

fn for_blocks<F>(s: Scanner&, first: i64) {
    var at = first;
    while is_block(s, at, LIVE) || is_block(s, at, FREED) {
        let next = at+get_64(at-HEADER)+HEADER;
        F(at);
        at = next;
    }
}

// ---- library -------------------------------------------------------------

fn touch(size: i64) -> bool { touched += size; touched <= MAX_TOUCHED }

fn text_length(at: i64) -> i64, bool {
    if !mapped(at, 1) { return 0, false; }
    let end = position(memory[at..code::LEXER_BASE+room], 0);
    return end, end >= 0 && touch(end);
}

fn order(a: u8, b: u8) -> i64 { (a as i64)-b }

fn compare_memory(a: i64, b: i64, size: i64) -> i64 {
    for i in size { if memory[a+i] != memory[b+i] { return order(memory[a+i], memory[b+i]); } }
    0
}

// strncmp, which strcmp calls with the greatest size.
fn compare_text(a: i64, b: i64, size: i64) -> i64, bool {
    for i in size {
        if !mapped(a+i, 1) || !mapped(b+i, 1) { return 0, false; }
        let x = memory[a+i];
        let y = memory[b+i];
        if x != y || x == 0 { return order(x, y), touch(i); }
    }
    return 0, true;
}

// strncpy: the text up to its end or `size`, and zeros for the rest.
fn copy_text(to: i64, from: i64, size: i64) -> bool {
    if !mapped(to, size) { return false; }
    note_write(to);
    var length = 0;
    while length < size {
        if outside(from+length, room) { return false; }
        let ch = memory[(from+length) & (MEMORY-1)];
        if ch == 0 { break; }
        memory[(to+length) & (MEMORY-1)] = ch;
        length += 1;
    }
    clear_memory(to+length, size-length);
    true
}

inline fn classify(ch: i64, bits: i64) -> i64 { code::classes(ch) & bits }
inline fn lower(ch: i64) -> i64 { if ch >= 'A' && ch <= 'Z' { ch+32 } else { ch } }
inline fn upper(ch: i64) -> i64 { if ch >= 'a' && ch <= 'z' { ch-32 } else { ch } }

// Runs a native function on the arguments a, b and c. False on a fault.
fn native(s: Scanner&, l: sitter::Lexer&, index: i64, a: i64, b: i64, c: i64) -> i64, bool {
    match index {
        // Finding the size class takes about as long as this many bytes.
        code::MALLOC => { return allocate(s, a), touch(256); },
        code::CALLOC => {
            if a < 0 || b < 0 || (b > 0 && a > MEMORY/b) { return 0, true; }
            let at = allocate(s, a*b);
            if !touch(a*b) { return 0, false; }
            if at != 0 { fill(memory[at..at+a*b], 0); }
            return at, true;
        },
        code::REALLOC => {
            if a != 0 && !is_block(s, a, LIVE) { return 0, false; }
            return reallocate(s, a, b), touch(max(b, 0));
        },
        code::FREE => {
            if a == 0 { return 0, true; }
            if !is_block(s, a, LIVE) { return 0, false; }
            release(s, a);
            return 0, true;
        },
        code::MEMCPY, code::MEMMOVE => {
            if !mapped(a, c) || !mapped(b, c) || !touch(c) { return 0, false; }
            if c > 0 { note_write(a); memory[a..a+c].move_from(memory[b..b+c]); }
            return a, true;
        },
        code::MEMSET => {
            if !mapped(a, c) || !touch(c) { return 0, false; }
            if c > 0 { note_write(a); fill(memory[a..a+c], b as! u8); }
            return a, true;
        },
        code::MEMCMP => {
            if !mapped(a, c) || !mapped(b, c) || !touch(c) { return 0, false; }
            return compare_memory(a, b, c), true;
        },
        code::MEMCHR => {
            if !mapped(a, c) || !touch(c) { return 0, false; }
            let at = if c > 0 { position(memory[a..a+c], b as! u8) } else { -1 };
            return if at < 0 { 0 } else { a+at }, true;
        },
        code::STRLEN => {
            let length, ok = text_length(a);
            return length, ok;
        },
        code::STRCHR => {
            let length, ok = text_length(a);
            if !ok { return 0, false; }
            let at = position(memory[a..a+length+1], b as! u8);
            return if at < 0 { 0 } else { a+at }, true;
        },
        code::STRCMP, code::STRNCMP => {
            let limit = if index == code::STRCMP { MEMORY } else { min(c as! u64, MEMORY) as i64 };
            let result, ok = compare_text(a, b, limit);
            return result, ok;
        },
        code::STRNCPY => { return a, copy_text(a, b, c) && touch(c); },
        code::TOLOWER, code::TOWLOWER => { return lower(a), true; },
        code::TOUPPER, code::TOWUPPER => { return upper(a), true; },
        // Scanners call these through the pointers in the TSLexer, mostly in a
        // way that the compiler has an instruction for.
        code::LEXER_ADVANCE => { advance(l, b & 255 != 0); return 0, true; },
        code::LEXER_MARK_END => { is_marked = true; return 0, true; },
        code::LEXER_GET_COLUMN => { return column(l), true; },
        code::LEXER_RANGE_START => { return if sitter::is_at_included_range_start(l) { 1 } else { 0 }, true; },
        code::LEXER_EOF => { return if sitter::eof(l) { 1 } else { 0 }, true; },
        code::LEXER_LOG => { return 0, true; },
        _ => {
            if index < code::ISALNUM || index >= code::LEXER_ADVANCE { return 0, false; }
            return classify(a, code::CLASS_BITS[(index-code::ISALNUM)%code::CLASS_BITS.len]), true;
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

inline fn flag(value: bool) -> i64 { if value { 1 } else { 0 } }

inline fn in_set(value: i64, i: const code::Instruction&) -> bool {
    (value as! u64) < 128 && (constants[(i.imm+(value >> 6)) & (code::MAX_CONSTANTS-1)] >> (value & 63)) & 1 != 0
}

// The state of the machine while it does not run in `simple_code`.
var window = 0;                     // register 0 of the current function
var steps = 0;                      // left for this scan
var touched = 0;                    // bytes, by memory functions
var stack = 0;                      // first free address of the stack
var depth = 0;                      // calls that have not returned
// Whether the token ends at the lexer's position. It is told so when it is
// about to leave it.
var is_marked = false;
var at_end = 0;                     // whether the lexer is at the end

// Runs instructions from `first` on and returns the place of the first one
// that needs more than the registers and the memory. Without calls and other
// variables, what every instruction uses stays in the registers of the host.
//
// Validation has made sure that a function uses no more than WINDOW
// registers, and that every jump stays in the code.
fn simple_code(s: Scanner&, l: sitter::Lexer&, first: i64) -> i64 {
    var pc = first;
    var window = scanner::window;
    loop {
        let i .= program[pc & (code::MAX_CODE-1)];
        pc += 1;
        match i.op {
            code::MOVE => { registers[window+i.a] = registers[window+i.b]; },
            code::SET => { registers[window+i.a] = i.imm; },
            code::SET_WIDE => { registers[window+i.a] = constants[i.imm & (code::MAX_CONSTANTS-1)]; },

            code::ADD => { registers[window+i.a] = registers[window+i.b]+registers[window+i.c]; },
            code::ADD_S32 => { registers[window+i.a] = (registers[window+i.b]+registers[window+i.c]) as! i32; },
            code::ADD_U32 => { registers[window+i.a] = (registers[window+i.b]+registers[window+i.c]) & 0xffffffff; },
            code::MUL => { registers[window+i.a] = registers[window+i.b]*registers[window+i.c]; },
            code::MUL_S32 => { registers[window+i.a] = (registers[window+i.b]*registers[window+i.c]) as! i32; },
            code::MUL_U32 => { registers[window+i.a] = (registers[window+i.b]*registers[window+i.c]) & 0xffffffff; },
            code::SUB => { registers[window+i.a] = registers[window+i.b]-registers[window+i.c]; },
            code::SUB_S32 => { registers[window+i.a] = (registers[window+i.b]-registers[window+i.c]) as! i32; },
            code::SUB_U32 => { registers[window+i.a] = (registers[window+i.b]-registers[window+i.c]) & 0xffffffff; },
            code::SHL => { registers[window+i.a] = registers[window+i.b] << (registers[window+i.c] & 63); },
            code::SHL_S32 => { registers[window+i.a] = (registers[window+i.b] << (registers[window+i.c] & 31)) as! i32; },
            code::SHL_U32 => { registers[window+i.a] = (registers[window+i.b] << (registers[window+i.c] & 31)) & 0xffffffff; },
            code::SHR_S => { registers[window+i.a] = registers[window+i.b] >> (registers[window+i.c] & 63); },
            code::SHR_U => { registers[window+i.a] = ((registers[window+i.b] as! u64) >> (registers[window+i.c] & 63)) as! i64; },
            code::AND => { registers[window+i.a] = registers[window+i.b] & registers[window+i.c]; },
            code::OR => { registers[window+i.a] = registers[window+i.b] | registers[window+i.c]; },
            code::XOR => { registers[window+i.a] = registers[window+i.b] ^ registers[window+i.c]; },
            code::EQ => { registers[window+i.a] = flag(registers[window+i.b] == registers[window+i.c]); },
            code::NE => { registers[window+i.a] = flag(registers[window+i.b] != registers[window+i.c]); },
            code::LT_S => { registers[window+i.a] = flag(registers[window+i.b] < registers[window+i.c]); },
            code::LT_U => { registers[window+i.a] = flag((registers[window+i.b] as! u64) < (registers[window+i.c] as! u64)); },
            code::LE_S => { registers[window+i.a] = flag(registers[window+i.b] <= registers[window+i.c]); },
            code::LE_U => { registers[window+i.a] = flag((registers[window+i.b] as! u64) <= (registers[window+i.c] as! u64)); },
            code::DIV_S, code::DIV_U, code::MOD_S, code::MOD_U => {
                let result, ok = divide(i.op, registers[window+i.b], registers[window+i.c]);
                if !ok { break; }
                registers[window+i.a] = result;
            },

            code::ADD_I => { registers[window+i.a] = registers[window+i.b]+i.imm; },
            code::ADD_S32_I => { registers[window+i.a] = (registers[window+i.b]+i.imm) as! i32; },
            code::ADD_U32_I => { registers[window+i.a] = (registers[window+i.b]+i.imm) & 0xffffffff; },
            code::MUL_I => { registers[window+i.a] = registers[window+i.b]*i.imm; },
            code::MUL_S32_I => { registers[window+i.a] = (registers[window+i.b]*i.imm) as! i32; },
            code::MUL_U32_I => { registers[window+i.a] = (registers[window+i.b]*i.imm) & 0xffffffff; },
            code::SUB_I => { registers[window+i.a] = i.imm-registers[window+i.b]; },
            code::SUB_S32_I => { registers[window+i.a] = (i.imm-registers[window+i.b]) as! i32; },
            code::SUB_U32_I => { registers[window+i.a] = (i.imm-registers[window+i.b]) & 0xffffffff; },
            code::SHL_I => { registers[window+i.a] = registers[window+i.b] << (i.imm & 63); },
            code::SHL_S32_I => { registers[window+i.a] = (registers[window+i.b] << (i.imm & 31)) as! i32; },
            code::SHL_U32_I => { registers[window+i.a] = (registers[window+i.b] << (i.imm & 31)) & 0xffffffff; },
            code::SHR_S_I => { registers[window+i.a] = registers[window+i.b] >> (i.imm & 63); },
            code::SHR_U_I => { registers[window+i.a] = ((registers[window+i.b] as! u64) >> (i.imm & 63)) as! i64; },
            code::AND_I => { registers[window+i.a] = registers[window+i.b] & i.imm; },
            code::OR_I => { registers[window+i.a] = registers[window+i.b] | i.imm; },
            code::XOR_I => { registers[window+i.a] = registers[window+i.b] ^ i.imm; },
            code::EQ_I => { registers[window+i.a] = flag(registers[window+i.b] == i.imm); },
            code::NE_I => { registers[window+i.a] = flag(registers[window+i.b] != i.imm); },
            code::LT_S_I => { registers[window+i.a] = flag(registers[window+i.b] < i.imm); },
            code::LT_U_I => { registers[window+i.a] = flag((registers[window+i.b] as! u64) < ((i.imm as i64) as! u64)); },
            code::LE_S_I => { registers[window+i.a] = flag(registers[window+i.b] <= i.imm); },
            code::LE_U_I => { registers[window+i.a] = flag((registers[window+i.b] as! u64) <= ((i.imm as i64) as! u64)); },
            code::DIV_S_I, code::DIV_U_I, code::MOD_S_I, code::MOD_U_I => {
                let result, ok = divide(i.op-code::IMMEDIATE, registers[window+i.b], i.imm);
                if !ok { break; }
                registers[window+i.a] = result;
            },

            code::ADD_U16_I => { registers[window+i.a] = (registers[window+i.b]+i.imm) & 0xffff; },
            code::ADD_S16_I => { registers[window+i.a] = (registers[window+i.b]+i.imm) as! i16; },
            code::SIGN_8 => { registers[window+i.a] = registers[window+i.b] as! i8; },
            code::SIGN_16 => { registers[window+i.a] = registers[window+i.b] as! i16; },
            code::SIGN_32 => { registers[window+i.a] = registers[window+i.b] as! i32; },
            code::ZERO_8 => { registers[window+i.a] = registers[window+i.b] & 0xff; },
            code::ZERO_16 => { registers[window+i.a] = registers[window+i.b] & 0xffff; },
            code::ZERO_32 => { registers[window+i.a] = registers[window+i.b] & 0xffffffff; },

            code::LOAD_S8 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)] as! i8; },
            code::LOAD_U8 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)]; },
            code::LOAD_S16 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at) as! i16; },
            code::LOAD_U16 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at); },
            code::LOAD_S32 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at) as! i32; },
            code::LOAD_U32 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at); },
            code::LOAD_64 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_64(at); },
            code::LOAD_S8_AT => { let at = i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)] as! i8; },
            code::LOAD_U8_AT => { let at = i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)]; },
            code::LOAD_S16_AT => { let at = i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at) as! i16; },
            code::LOAD_U16_AT => { let at = i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at); },
            code::LOAD_S32_AT => { let at = i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at) as! i32; },
            code::LOAD_U32_AT => { let at = i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at); },
            code::LOAD_64_AT => { let at = i.imm; if outside(at, room) { break; } registers[window+i.a] = get_64(at); },
            code::TABLE_S8 => { let at = registers[window+i.b]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)] as! i8; },
            code::TABLE_U8 => { let at = registers[window+i.b]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)]; },
            code::TABLE_S16 => { let at = registers[window+i.b]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at) as! i16; },
            code::TABLE_U16 => { let at = registers[window+i.b]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at); },
            code::TABLE_S32 => { let at = registers[window+i.b]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at) as! i32; },
            code::TABLE_U32 => { let at = registers[window+i.b]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at); },
            code::TABLE_64 => { let at = registers[window+i.b]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_64(at); },
            code::INDEX_S8 => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)] as! i8; },
            code::INDEX_U8 => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = memory[at & (MEMORY-1)]; },
            code::INDEX_S16 => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at) as! i16; },
            code::INDEX_U16 => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_16(at); },
            code::INDEX_S32 => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at) as! i32; },
            code::INDEX_U32 => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_32(at); },
            code::INDEX_64 => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } registers[window+i.a] = get_64(at); },
            code::STORE_8 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); memory[at & (MEMORY-1)] = registers[window+i.a] as! u8; },
            code::STORE_16 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); set_16(at, registers[window+i.a]); },
            code::STORE_32 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); set_32(at, registers[window+i.a]); },
            code::STORE_64 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); set_64(at, registers[window+i.a]); },
            code::STORE_8_AT => { let at = i.imm; if outside(at, room) { break; } note_write(at); memory[at & (MEMORY-1)] = registers[window+i.a] as! u8; },
            code::STORE_16_AT => { let at = i.imm; if outside(at, room) { break; } note_write(at); set_16(at, registers[window+i.a]); },
            code::STORE_32_AT => { let at = i.imm; if outside(at, room) { break; } note_write(at); set_32(at, registers[window+i.a]); },
            code::STORE_64_AT => { let at = i.imm; if outside(at, room) { break; } note_write(at); set_64(at, registers[window+i.a]); },
            code::STORE_8_INDEX => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } note_write(at); memory[at & (MEMORY-1)] = registers[window+i.a] as! u8; },
            code::STORE_16_INDEX => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } note_write(at); set_16(at, registers[window+i.a]); },
            code::STORE_32_INDEX => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } note_write(at); set_32(at, registers[window+i.a]); },
            code::STORE_64_INDEX => { let at = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; if outside(at, room) { break; } note_write(at); set_64(at, registers[window+i.a]); },
            code::STORE_8_CONSTANT => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); memory[at & (MEMORY-1)] = i.target as! u8; },
            code::STORE_16_CONSTANT => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); set_16(at, i.target); },
            code::STORE_32_CONSTANT => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); set_32(at, i.target); },
            code::STORE_64_CONSTANT => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); set_64(at, i.target); },
            code::BUMP_16 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let old: i64 = get_16(at); set_16(at, old+i.target); },
            code::BUMP_32 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let old: i64 = (get_32(at) as! i32); set_32(at, old+i.target); },
            code::BUMP_64 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let old: i64 = get_64(at); set_64(at, old+i.target); },
            code::CARRY_S8 => { let from = registers[window+i.b]+i.imm; if outside(from, room) { break; } let value: i64 = memory[from & (MEMORY-1)] as! i8; let at = registers[window+i.a]+i.target; if outside(at, room) { break; } registers[window+i.c] = value; note_write(at); memory[at & (MEMORY-1)] = value as! u8; },
            code::CARRY_U8 => { let from = registers[window+i.b]+i.imm; if outside(from, room) { break; } let value: i64 = memory[from & (MEMORY-1)]; let at = registers[window+i.a]+i.target; if outside(at, room) { break; } registers[window+i.c] = value; note_write(at); memory[at & (MEMORY-1)] = value as! u8; },
            code::CARRY_S16 => { let from = registers[window+i.b]+i.imm; if outside(from, room) { break; } let value: i64 = get_16(from) as! i16; let at = registers[window+i.a]+i.target; if outside(at, room) { break; } registers[window+i.c] = value; note_write(at); set_16(at, value); },
            code::CARRY_U16 => { let from = registers[window+i.b]+i.imm; if outside(from, room) { break; } let value: i64 = get_16(from); let at = registers[window+i.a]+i.target; if outside(at, room) { break; } registers[window+i.c] = value; note_write(at); set_16(at, value); },
            code::CARRY_S32 => { let from = registers[window+i.b]+i.imm; if outside(from, room) { break; } let value: i64 = get_32(from) as! i32; let at = registers[window+i.a]+i.target; if outside(at, room) { break; } registers[window+i.c] = value; note_write(at); set_32(at, value); },
            code::CARRY_U32 => { let from = registers[window+i.b]+i.imm; if outside(from, room) { break; } let value: i64 = get_32(from); let at = registers[window+i.a]+i.target; if outside(at, room) { break; } registers[window+i.c] = value; note_write(at); set_32(at, value); },
            code::CARRY_64 => { let from = registers[window+i.b]+i.imm; if outside(from, room) { break; } let value: i64 = get_64(from); let at = registers[window+i.a]+i.target; if outside(at, room) { break; } registers[window+i.c] = value; note_write(at); set_64(at, value); },
            code::RAISE_S8 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = (memory[at & (MEMORY-1)] as! i8) as i64+i.target; registers[window+i.a] = value; memory[at & (MEMORY-1)] = value as! u8; },
            code::RAISE_U8 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = memory[at & (MEMORY-1)] as i64+i.target; registers[window+i.a] = value; memory[at & (MEMORY-1)] = value as! u8; },
            code::RAISE_S16 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = (get_16(at) as! i16) as i64+i.target; registers[window+i.a] = value; set_16(at, value); },
            code::RAISE_U16 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = get_16(at)+i.target; registers[window+i.a] = value; set_16(at, value); },
            code::RAISE_S32 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = ((get_32(at) as! i32) as i64+i.target) as! i32; registers[window+i.a] = value; set_32(at, value); },
            code::RAISE_U32 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = ((get_32(at) as i64)+i.target) & 0xffffffff; registers[window+i.a] = value; set_32(at, value); },
            code::RAISE_64 => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = get_64(at)+i.target; registers[window+i.a] = value; set_64(at, value); },
            code::RAISE_64_UNTIL => {
                let at = registers[window+i.b]+i.imm;
                let added = i.size as! i8;
                if outside(at, room) || added == 0 { break; }
                let missing = registers[window+i.c]-get_64(at);
                // Otherwise it would go on without end, or for too long.
                if abs(missing >> 1) > STEPS*64 || missing%added != 0 || missing/added <= 0 { break; }
                note_write(at);
                set_64(at, registers[window+i.c]);
                registers[window+i.a] = registers[window+i.c];
            },
            code::STORE_64_SUM => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value = registers[window+i.c]+(i.size as! i8); set_64(at, value); registers[window+i.a] = value; },
            code::PAIR_EQ => { let from = registers[window+i.b]; if outside(from+i.size, room) || outside(from+i.imm, room) { break; } let value = get_64(from+i.size); let other = get_64(from+i.imm); registers[window+i.a] = value; registers[window+i.c] = other; if value == other { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::PAIR_NE => { let from = registers[window+i.b]; if outside(from+i.size, room) || outside(from+i.imm, room) { break; } let value = get_64(from+i.size); let other = get_64(from+i.imm); registers[window+i.a] = value; registers[window+i.c] = other; if value != other { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::RESIZE_16_8 => { let from = registers[window+i.b]+i.imm; let at = (if i.size != 0 { 0 } else { registers[window+i.a] })+i.target; if outside(from, room) || outside(at, room) { break; } note_write(at); memory[at & (MEMORY-1)] = get_16(from) as! u8; },
            code::RESIZE_32_8 => { let from = registers[window+i.b]+i.imm; let at = (if i.size != 0 { 0 } else { registers[window+i.a] })+i.target; if outside(from, room) || outside(at, room) { break; } note_write(at); memory[at & (MEMORY-1)] = get_32(from) as! u8; },
            code::RESIZE_S8_16 => { let from = registers[window+i.b]+i.imm; let at = (if i.size != 0 { 0 } else { registers[window+i.a] })+i.target; if outside(from, room) || outside(at, room) { break; } note_write(at); set_16(at, memory[from & (MEMORY-1)] as! i8); },
            code::RESIZE_U8_16 => { let from = registers[window+i.b]+i.imm; let at = (if i.size != 0 { 0 } else { registers[window+i.a] })+i.target; if outside(from, room) || outside(at, room) { break; } note_write(at); set_16(at, memory[from & (MEMORY-1)]); },
            code::RESIZE_S8_32 => { let from = registers[window+i.b]+i.imm; let at = (if i.size != 0 { 0 } else { registers[window+i.a] })+i.target; if outside(from, room) || outside(at, room) { break; } note_write(at); set_32(at, memory[from & (MEMORY-1)] as! i8); },
            code::RESIZE_U8_32 => { let from = registers[window+i.b]+i.imm; let at = (if i.size != 0 { 0 } else { registers[window+i.a] })+i.target; if outside(from, room) || outside(at, room) { break; } note_write(at); set_32(at, memory[from & (MEMORY-1)]); },
            code::COPY => {
                let to = registers[window+i.a]+i.imm;
                let from = registers[window+i.b]+i.target;
                if !mapped(to, i.c) || !mapped(from, i.c) { break; }
                note_write(to);
                copy_memory(to, from, i.c);
            },
            code::CLEAR => {
                let at = registers[window+i.a]+i.imm;
                if !mapped(at, i.c) { break; }
                note_write(at);
                clear_memory(at, i.c);
            },
            code::ADDRESS_TABLE => { registers[window+i.a] = registers[window+i.b]*i.size+i.imm; },
            code::ADDRESS_INDEX => { registers[window+i.a] = registers[window+i.b]+registers[window+i.c]*i.size+i.imm; },

            code::JUMP_EQ => { if registers[window+i.a] == registers[window+i.b] { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_NE => { if registers[window+i.a] != registers[window+i.b] { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_LT_S => { if registers[window+i.a] < registers[window+i.b] { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_LE_S => { if registers[window+i.a] <= registers[window+i.b] { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_LT_U => { if (registers[window+i.a] as! u64) < (registers[window+i.b] as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_LE_U => { if (registers[window+i.a] as! u64) <= (registers[window+i.b] as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_EQ_I => { if registers[window+i.a] == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_NE_I => { if registers[window+i.a] != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_LT_S_I => { if registers[window+i.a] < i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_GE_S_I => { if registers[window+i.a] >= i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_LT_U_I => { if (registers[window+i.a] as! u64) < ((i.imm as i64) as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_GE_U_I => { if (registers[window+i.a] as! u64) >= ((i.imm as i64) as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_IN => { if in_set(registers[window+i.a], i) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP_OUT => { if !in_set(registers[window+i.a], i) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::JUMP => { pc = i.target; steps -= 1; if steps < 0 { break; } },
            code::SWITCH => {
                let slot = min((registers[window+i.a]-i.imm) as! u64, i.b) as i64;
                pc = jump_tables[(i.target+slot) & (code::MAX_TABLES-1)];
                steps -= 1;
                if steps < 0 { break; }
            },
            code::LOOK_EQ => { let ch: i64 = get_32(code::LEXER_BASE) as! i32; registers[window+i.a] = ch; if ch == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOOK_NE => { let ch: i64 = get_32(code::LEXER_BASE) as! i32; registers[window+i.a] = ch; if ch != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOOK_IN => { let ch: i64 = get_32(code::LEXER_BASE) as! i32; registers[window+i.a] = ch; if in_set(ch, i) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOOK_OUT => { let ch: i64 = get_32(code::LEXER_BASE) as! i32; registers[window+i.a] = ch; if !in_set(ch, i) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_S8_EQ => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)] as! i8; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_U8_EQ => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)]; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_S16_EQ => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_16(at) as! i16; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_U16_EQ => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_16(at); registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_S32_EQ => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_32(at) as! i32; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_U32_EQ => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_32(at); registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_64_EQ => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_64(at); registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_S8_NE => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)] as! i8; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_U8_NE => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)]; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_S16_NE => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_16(at) as! i16; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_U16_NE => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_16(at); registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_S32_NE => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_32(at) as! i32; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_U32_NE => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_32(at); registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::LOAD_64_NE => { let at = registers[window+i.b]+i.c; if outside(at, room) { break; } let value: i64 = get_64(at); registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_S8_EQ => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)] as! i8; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_U8_EQ => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)]; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_S16_EQ => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_16(at) as! i16; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_U16_EQ => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_16(at); registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_S32_EQ => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_32(at) as! i32; registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_U32_EQ => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_32(at); registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_64_EQ => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_64(at); registers[window+i.a] = value; if value == i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_S8_NE => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)] as! i8; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_U8_NE => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = memory[at & (MEMORY-1)]; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_S16_NE => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_16(at) as! i16; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_U16_NE => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_16(at); registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_S32_NE => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_32(at) as! i32; registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_U32_NE => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_32(at); registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::INDEX_64_NE => { let at = registers[window+i.b]+registers[window+i.c]*i.size; if outside(at, room) { break; } let value: i64 = get_64(at); registers[window+i.a] = value; if value != i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_S32 => { let next: i64 = (registers[window+i.b]+i.size) as! i32; registers[window+i.a] = next; if next < registers[window+i.c] { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_U16 => { let next = (registers[window+i.b]+i.size) & 0xffff; registers[window+i.a] = next; if next < registers[window+i.c] { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_U32 => { let next = (registers[window+i.b]+i.size) & 0xffffffff; registers[window+i.a] = next; if (next as! u64) < (registers[window+i.c] as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_64 => { let next = registers[window+i.b]+i.size; registers[window+i.a] = next; if (next as! u64) < (registers[window+i.c] as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_S32_I => { let next: i64 = (registers[window+i.b]+i.size) as! i32; registers[window+i.a] = next; if next < i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_U16_I => { let next = (registers[window+i.b]+i.size) & 0xffff; registers[window+i.a] = next; if next < i.imm { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_U32_I => { let next = (registers[window+i.b]+i.size) & 0xffffffff; registers[window+i.a] = next; if (next as! u64) < ((i.imm as i64) as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_64_I => { let next = registers[window+i.b]+i.size; registers[window+i.a] = next; if (next as! u64) < ((i.imm as i64) as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_U32_GE_I => { let next = (registers[window+i.b]+i.size) & 0xffffffff; registers[window+i.a] = next; if (next as! u64) >= ((i.imm as i64) as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::STEP_U32_LE => { let next = (registers[window+i.b]+i.size) & 0xffffffff; registers[window+i.a] = next; if (next as! u64) <= (registers[window+i.c] as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::TEST_64_EQ => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } let value: i64 = get_64(at); registers[window+i.c] = value; if registers[window+i.a] == value { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::TEST_64_NE => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } let value: i64 = get_64(at); registers[window+i.c] = value; if registers[window+i.a] != value { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::TEST_U32_LT => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } let value: i64 = get_32(at); registers[window+i.c] = value; if (registers[window+i.a] as! u64) < (value as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::TEST_U32_LE => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } let value: i64 = get_32(at); registers[window+i.c] = value; if (registers[window+i.a] as! u64) <= (value as! u64) { pc = i.target; steps -= 1; if steps < 0 { break; } } },
            code::RAISE_64_NE => { let at = registers[window+i.b]+i.imm; if outside(at, room) { break; } note_write(at); let value: i64 = get_64(at)+(i.size as! i8); set_64(at, value); registers[window+i.a] = value; if value != registers[window+i.c] { pc = i.target; steps -= 1; if steps < 0 { break; } } },

            code::ENTER => {
                registers[window+i.a] = stack;
                stack += i.imm;
                if stack > code::DATA_BASE { break; }
                deepest = max(deepest, stack);
            },
            // The callee's window starts at b, so its limit bounds this one's.
            code::CALL => {
                steps -= 1;
                if steps < 0 || depth == CALL_DEPTH || window+i.b > REGISTERS-2*code::WINDOW { break; }
                registers[window+i.b] = registers[window+i.c];
                registers[window+i.b+1] = registers[window+i.imm];
                return_code[depth] = pc;
                return_window[depth] = window;
                return_stack[depth] = stack;
                depth += 1;
                window += i.b;
                pc = i.target;
            },
            code::ANSWER => {
                let ch = registers[window+i.a];
                if (ch as! u64) < 128 {
                    let result = (constants[(i.imm+(ch >> 6)) & (code::MAX_CONSTANTS-1)] >> (ch & 63)) & 1;
                    if depth == 0 { break; }
                    depth -= 1;
                    pc = return_code[depth];
                    window = return_window[depth];
                    stack = return_stack[depth];
                    registers[window+program[(pc-1) & (code::MAX_CODE-1)].a] = result;
                }
            },
            code::ASK => {
                let answer .= program[i.target & (code::MAX_CODE-1)];
                let ch = registers[window+(if answer.a == 0 { i.c } else { i.imm })];
                if (ch as! u64) < 128 { registers[window+i.a] = (constants[(answer.imm+(ch >> 6)) & (code::MAX_CONSTANTS-1)] >> (ch & 63)) & 1; continue; }
                steps -= 1;
                if steps < 0 || depth == CALL_DEPTH || window+i.b > REGISTERS-2*code::WINDOW { break; }
                registers[window+i.b] = registers[window+i.c];
                registers[window+i.b+1] = registers[window+i.imm];
                return_code[depth] = pc;
                return_window[depth] = window;
                return_stack[depth] = stack;
                depth += 1;
                window += i.b;
                pc = i.target;
            },
            code::CALL_POINTER => {
                let entry = function_entry(registers[window+i.c]);
                registers[window+i.b] = registers[window+i.imm];
                registers[window+i.b+1] = registers[window+i.target];
                if entry < 0 { break; }
                let answer .= program[entry & (code::MAX_CODE-1)];
                if answer.op == code::ANSWER && answer.a < 2 {
                    let ch = registers[window+i.b+answer.a];
                    if (ch as! u64) < 128 { registers[window+i.a] = (constants[(answer.imm+(ch >> 6)) & (code::MAX_CONSTANTS-1)] >> (ch & 63)) & 1; continue; }
                }
                steps -= 1;
                if steps < 0 || depth == CALL_DEPTH || window+i.b > REGISTERS-2*code::WINDOW { break; }
                return_code[depth] = pc;
                return_window[depth] = window;
                return_stack[depth] = stack;
                depth += 1;
                window += i.b;
                pc = entry;
            },
            code::RETURN, code::RETURN_CONSTANT => {
                // The last one leaves the result where `run` finds it.
                let result = if i.op == code::RETURN { registers[window+i.a] } else { i.imm };
                if depth == 0 { registers[0] = result; break; }
                depth -= 1;
                pc = return_code[depth];
                window = return_window[depth];
                stack = return_stack[depth];
                registers[window+program[(pc-1) & (code::MAX_CODE-1)].a] = result;
            },
            // A range of names would make the compiler test one after the other.
            code::SEEK_S8, code::SEEK_U8, code::SEEK_S16, code::SEEK_U16, code::SEEK_S32, code::SEEK_U32, code::SEEK_64, code::SEEK_STRLEN => { seek(i, program[pc & (code::MAX_CODE-1)], window); },
            code::ADVANCE => {
                if i.imm & code::STORES != 0 {
                    let at = registers[window+i.b]+i.target;
                    if outside(at, room) { break; }
                    note_write(at);
                    set_32(at, registers[window+i.a]);
                }
                if i.imm & code::COUNTS != 0 {
                    let at = registers[window+i.b]+i.c;
                    if outside(at, room) { break; }
                    note_write(at);
                    set_16(at, get_16(at)+1);
                }
                steps -= 1;
                if steps < 0 { break; }
                advance(l, i.imm & 1 != 0);
                is_marked = i.imm & code::MARKS_END != 0;
                // Tests of the next character mostly follow.
                pc = look(l.lookahead, pc, window);
            },
            code::NATIVE => {
                let result, ok = native(s, l, i.imm, registers[window+i.b], registers[window+i.c], registers[window+(i.target & (code::WINDOW-1))]);
                if !ok { break; }
                registers[window+i.a] = result;
            },
            // Loops that mostly take other paths are not tried every time.
            code::BATCH => {
                let last .= program[i.target & (code::MAX_CODE-1)];
                if batch_limit(last, window)-registers[window+last.b] < LEAST_COUNT*last.size { continue; }
                if i.c == 0 { break; }
                program[(pc-1) & (code::MAX_CODE-1)].c -= 1;
            },
            code::MARK_END => { is_marked = true; },
            code::AT_EOF => { registers[window+i.a] = at_end; },
            code::CLASSIFY => { registers[window+i.a] = classify(registers[window+i.b], i.imm); },
            code::LOWER => { registers[window+i.a] = lower(registers[window+i.b]); },
            code::UPPER => { registers[window+i.a] = upper(registers[window+i.b]); },
            _ => { break; },
        }
    }
    scanner::window = window;
    pc-1
}

// Runs one function whose arguments are in the first registers and
// returns its result. Zero after a fault, with `failed` set.
fn run(s: Scanner&, l: sitter::Lexer&, entry: i64) -> i64 {
    window = 0;
    stack = code::STACK_BASE;
    depth = 0;
    steps = STEPS;
    touched = 0;
    note_position(l);
    var pc = entry;
    loop {
        pc = simple_code(s, l, pc);
        let i .= program[pc & (code::MAX_CODE-1)];
        pc += 1;
        match i.op {
            code::ADVANCE_IF => { advance(l, registers[window+i.a] != 0); },
            code::COLUMN => { registers[window+i.a] = column(l); },
            code::BATCH => { steps -= CALL_STEPS+run_batch(program[(pc-1) & (code::MAX_CODE-1)], pc)/BATCH_STEP; },
            code::RANGE_START => { registers[window+i.a] = flag(sitter::is_at_included_range_start(l)); },
            code::CALL_POINTER => {
                let entry = function_entry(registers[window+i.c]);
                if entry >= 0 { break; }
                let next = window+i.b;
                let result, ok = native(s, l, -entry-1, registers[next], registers[next+1], registers[next+2]);
                if !ok { break; }
                registers[window+i.a] = result;
            },
            code::RETURN, code::RETURN_CONSTANT => {
                mark_end(l);
                return registers[0];
            },
            _ => {
                if i.op < code::FLOAT_ADD || i.op > code::STORE_F32 || !float_operation(i, window) { break; }
            },
        }
    }
    s.failed = true;
    0
}

// Runs the instruction at `pc` if it is one of the LOOK group.
fn look(ch: i64, pc: i64, window: i64) -> i64 {
    let i .= program[pc & (code::MAX_CODE-1)];
    if i.op < code::LOOK_EQ || i.op > code::LOOK_OUT { return pc; }
    registers[window+i.a] = ch;
    let is_met = if i.op < code::LOOK_IN { ch == i.imm } else { in_set(ch, i) };
    // The second and the fourth jump if it is not so.
    if is_met == (i.op & 1 == code::LOOK_EQ & 1) { i.target } else { pc+1 }
}

// See SEEK. `jump` is the instruction after it, with the limit.
fn seek(i: const code::Instruction&, jump: const code::Instruction&, window: i64) {
    let first = registers[window+i.a];
    let last = match jump.op {
        code::JUMP_LT_S, code::JUMP_LT_U => registers[window+jump.b]-1,
        code::JUMP_LT_S_I, code::JUMP_LT_U_I => jump.imm-1,
        code::JUMP_GE_S_I, code::JUMP_GE_U_I => jump.imm,
        // Not zero.
        _ => 1,
    };
    let goes_down = i.target & code::SEEK_DOWN != 0;
    let base = if i.target & code::SEEK_WITHOUT_BASE != 0 { 0 } else { registers[window+i.b] };
    let other: i64 = if i.target & code::SEEK_CONSTANT != 0 { i.target >> 8 } else { registers[window+i.c] };
    if first < 0 || last < 0 || max(first, last) > MEMORY || base < 0 || base > MEMORY { return; }
    let at = base+(if goes_down { first-1 } else { first })*i.size+i.imm;
    let count = in_memory(at, if goes_down { -(i.size as i64) } else { i.size }, if goes_down { first-last } else { last-first });
    if count <= 0 { return; }
    let least, span, sense = range_to_pass(i.target & 15, other);
    let step = if goes_down { -(i.size as i64) } else { i.size };
    let passed = if i.op == code::SEEK_STRLEN { pass_strings(at, step, count, least, span, sense) }
        else { pass_values(i.op as i64-code::SEEK, at, step, count, least, span, sense) };
    steps -= CALL_STEPS+passed/BATCH_STEP;
    registers[window+i.a] = if goes_down { first-passed } else { first+passed };
}

// How many of `count` elements lie in the scanner's memory.
inline fn in_memory(at: i64, step: i64, count: i64) -> i64 {
    if outside(at, room) { return 0; }
    if step == 0 { return count; }
    min(count, (if step > 0 { code::LEXER_BASE+room-1-at } else { code::LEXER_BASE-at })/step+1)
}

// The values to pass over: those from `least` up to `span` more, in unsigned
// order, or all others.
inline fn range_to_pass(relation: i64, other: i64) -> i64, u64, bool {
    let least = if relation >= code::IS_LESS_U { 0 } else { -0x7fffffffffffffff-1 };
    let below = other as! u64-least as! u64;
    match relation {
        code::IS_EQUAL => { return other, 0, true; },
        code::IS_OTHER => { return other, 0, false; },
        code::IS_LEAST_S, code::IS_LEAST_U, code::IS_LESS_S, code::IS_LESS_U => {
            // From the other value to the greatest.
            return other, least as! u64-1-other as! u64, relation == code::IS_LEAST_S || relation == code::IS_LEAST_U;
        },
        _ => { return least, below, relation == code::IS_MOST_S || relation == code::IS_MOST_U; },
    }
}

fn pass_values(kind: i64, start: i64, step: i64, count: i64, least: i64, span: u64, sense: bool) -> i64 {
    if span == 0 && extended(kind, least) == least { return pass_equal(kind, start, step, count, least, sense); }
    // Each element is the low part of 64 bits: signed, or with a mask.
    let unused = [56, 56, 48, 48, 32, 32, 0][kind & 7];
    let mask = if kind == 6 || kind & 1 == 0 { -1 } else { (1 << (64-unused))-1 };
    var at = start;
    for passed in count {
        let value = ((get_64(at) << unused) >> unused) & mask;
        if (((value-least) as! u64) <= span) != sense { return passed; }
        at += step;
    }
    count
}

// The same for one value, which needs no extension.
fn pass_equal(kind: i64, start: i64, step: i64, count: i64, value: i64, sense: bool) -> i64 {
    let unused = 64-8*kind_width(kind);
    let bits = value << unused;
    var at = start;
    for passed in count {
        if (get_64(at) << unused == bits) != sense { return passed; }
        at += step;
    }
    count
}

fn pass_strings(start: i64, step: i64, count: i64, least: i64, span: u64, sense: bool) -> i64 {
    var at = start;
    for passed in count {
        let length, ok = text_length(at);
        if !ok || (((length-least) as! u64) <= span) != sense { return passed; }
        at += step;
    }
    count
}

fn advance(l: sitter::Lexer&, skip: bool) {
    mark_end(l);
    sitter::advance(l, skip);
    note_position(l);
}

fn column(l: sitter::Lexer&) -> i64 {
    mark_end(l);
    let result = sitter::get_column(l);
    note_position(l);
    result
}

fn mark_end(l: sitter::Lexer&) {
    if is_marked { sitter::mark_end(l); }
    is_marked = false;
}

// Keeps what scanners ask about the lexer most often at hand.
fn note_position(l: const sitter::Lexer&) {
    set_32(code::LEXER_BASE+code::LOOKAHEAD, l.lookahead);
    at_end = flag(sitter::eof(l));
}

// Scanners hardly ever need these. False on a fault.
fn float_operation(i: const code::Instruction&, window: i64) -> bool {
    let a = window+i.a;
    let b = registers[window+i.b];
    let c = registers[window+i.c];
    match i.op {
        code::FLOAT_ADD => { registers[a] = bits(real(b)+real(c)); },
        code::FLOAT_SUB => { registers[a] = bits(real(b)-real(c)); },
        code::FLOAT_MUL => { registers[a] = bits(real(b)*real(c)); },
        code::FLOAT_DIV => { registers[a] = bits(real(b)/real(c)); },
        code::FLOAT_EQ => { registers[a] = flag(real(b) == real(c)); },
        code::FLOAT_LT => { registers[a] = flag(real(b) < real(c)); },
        code::FLOAT_LE => { registers[a] = flag(real(b) <= real(c)); },
        code::FLOAT_ROUND => { let single: f32 = real(b) as f32; registers[a] = bits(single); },
        code::FLOAT_OF_S => { registers[a] = bits(b); },
        code::FLOAT_OF_U => { registers[a] = bits(b as! u64); },
        code::FLOAT_TO_S => { registers[a] = truncated(real(b), false); },
        code::FLOAT_TO_U => { registers[a] = truncated(real(b), true); },
        code::LOAD_F32 => {
            if outside(b, room) { return false; }
            registers[a] = bits(f32_of_bits(get_32(b)));
        },
        _ => {
            if outside(b, room) { return false; }
            note_write(b);
            set_32(b, bits_of_f32(real(registers[a]) as f32));
        },
    }
    true
}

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
fn function_entry(pointer: i64) -> i64 {
    let index = pointer-code::FUNCTION_BASE;
    if (index as! u64) < (function_count as! u64) {
        let entry: i64 = functions[index & (code::MAX_FUNCTIONS-1)];
        return if entry >= language::NATIVE_ENTRY { language::NATIVE_ENTRY-entry-1 } else { entry };
    }
    if pointer >= code::NATIVE_BASE && pointer < code::NATIVE_BASE+code::NATIVE_COUNT { return code::NATIVE_BASE-pointer-1; }
    // Instruction 0 is a trap.
    0
}

// ---- entry points --------------------------------------------------------

// Runs an entry point that reads no source.
fn call(lang: const language::Language&, s: Scanner&, which: i64) -> i64 {
    let none: const u8[:] = "";
    var source = sitter::Source { head: none, tail: none, .. };
    let ranges = [sitter::Range { start_byte: 0, end_byte: 0xffffffff, .. }];
    var l = sitter::Lexer { source: source, ranges: ranges[..], chunk: none, .. };
    run(s, l, lang.scan_entries[which])
}

// Copies the code of a language, unless it is there already.
fn load_program(lang: const language::Language&) {
    if lang.serial == loaded { return; }
    loaded = lang.serial;
    program[..lang.scan_code.len].move_from(lang.scan_code);
    constants[..lang.scan_constants.len].move_from(lang.scan_constants);
    jump_tables[..lang.scan_tables.len].move_from(lang.scan_tables);
    functions[..lang.scan_functions.len].move_from(lang.scan_functions);
    function_count = lang.scan_functions.len;
}

fn create(lang: const language::Language&, s: Scanner&) {
    s.failed = false;
    s.payload = 0;
    if lang.scan_entries.len == 0 { return; }
    load_program(lang);
    // The part of the stack that no scanner has used is still clear.
    if room > 0 {
        fill(memory[code::LEXER_BASE..max(deepest, code::STACK_BASE)], 0);
        fill(memory[code::DATA_BASE..code::LEXER_BASE+room+SLACK], 0);
    }
    s.free = [0; 64];
    room = 0;
    deepest = 0;
    let states = lang.external_states.len;
    memory[code::DATA_BASE..code::DATA_BASE+lang.scan_data.len].move_from(lang.scan_data);
    s.states = (code::DATA_BASE+lang.scan_data.len+15) & ~15;
    s.heap = (s.states+states+15) & ~15;
    grow(s, s.heap);
    memory[s.states..s.states+states].move_from(lang.external_states);
    for i in 6 { set_64(code::LEXER_BASE+code::LEXER_METHODS+i*8, code::NATIVE_BASE+code::LEXER_ADVANCE+i); }
    is_changed = true;
    kept = MEMORY;
    s.current = -1;
    forget_images();
    s.payload = call(lang, s, language::SCAN_CREATE);
}

fn destroy(lang: const language::Language&, s: Scanner&) {
    if lang.scan_entries.len == 0 || s.failed { return; }
    registers[0] = s.payload;
    let _ = call(lang, s, language::SCAN_DESTROY);
}

// `state` is an external lex state, a row of flags in external_states. A
// scanner sees the whole table, since some read past the end of a row.
fn scan(lang: const language::Language&, s: Scanner&, l: sitter::Lexer&, state: i64) -> bool {
    if lang.scan_entries.len == 0 || s.failed { return false; }
    s.current = -1;
    set_16(code::LEXER_BASE+code::RESULT_SYMBOL, l.result_symbol);
    registers[0] = s.payload;
    registers[1] = code::LEXER_BASE;
    registers[2] = s.states+state*lang.external_token_count;
    kept = s.top-code::DATA_BASE;
    let found = run(s, l, lang.scan_entries[language::SCAN_SCAN]);
    if is_changed { settle(s); } else { s.top = fresh(); }
    kept = MEMORY;
    if s.failed { return false; }
    l.result_symbol = get_16(code::LEXER_BASE+code::RESULT_SYMBOL);
    found & 255 != 0
}

// Writes the state to `out`, which has room for code::BUFFER_SIZE bytes, and
// returns its length.
fn serialize(lang: const language::Language&, s: Scanner&, out: u8[:]) -> i64 {
    if lang.scan_entries.len == 0 || s.failed { return 0; }
    registers[0] = s.payload;
    registers[1] = code::BUFFER_BASE;
    let length = call(lang, s, language::SCAN_SERIALIZE) & 0xffffffff;
    if s.failed || length > code::BUFFER_SIZE { s.failed = true; return 0; }
    out[..length].move_from(memory[code::BUFFER_BASE..code::BUFFER_BASE+length]);
    s.current = length;
    length
}

// Most scans find nothing and leave the scanner as it was. The next one then
// starts from the same state, and there is nothing to do.
fn deserialize(lang: const language::Language&, s: Scanner&, bytes: const u8[:]) {
    if lang.scan_entries.len == 0 || s.failed || (!is_changed && is_same(s.restored, bytes)) { return; }
    let length = min(bytes.len, code::BUFFER_SIZE);
    let keep = length >= LEAST_IMAGE_STATE && s.current == length && is_same(memory[code::BUFFER_BASE..code::BUFFER_BASE+length], bytes[..length]);
    s.current = -1;
    s.restored.clear();
    s.restored.append(bytes[..length]);
    memory[code::BUFFER_BASE..code::BUFFER_BASE+length].move_from(bytes[..length]);
    if !keep || !load_image(s) {
        registers[0] = s.payload;
        registers[1] = if length > 0 { code::BUFFER_BASE } else { 0 };
        registers[2] = length;
        let _ = call(lang, s, language::SCAN_DESERIALIZE);
        if keep && (STEPS-steps)*IMAGE_STEP+touched > s.top-code::DATA_BASE { save_image(s); }
    }
    is_changed = false;
}

fn image_slot(state: const u8[:]) -> i64 {
    var hash: u64 = 14695981039346656037;
    var at = 0;
    while at+8 <= state.len {
        hash = (hash ^ word_of(state, at))*1099511628211;
        hash ^= hash >> 29;
        at += 8;
    }
    for byte in state[at..] { hash = (hash ^ byte)*1099511628211; }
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
    for part in [[code::DATA_BASE, s.states], [s.heap, top]] {
        var at = part[0];
        while at < part[1] {
            F(page, at, min(PAGE, part[1]-at));
            page += 1;
            at += PAGE;
        }
    }
}

fn save_image(s: const Scanner&) {
    let size = s.states-code::DATA_BASE+s.top-s.heap;
    if s.failed || size > (MAX_PAGES-2)*PAGE { return; }
    if images.len == IMAGES || image_bytes.len+size+code::BUFFER_SIZE > IMAGE_LIMIT { forget_images(); }
    if image_slots.len == 0 { image_slots.resize(IMAGE_SLOTS, -1); }
    let previous = if images.len > 0 { images[images.len-1] } else { Image { .. } };
    var image = Image { state: image_bytes.len, state_size: s.restored.len, top: s.top, free: s.free, .. };
    image_bytes.append(s.restored);
    each_page(s, s.top) { page, at, length =>
        let known: i64 = previous.pages[page];
        // Equal bytes are as good wherever they are.
        if known+length <= image_bytes.len && is_same(image_bytes[known..known+length], memory[at..at+length]) { image.pages[page] = known as u32; }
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
    if !is_same(image_bytes[image.state..image.state+image.state_size], s.restored) { return false; }
    each_page(s, image.top) { page, at, length =>
        let from: i64 = image.pages[page];
        memory[at..at+length].move_from(image_bytes[from..from+length]);
    }
    s.top = image.top;
    s.free = image.free;
    true
}
