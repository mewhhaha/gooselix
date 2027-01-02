// Port of tree-sitter's language.c and language.h (0.25, ABI 13 to 15). A
// grammar is loaded from the `.tsg` file that `hx -g build` writes instead
// of a shared object. See LICENSE-tree-sitter for the upstream notice.
//
// .tsg format, version 5. All integers are little-endian.
//
//   8 bytes    "gooseTSG"
//   u64        format version
//   u64        hash() of every byte that follows
//   i64 each   the scalars, in the order of `scalars` below
//   sections   in the order of `sections` below: u64 element count, then
//              the elements, then zeros up to a multiple of eight bytes
//
// A section holds the flat C array of the same name. The exceptions:
// - parse_actions packs the eight bytes of a TSParseActionEntry in a u64.
// - lex_modes is a triple per state for every ABI: lex state, external lex
//   state and reserved word set.
// - symbol_metadata has a flag byte per symbol: VISIBLE, NAMED, SUPERTYPE.
// - field_map_entries has field id | child index << 16 | inherited << 24.
// - field_map_slices and supertype_map_slices have index | length << 16.
// - names are zero-terminated in one section, located by an offset each.
// - lex_* hold the automata compiled from ts_lex and ts_lex_keywords (see
//   lex.goose).
// - scan_* hold the external scanner (see vm.goose): its instructions, wide
//   constants and jump tables, the image of its static data, where each
//   function starts and where the five entry points do. scan_port tells
//   whether a port runs in place of it (see external.goose).
//
// The hash rejects damaged files. Before the builder writes one, `valid` checks
// every index stored in a table, so the parser follows them without tests.
namespace language;
import std;
import os;
import stdx.path;
import binary;
import tree_sitter.opcodes;
import tree_sitter.scanners.ports;

let MAGIC: const u8[:] = "gooseTSG";
const VERSION = 5;
const HEADER = 24;

const ERROR = 0xffff;
const ERROR_REPEAT = 0xfffe;
const END = 0;
const NO_LEX_STATE = 0xffff;

const VISIBLE = 1;
const NAMED = 2;
const SUPERTYPE = 4;

const SHIFT = 0;
const REDUCE = 1;
const ACCEPT = 2;
const RECOVER = 3;

// Indices into scan_entries.
const SCAN_CREATE = 0;
const SCAN_DESTROY = 1;
const SCAN_SCAN = 2;
const SCAN_SERIALIZE = 3;
const SCAN_DESERIALIZE = 4;
// scan_functions has this plus a number for a function of the machine.
const NATIVE_ENTRY = 1 << 24;

root struct Language {
    abi_version: i64 = 0,
    symbol_count: i64 = 0,
    alias_count: i64 = 0,
    token_count: i64 = 0,
    external_token_count: i64 = 0,
    state_count: i64 = 0,
    large_state_count: i64 = 0,
    production_id_count: i64 = 0,
    field_count: i64 = 0,
    max_alias_sequence_length: i64 = 0,
    keyword_capture_token: i64 = 0,
    max_reserved_word_set_size: i64 = 0,
    supertype_count: i64 = 0,
    major_version: i64 = 0,
    minor_version: i64 = 0,
    patch_version: i64 = 0,

    name: u8[>..] = [],
    parse_table: u16[>..] = [],
    small_parse_table: u16[>..] = [],
    small_parse_table_map: u32[>..] = [],
    parse_actions: u64[>..] = [],
    symbol_name_at: u32[>..] = [],
    symbol_names: u8[>..] = [],
    field_name_at: u32[>..] = [],
    field_names: u8[>..] = [],
    field_map_slices: u32[>..] = [],
    field_map_entries: u32[>..] = [],
    symbol_metadata: u8[>..] = [],
    public_symbol_map: u16[>..] = [],
    alias_map: u16[>..] = [],
    alias_sequences: u16[>..] = [],
    lex_modes: u16[>..] = [],
    external_states: u8[>..] = [],
    external_symbol_map: u16[>..] = [],
    primary_state_ids: u16[>..] = [],
    reserved_words: u16[>..] = [],
    supertype_symbols: u16[>..] = [],
    supertype_map_slices: u32[>..] = [],
    supertype_map_entries: u16[>..] = [],

    // Automata of the generated lexers, see lex.goose. The keyword lexer's
    // states follow those of the main lexer.
    lex_states: i64 = 0,
    keyword_states: i64 = 0,
    lex_state_at: u32[>..] = [],
    lex_code: u32[>..] = [],
    lex_columns: u8[>..] = [],
    lex_wide_at: u32[>..] = [],
    lex_wide_start: u32[>..] = [],
    lex_wide_class: u16[>..] = [],

    // All empty for a grammar without an external scanner.
    // `serial` tells the scanner machine whose code it has.
    serial: i64 = 0,
    scan_port: i64 = 0,
    scan_code: code::Instruction[>..] = [],
    scan_constants: i64[>..] = [],
    scan_tables: u32[>..] = [],
    scan_data: u8[>..] = [],
    scan_functions: u32[>..] = [],
    scan_entries: u32[>..] = [],
}

// ---- parse actions -------------------------------------------------------

fn action_type(a: u64) -> i64 { (a & 0xff) as i64 }
fn shift_state(a: u64) -> i64 { ((a >> 16) & 0xffff) as i64 }
fn shift_extra(a: u64) -> bool { (a >> 32) & 0xff != 0 }
fn shift_repetition(a: u64) -> bool { (a >> 40) & 0xff != 0 }
fn reduce_child_count(a: u64) -> i64 { ((a >> 8) & 0xff) as i64 }
fn reduce_symbol(a: u64) -> i64 { ((a >> 16) & 0xffff) as i64 }
fn reduce_dynamic_precedence(a: u64) -> i64 { (a >> 32) as! i16 }
fn reduce_production_id(a: u64) -> i64 { (a >> 48) as i64 }
inline fn entry_count(a: u64) -> i64 { (a & 0xff) as i64 }
inline fn entry_reusable(a: u64) -> bool { (a >> 8) & 0xff != 0 }

fn pack_shift(state: i64, extra: bool, repetition: bool) -> u64 {
    let flags: u64 = (if extra { 1 } else { 0 }) | (if repetition { 256 } else { 0 });
    SHIFT | (state as u64) << 16 | flags << 32
}

fn pack_reduce(symbol: i64, children: i64, precedence: i64, production: i64) -> u64 {
    REDUCE | (children as u64) << 8 | (symbol as u64) << 16 |
        ((precedence as! u16) as u64) << 32 | (production as u64) << 48
}

fn pack_entry(count: i64, is_reusable: bool) -> u64 { (count as u64) | (if is_reusable { 256 } else { 0 }) }

// Terminals map to an index into parse_actions, nonterminals to the next
// state. Large states have a row of their own. The others list groups of
// symbols that share a value.
fn lookup(lang: const Language&, state: i64, symbol: i64) -> i64 {
    if state < lang.large_state_count { return lang.parse_table[state*lang.symbol_count+symbol]; }
    let key = (lang.serial << 32 | state << 16 | symbol) as! u64;
    let slot = (state*37+symbol) & (RECENT-1);
    let known = recent[slot];
    if known >> 16 == key { return (known & 0xffff) as i64; }
    let value = search(lang, state, symbol);
    if lang.serial > 0 && lang.serial < 1 << 16 { recent[slot] = key << 16 | (value as! u64); }
    value
}

// Values that were found in the small states, with the language, the state
// and the symbol, 16 bits each. A parse asks for the same few all the time.
const RECENT = 1 << 12;
var recent: u64[RECENT] = [0; RECENT];

fn search(lang: const Language&, state: i64, symbol: i64) -> i64 {
    let data = lang.small_parse_table[lang.small_parse_table_map[state-lang.large_state_count]..];
    let wanted = symbol as u16;
    var at = 1;
    for _ in data[0] {
        let value = data[at];
        let past = at+2+data[at+1];
        for candidate in data[at+2..past] { if candidate == wanted { return value; } }
        at = past;
    }
    0
}

// The place of an entry in parse_actions. Its actions follow it. The first
// entry has none.
inline fn table_entry(lang: const Language&, state: i64, symbol: i64) -> i64 {
    if symbol >= ERROR_REPEAT { 0 } else { lookup(lang, state, symbol) }
}
inline fn action_count(lang: const Language&, entry: i64) -> i64 { entry_count(lang.parse_actions[entry]) }

// Whether to join two parts of a repetition before going on with the next.
fn repeats(lang: const Language&, entry: i64) -> bool {
    if action_count(lang, entry) != 2 || action_type(lang.parse_actions[entry+1]) != REDUCE { return false; }
    let other = lang.parse_actions[entry+2];
    action_type(other) == SHIFT && shift_repetition(other)
}

fn has_actions(lang: const Language&, state: i64, symbol: i64) -> bool { lookup(lang, state, symbol) != 0 }

fn has_reduce_action(lang: const Language&, state: i64, symbol: i64) -> bool {
    let entry = table_entry(lang, state, symbol);
    action_count(lang, entry) > 0 && action_type(lang.parse_actions[entry+1]) == REDUCE
}

fn next_state(lang: const Language&, state: i64, symbol: i64) -> i64 {
    if symbol >= ERROR_REPEAT { return 0; }
    if symbol >= lang.token_count { return lookup(lang, state, symbol); }
    let entry = table_entry(lang, state, symbol);
    let count = action_count(lang, entry);
    if count == 0 { return 0; }
    let action = lang.parse_actions[entry+count];
    if action_type(action) != SHIFT { return 0; }
    if shift_extra(action) { state } else { shift_state(action) }
}

// ---- lexical states ------------------------------------------------------

struct LexMode { lex_state: i64, external_lex_state: i64, reserved_word_set_id: i64 }

inline fn lex_mode_for_state(lang: const Language&, state: i64) -> LexMode {
    let mode = lang.lex_modes[state*3..state*3+3];
    LexMode { lex_state: mode[0], external_lex_state: mode[1], reserved_word_set_id: mode[2] }
}

fn is_reserved_word(lang: const Language&, state: i64, symbol: i64) -> bool {
    let set: i64 = lang.lex_modes[state*3+2];
    if set == 0 { return false; }
    let size = lang.max_reserved_word_set_size;
    for word in lang.reserved_words[set*size..(set+1)*size] {
        if word == symbol { return true; }
        if word == 0 { break; }
    }
    false
}

// Another state can behave identically to this one in query analysis. The
// tables of ABI 13 do not say so.
fn state_is_primary(lang: const Language&, state: i64) -> bool {
    lang.abi_version < 14 || lang.primary_state_ids[state] == state
}

// ---- symbols -------------------------------------------------------------

// ts_language_symbol_count. The field of that name excludes aliases.
fn total_symbol_count(lang: const Language&) -> i64 { lang.symbol_count+lang.alias_count }

fn symbol_metadata(lang: const Language&, symbol: i64) -> i64 {
    if symbol == ERROR { return VISIBLE|NAMED; }
    if symbol == ERROR_REPEAT { return 0; }
    lang.symbol_metadata[symbol]
}

fn public_symbol(lang: const Language&, symbol: i64) -> i64 {
    if symbol == ERROR { return symbol; }
    lang.public_symbol_map[symbol]
}

fn name_at(at: const u32[:], names: const u8[:], i: i64) -> const u8[:] { names[at[i]..at[i+1]-1] }

// C returns NULL for an unknown symbol. No generated symbol has an empty
// name except for the token of an empty string, which cannot be written.
fn symbol_name(lang: const Language&, symbol: i64) -> const u8[:] {
    if symbol == ERROR { return "ERROR"; }
    if symbol == ERROR_REPEAT { return "_ERROR"; }
    if symbol >= total_symbol_count(lang) { return ""; }
    name_at(lang.symbol_name_at, lang.symbol_names, symbol)
}

// strncmp compares only `name.len` bytes with "ERROR", so any prefix of it
// names the error symbol. Queries rely on neither, but it is what C does.
fn symbol_for_name(lang: const Language&, name: const u8[:], is_named: bool) -> i64 {
    if is_named && starts_with("ERROR", name) { return ERROR; }
    for i in total_symbol_count(lang) {
        let flags = lang.symbol_metadata[i];
        if flags & (VISIBLE|SUPERTYPE) == 0 || (flags & NAMED != 0) != is_named { continue; }
        if name_at(lang.symbol_name_at, lang.symbol_names, i) == name { return lang.public_symbol_map[i]; }
    }
    0
}

fn supertypes(lang: const Language&) -> const u16[:] {
    if lang.abi_version < 15 { return lang.supertype_symbols[..0]; }
    lang.supertype_symbols[..lang.supertype_count]
}

fn subtypes(lang: const Language&, supertype: i64) -> const u16[:] {
    if lang.abi_version < 15 || symbol_metadata(lang, supertype) & SUPERTYPE == 0 ||
       supertype >= lang.supertype_map_slices.len { return lang.supertype_map_entries[..0]; }
    let slice: i64 = lang.supertype_map_slices[supertype];
    let at = slice & 0xffff;
    lang.supertype_map_entries[at..at+(slice >> 16)]
}

// ---- fields and aliases --------------------------------------------------

fn field_name_for_id(lang: const Language&, id: i64) -> const u8[:] {
    if lang.field_count == 0 || id > lang.field_count { return ""; }
    name_at(lang.field_name_at, lang.field_names, id)
}

// Field names are sorted. C gives up only where strncmp returns exactly
// -1, which merely saves time. An absent name has no match either way.
fn field_id_for_name(lang: const Language&, name: const u8[:]) -> i64 {
    for i in 1..lang.field_count+1 { if field_name_for_id(lang, i) == name { return i; } }
    0
}

fn entry_field(entry: u32) -> i64 { entry & 0xffff }
fn entry_child(entry: u32) -> i64 { (entry >> 16) & 0xff }
fn entry_inherited(entry: u32) -> bool { entry >> 24 != 0 }

fn field_map(lang: const Language&, production: i64) -> const u32[:] {
    if lang.field_count == 0 { return lang.field_map_entries[..0]; }
    let slice: i64 = lang.field_map_slices[production];
    let at = slice & 0xffff;
    lang.field_map_entries[at..at+(slice >> 16)]
}

// Production zero has no aliases and C returns NULL for it.
fn alias_sequence(lang: const Language&, production: i64) -> const u16[:] {
    if production == 0 { return lang.alias_sequences[..0]; }
    let size = lang.max_alias_sequence_length;
    lang.alias_sequences[production*size..(production+1)*size]
}

// Error recovery can leave a node with more children than any production.
// C reads on into the next row, and past the last one there is no alias.
fn alias_at(lang: const Language&, production: i64, child: i64) -> i64 {
    let at = production*lang.max_alias_sequence_length+child;
    if production == 0 || at >= lang.alias_sequences.len { return 0; }
    lang.alias_sequences[at]
}

// Every public symbol under which a symbol can appear.
fn aliases_for_symbol(lang: const Language&, symbol: i64) -> const u16[:] {
    var at = 0;
    loop {
        let found = lang.alias_map[at];
        if found == 0 || found > symbol { break; }
        let first = at+2;
        let past = first+lang.alias_map[at+1];
        if found == symbol { return lang.alias_map[first..past]; }
        at = past;
    }
    lang.public_symbol_map[symbol..symbol+1]
}

// ---- lookahead iterator --------------------------------------------------

// Visits the symbols that are valid in a state. Large states test every
// symbol. Small ones only walk their groups.
struct Lookaheads {
    state: i64 = 0,
    small: bool = false,
    at: i64 = 0,            // position in the state's table
    group_end: i64 = 0,
    group_count: i64 = 0,
    symbol: i64 = 0xffff,
    table_value: i64 = 0,
    next_state: i64 = 0,    // for nonterminals
    first_action: i64 = 0,  // for terminals, with action_count
    action_count: i64 = 0,
}

fn lookaheads(lang: const Language&, state: i64) -> Lookaheads {
    if state < lang.large_state_count {
        return Lookaheads { state: state, at: state*lang.symbol_count-1, .. };
    }
    let at: i64 = lang.small_parse_table_map[state-lang.large_state_count];
    Lookaheads { state: state, small: true, at: at, group_end: at+1,
                 group_count: lang.small_parse_table[at], .. }
}

fn next(lang: const Language&, it: Lookaheads&) -> bool {
    if it.small {
        it.at += 1;
        if it.at != it.group_end {
            it.symbol = lang.small_parse_table[it.at];
            return true;
        }
        if it.group_count == 0 { return false; }
        it.group_count -= 1;
        it.table_value = lang.small_parse_table[it.at];
        it.group_end = it.at+2+lang.small_parse_table[it.at+1];
        it.at += 2;
        it.symbol = lang.small_parse_table[it.at];
    } else {
        // Symbol 0xffff precedes the first one, as in C.
        if it.symbol == ERROR { it.symbol = -1; }
        loop {
            it.at += 1;
            it.symbol += 1;
            if it.symbol >= lang.symbol_count { return false; }
            it.table_value = lang.parse_table[it.at];
            if it.table_value != 0 { break; }
        }
    }
    if it.symbol < lang.token_count {
        it.action_count = entry_count(lang.parse_actions[it.table_value]);
        it.first_action = it.table_value+1;
        it.next_state = 0;
    } else {
        it.action_count = 0;
        it.next_state = it.table_value;
    }
    true
}

// ---- file format ---------------------------------------------------------

fn put(out: u8[>..]&, value: u64) { for i in 8 { out.push((value >> (i*8)) as! u8); } }

fn align(out: u8[>..]&) { while out.len & 7 != 0 { out.push(0); } }

var last_serial = 0;

fn renew(lang: Language&) { last_serial += 1; lang.serial = last_serial; }

fn put_array<T>(out: u8[>..]&, items: const T[:]) {
    put(out, items.len as u64);
    out.append(bytes_of(items));
    align(out);
}

// Applies F to each scalar in file order.
fn scalars<F>(lang: Language&) {
    F(&lang.abi_version); F(&lang.symbol_count); F(&lang.alias_count); F(&lang.token_count);
    F(&lang.external_token_count); F(&lang.state_count); F(&lang.large_state_count);
    F(&lang.production_id_count); F(&lang.field_count); F(&lang.max_alias_sequence_length);
    F(&lang.keyword_capture_token); F(&lang.max_reserved_word_set_size); F(&lang.supertype_count);
    F(&lang.major_version); F(&lang.minor_version); F(&lang.patch_version);
    F(&lang.lex_states); F(&lang.keyword_states); F(&lang.scan_port);
}

// Applies F to each table in file order.
fn sections<F>(lang: Language&) {
    F(&lang.name);
    F(&lang.parse_table); F(&lang.small_parse_table); F(&lang.small_parse_table_map);
    F(&lang.parse_actions);
    F(&lang.symbol_name_at); F(&lang.symbol_names); F(&lang.field_name_at); F(&lang.field_names);
    F(&lang.field_map_slices); F(&lang.field_map_entries);
    F(&lang.symbol_metadata); F(&lang.public_symbol_map);
    F(&lang.alias_map); F(&lang.alias_sequences);
    F(&lang.lex_modes); F(&lang.external_states); F(&lang.external_symbol_map);
    F(&lang.primary_state_ids); F(&lang.reserved_words);
    F(&lang.supertype_symbols); F(&lang.supertype_map_slices); F(&lang.supertype_map_entries);
    F(&lang.lex_state_at); F(&lang.lex_code); F(&lang.lex_columns);
    F(&lang.lex_wide_at); F(&lang.lex_wide_start); F(&lang.lex_wide_class);
    F(&lang.scan_code); F(&lang.scan_constants); F(&lang.scan_tables); F(&lang.scan_data);
    F(&lang.scan_functions); F(&lang.scan_entries);
}

fn encode(lang: Language&, out: u8[>..]&) {
    out.append(MAGIC);
    put(out, VERSION);
    let digest = out.len;
    put(out, 0);
    scalars(lang) { value => put(out, value as! u64) };
    sections(lang) { table => put_array(out, table[..]) };
    let value = hash(out[HEADER..]);
    for i in 8 { out[digest+i] = (value >> (i*8)) as! u8; }
}

struct Reader { at: i64 = 0, ok: bool = true }

// The bytes of a section, or none after a damaged length.
fn take(r: Reader&, data: const u8[:], width: i64) -> const u8[:] {
    let count = take_word(r, data);
    if count > (data.len-r.at) as! u64 / width as u64 { r.ok = false; return data[..0]; }
    let at = r.at;
    let size = count as i64*width;
    r.at = min(data.len, at+(size+7)/8*8);
    data[at..at+size]
}

fn take_word(r: Reader&, data: const u8[:]) -> u64 {
    if data.len-r.at < 8 { r.ok = false; return 0; }
    r.at += 8;
    binary::u64le(data, r.at-8)
}

fn read(r: Reader&, data: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append(take(r, data, 1));
}
fn read(r: Reader&, data: const u8[:], out: u16[>..]&) {
    let src = take(r, data, 2);
    out.clear();
    out.resize(src.len/2, 0);
    let words = src.len/8;
    for i in words {
        let word = binary::u64le(src, i*8);
        let cells = out[i*4..i*4+4];
        cells[0] = word as! u16;
        cells[1] = (word >> 16) as! u16;
        cells[2] = (word >> 32) as! u16;
        cells[3] = (word >> 48) as! u16;
    }
    for i in words*4..out.len { out[i] = binary::u16le(src, i*2); }
}
fn read(r: Reader&, data: const u8[:], out: u32[>..]&) {
    let src = take(r, data, 4);
    out.clear();
    out.resize(src.len/4, 0);
    for i in out.len { out[i] = binary::u32le(src, i*4); }
}
fn read(r: Reader&, data: const u8[:], out: u64[>..]&) {
    let src = take(r, data, 8);
    out.clear();
    out.resize(src.len/8, 0);
    for i in out.len { out[i] = binary::u64le(src, i*8); }
}

fn read(r: Reader&, data: const u8[:], out: i64[>..]&) {
    let src = take(r, data, 8);
    out.clear();
    for i in src.len/8 { out.push(binary::u64le(src, i*8) as! i64); }
}
fn read(r: Reader&, data: const u8[:], out: code::Instruction[>..]&) {
    let src = take(r, data, 16);
    out.clear();
    for i in src.len/16 {
        let low = binary::u64le(src, i*16);
        let high = binary::u64le(src, i*16+8);
        out.push(code::Instruction {
            op: low as! u8, size: (low >> 8) as! u8, a: (low >> 16) as! u16, b: (low >> 32) as! u16, c: (low >> 48) as! u16,
            imm: high as! i32, target: (high >> 32) as! i32,
        });
    }
}

// Take the tables of a file with a proper hash. False leaves `lang` unusable.
// Load it again before anything else.
fn unpack(lang: Language&, data: const u8[:]) -> bool {
    if data.len < HEADER || !starts_with(data, MAGIC) || binary::u64le(data, 8) != VERSION ||
       binary::u64le(data, 16) != hash(data[HEADER..]) { return false; }
    renew(lang);
    var r = Reader { at: HEADER, .. };
    scalars(lang) { value => { value = take_word(r, data) as! i64; } };
    sections(lang) { table => read(r, data, table) };
    r.ok && r.at == data.len
}

// The same with a check of every index, for a grammar that is new.
fn decode(lang: Language&, data: const u8[:]) -> bool { unpack(lang, data) && valid(lang) }

fn load(lang: Language&, file: const u8[:]) -> bool {
    var data: u8[>..] = [];
    path::load(file, data) && unpack(lang, data)
}

// ---- validation ----------------------------------------------------------

fn below<T>(items: const T[:], limit: i64) -> bool {
    for item in items { if item >= limit { return false; } }
    true
}

fn valid(lang: const Language&) -> bool {
    valid_counts(lang) && valid_names(lang) && valid_actions(lang) && valid_parse_table(lang) &&
        valid_symbols(lang) && valid_lex_modes(lang) && valid_lexer(lang) && valid_scanner(lang)
}

fn valid_counts(lang: const Language&) -> bool {
    let symbols = total_symbol_count(lang);
    lang.abi_version >= 13 && lang.abi_version <= 15 &&
        lang.symbol_count > 0 && lang.alias_count >= 0 && symbols < ERROR_REPEAT &&
        lang.token_count > 0 && lang.token_count <= lang.symbol_count &&
        lang.external_token_count >= 0 && lang.external_token_count <= lang.token_count &&
        lang.state_count > 0 && lang.state_count <= 65536 &&
        lang.large_state_count >= 0 && lang.large_state_count <= lang.state_count &&
        lang.production_id_count >= 0 && lang.production_id_count <= 65536 &&
        lang.field_count >= 0 && lang.field_count < 65536 &&
        lang.max_alias_sequence_length >= 0 && lang.max_alias_sequence_length < 65536 &&
        lang.keyword_capture_token >= 0 && lang.keyword_capture_token < lang.token_count &&
        lang.max_reserved_word_set_size >= 0 && lang.max_reserved_word_set_size < 65536 &&
        lang.supertype_count >= 0 && lang.supertype_count == lang.supertype_symbols.len &&
        lang.parse_table.len == lang.large_state_count*lang.symbol_count &&
        lang.small_parse_table_map.len == lang.state_count-lang.large_state_count &&
        lang.symbol_metadata.len == symbols && lang.public_symbol_map.len == symbols &&
        lang.lex_modes.len == lang.state_count*3 &&
        (lang.abi_version < 14 || lang.primary_state_ids.len == lang.state_count)
}

fn valid_name_table(at: const u32[:], names: const u8[:], count: i64) -> bool {
    if at.len != count+1 || at[0] != 0 || at[count] != names.len { return false; }
    for i in count { if at[i+1] <= at[i] || at[i+1] > names.len || names[at[i+1]-1] != 0 { return false; } }
    true
}

fn valid_names(lang: const Language&) -> bool {
    valid_name_table(lang.symbol_name_at, lang.symbol_names, total_symbol_count(lang)) &&
        (lang.field_count == 0 || valid_name_table(lang.field_name_at, lang.field_names, lang.field_count+1))
}

// Entries and their actions alternate, so a single walk checks them all.
// `action_heads` then tells a table value that points at an entry.
var action_heads: bool[>..] = [];

fn valid_actions(lang: const Language&) -> bool {
    action_heads.clear();
    action_heads.resize(lang.parse_actions.len, false);
    var at = 0;
    while at < lang.parse_actions.len {
        action_heads[at] = true;
        let past = at+1+entry_count(lang.parse_actions[at]);
        if past > lang.parse_actions.len { return false; }
        for action in lang.parse_actions[at+1..past] { if !valid_action(lang, action) { return false; } }
        at = past;
    }
    at > 0 && entry_count(lang.parse_actions[0]) == 0 && !entry_reusable(lang.parse_actions[0])
}

fn valid_action(lang: const Language&, action: u64) -> bool {
    match action_type(action) {
        SHIFT => shift_state(action) < lang.state_count,
        REDUCE => {
            let production = reduce_production_id(action);
            reduce_symbol(action) >= lang.token_count && reduce_symbol(action) < lang.symbol_count &&
                (production == 0 || production < lang.production_id_count) &&
                (production == 0 || reduce_child_count(action) <= lang.max_alias_sequence_length)
        },
        ACCEPT, RECOVER => true,
        _ => false,
    }
}

fn valid_value(lang: const Language&, symbol: i64, value: i64) -> bool {
    if symbol < lang.token_count { value < action_heads.len && action_heads[value] }
    else { value < lang.state_count }
}

fn valid_parse_table(lang: const Language&) -> bool {
    var at = 0;
    for _ in lang.large_state_count {
        let row = lang.parse_table[at..at+lang.symbol_count];
        for value, symbol in row { if value != 0 && !valid_value(lang, symbol, value) { return false; } }
        at += lang.symbol_count;
    }
    for start in lang.small_parse_table_map { if !valid_small_state(lang, start) { return false; } }
    true
}

fn valid_small_state(lang: const Language&, start: i64) -> bool {
    let table = lang.small_parse_table[..];
    if start >= table.len { return false; }
    var at = start+1;
    for _ in table[start] {
        if at+2 > table.len { return false; }
        let value = table[at];
        let first = at+2;
        at = first+table[at+1];
        if at == first || at > table.len { return false; }
        for symbol in table[first..at] {
            if symbol >= lang.symbol_count || !valid_value(lang, symbol, value) { return false; }
        }
    }
    true
}

fn valid_slices(slices: const u32[:], limit: i64) -> bool {
    for slice in slices { if (slice & 0xffff) as i64+(slice >> 16) > limit { return false; } }
    true
}

fn valid_symbols(lang: const Language&) -> bool {
    let symbols = total_symbol_count(lang);
    for entry in lang.field_map_entries { if entry_field(entry) > lang.field_count { return false; } }
    below(lang.public_symbol_map[..], symbols) &&
        lang.alias_sequences.len == lang.production_id_count*lang.max_alias_sequence_length &&
        below(lang.alias_sequences[..], symbols) && valid_alias_map(lang) &&
        lang.field_map_slices.len == (if lang.field_count > 0 { lang.production_id_count } else { 0 }) &&
        valid_slices(lang.field_map_slices[..], lang.field_map_entries.len) &&
        below(lang.primary_state_ids[..], lang.state_count) &&
        below(lang.supertype_symbols[..], symbols) && below(lang.supertype_map_entries[..], symbols) &&
        valid_slices(lang.supertype_map_slices[..], lang.supertype_map_entries.len)
}

fn valid_alias_map(lang: const Language&) -> bool {
    var at = 0;
    while at < lang.alias_map.len {
        if lang.alias_map[at] == 0 { return true; }
        if at+2 > lang.alias_map.len { return false; }
        let past = at+2+lang.alias_map[at+1];
        if past > lang.alias_map.len || !below(lang.alias_map[at+2..past], total_symbol_count(lang)) { return false; }
        at = past;
    }
    false
}

fn valid_lex_modes(lang: const Language&) -> bool {
    let tokens = lang.external_token_count;
    if lang.external_symbol_map.len != tokens || !below(lang.external_symbol_map[..], lang.symbol_count) ||
       (tokens > 0 && lang.external_states.len % tokens != 0) { return false; }
    for state in lang.state_count {
        let mode = lex_mode_for_state(lang, state);
        // Error recovery reads tokens in state zero, so it needs a lexer.
        if (mode.lex_state >= lang.lex_states && (mode.lex_state != NO_LEX_STATE || state == 0)) ||
           (mode.external_lex_state > 0 && (mode.external_lex_state+1)*tokens > lang.external_states.len) ||
           (mode.external_lex_state > 0 && tokens == 0) ||
           (mode.reserved_word_set_id > 0 &&
            (mode.reserved_word_set_id+1)*lang.max_reserved_word_set_size > lang.reserved_words.len) { return false; }
    }
    true
}

// Characters 0 to 127, the end of input and an invalid byte have a column
// each in lex_columns. Other characters are found in the lex_wide lists.
const LEX_COLUMNS = 130;
const LEX_NONE = 0xffffffff;
const LEX_SKIP = 0x80000000;

fn valid_lexer(lang: const Language&) -> bool {
    let total = lang.lex_states+lang.keyword_states;
    let sets = lang.lex_columns.len/LEX_COLUMNS;
    if lang.lex_states <= 0 || lang.keyword_states < 0 || lang.lex_state_at.len != total ||
       lang.lex_columns.len != sets*LEX_COLUMNS || lang.lex_wide_at.len != sets+1 ||
       lang.lex_wide_at[sets] != lang.lex_wide_start.len ||
       lang.lex_wide_start.len != lang.lex_wide_class.len ||
       (lang.keyword_capture_token > 0 && lang.keyword_states == 0) { return false; }
    // Every set has a class for character 128 onwards.
    var classes: i64[>..] = [];
    for set in sets {
        let first: i64 = lang.lex_wide_at[set];
        let past: i64 = lang.lex_wide_at[set+1];
        if first >= past || past > lang.lex_wide_start.len || lang.lex_wide_start[first] != 128 { return false; }
        for i in first+1..past { if lang.lex_wide_start[i] <= lang.lex_wide_start[i-1] { return false; } }
        var most = 0;
        for class in lang.lex_columns[set*LEX_COLUMNS..(set+1)*LEX_COLUMNS] { most = max(most, class); }
        for class in lang.lex_wide_class[first..past] { most = max(most, class); }
        classes.push(most);
    }
    for start, state in lang.lex_state_at {
        if start >= lang.lex_code.len { return false; }
        let head = lang.lex_code[start];
        let set = head >> 16;
        if set >= sets || (head & 0xffff != ERROR && head & 0xffff >= lang.token_count) { return false; }
        let first = start+1;
        let past = first+classes[set]+1;
        if past > lang.lex_code.len { return false; }
        let keyword = state >= lang.lex_states;
        for move in lang.lex_code[first..past] {
            if move == LEX_NONE { continue; }
            let target: i64 = move & 0x7fffffff;
            if target >= total || (target >= lang.lex_states) != keyword { return false; }
        }
    }
    true
}

// The machine checks what a scanner does to memory. That it stays in its
// code, tables and registers is checked here.
fn valid_scanner(lang: const Language&) -> bool {
    if !ports::is_valid(lang.scan_port, lang.external_token_count) { return false; }
    let code = lang.scan_code[..];
    if lang.scan_entries.len == 0 { return code.len == 0 && lang.scan_functions.len == 0; }
    if lang.scan_entries.len != 5 || code.len == 0 || code.len > code::MAX_CODE || lang.scan_tables.len > code::MAX_TABLES || lang.scan_functions.len > code::MAX_FUNCTIONS ||
       lang.scan_constants.len > code::MAX_CONSTANTS || lang.scan_data.len+lang.external_states.len > code::MAX_DATA { return false; }
    if code::shape(code[code.len-1].op) & code::ENDS == 0 { return false; }
    for &i in code { if !valid_instruction(lang, i) { return false; } }
    for entry in lang.scan_functions { if entry < NATIVE_ENTRY && entry >= code.len { return false; } }
    below(lang.scan_tables[..], code.len) && below(lang.scan_entries[..], code.len)
}

fn is_register(number: i32) -> bool { number >= 0 && number < code::WINDOW }

fn valid_instruction(lang: const Language&, i: const code::Instruction&) -> bool {
    let shape = code::shape(i.op);
    let code_len = lang.scan_code.len;
    if (shape & (code::DEFINES|code::USES_A) != 0 && i.a >= code::WINDOW) || (shape & code::USES_B != 0 && i.b >= code::WINDOW) ||
       (shape & code::USES_C != 0 && i.c >= code::WINDOW) { return false; }
    if shape & code::HAS_CONSTANT != 0 && (i.imm < 0 || i.imm >= lang.scan_constants.len) { return false; }
    if shape & code::HAS_SET != 0 && (i.imm < 0 || i.imm >= lang.scan_constants.len-1) { return false; }
    if shape & code::JUMPS != 0 && (i.target < 0 || i.target >= code_len) { return false; }
    match i.op {
        code::CALL, code::ASK => i.b < code::WINDOW && i.c < code::WINDOW && is_register(i.imm) && i.target >= 0 && i.target < code_len,
        code::CALL_POINTER => i.b < code::WINDOW && is_register(i.imm) && is_register(i.target),
        code::SWITCH => i.target >= 0 && i.target < lang.scan_tables.len-i.b,
        code::ADVANCE => i.a < code::WINDOW && i.b < code::WINDOW,
        code::ENTER => i.imm >= 0,
        code::BATCH => i.target >= 0 && i.target < code_len && lang.scan_code[i.target].op >= code::STEP_S32 && lang.scan_code[i.target].op < code::PAST_STEP,
        _ => true,
    }
}
