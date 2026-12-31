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
// a-first table: the next word is the first value, then follow c targets
// and the target for every other value.
const SWITCH = 124;

const ENTER = 128;          // a = c bytes of stack memory
const CALL = 129;           // window at a, target c
const CALL_POINTER = 130;   // window at a, function address in b
const NATIVE = 131;         // arguments and result at a, function c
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

const MAX_CODE = 1 << 18;   // words

// ---- memory layout -------------------------------------------------------

// Nothing is mapped below this address, so a null pointer always faults.
const DATA_BASE = 4096;
// Function pointers are numbers outside the scanner's memory: the index of
// a function, or NATIVE_BASE plus that of a native one.
const FUNCTION_BASE = 1 << 40;
const NATIVE_BASE = (1 << 40)+(1 << 24);

// Functions of the C library that the machine implements, by number.
let NATIVES: const u8[:] = "malloc calloc realloc free abort __assert_fail memcpy memmove memset memcmp memchr strlen strcmp strncmp strchr tolower toupper towlower towupper isalnum isalpha isblank iscntrl isdigit isgraph islower isprint ispunct isspace isupper isxdigit iswalnum iswalpha iswblank iswcntrl iswdigit iswgraph iswlower iswprint iswpunct iswspace iswupper iswxdigit";
const MALLOC = 0;
const CALLOC = 1;
const REALLOC = 2;
const FREE = 3;
const ABORT = 4;
const ASSERT_FAIL = 5;
const MEMCPY = 6;
const MEMMOVE = 7;
const MEMSET = 8;
const MEMCMP = 9;
const MEMCHR = 10;
const STRLEN = 11;
const STRCMP = 12;
const STRNCMP = 13;
const STRCHR = 14;
const TOLOWER = 15;
const TOUPPER = 16;
const TOWLOWER = 17;
const TOWUPPER = 18;
const ISALNUM = 19;         // twelve classes, then the same for wide ones
const ISWALNUM = 31;
const LEXER_ADVANCE = 43;     // the methods in the order of TSLexer
const LEXER_MARK_END = 44;
const LEXER_GET_COLUMN = 45;
const LEXER_RANGE_START = 46;
const LEXER_EOF = 47;
const LEXER_LOG = 48;
const NATIVE_COUNT = 49;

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

fn is_jump(operation: i64) -> bool { operation >= JUMP && operation <= JUMP_GE_U_I }
