// File pairs for gix-diff/src/rewrites/tracker.rs. Porcelain supplies the
// exact object names from each side of the tree-to-index comparison.
namespace vcs;

import std;

let REGULAR: u8 = 1;
let LINK: u8 = 2;
let NO_REWRITE: u8 = 0;
let INDEX_CONTENTS: const u8[:] = "cat-file\x00--batch";
let RENAME_PAIRS: i64 = 1000;

fn empty_blob(oid: const u8[:]) -> bool {
    oid == "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391" ||
    oid == "473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813"
}

fn valid_oid(oid: const u8[:]) -> bool {
    if oid.len != 40 && oid.len != 64 { return false; }
    for digit in oid {
        if !((digit >= '0' && digit <= '9') || (digit >= 'a' && digit <= 'f')) { return false; }
    }
    true
}

struct Rewrite {
    entry: i64, oid: const u8[:], mode: u8,
    partner: i64 = -1,
    a: i64 = 0, b: i64 = 0,
}

fn oid_order(a: const u8[:], b: const u8[:]) -> i64 {
    for i in min(a.len, b.len) {
        if a[i] != b[i] { return (a[i] as i64) - b[i]; }
    }
    a.len - b.len
}

fn rewrite_order(a: Rewrite, b: Rewrite) -> i64 {
    let order = oid_order(a.oid, b.oid);
    if order != 0 { return order; }
    (a.mode as i64) - b.mode
}

fn earlier(a: Rewrite, b: Rewrite) -> bool {
    let order = rewrite_order(a, b);
    order < 0 || (order == 0 && a.entry < b.entry)
}

fn wants_blob(item: Rewrite) -> bool {
    item.partner < 0 && item.mode == REGULAR && !empty_blob(item.oid)
}

// Match identical files in one merge pass, including duplicate contents.
// Keep empty blobs and unmatched links in the candidate count, even though
// only nonempty regular files go on to the similarity pass.
fn pair_objects(sources: Rewrite[:], targets: Rewrite[:]) -> bool {
    if sources.len == 0 || targets.len == 0 { return false; }
    sort(sources) { a, b => earlier(a, b) };
    sort(targets) { a, b => earlier(a, b) };
    var cursor = 0;
    var pairs = 0;
    for &dest in targets {
        if empty_blob(dest.oid) { continue; }
        while cursor < sources.len && rewrite_order(sources[cursor], dest) < 0 { cursor++; }
        if cursor == sources.len { break; }
        if rewrite_order(sources[cursor], dest) == 0 {
            sources[cursor].partner = dest.entry;
            dest.partner = sources[cursor].entry;
            cursor++;
            pairs++;
        }
    }
    if (sources.len - pairs) * (targets.len - pairs) > RENAME_PAIRS { return false; }
    for src in sources {
        if wants_blob(src) {
            for dest in targets { if wants_blob(dest) { return true; } }
            break;
        }
    }
    false
}

struct BatchBlob {
    oid: const u8[:] = "",
    a: i64 = 0, b: i64 = 0,
}

// The payload may contain both line breaks and NULs. Use only its declared
// length, and reject a partial header or a truncated final record.
fn next_blob(blobs: const u8[:], p: i64&) -> BatchBlob, bool {
    if p >= blobs.len { return BatchBlob {}, false; }
    let delimiter = if blobs[blobs.len - 1] == 0 { "\x00" } else { "\n" };
    let length = find(blobs[p..], delimiter);
    if length < 0 { return BatchBlob {}, false; }
    let header = blobs[p..p + length];
    p += length + 1;
    let fields = split(header, ' ');
    if fields.len < 2 || !valid_oid(fields[0]) { return BatchBlob {}, false; }
    var blob = BatchBlob { oid: fields[0], .. };
    if fields.len == 2 && fields[1] == "missing" { return blob, true; }
    if fields.len != 3 { return BatchBlob {}, false; }
    let size, ok = parse_int(fields[2]);
    if !ok || size < 0 || size >= blobs.len - p || blobs[p + size] != delimiter[0] {
        return BatchBlob {}, false;
    }
    if fields[1] == "blob" { blob.a = p; blob.b = p + size; }
    p += size + 1;
    return blob, true;
}

fn request_blobs(items: const Rewrite[:], out: u8[>..]&) {
    for item in items { if wants_blob(item) { format(out, item.oid, "\n"); } }
}

fn read_blobs(items: Rewrite[:], blobs: const u8[:], at: i64&) -> bool {
    for &item in items {
        if !wants_blob(item) { continue; }
        let blob, ok = next_blob(blobs, at);
        if !ok || blob.oid != item.oid { return false; }
        item.a = blob.a;
        item.b = blob.b;
    }
    true
}
