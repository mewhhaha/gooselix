// Instructions of the scanner machine (vm.goose), which cc/emit.goose
// generates. An instruction is a little-endian u64:
//
//   bits 0-7   operation
//   bits 8-19  register a, usually the result
//   bits 20-31 register b
//   bits 32-63 register c or a signed immediate
//
// A conditional jump has its target in the top 24 bits. Below it are a
// signed 20-bit immediate (bits 20-39), or registers b and nothing.
//
// Registers have 64 bits and are numbered from the start of the current
// function's window. Integers are kept sign- or zero-extended from their C
// type, so that one compare, divide or right shift suits every width.
namespace code;

const TRAP = 0;             // stops the scanner for good
const MOVE = 1;
const SET = 2;              // a = immediate
const SET_WIDE = 3;         // a = the next word

// a = b op c. The same operation plus IMMEDIATE takes a constant for c.
const ADD = 4;
const ADD_S32 = 5;
const ADD_U32 = 6;
const SUB = 7;
const SUB_S32 = 8;
const SUB_U32 = 9;
const MUL = 10;
const MUL_S32 = 11;
const MUL_U32 = 12;
const SHL = 13;
const SHL_S32 = 14;
const SHL_U32 = 15;
const SHR_S = 16;
const SHR_U = 17;
const AND = 18;
const OR = 19;
const XOR = 20;
const EQ = 21;
const NE = 22;
const LT_S = 23;
const LT_U = 24;
const LE_S = 25;
const LE_U = 26;
const DIV_S = 27;
const DIV_U = 28;
const MOD_S = 29;
const MOD_U = 30;
const IMMEDIATE = 32;       // subtracts b from the constant for SUB
const ADD_I = 36;
const ADD_S32_I = 37;
const ADD_U32_I = 38;
const SUB_I = 39;
const SUB_S32_I = 40;
const SUB_U32_I = 41;
const MUL_I = 42;
const MUL_S32_I = 43;
const MUL_U32_I = 44;
const SHL_I = 45;
const SHL_S32_I = 46;
const SHL_U32_I = 47;
const SHR_S_I = 48;
const SHR_U_I = 49;
const AND_I = 50;
const OR_I = 51;
const XOR_I = 52;
const EQ_I = 53;
const NE_I = 54;
const LT_S_I = 55;
const LT_U_I = 56;
const LE_S_I = 57;
const LE_U_I = 58;
const DIV_S_I = 59;
const DIV_U_I = 60;
const MOD_S_I = 61;
const MOD_U_I = 62;

const SIGN_8 = 64;          // a = b extended
const SIGN_16 = 65;
const SIGN_32 = 66;
const ZERO_8 = 67;
const ZERO_16 = 68;
const ZERO_32 = 69;

// a = memory at b+c, or memory at b+c = a. ABSOLUTE variants ignore b.
const LOAD_S8 = 72;
const LOAD_U8 = 73;
const LOAD_S16 = 74;
const LOAD_U16 = 75;
const LOAD_S32 = 76;
const LOAD_U32 = 77;
const LOAD_64 = 78;
const STORE_8 = 79;
const STORE_16 = 80;
const STORE_32 = 81;
const STORE_64 = 82;
const ABSOLUTE = 16;
const LOAD_S8_AT = 88;
const LOAD_U8_AT = 89;
const LOAD_S16_AT = 90;
const LOAD_U16_AT = 91;
const LOAD_S32_AT = 92;
const LOAD_U32_AT = 93;
const LOAD_64_AT = 94;
const STORE_8_AT = 95;
const STORE_16_AT = 96;
const STORE_32_AT = 97;
const STORE_64_AT = 98;
const COPY = 100;           // c bytes from the address in b to that in a
const CLEAR = 101;          // c zero bytes at a

const JUMP = 104;
const JUMP_ZERO = 106;
const JUMP_NONZERO = 107;
const JUMP_EQ = 108;        // compares a and b
const JUMP_NE = 109;
const JUMP_LT_S = 110;
const JUMP_LT_U = 111;
const JUMP_LE_S = 112;
const JUMP_LE_U = 113;
const JUMP_EQ_I = 114;      // compares a and an immediate
const JUMP_NE_I = 115;
const JUMP_LT_S_I = 116;
const JUMP_LT_U_I = 117;
const JUMP_LE_S_I = 118;
const JUMP_LE_U_I = 119;
const JUMP_GT_S_I = 120;
const JUMP_GT_U_I = 121;
const JUMP_GE_S_I = 122;
const JUMP_GE_U_I = 123;
// These test memory: the byte at a+immediate, or the signed 32 bits at a
// against an immediate, which is mostly the lookahead of the lexer.
const JUMP_ZERO_8 = 124;
const JUMP_NONZERO_8 = 125;
const JUMP_EQ_32 = 126;
const JUMP_NE_32 = 127;
// a-first table: the next word is the first value, then follow c targets
// and the target for every other value.
const SWITCH = 102;

const ENTER = 128;          // a = c bytes of stack memory
const CALL = 129;           // window at a, target c
const CALL_POINTER = 130;   // window at a, function address in b
const NATIVE = 131;         // arguments and result at a except the first in b, function c
const RETURN = 132;         // a
const CLASSIFY = 133;       // a = character class bits c of b
const LOWER = 134;
const UPPER = 135;

// The TSLexer of the scan.
const ADVANCE = 140;        // c: whether to skip
const ADVANCE_IF = 141;     // a: whether to skip
const MARK_END = 142;
const COLUMN = 143;
const RANGE_START = 144;
const AT_EOF = 145;

const FLOAT_ADD = 150;
const FLOAT_SUB = 151;
const FLOAT_MUL = 152;
const FLOAT_DIV = 153;
const FLOAT_EQ = 154;
const FLOAT_LT = 155;
const FLOAT_LE = 156;
const FLOAT_ROUND = 157;    // to 32-bit precision
const FLOAT_OF_S = 158;
const FLOAT_OF_U = 159;
const FLOAT_TO_S = 160;
const FLOAT_TO_U = 161;
const LOAD_F32 = 162;
const STORE_F32 = 163;

// Loads from an array. An index in a register is multiplied with a size of
// up to 255. The order of the operations is that of the other loads.
const TABLE = 170;          // a = memory at b*size+offset: see pack_table
const TABLE_S8 = 170;
const TABLE_U8 = 171;
const TABLE_S16 = 172;
const TABLE_U16 = 173;
const TABLE_S32 = 174;
const TABLE_U32 = 175;
const TABLE_64 = 176;
const INDEX = 177;          // a = memory at b+c*size+offset: see pack_index
const INDEX_S8 = 177;
const INDEX_U8 = 178;
const INDEX_S16 = 179;
const INDEX_U16 = 180;
const INDEX_S32 = 181;
const INDEX_U32 = 182;
const INDEX_64 = 183;
// The same loads as the first of a loop that `seeks` accepts, which go on
// to the first element where the loop has something to do.
const SEEK = 184;
const SEEK_64 = 197;
const ADDRESS_TABLE = 198;  // a = the address itself
const ADDRESS_INDEX = 199;

const MAX_CODE = 1 << 18;   // words

// ---- memory layout -------------------------------------------------------

// Nothing is mapped below this address, so a null pointer always faults.
const DATA_BASE = 4096;
// Function pointers are numbers outside the scanner's memory: the index of
// a function, or NATIVE_BASE plus that of a native one.
const FUNCTION_BASE = 1 << 40;
const NATIVE_BASE = (1 << 40)+(1 << 24);

// Functions of the C library that the machine implements, by number.
let NATIVES: const u8[:] = "malloc calloc realloc free abort memcpy memmove memset memcmp memchr strlen strcmp strncmp strchr tolower toupper towlower towupper isalnum isalpha isblank iscntrl isdigit isgraph islower isprint ispunct isspace isupper isxdigit iswalnum iswalpha iswblank iswcntrl iswdigit iswgraph iswlower iswprint iswpunct iswspace iswupper iswxdigit";
const MALLOC = 0;
const CALLOC = 1;
const REALLOC = 2;
const FREE = 3;
const ABORT = 4;
const MEMCPY = 5;
const MEMMOVE = 6;
const MEMSET = 7;
const MEMCMP = 8;
const MEMCHR = 9;
const STRLEN = 10;
const STRCMP = 11;
const STRNCMP = 12;
const STRCHR = 13;
const TOLOWER = 14;
const TOUPPER = 15;
const TOWLOWER = 16;
const TOWUPPER = 17;
const ISALNUM = 18;         // twelve classes, then the same for wide ones
const ISWALNUM = 30;
const LEXER_ADVANCE = 42;     // the methods in the order of TSLexer
const LEXER_MARK_END = 43;
const LEXER_GET_COLUMN = 44;
const LEXER_RANGE_START = 45;
const LEXER_EOF = 46;
const LEXER_LOG = 47;
const NATIVE_COUNT = 48;

// Class bits as glibc returns them, in the order of the names above.
let CLASS_BITS: i64[12] = [8,1024,1,2,2048,32768,512,16384,4,8192,256,4096];

// Offsets in TSLexer.
const LOOKAHEAD = 0;
const RESULT_SYMBOL = 4;
const LEXER_METHODS = 8;
const LEXER_SIZE = 64;

fn pack(operation: i64, a: i64, b: i64, c: i64) -> u64 {
    (operation | a << 8 | (b & 0xfff) << 20 | c << 32) as! u64
}

// The size takes 8 bits. An offset has 24 bits in a table, else 12.
fn pack_table(operation: i64, a: i64, b: i64, size: i64, offset: i64) -> u64 {
    pack(operation,a,b,size) | (offset as! u64) << 40
}
fn pack_index(operation: i64, a: i64, b: i64, c: i64, size: i64, offset: i64) -> u64 {
    pack(operation,a,b,c) | (size as! u64) << 44 | (offset as! u64) << 52
}
fn table_address(i: u64, index: i64) -> i64 { index*((i >> 32) & 255) as i64+(i >> 40) as i64 }
fn index_address(i: u64, base: i64, index: i64) -> i64 { base+index*((i >> 44) & 255) as i64+(i >> 52) as i64 }

// Without a target, which `link` adds.
fn pack_jump(operation: i64, a: i64, b: i64) -> u64 { (operation | a << 8 | (b & 0xfffff) << 20) as! u64 }

fn link(word: u64, target: i64) -> u64 { (word & 0xffffffffff) | (target as! u64) << 40 }

fn is_jump(operation: i64) -> bool { operation >= JUMP && operation <= JUMP_NE_32 }

fn operation_of(word: u64) -> i64 { (word & 0xff) as i64 }
fn register_a(word: u64) -> i64 { ((word >> 8) & 0xfff) as i64 }
fn register_b(word: u64) -> i64 { ((word >> 20) & 0xfff) as i64 }
fn register_c(word: u64) -> i64 { ((word >> 32) & 0xfff) as i64 }
fn jump_target(word: u64) -> i64 { (word >> 40) as i64 }

fn instruction_words(word: u64) -> i64 {
    match operation_of(word) {
        SET_WIDE => 2,
        SWITCH => ((word >> 32) & 0x7fffffff) as i64+3,
        _ => 1,
    }
}

// Whether the load of an array element at `at` starts a search:
//
//   at: value = array[index]
//       jump to next if value ...
//       ...
//   next: index += 1
//       jump to at if index < limit
fn seeks(code: const u64[:], at: i64) -> bool {
    let load = code[at];
    let is_table = operation_of(load) < INDEX || (operation_of(load) >= SEEK && operation_of(load) < SEEK+INDEX-TABLE);
    let index = if is_table { register_b(load) } else { register_c(load) };
    let value = register_a(load);
    if value == index || (!is_table && register_b(load) == value) || at+1 >= code.len { return false; }
    let skip = code[at+1];
    let next = jump_target(skip);
    if operation_of(skip) < JUMP_EQ || operation_of(skip) > JUMP_GE_U_I || next <= at || next+1 >= code.len { return false; }
    let step = code[next];
    if operation_of(step) < ADD_I || operation_of(step) > ADD_U32_I || step >> 32 != 1 { return false; }
    if register_a(step) != index || register_b(step) != index { return false; }
    let test = code[next+1];
    let is_test = operation_of(test) == JUMP_LT_S || operation_of(test) == JUMP_LT_U || operation_of(test) == JUMP_LT_S_I || operation_of(test) == JUMP_LT_U_I;
    if !is_test || register_a(test) != index || jump_target(test) != at { return false; }
    // One side of the first jump is the element. The other and the limit
    // stay the same.
    let has_other = operation_of(skip) < JUMP_EQ_I;
    let other = if register_a(skip) == value { register_b(skip) } else { register_a(skip) };
    if register_a(skip) != value && (!has_other || register_b(skip) != value) { return false; }
    if has_other && (other == value || other == index) { return false; }
    operation_of(test) >= JUMP_EQ_I || (register_b(test) != value && register_b(test) != index)
}
