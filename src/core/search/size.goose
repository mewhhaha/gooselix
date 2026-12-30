// NFA size accounting for helix-stdx/src/rope.rs. The editor uses
// regex-automata's forward and reverse Thompson compilers. Gooselix
// evaluates Unicode code points directly, so derive the equivalent
// byte-state costs separately. See LICENSE.regex.
namespace hxre;

import std;
import core.search.classes;
import core.search.program;

// regex-automata's two Thompson builders have separate 10 MiB limits.
// A forward sparse state costs 32 bytes plus 8 per transition. Reverse
// Unicode classes use a union, an exit and a byte state per shared UTF-8
// prefix. Simple-fold classes have at most four scalar members.
inline fn scalar_size(ch: i64) -> i64 {
    if ch < 128 { return 1; }
    if ch < 2048 { return 2; }
    if ch < 65536 { return 3; }
    return 4;
}

fn literal_cost(ch: i64, flags: i64) -> i64, i64 {
    let literal = 32*scalar_size(ch);
    if (flags & IGNORE_CASE) == 0 { return literal,literal; }
    if ch < 128 {
        if ch < 'a' || ch > 'z' { return literal,literal; }
        if (flags & ASCII) == 0 {
            if ch == 'k' { return 168,236; }
            if ch == 's' { return 128,204; }
        }
        return 80,80;
    }
    if (flags & ASCII) != 0 || next_fold(ch) == ch { return literal,literal; }
    var ranges = 1;
    var edges = scalar_size(ch);
    var prev = ch;
    // fold() chose the lowest non-ASCII member. next_fold visits the
    // equivalence class in ascending order, wrapping at its last member.
    var item = next_fold(ch);
    while item != ch {
        let width = scalar_size(item);
        let diff = prev^item;
        if item != prev+1 || diff >= 64 {
            ranges += 1;
            var bytes = width;
            if scalar_size(prev) == width {
                while bytes > 1 && (diff >> (6*(bytes-1))) == 0 { bytes -= 1; }
            }
            edges += bytes;
        }
        prev = item;
        item = next_fold(item);
    }
    return 64+40*edges-32*ranges,64+32*edges+4*ranges;
}

fn literal_fits(p: const Program&, flags: i64) -> bool {
    if p.workspace || p.ops.len <= 16384 { return true; }
    var forward = 208;
    var reverse = 144;
    var last = -1;
    var f = 0;
    var r = 0;
    for op in p.ops {
        if op.kind == Kind.Accept { continue; }
        if op.kind == Kind.Save { forward += 32; continue; }
        if op.kind == Kind.Look { forward += 32; reverse += 32; continue; }
        if op.value != last {
            last = op.value;
            f,r = literal_cost(last,flags);
        }
        forward += f;
        reverse += r;
        if forward > NFA_LIMIT || reverse > NFA_LIMIT { return false; }
    }
    return forward <= NFA_LIMIT && reverse <= NFA_LIMIT;
}

fn leading_byte(ch: i64) -> i64 {
    if ch < 128 { return ch; }
    if ch < 2048 { return 0xC0 | (ch >> 6); }
    if ch < 65536 { return 0xE0 | (ch >> 12); }
    return 0xF0 | (ch >> 18);
}

// Split an inclusive scalar range at UTF-8 length changes, the surrogate
// gap, and partially covered continuation-byte blocks. Each resulting
// sequence is a Cartesian product of byte ranges (regex-syntax/src/utf8.rs).
fn sequence_end(start: i64, last: i64) -> i64 {
    if start < 128 { return min(last,127); }
    var stop = last;
    if start < 0x800 { stop = min(stop,0x7ff); }
    else if start < 0xd800 { stop = min(stop,0xd7ff); }
    else if start < 0x10000 { stop = min(stop,0xffff); }
    for n in 1..4 {
        let mask = (1 << (6*n))-1;
        if (start & ~mask) == (stop & ~mask) { break; }
        if (start & mask) != 0 { return start | mask; }
        if (stop & mask) != mask { stop = (stop & ~mask)-1; }
    }
    return stop;
}

struct Suffix { key: i64 = -1, id: i64 = 0 }

// Reverse UTF-8 compilation shares suffixes within a class. A collision
// replaces the previous entry in a 1,000-slot FNV-1a cache. State IDs
// increase across classes, so an earlier class can never supply a hit.
fn byte_state(cache: Suffix[>..]&, states: i64&, from: i64, a: i64, b: i64) -> i64 {
    var hash: u64 = 14695981039346656037;
    hash = (hash ^ (from as u64))*1099511628211;
    hash = (hash ^ (a as u64))*1099511628211;
    hash = (hash ^ (b as u64))*1099511628211;
    let slot = (hash%1000) as i64;
    let key = (from << 16) | (a << 8) | b;
    if cache[slot].key == key { return cache[slot].id; }
    let id: i64 = states;
    states += 1;
    cache[slot] = Suffix { key:key,id:id };
    return id;
}

fn unicode_cost(cache: Suffix[>..]&, spans: const Interval[:], base: i64) -> i64, i64 {
    let sink = base+1;
    var states = base+2;
    var sequences = 0;
    for span in spans {
        var a = span.low;
        while a < span.high {
            if a >= 0xd800 && a < 0xe000 { a = 0xe000; continue; }
            let b = sequence_end(a,span.high-1);
            var id = byte_state(cache,states,sink,leading_byte(a),leading_byte(b));
            var shift = (scalar_size(a)-2)*6;
            while shift >= 0 {
                let x = 128 | ((a>>shift)&63);
                let y = 128 | ((b>>shift)&63);
                id = byte_state(cache,states,id,x,y);
                shift -= 6;
            }
            sequences += 1;
            a = b+1;
        }
    }
    return states-base,4*sequences;
}

fn classes_fit(p: const Program&) -> bool {
    // grep-regex uses a tenfold larger NFA limit for project searches.
    let limit = if p.workspace { NFA_LIMIT*10 } else { NFA_LIMIT };
    // Ordinary expressions cannot exhaust the budget. A single scalar
    // interval contributes at most 4 KiB, a dot at most 1,036 bytes.
    var bound = 208+p.ops.len*1280;
    for op in p.ops {
        if op.kind == Kind.Class {
            let set = p.sets[op.value];
            bound += (set.past-set.first)*4096;
        }
    }
    if bound <= limit { return true; }
    var cache: Suffix[>..] = [];
    // Byte wildcard loop before an unanchored search. Include the
    // terminal match state separately so cache keys start at state 3.
    var states = 3;
    var extra = 16+32;
    // The forward prefix also saves both ends of the overall capture.
    // For byte ranges and singleton classes, the forward body is the
    // same size. A bounded quantifier adds one common exit and, when its
    // required count is zero, an empty prefix.
    var same = true;
    if p.run.atom >= 0 && p.run.high > p.run.low {
        states += 1;
        if p.run.low == 0 && p.run.high > 1 { states += 1; }
    }
    for op in p.ops {
        if op.kind == Kind.Class {
            let set = p.sets[op.value];
            let spans = p.ranges[set.first..set.past];
            if (op.flags & BYTE_MATCH) != 0 {
                states += 2;
                extra += 8*spans.len;
            } else if spans.len == 1 && spans[0].high == spans[0].low+1 {
                states += scalar_size(spans[0].low);
            } else if spans.len == 0 || spans[spans.len-1].high <= 128 {
                states += 2;
                extra += 8*spans.len;
            } else {
                same = false;
                if cache.len == 0 { cache.resize(1000,Suffix {}); }
                let count,edges = unicode_cost(cache,spans,states);
                states += count;
                extra += edges;
            }
        } else if op.kind == Kind.Dot {
            // All Unicode scalars, optionally excluding LF and CR.
            let excluded = if (op.flags & DOT_ALL) != 0 { 0 }
                           else if (op.flags & CRLF) != 0 { 2 } else { 1 };
            if (op.flags & BYTE_MATCH) != 0 {
                states += 2;
                extra += 8*(1+excluded);
            } else {
                same = false;
                states += 29+excluded;
                extra += 4*(9+excluded);
            }
        } else if op.kind == Kind.Literal {
            let forward,cost = literal_cost(op.value,op.flags);
            if forward != cost { same = false; }
            states += cost/32;
            extra += cost%32;
        } else if op.kind == Kind.Look { states += 1; }
        else if op.kind == Kind.Split { states += 1; extra += 8; }
        if states*32+extra > limit { return false; }
    }
    return !same || states*32+extra+64 <= limit;
}
