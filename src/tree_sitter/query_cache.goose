// Compiled queries in the cache directory of the user. To compile one takes
// up to 25 ms, mostly for a look at the whole parse table of its grammar. A
// file serves only the same source, grammar file and editor executable. Any
// failure just means to compile again.
namespace query;

import std;
import platform.linux;
import binary;
import stdx.fs;
import stdx.path;
import tree_sitter.language;
import tree_sitter.query;
import tree_sitter.query_parse;

const MAGIC = 0x3151_5354_6573_6f67;        // "goseTSQ1"
const HEADER = 24;

// Applies F to each number of a record.
fn fields<F>(x: QueryStep&) {
    F(&x.symbol); F(&x.supertype); F(&x.field);
    for &id in x.captures { F(&id); }
    F(&x.depth); F(&x.alternative); F(&x.negated_fields); F(&x.flags);
}
fn fields<F>(x: PatternEntry&) { F(&x.step); F(&x.pattern); F(&x.rooted); }
fn fields<F>(x: QuerySlice&) { F(&x.offset); F(&x.len); }
fn fields<F>(x: QueryPattern&) {
    fields(x.steps) { F(it) };
    fields(x.predicates) { F(it) };
    F(&x.start_byte); F(&x.end_byte); F(&x.non_local);
}
fn fields<F>(x: PredicateStep&) { F(&x.kind); F(&x.value); }
fn fields<F>(x: StepOffset&) { F(&x.byte); F(&x.step); }
fn fields<F>(x: u16&) { F(x); }
fn fields<F>(x: u8&) { F(x); }

// Applies F to each table and a record to fill it with.
fn tables<F>(b: QueryBuilder&) {
    let none = QuerySlice { offset: 0, len: 0 };
    F(&b.steps, QueryStep {});
    F(&b.pattern_map, PatternEntry { step: 0, pattern: 0, rooted: false });
    F(&b.patterns, QueryPattern { steps: none, predicates: none, start_byte: 0, .. });
    F(&b.predicates, PredicateStep { kind: 0, value: 0 });
    F(&b.step_offsets, StepOffset { byte: 0, step: 0 });
    F(&b.negated_fields, 0 as u16);
    F(&b.rootless_repeats, 0 as u16);
    F(&b.capture_names, none);
    F(&b.strings, none);
    F(&b.text, 0 as u8);
    F(&b.quantifiers, 0 as u8);
    F(&b.quantifier_rows, none);
}

fn word(x: bool) -> u32 { if x { 1 } else { 0 } }
fn word(x: u8) -> u32 { x }
fn word(x: u16) -> u32 { x }
fn word(x: u32) -> u32 { x }
fn assign(x: bool&, value: u32) { x = value != 0; }
fn assign(x: u8&, value: u32) { x = value as! u8; }
fn assign(x: u16&, value: u32) { x = value as! u16; }
fn assign(x: u32&, value: u32) { x = value; }

fn put(out: u8[>..]&, value: u32) { for i in 4 { out.push((value >> (i * 8)) as! u8); } }
fn put(out: u8[>..]&, value: u64) { for i in 8 { out.push((value >> (i * 8)) as! u8); } }

fn encode(b: QueryBuilder&, key: u64, out: u8[>..]&) {
    var body: u8[>..] = [];
    put(body, b.wildcard_roots as u32);
    tables(b) { table, _ =>
        put(body, table.len as u32);
        for &record in table { fields(record) { put(body, word(it)) }; }
    };
    put(out, MAGIC as u64);
    put(out, key);
    put(out, hash(body));
    out.append(body);
}

fn decode(b: QueryBuilder&, key: u64, data: const u8[:]) -> bool {
    if data.len < HEADER || binary::u64le(data, 0) != MAGIC || binary::u64le(data, 8) != key ||
       binary::u64le(data, 16) != hash(data[HEADER..]) { return false; }
    clear(b);
    b.wildcard_roots = binary::u32le(data, HEADER);
    var at = HEADER + 4;
    tables(b) { table, blank =>
        table.resize(binary::u32le(data, at), blank);
        at += 4;
        for &record in table {
            fields(record) { value =>
                assign(value, binary::u32le(data, at));
                at += 4;
            };
        }
    };
    at == data.len
}

struct CacheKey { name: u64 = 0, value: u64 = 0 }

// The file name depends on the source, which changes rarely. A new grammar or
// editor replaces the file.
fn cache_key(grammar: const u8[:], source: const u8[:]) -> CacheKey {
    let name = hash_combine(hash(path::basename(grammar)), hash(source));
    var value = hash(source);
    for file in [grammar, "/proc/self/exe"] {
        let meta = path::metadata(file);
        for number in [meta.device, meta.inode, meta.size, meta.mtime] { value = hash_combine(value, hash(number)); }
    }
    CacheKey { name: name, value: value }
}

fn cache_file(key: CacheKey, out: u8[>..]&) -> bool {
    if !path::base_dir("XDG_CACHE_HOME", ".cache", out) { return false; }
    out.append("/helix/goose-helix-queries/");
    for i in 16 { out.push("0123456789abcdef"[(key.name >> (i * 4)) & 15]); }
    true
}

fn restore(b: QueryBuilder&, key: CacheKey) -> bool {
    var file: u8[>..] = [];
    var data: u8[>..] = [];
    cache_file(key, file) && path::load(file, data) && decode(b, key.value, data)
}

// A torn file has the wrong hash, so there is no need to wait for the disk.
fn save(b: QueryBuilder&, key: CacheKey) {
    var file: u8[>..] = [];
    if !cache_file(key, file) || !path::mkdir_all(path::parent(file)) { return; }
    var data: u8[>..] = [];
    encode(b, key.value, data);
    var temporary: u8[>..] = [];
    let fd = disk::temporary(file, "", temporary);
    if fd < 0 { return; }
    let written = disk::write(fd, data) == 0;
    if unix::hx_close(fd) != 0 || !written || unix::hx_replace(temporary, file) != 0 { let _ = unix::hx_unlink(temporary); }
}
