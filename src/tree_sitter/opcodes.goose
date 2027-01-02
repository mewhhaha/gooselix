// Instructions of the scanner machine (vm.goose), which cc/emit.goose
// generates and cc/fuse.goose combines.
//
// Registers have 64 bits and are numbered from the start of the current
// function's window. Integers are kept sign- or zero-extended from their C
// type, so that one compare, divide or right shift suits every width.
//
// Operations that differ only in the size of memory come in groups. The
// order in a group is signed 8 bits, unsigned 8, signed 16 and so on to 64
// for loads, and 8, 16, 32, 64 for stores.
namespace code;
import std;

struct Instruction {
    op: u8 = 0,
    size: u8 = 0,           // factor of an index, or what is added in a step
    a: u16 = 0,             // registers, `a` usually the result
    b: u16 = 0,
    c: u16 = 0,
    imm: i32 = 0,
    target: i32 = 0,        // instruction of a jump, or a second constant
}

const TRAP = 0;             // stops the scanner for good
const MOVE = 1;
const SET = 2;              // a = immediate
const SET_WIDE = 3;         // a = constant number imm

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
const PAST_REGISTERS = 31;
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
const ADD_U16_I = 63;

const SIGN_8 = 64;          // a = b extended
const SIGN_16 = 65;
const SIGN_32 = 66;
const ZERO_8 = 67;
const ZERO_16 = 68;
const ZERO_32 = 69;

const LOAD = 70;            // a = memory at b+imm
const LOAD_S8 = 70;
const LOAD_U8 = 71;
const LOAD_S16 = 72;
const LOAD_U16 = 73;
const LOAD_S32 = 74;
const LOAD_U32 = 75;
const LOAD_64 = 76;
const LOAD_AT = 77;         // a = memory at imm
const LOAD_S8_AT = 77;
const LOAD_U8_AT = 78;
const LOAD_S16_AT = 79;
const LOAD_U16_AT = 80;
const LOAD_S32_AT = 81;
const LOAD_U32_AT = 82;
const LOAD_64_AT = 83;
const TABLE = 84;           // a = memory at b*size+imm
const TABLE_S8 = 84;
const TABLE_U8 = 85;
const TABLE_S16 = 86;
const TABLE_U16 = 87;
const TABLE_S32 = 88;
const TABLE_U32 = 89;
const TABLE_64 = 90;
const INDEX = 91;           // a = memory at b+c*size+imm
const INDEX_S8 = 91;
const INDEX_U8 = 92;
const INDEX_S16 = 93;
const INDEX_U16 = 94;
const INDEX_S32 = 95;
const INDEX_U32 = 96;
const INDEX_64 = 97;
const STORE = 98;           // memory at b+imm = a
const STORE_8 = 98;
const STORE_16 = 99;
const STORE_32 = 100;
const STORE_64 = 101;
const STORE_AT = 102;       // memory at imm = a
const STORE_8_AT = 102;
const STORE_16_AT = 103;
const STORE_32_AT = 104;
const STORE_64_AT = 105;
const STORE_INDEX = 106;    // memory at b+c*size+imm = a
const STORE_8_INDEX = 106;
const STORE_16_INDEX = 107;
const STORE_32_INDEX = 108;
const STORE_64_INDEX = 109;
const STORE_CONSTANT = 110; // memory at b+imm = target
const STORE_8_CONSTANT = 110;
const STORE_16_CONSTANT = 111;
const STORE_32_CONSTANT = 112;
const STORE_64_CONSTANT = 113;
const BUMP = 114;           // memory at b+imm += target
const BUMP_16 = 115;
const BUMP_32 = 116;
const BUMP_64 = 117;
const COPY = 118;           // c bytes from b+target to a+imm
const CLEAR = 119;          // c zero bytes at a+imm
const ADDRESS_TABLE = 120;  // a = b*size+imm
const ADDRESS_INDEX = 121;  // a = b+c*size+imm

// a = the 64 bits at b+size, c = those at b+imm, and a jump that compares them.
const PAIR_EQ = 122;
const PAIR_NE = 123;

// Jumps that compare a and b, or a and imm.
const JUMP_EQ = 124;
const JUMP_NE = 125;
const JUMP_LT_S = 126;
const JUMP_LE_S = 127;
const JUMP_LT_U = 128;
const JUMP_LE_U = 129;
const JUMP_EQ_I = 130;
const JUMP_NE_I = 131;
const JUMP_LT_S_I = 132;
const JUMP_GE_S_I = 133;
const JUMP_LT_U_I = 134;
const JUMP_GE_U_I = 135;
// If a is a character in the set of ASCII characters whose bits the constants
// imm and imm+1 have, or if it is not.
const JUMP_IN = 136;
const JUMP_OUT = 137;
const JUMP = 138;
// To jump_tables[target+a-imm], or to entry b if that is less.
const SWITCH = 139;
// a = the lookahead of the lexer, and a jump that tests it.
const LOOK_EQ = 140;
const LOOK_NE = 141;
const LOOK_IN = 142;
const LOOK_OUT = 143;
// a = memory at b+c, and a jump that compares it with imm.
const LOAD_JUMP = 144;
const LOAD_S8_EQ = 144;
const LOAD_U8_EQ = 145;
const LOAD_S16_EQ = 146;
const LOAD_U16_EQ = 147;
const LOAD_S32_EQ = 148;
const LOAD_U32_EQ = 149;
const LOAD_64_EQ = 150;
const LOAD_S8_NE = 151;
const LOAD_U8_NE = 152;
const LOAD_S16_NE = 153;
const LOAD_U16_NE = 154;
const LOAD_S32_NE = 155;
const LOAD_U32_NE = 156;
const LOAD_64_NE = 157;
// a = memory at b+c*size, and such a jump.
const INDEX_JUMP = 158;
const INDEX_S8_EQ = 158;
const INDEX_U8_EQ = 159;
const INDEX_S16_EQ = 160;
const INDEX_U16_EQ = 161;
const INDEX_S32_EQ = 162;
const INDEX_U32_EQ = 163;
const INDEX_64_EQ = 164;
const INDEX_S8_NE = 165;
const INDEX_U8_NE = 166;
const INDEX_S16_NE = 167;
const INDEX_U16_NE = 168;
const INDEX_S32_NE = 169;
const INDEX_U32_NE = 170;
const INDEX_64_NE = 171;
// a = b+size, and a jump if a < c, or if a < imm. The addition wraps around
// at the named width. That for 64 bits compares without a sign.
const STEP_S32 = 172;
const STEP_U16 = 173;
const STEP_U32 = 174;
const STEP_64 = 175;
const STEP_S32_I = 176;
const STEP_U16_I = 177;
const STEP_U32_I = 178;
const STEP_64_I = 179;
const STEP_U32_GE_I = 180;  // the same, with a jump if a >= imm
const STEP_U32_LE = 181;    // or if a <= c
const PAST_STEP = 182;
// Before a loop: runs iterations at once if that is possible, see batch.goose.
// `target` is one of these at an end of the loop, which has the limit. Bit k of
// imm says whether jump number k is taken, if there is only one way that can be
// combined. The machine counts in b and c.
const BATCH = 183;
const MAX_BATCH = 48;           // instructions of a loop
const MAX_BATCH_JUMPS = 16;
const SEVERAL = -1;
// Moves the index a of a loop over elements ahead to the first one that the
// loop does something with, but not past the last. The jump back must come
// next and has the limit. An element is a value of one of the kinds of LOAD, or
// the length of a string, at b+a*size+imm. `target` says how it compares with
// c in the elements to pass over, see SEEK_WITHOUT_BASE and vm.goose.
const SEEK = 184;
const SEEK_S8 = 184;
const SEEK_U8 = 185;
const SEEK_S16 = 186;
const SEEK_U16 = 187;
const SEEK_S32 = 188;
const SEEK_U32 = 189;
const SEEK_64 = 190;
const SEEK_STRLEN = 191;
const PAST_SEEK = 192;
const SEEK_WITHOUT_BASE = 16;   // b is not used
const SEEK_CONSTANT = 32;       // the other value is target >> 8 instead of c
const SEEK_DOWN = 64;           // the index goes down, before the element is read
// How elements compare with the other value.
const IS_EQUAL = 0;
const IS_OTHER = 1;
const IS_LESS_S = 2;
const IS_LEAST_S = 3;           // not less
const IS_MOST_S = 4;            // not greater
const IS_GREATER_S = 5;
const IS_LESS_U = 6;
const IS_LEAST_U = 7;
const IS_MOST_U = 8;
const IS_GREATER_U = 9;
// c = memory at b+imm, and a jump that compares a with it.
const TEST_64_EQ = 193;
const TEST_64_NE = 194;
const TEST_U32_LT = 195;
const TEST_U32_LE = 196;
const PAST_TEST = 197;
// a = memory at b+imm, which has `size` with its sign added first, and a jump
// if it is not c then.
const RAISE_64_NE = 197;

// Returns whether the character a is in the set at constant imm if it is one of
// ASCII, and goes on otherwise.
const ANSWER = 198;
// A call of a function that starts with one, for its first or second argument.
const ASK = 199;

const ENTER = 200;          // a = imm bytes of stack memory
// a = result of the function at target, or at address c. The registers from
// b on are its window. Its first two are copied from registers c and imm, or
// from imm and target.
const CALL = 201;
const CALL_POINTER = 202;
const ARGUMENT = 203;       // register c of the next call's window = b
const NATIVE = 204;         // a = native function imm of b, c and register target
const RETURN = 205;         // a
const CLASSIFY = 206;       // a = character class bits imm of b
const LOWER = 207;
const UPPER = 208;
const PAST_UPPER = 209;

// The TSLexer of the scan.
const ADVANCE = 210;        // imm: 1 to skip, plus MARKS_END
const ADVANCE_IF = 211;     // a: whether to skip
const MARK_END = 212;
const COLUMN = 213;
const RANGE_START = 214;
const AT_EOF = 215;
const RETURN_CONSTANT = 216;    // imm
const MARKS_END = 2;        // the token ends behind the character
const STORES = 4;           // the 32 bits at b+target = a, before that
const COUNTS = 8;           // the 16 bits at b+c are raised by one, before that

// a = memory at b+imm, which has `size` with its sign added until it is c.
const RAISE_64_UNTIL = 217;
// a = c plus `size` with its sign, and memory at b+imm = a.
const STORE_64_SUM = 218;
const ADD_S16_I = 219;      // a = the low 16 bits of b+imm with their sign

const FLOAT_ADD = 220;
const FLOAT_SUB = 221;
const FLOAT_MUL = 222;
const FLOAT_DIV = 223;
const FLOAT_EQ = 224;
const FLOAT_LT = 225;
const FLOAT_LE = 226;
const FLOAT_ROUND = 227;    // to 32-bit precision
const FLOAT_OF_S = 228;
const FLOAT_OF_U = 229;
const FLOAT_TO_S = 230;
const FLOAT_TO_U = 231;
const LOAD_F32 = 232;       // a = memory at b
const STORE_F32 = 233;      // memory at b = a

// c = memory at b+imm, and memory at a+target = c.
const CARRY = 236;
const CARRY_S8 = 236;
const CARRY_U8 = 237;
const CARRY_S16 = 238;
const CARRY_U16 = 239;
const CARRY_S32 = 240;
const CARRY_U32 = 241;
const CARRY_64 = 242;
// a = memory at b+imm, which has `target` added first.
const RAISE = 243;
const RAISE_S8 = 243;
const RAISE_U8 = 244;
const RAISE_S16 = 245;
const RAISE_U16 = 246;
const RAISE_S32 = 247;
const RAISE_U32 = 248;
const RAISE_64 = 249;
const PAST_RAISE = 250;
// Memory at a+target, or at target if `size` is not 0, = memory at b+imm, which
// is narrower or wider.
const RESIZE = 250;
const RESIZE_16_8 = 250;
const RESIZE_32_8 = 251;
const RESIZE_S8_16 = 252;
const RESIZE_U8_16 = 253;
const RESIZE_S8_32 = 254;
const RESIZE_U8_32 = 255;
const PAST_RESIZE = 256;

// The program clears an array of this many instructions in a stack frame when
// it starts. A stack reserve of 16 MiB leaves 4 MiB for frames.
const MAX_CODE = 1 << 17;
const MAX_FUNCTIONS = 1 << 14;
const MAX_TABLES = 1 << 18;
const MAX_CONSTANTS = 1 << 16;
const WINDOW = 1 << 12;     // registers of a function

// ---- memory layout -------------------------------------------------------

// Nothing is mapped below the first address, so a null pointer always
// faults. The first part is a copy of the TSLexer structure, the buffer for
// serialized states and the stack. What lasts between two calls follows: the
// static data, the external lex states and the heap.
const LEXER_BASE = 4096;
const LEXER_SIZE = 64;
const BUFFER_BASE = LEXER_BASE+LEXER_SIZE;
const BUFFER_SIZE = 1024;   // TREE_SITTER_SERIALIZATION_BUFFER_SIZE
const STACK_BASE = BUFFER_BASE+BUFFER_SIZE;
const STACK_SIZE = 1 << 18;
const DATA_BASE = STACK_BASE+STACK_SIZE;
const MAX_DATA = 1 << 24;
// Function pointers are numbers outside the scanner's memory: the index of
// a function, or NATIVE_BASE plus that of a native one.
const FUNCTION_BASE = 1 << 40;
const NATIVE_BASE = (1 << 40)+(1 << 24);

// Functions of the C library that the machine implements, by number.
let NATIVES: const u8[:] = "malloc calloc realloc free abort memcpy memmove memset memcmp memchr strlen strcmp strncmp strchr strncpy tolower toupper towlower towupper isalnum isalpha isblank iscntrl isdigit isgraph islower isprint ispunct isspace isupper isxdigit iswalnum iswalpha iswblank iswcntrl iswdigit iswgraph iswlower iswprint iswpunct iswspace iswupper iswxdigit";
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
const STRNCPY = 14;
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
let CLASS_BITS: i64[12] = [8, 1024, 1, 2, 2048, 32768, 512, 16384, 4, 8192, 256, 4096];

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
        for set, k in bits { if set { table[i] |= CLASS_BITS[k] as! u16; } }
    }
    return table;
}

// All classes of a character.
inline fn classes(ch: i64) -> i64 { if (ch as! u64) < 128 { CLASSES[ch] } else { 0 } }

// Offsets in TSLexer.
const LOOKAHEAD = 0;
const RESULT_SYMBOL = 4;
const LEXER_METHODS = 8;

// ---- shapes --------------------------------------------------------------

// What an operation does with the fields of its instruction.
const DEFINES = 1;          // writes register a
const USES_A = 2;
const USES_B = 4;
const USES_C = 8;
const USES_TARGET = 16;     // a register in `target`
const JUMPS = 32;           // to `target`, or goes on
const ENDS = 64;            // never goes on
const PURE = 128;           // nothing but the result, from the operands alone
const READS = 256;          // memory
const WRITES = 512;
const HAS_CONSTANT = 1024;  // number imm
const HAS_SET = 2048;       // constants imm and imm+1

let SHAPES: u32[256] = all_shapes();

fn shape(op: i64) -> i64 { SHAPES[op & 255] }

fn all_shapes() -> u32[256] {
    var shapes: u32[256] = [0; 256];
    for op in 256 { shapes[op] = shape_of(op) as u32; }
    return shapes;
}

// What a loop that a BATCH runs may consist of.
fn is_regular(op: i64) -> bool {
    match op {
        MOVE..MUL, ADD_I..SUB_I, ADD_U16_I..STORE, STORE..JUMP_IN, JUMP, LOAD_JUMP..PAST_STEP, SEEK..PAST_SEEK, TEST_64_EQ..ANSWER, STORE_64_SUM, ADD_S16_I,
        CARRY..PAST_RESIZE => true,
        _ => false,
    }
}

fn shape_of(op: i64) -> i64 {
    match op {
        TRAP => ENDS,
        JUMP => ENDS|JUMPS,
        SWITCH, RETURN => ENDS|USES_A,
        SET => DEFINES|PURE,
        SET_WIDE => DEFINES|PURE|HAS_CONSTANT,
        ADD..PAST_REGISTERS, ADDRESS_INDEX, FLOAT_ADD..FLOAT_ROUND => DEFINES|USES_B|USES_C|PURE,
        MOVE, ADD_I..LOAD, ADD_S16_I, ADDRESS_TABLE, CLASSIFY..PAST_UPPER, FLOAT_ROUND..LOAD_F32 => DEFINES|USES_B|PURE,
        LOAD..LOAD_AT, TABLE..INDEX, LOAD_F32 => DEFINES|USES_B|READS,
        LOAD_AT..TABLE => DEFINES|READS,
        INDEX..STORE => DEFINES|USES_B|USES_C|READS,
        STORE..STORE_AT, STORE_F32 => USES_A|USES_B|WRITES,
        STORE_AT..STORE_INDEX => USES_A|WRITES,
        STORE_INDEX..STORE_CONSTANT => USES_A|USES_B|USES_C|WRITES,
        STORE_CONSTANT..BUMP => USES_B|WRITES,
        BUMP_16..COPY => USES_B|READS|WRITES,
        COPY => USES_A|USES_B|READS|WRITES,
        CLEAR => USES_A|WRITES,
        PAIR_EQ, PAIR_NE => DEFINES|USES_B|USES_C|READS|JUMPS,
        JUMP_EQ..JUMP_EQ_I => USES_A|USES_B|JUMPS,
        JUMP_EQ_I..JUMP_IN => USES_A|JUMPS,
        JUMP_IN, JUMP_OUT => USES_A|JUMPS|HAS_SET,
        LOOK_EQ, LOOK_NE => DEFINES|READS|JUMPS,
        LOOK_IN, LOOK_OUT => DEFINES|READS|JUMPS|HAS_SET,
        LOAD_JUMP..INDEX_JUMP => DEFINES|USES_B|READS|JUMPS,
        INDEX_JUMP..STEP_S32 => DEFINES|USES_B|USES_C|READS|JUMPS,
        STEP_S32..STEP_S32_I, STEP_U32_LE => DEFINES|USES_B|USES_C|JUMPS,
        STEP_S32_I..STEP_U32_LE => DEFINES|USES_B|JUMPS,
        SEEK..PAST_SEEK => DEFINES|USES_A|USES_B|USES_C|READS,
        TEST_64_EQ..PAST_TEST => USES_A|USES_B|USES_C|READS|JUMPS,
        RAISE_64_NE => DEFINES|USES_B|USES_C|READS|WRITES|JUMPS,
        RAISE_64_UNTIL => DEFINES|USES_B|USES_C|READS|WRITES,
        STORE_64_SUM => DEFINES|USES_B|USES_C|WRITES,
        ANSWER => USES_A|HAS_SET,
        RETURN_CONSTANT => ENDS,
        ENTER, RANGE_START, AT_EOF => DEFINES,
        COLUMN => DEFINES|WRITES,
        ADVANCE => WRITES,
        ADVANCE_IF => USES_A|WRITES,
        CALL, ASK => DEFINES|READS|WRITES,
        CALL_POINTER => DEFINES|USES_C|READS|WRITES,
        ARGUMENT => USES_B,
        NATIVE => DEFINES|USES_B|USES_C|USES_TARGET|READS|WRITES,
        CARRY..RAISE => USES_A|USES_B|USES_C|READS|WRITES,
        RAISE..PAST_RAISE => DEFINES|USES_B|READS|WRITES,
        RESIZE..PAST_RESIZE => USES_A|USES_B|READS|WRITES,
        _ => 0,
    }
}
