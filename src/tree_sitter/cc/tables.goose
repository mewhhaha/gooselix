// Reads the tables of a generated parser.c into a Language record. The
// generator has kept its output format stable from ABI 13 to 15, apart from
// optional tables and macro arguments. Anything unknown is an error.
namespace generated;
import std;
import os;
import tree_sitter.language;
import tree_sitter.cc.source;
import tree_sitter.cc.automata;

fn read_parser(src: Source&, auto: Automata&, lang: language::Language&, scanner: u8[>..]&) -> bool {
    while peek(src) != 0 {
        if accept(src, '#') { directive(src); continue; }
        // Closes extern "C".
        if accept(src, '}') || accept(src, ';') { continue; }
        let first = word(src);
        if first == "enum" { enumerators(src); continue; }
        if first == "extern" && accept(src, '"') {
            src.at += 2;
            expect(src, '{');
            continue;
        }
        declaration(src, auto, lang, scanner);
    }
    finish(src, lang);
    true
}

fn directive(src: Source&) {
    if accept_word(src, "define") {
        let first = src.at+1;
        let past = first+word(src).len;
        // Only numbers matter. The rest are function-like macros and
        // attributes that differ between compilers.
        while src.text[src.at] == ' ' || src.text[src.at] == '\t' { src.at += 1; }
        if CLASS[src.text[src.at]] & DIGIT != 0 { define_at(src, first, past-first, CONSTANT, number(src)); }
    }
    skip_line(src);
}

fn enumerators(src: Source&) {
    if at_word(src) { let _ = word(src); }
    expect(src, '{');
    var next = 0;
    while !accept(src, '}') {
        let name = word(src);
        let at = src.at-name.len;
        if accept(src, '=') { next = value(src); }
        define_at(src, at, name.len, CONSTANT, next);
        next += 1;
        if !accept(src, ',') { expect(src, '}'); break; }
    }
    expect(src, ';');
}

// The last name before a bracket is the one declared.
fn declaration(src: Source&, auto: Automata&, lang: language::Language&, scanner: u8[>..]&) {
    var name: const u8[:] = src.text[..0];
    var at = 0;
    loop {
        if at_word(src) { name = word(src); at = src.at-name.len; continue; }
        if accept(src, '*') { continue; }
        break;
    }
    if name.len == 0 { fail(src, "expected a declaration"); }
    if peek(src) == '(' {
        while !accept(src, ')') { if src.text[src.at] == 0 { fail(src, "unterminated declaration"); } src.at += 1; }
        if accept(src, ';') { return; }
        expect(src, '{');
        if name == "ts_lex" { automaton(src, auto, lang, false); }
        else if name == "ts_lex_keywords" { automaton(src, auto, lang, true); }
        else if accept_word(src, "return") { character_function(src, auto, at, name.len); }
        else { language_record(src, lang, scanner); }
        return;
    }
    while accept(src, '[') {
        while !accept(src, ']') { if src.text[src.at] == 0 { fail(src, "unterminated declaration"); } src.at += 1; }
    }
    expect(src, '=');
    if ends_with(name, "character_set") || contains_set_number(name) { character_table(src, auto, at, name.len); }
    else { table(src, lang, name); }
    expect(src, ';');
}

// sym_identifier_character_set_12
fn contains_set_number(name: const u8[:]) -> bool {
    var past = name.len;
    while past > 0 && ascii::is_digit(name[past-1]) { past -= 1; }
    past < name.len && ends_with(name[..past], "_character_set_")
}

fn table(src: Source&, lang: language::Language&, name: const u8[:]) {
    let symbols = constant(src, "SYMBOL_COUNT");
    if name == "ts_symbol_names" { names(src, lang.symbol_name_at, lang.symbol_names, symbols+constant(src, "ALIAS_COUNT")); }
    else if name == "ts_field_names" { names(src, lang.field_name_at, lang.field_names, constant(src, "FIELD_COUNT")+1); }
    else if name == "ts_symbol_map" { list(src, lang.public_symbol_map); }
    else if name == "ts_symbol_metadata" { metadata(src, lang.symbol_metadata); }
    else if name == "ts_alias_sequences" { rows(src, lang.alias_sequences, constant(src, "MAX_ALIAS_SEQUENCE_LENGTH")); }
    else if name == "ts_non_terminal_alias_map" { list(src, lang.alias_map); }
    else if name == "ts_primary_state_ids" { list(src, lang.primary_state_ids); }
    else if name == "ts_field_map_slices" { slices(src, lang.field_map_slices); }
    else if name == "ts_field_map_entries" { field_entries(src, lang.field_map_entries); }
    else if name == "ts_lex_modes" { lex_modes(src, lang.lex_modes); }
    else if name == "ts_parse_table" { parse_table(src, lang.parse_table, symbols); }
    else if name == "ts_small_parse_table" { small_parse_table(src, lang.small_parse_table); }
    else if name == "ts_small_parse_table_map" { list(src, lang.small_parse_table_map); }
    else if name == "ts_parse_actions" { actions(src, lang.parse_actions); }
    else if name == "ts_external_scanner_symbol_map" { list(src, lang.external_symbol_map); }
    else if name == "ts_external_scanner_states" { rows(src, lang.external_states, constant(src, "EXTERNAL_TOKEN_COUNT")); }
    else if name == "ts_reserved_words" { rows(src, lang.reserved_words, constant(src, "MAX_RESERVED_WORD_SET_SIZE")); }
    else if name == "ts_supertype_symbols" { list(src, lang.supertype_symbols); }
    else if name == "ts_supertype_map_slices" { slices(src, lang.supertype_map_slices); }
    else if name == "ts_supertype_map_entries" { list(src, lang.supertype_map_entries); }
    else { fail(src, "unknown table"); }
}

// ---- table contents ------------------------------------------------------

// The largest table is a few megabytes. A designator or a count beyond this
// limit is a damaged file rather than a grammar.
const MAX_CELLS = 1 << 26;

fn store<T>(src: Source&, out: T[>..]&, at: i64, item: i64) {
    if at >= out.len {
        if at >= MAX_CELLS { fail(src, "table index out of range"); }
        out.resize(at+1, 0);
    }
    out[at] = item as! T;
    if out[at] as! i64 != item { fail(src, "value out of range"); }
}

fn list<T>(src: Source&, out: T[>..]&) { each_item(src) { index => store(src, out, index, value(src)) }; }

fn rows<T>(src: Source&, out: T[>..]&, width: i64) {
    each_item(src) { row =>
        if row >= MAX_CELLS { fail(src, "table index out of range"); }
        each_item(src) { index =>
            // An empty dimension leaves `[0] = {0}` without a place.
            let item = value(src);
            if index < width { store(src, out, row*width+index, item); }
            else if item != 0 { fail(src, "table column out of range"); }
        };
        fit(src, out, (row+1)*width);
    };
}

// Both parse tables hold nearly all of the text. Read their regular lines
// `[sym_x] = ACTIONS(12),` without going through the general expression.
fn cell(src: Source&) -> i64 {
    let text = src.text[..];
    var at = src.at;
    while CLASS[text[at]] == SPACE { at += 1; }
    if text[at] == 'A' && text[at..at+8] == "ACTIONS(" { at += 8; }
    else if text[at] == 'S' && text[at..at+6] == "STATE(" { at += 6; }
    else { return value(src); }
    var number = 0;
    while CLASS[text[at]] & DIGIT != 0 { number = number*10+(text[at]-'0'); at += 1; }
    src.at = at;
    if text[at] != ')' { number = value(src); }
    expect(src, ')');
    number
}

fn parse_table(src: Source&, out: u16[>..]&, symbols: i64) {
    let states = constant(src, "LARGE_STATE_COUNT");
    if states*symbols > MAX_CELLS { fail(src, "parse table is too large"); }
    out.clear();
    out.resize(states*symbols, 0);
    each_item(src) { state =>
        if state >= states { fail(src, "state out of range"); }
        let row = out[state*symbols..(state+1)*symbols];
        each_item(src) { symbol =>
            let item = cell(src);
            if symbol >= symbols || item < 0 || item > 0xffff { fail(src, "parse table entry out of range"); }
            row[symbol] = item as! u16;
        };
    };
}

fn small_parse_table(src: Source&, out: u16[>..]&) {
    each_item(src) { index =>
        let item = cell(src);
        if index != out.len || item < 0 || item > 0xffff { fail(src, "small parse table entry out of range"); }
        out.push(item as! u16);
    };
}

struct Span { first: i64 = 0, past: i64 = 0 }

fn names(src: Source&, at: u32[>..]&, out: u8[>..]&, count: i64) {
    var text: u8[>..] = [];
    var spans: Span[>..] = [];
    spans.resize(count, Span {});
    each_item(src) { index =>
        if index >= count { fail(src, "name out of range"); }
        // The unused name of field zero.
        let first = text.len;
        if peek(src) == '"' { string(src, text); } else { let _ = value(src); }
        let zero = position(text[first..], 0);
        spans[index] = Span { first: first, past: if zero < 0 { text.len } else { first+zero } };
    };
    for span in spans {
        at.push(out.len as u32);
        out.append(text[span.first..span.past]);
        out.push(0);
    }
    at.push(out.len as u32);
}

fn metadata(src: Source&, out: u8[>..]&) {
    each_item(src) { symbol =>
        var flags = 0;
        each_field(src) { name, position =>
            if value(src) == 0 {}
            else if name == "visible" || (name.len == 0 && position == 0) { flags |= language::VISIBLE; }
            else if name == "named" || (name.len == 0 && position == 1) { flags |= language::NAMED; }
            else { flags |= language::SUPERTYPE; }
        };
        store(src, out, symbol, flags);
    };
}

fn slices(src: Source&, out: u32[>..]&) {
    each_item(src) { index =>
        var slice = 0;
        each_field(src) { name, position =>
            let length = name == "length" || (name.len == 0 && position == 1);
            slice |= (value(src) & 0xffff) << (if length { 16 } else { 0 });
        };
        store(src, out, index, slice);
    };
}

fn field_entries(src: Source&, out: u32[>..]&) {
    each_item(src) { index =>
        var entry = 0;
        each_field(src) { name, position =>
            let shift = if name == "inherited" { 24 } else { position*16 };
            entry |= value(src) << (if shift == 32 { 24 } else { shift });
        };
        store(src, out, index, entry);
    };
}

fn lex_modes(src: Source&, out: u16[>..]&) {
    each_item(src) { state =>
        store(src, out, state*3+2, 0);
        each_field(src) { name, position =>
            let column = if name == "external_lex_state" { 1 } else if name == "reserved_word_set_id" { 2 }
                else if name.len > 0 { 0 } else { position };
            store(src, out, state*3+column, value(src));
        };
    };
}

fn actions(src: Source&, out: u64[>..]&) {
    each_item(src) { index =>
        let item = if peek(src) == '{' { action_entry(src) } else { action(src) };
        if index != out.len { fail(src, "parse action out of order"); }
        out.push(item);
    };
}

// {.entry = {.count = 1, .reusable = true}}
fn action_entry(src: Source&) -> u64 {
    var count = 0;
    var is_reusable = false;
    each_field(src) { outer, _ =>
        each_field(src) { name, position =>
            let item = value(src);
            if name == "count" || (name.len == 0 && position == 0) { count = item; } else { is_reusable = item != 0; }
        };
    };
    if count < 0 || count > 255 { fail(src, "too many actions"); }
    language::pack_entry(count, is_reusable)
}

fn shifted(src: Source&) -> i64 {
    let state = value(src);
    if state < 0 || state > 0xffff { fail(src, "state out of range"); }
    state
}

fn action(src: Source&) -> u64 {
    let kind = word(src);
    expect(src, '(');
    var result: u64 = 0;
    if kind == "SHIFT" { result = language::pack_shift(shifted(src), false, false); }
    else if kind == "SHIFT_REPEAT" { result = language::pack_shift(shifted(src), false, true); }
    else if kind == "SHIFT_EXTRA" { result = language::pack_shift(0, true, false); }
    else if kind == "ACCEPT_INPUT" { result = language::ACCEPT; }
    else if kind == "RECOVER" { result = language::RECOVER; }
    else if kind == "REDUCE" { result = reduction(src); }
    else { fail(src, "unknown parse action"); }
    expect(src, ')');
    result
}

// Older generators name the last two arguments and leave out zeros.
fn reduction(src: Source&) -> u64 {
    let symbol = value(src);
    expect(src, ',');
    let children = value(src);
    var precedence = 0;
    var production = 0;
    var position = 0;
    while accept(src, ',') {
        var named = position == 1;
        if accept(src, '.') {
            named = word(src) == "production_id";
            expect(src, '=');
        }
        if named { production = value(src); } else { precedence = value(src); }
        position += 1;
    }
    if children < 0 || children > 255 { fail(src, "too many children"); }
    if symbol < 0 || symbol > 0xffff || production < 0 || production > 0xffff { fail(src, "reduction out of range"); }
    language::pack_reduce(symbol, children, precedence, production)
}

// ---- language record -----------------------------------------------------

// Tables are recognized by name. This function supplies the rest: counts,
// the names of the external scanner functions, and the ABI 15 metadata.
fn language_record(src: Source&, lang: language::Language&, scanner: u8[>..]&) {
    while !accept(src, '=') {
        if src.text[src.at] == 0 { fail(src, "expected a language record"); }
        if at_word(src) { let _ = word(src); } else { src.at += 1; }
    }
    each_field(src) { name, _ => language_field(src, lang, scanner, name) };
    expect(src, ';');
    expect_word(src, "return");
    let _ = skip_value(src);
    expect(src, ';');
    expect(src, '}');
}

// Every count of a grammar fits in 16 bits, so products do not overflow.
fn count(src: Source&) -> i64 {
    let count = value(src);
    if count < 0 || count > 0x10000 { fail(src, "count out of range"); }
    count
}

fn language_field(src: Source&, lang: language::Language&, scanner: u8[>..]&, name: const u8[:]) {
    if name == "abi_version" || name == "version" { lang.abi_version = value(src); }
    else if name == "symbol_count" { lang.symbol_count = count(src); }
    else if name == "alias_count" { lang.alias_count = count(src); }
    else if name == "token_count" { lang.token_count = count(src); }
    else if name == "external_token_count" { lang.external_token_count = count(src); }
    else if name == "state_count" { lang.state_count = count(src); }
    else if name == "large_state_count" { lang.large_state_count = count(src); }
    else if name == "production_id_count" { lang.production_id_count = count(src); }
    else if name == "field_count" { lang.field_count = count(src); }
    else if name == "max_alias_sequence_length" { lang.max_alias_sequence_length = count(src); }
    else if name == "keyword_capture_token" { lang.keyword_capture_token = count(src); }
    else if name == "supertype_count" { lang.supertype_count = count(src); }
    else if name == "max_reserved_word_set_size" { lang.max_reserved_word_set_size = count(src); }
    else if name == "name" { string(src, lang.name); }
    else if name == "metadata" { version_fields(src, lang); }
    else if name == "external_scanner" {
        // States, symbol map, create, destroy, scan, serialize, deserialize.
        each_field(src) { _, position =>
            let function = skip_value(src);
            if position >= 2 { scanner.append(function); scanner.push(0); }
        };
    } else { let _ = skip_value(src); }
}

fn version_fields(src: Source&, lang: language::Language&) {
    each_field(src) { part, position =>
        let item = value(src);
        if part == "major_version" || (part.len == 0 && position == 0) { lang.major_version = item; }
        else if part == "minor_version" || (part.len == 0 && position == 1) { lang.minor_version = item; }
        else { lang.patch_version = item; }
    };
}

fn fit<T>(src: Source&, out: T[>..]&, count: i64) {
    if count > MAX_CELLS { fail(src, "table is too large"); }
    if out.len < count { out.resize(count, 0); }
}

// C fills the rest of a table with zeros.
fn finish(src: Source&, lang: language::Language&) {
    if lang.abi_version < 13 || lang.abi_version > 15 { fail(src, "unsupported language version"); }
    let symbols = lang.symbol_count+lang.alias_count;
    fit(src, lang.symbol_metadata, symbols);
    fit(src, lang.public_symbol_map, symbols);
    fit(src, lang.alias_sequences, lang.production_id_count*lang.max_alias_sequence_length);
    fit(src, lang.lex_modes, lang.state_count*3);
    fit(src, lang.external_symbol_map, lang.external_token_count);
    if lang.abi_version >= 14 { fit(src, lang.primary_state_ids, lang.state_count); }
    if lang.field_count > 0 { fit(src, lang.field_map_slices, lang.production_id_count); }
    if lang.small_parse_table_map.len == 0 { return; }
    fit(src, lang.small_parse_table_map, lang.state_count-lang.large_state_count);
}
