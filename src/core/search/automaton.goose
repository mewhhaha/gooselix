// A table that follows all threads of a program at once, one lookup for
// each scalar. Its rows are made when the scan first needs them. The order
// of the threads in a row gives the same match as the general matcher.
namespace hxre;

import std;
import dictionary;
import core.chars;
import core.search.classes;
import core.search.machine;
import core.search.program;

// An entry is the offset of the next row. It is negative if the scan has to
// look at it: no row yet, a byte of a longer scalar, or a state that is
// matched, idle or the end.
const UNKNOWN: i32 = -1;
const WIDE: i32 = -2;
const ROW_MASK = 0x7fffffff;
const STOP: i32 = -0x80000000;

const MAX_CELLS = 2*1024*1024;
// More instructions than this make each new state too slow.
const MAX_TABLE_OPS = 262144;

// The last three classes: an invalid byte, either end of the text, and the
// first byte of a longer scalar.
inline fn invalid_class(m: const Machine&) -> i64 { m.samples.len-2 }
inline fn edge_class(m: const Machine&) -> i64 { m.samples.len-1 }
inline fn wide_class(m: const Machine&) -> i64 { m.samples.len }

fn row_state(m: const Machine&, next: i64) -> State { m.states[(next & ROW_MASK) >> m.shift] }

struct Change { at: i64, key: u64 }

inline fn test_key(id: i64) -> u64 { hash_mix(hash(id)+0x9e3779b97f4a7c15) }

fn add_range(changes: Change[>..]&, low: i64, high: i64, key: u64) {
    changes.push(Change { at: low, key: key });
    changes.push(Change { at: high, key: ~key+1 });
}

fn add_literal(changes: Change[>..]&, op: Op, key: u64) {
    var ch = op.value;
    loop {
        if fold(ch, op.flags) == op.value { add_range(changes, ch, ch+1, key); }
        if (op.flags & IGNORE_CASE) == 0 { return; }
        ch = next_fold(ch);
        if ch == op.value { return; }
    }
}

// Every test of the program adds its key to the scalars that it accepts.
fn collect_changes(p: const Program&, looks: i64, changes: Change[>..]&) {
    var literals = dictionary<i64, bool> {};
    var sets: bool[>..] = [];
    sets.resize(p.sets.len, false);
    var breaks = (looks & (SIDE_LF|SIDE_CR)) != 0;
    for op in p.ops {
        match op.kind {
            Class => { sets[op.value] = true; },
            Dot => { breaks = breaks || (op.flags & DOT_ALL) == 0; },
            Literal => {
                let id = (op.value << 10) | (op.flags & (IGNORE_CASE|ASCII));
                if literals.insert(id, true) { add_literal(changes, op, test_key(id)); }
            },
            _ => {}
        }
    }
    for used, i in sets {
        if !used { continue; }
        for span in p.ranges[p.sets[i].first..p.sets[i].past] {
            add_range(changes, span.low, span.high, test_key(-10-i));
        }
    }
    if breaks {
        add_range(changes, '\n', '\n'+1, test_key(-1));
        add_range(changes, '\r', '\r'+1, test_key(-2));
    }
    if (looks & (SIDE_WORD|SIDE_ASCII_WORD)) == 0 { return; }
    for ch in 128 {
        if hx::char_is_word(ch) { add_range(changes, ch, ch+1, test_key(-3)); }
    }
    if (looks & SIDE_WORD) != 0 {
        var words: Interval[>..] = [];
        property_ranges(words, WORD, 0x110000);
        for span in words {
            if span.high > 128 { add_range(changes, max(128, span.low), span.high, test_key(-4)); }
        }
    }
}

// Scalars with the same sum of keys pass the same tests and form a class.
fn divide_scalars(p: const Program&, m: Machine&) {
    var changes: Change[>..] = [Change { at: 0, key: 0 }];
    collect_changes(p, m.looks, changes);
    sort(changes) { a, b => a.at < b.at };
    m.cuts.clear();
    m.cut_classes.clear();
    m.samples.clear();
    m.sides.clear();
    m.pages.clear();
    m.page_classes.clear();
    var known = dictionary<u64, i64> {};
    var key: u64 = 0;
    for change, i in changes {
        key += change.key;
        if i+1 < changes.len && changes[i+1].at == change.at { continue; }
        let class: i64 = known.get_or_insert(key, m.samples.len);
        if class == m.samples.len {
            m.samples.push(change.at as i32);
            m.sides.push(scalar_side(change.at, m.looks) as u8);
        }
        m.cuts.push(change.at as i32);
        m.cut_classes.push(class as u16);
    }
    m.samples.append([-1, -1]);
    m.sides.append([SIDE_INVALID & m.looks, SIDE_EDGE & m.looks]);
    for &class, byte in m.classes {
        class = if byte < 128 { m.cut_classes[hx::table_index(m.cuts, byte)] } else { wide_class(m) as u16 };
    }
}

fn scalar_class(m: Machine&, ch: i64) -> i64 {
    const NONE: u16 = 0xffff;
    if m.pages.len == 0 { m.pages.resize(0x110000/64, NONE); }
    if m.pages[ch/64] == NONE {
        m.pages[ch/64] = (m.page_classes.len/64) as u16;
        let first = ch & ~63;
        var cut = hx::table_index(m.cuts, first);
        for i in 64 {
            if cut+1 < m.cuts.len && m.cuts[cut+1] == first+i { cut += 1; }
            m.page_classes.push(m.cut_classes[cut]);
        }
    }
    m.page_classes[m.pages[ch/64]*64 + (ch&63)]
}

// The class of the scalar at a place, and where the next one starts.
fn class_at(m: Machine&, text: const u8[:], at: i64) -> i64, i64 {
    if at >= text.len { return edge_class(m), at+1; }
    if text[at] < 128 { return m.classes[text[at]], at+1; }
    let ch, past = hx::decode_char(text, at);
    return (if past == at+1 { invalid_class(m) } else { scalar_class(m, ch) }), past;
}

// The class of the scalar before a place, and where that one starts.
fn class_before(m: Machine&, text: const u8[:], at: i64) -> i64, i64 {
    if at == 0 { return edge_class(m), -1; }
    if text[at-1] < 128 { return m.classes[text[at-1]], at-1; }
    let first = hx::prev_char(text[..at], at);
    if first == at-1 { return invalid_class(m), first; }
    return scalar_class(m, hx::char_at(text, first)), first;
}

// List the instructions that lead to each instruction.
fn link_sources(p: const Program&, m: Machine&) {
    m.source_starts.clear();
    m.source_starts.resize(p.ops.len+1, 0);
    for op in p.ops {
        if op.kind == Kind.Accept { continue; }
        m.source_starts[op.next]++;
        if op.kind == Kind.Split { m.source_starts[op.value]++; }
    }
    var total: i32 = 0;
    for &start in m.source_starts { total += start; start = total; }
    m.sources.clear();
    m.sources.resize(total, 0);
    // Fill each list from its end, which leaves its start behind.
    for op, pc in p.ops {
        if op.kind == Kind.Accept { continue; }
        m.source_starts[op.next]--;
        m.sources[m.source_starts[op.next]] = pc as i32;
        if op.kind == Kind.Split {
            m.source_starts[op.value]--;
            m.sources[m.source_starts[op.value]] = pc as i32;
        }
    }
}

fn prepare_table(p: const Program&, m: Machine&) {
    var looks = 0;
    for op in p.ops { if op.kind == Kind.Look { looks |= sides_of(op.value, op.flags); } }
    m.looks = looks as u8;
    m.skips = p.needles.len > 0 || p.anchored || (p.filter_start && p.prefix_filter.count <= 2) || p.end_window >= 0;
    divide_scalars(p, m);
    link_sources(p, m);
    m.taken.clear();
    m.taken.resize(p.ops.len, 0);
    if m.seen.len < p.ops.len { m.seen.resize(p.ops.len, 0); }
    m.shift = 1;
    while (1 << m.shift) <= wide_class(m) { m.shift += 1; }
    m.strikes = 0;
    m.failed = false;
    clear_table(m);
}

fn clear_table(m: Machine&) {
    m.table.clear();
    m.states.clear();
    m.members.clear();
    m.index.clear();
    m.index.resize(1024, -1);
    m.initial = [-1;192];
    m.spare = 1024;
    // The first two rows are the end of a scan, without and with a match.
    m.states.append([State {}, State { matched: true, .. }]);
    m.table.resize(2 << m.shift, STOP);
}

fn ended_row(m: const Machine&) -> i32 { (1 << m.shift) as i32 | STOP }

// The offset of a row, marked if the scan has to look at its state.
fn row_of(m: const Machine&, id: i64) -> i32 {
    let s = m.states[id];
    let idle = s.first == s.past && (!s.searching || m.skips);
    let row = (id << m.shift) as i32;
    return if s.matched || idle { row | STOP } else { row };
}

fn state_hash(members: const i32[:], s: State) -> u64 {
    var h = hash(bytes_of(members));
    for flag in [s.matched, s.searching, s.backward] { h = hash_combine(h, hash(flag)); }
    hash_combine(h, hash(s.side))
}

// Find or add the state with these flags and the threads in m.targets.
fn add_state(m: Machine&, flags: State) -> i32 {
    if m.targets.len == 0 && !flags.searching { return if flags.matched { ended_row(m) } else { STOP }; }
    let mask = m.index.len-1;
    var slot = (state_hash(m.targets, flags) & (mask as u64)) as i64;
    while m.index[slot] >= 0 {
        let s = m.states[m.index[slot]];
        if s.side == flags.side && s.matched == flags.matched && s.searching == flags.searching &&
           s.backward == flags.backward && m.members[s.first..s.past] == m.targets { return row_of(m, m.index[slot]); }
        slot = (slot+1)&mask;
    }
    let id = m.states.len;
    m.index[slot] = id as i32;
    var s = flags;
    s.first = m.members.len as i32;
    m.members.append(m.targets);
    s.past = m.members.len as i32;
    m.states.push(s);
    m.table.resize(m.table.len+(1 << m.shift), UNKNOWN);
    m.table[(id << m.shift)+wide_class(m)] = WIDE;
    if 2*m.states.len > m.index.len { grow_index(m); }
    row_of(m, id)
}

fn grow_index(m: Machine&) {
    let size = 2*m.index.len;
    m.index.clear();
    m.index.resize(size, -1);
    for s, id in m.states {
        if id < 2 { continue; }
        var slot = (state_hash(m.members[s.first..s.past], s) & ((size-1) as u64)) as i64;
        while m.index[slot] >= 0 { slot = (slot+1)&(size-1); }
        m.index[slot] = id as i32;
    }
}

// The row at the start of a scan, which depends on the scalar next to it.
fn first_row(p: const Program&, m: Machine&, side: u8, task: Task) -> i64 {
    let known: i64 = match task { Search => side, Try => side+64, Retrace => side+128 };
    if m.initial[known] == -1 {
        m.targets.clear();
        match task {
            Search => {},
            Try => { m.targets.push(p.entry as i32); },
            // The first instruction of every program is the end of a match.
            Retrace => { m.targets.push(0); },
        }
        m.initial[known] = add_state(m, State { side: side, searching: task == Task.Search, backward: task == Task.Retrace, .. });
    }
    m.initial[known] & ROW_MASK
}

fn add_target(m: Machine&, pc: i64) {
    if m.taken[pc] == m.epoch { return; }
    m.taken[pc] = m.epoch;
    m.targets.push(pc as i32);
}

inline fn accepts(p: const Program&, m: const Machine&, op: Op, class: i64) -> bool {
    let ch = m.samples[class];
    ch >= 0 && consumes(p, op, ch)
}

// Follow a thread past everything that takes no input, in the order of the
// general matcher. True if it reaches the end, which cuts off later threads.
fn advance(p: const Program&, m: Machine&, start: i64, left: i64, class: i64) -> bool {
    let right = m.sides[class];
    m.stack.clear();
    m.stack.push(start as i32);
    while m.stack.len > 0 {
        var pc: i64 = m.stack.pop();
        while m.seen[pc] != m.epoch {
            m.seen[pc] = m.epoch;
            m.effort += 1;
            let op = p.ops[pc];
            if op.kind == Kind.Accept { return true; }
            if op.kind == Kind.Split { m.stack.push(op.value as i32); }
            else if op.kind == Kind.Look {
                if !holds(op.value, op.flags, left, right) { break; }
            } else if op.kind != Kind.Save {
                if accepts(p, m, op, class) { add_target(m, skip_saves(p, op.next)); }
                break;
            }
            pc = op.next;
        }
    }
    false
}

// Follow the threads from instructions back to all that lead to them. True
// if that includes the start of the program.
fn retreat(p: const Program&, m: Machine&, class: i64, right: i64) -> bool {
    let left = m.sides[class];
    var complete = false;
    while m.stack.len > 0 {
        let pc: i64 = m.stack.pop();
        if pc == p.entry { complete = true; }
        for i in m.source_starts[pc]..m.source_starts[pc+1] {
            m.effort += 1;
            let from = m.sources[i];
            let op = p.ops[from];
            if op.kind == Kind.Split || op.kind == Kind.Save ||
               (op.kind == Kind.Look && holds(op.value, op.flags, left, right)) {
                if m.seen[from] != m.epoch {
                    m.seen[from] = m.epoch;
                    m.stack.push(from);
                }
            } else if op.kind != Kind.Look && accepts(p, m, op, class) { add_target(m, from); }
        }
    }
    complete
}

fn backward_step(p: const Program&, m: Machine&, s: State, class: i64) -> i32 {
    m.epoch += 1;
    m.targets.clear();
    m.stack.clear();
    for pc in m.members[s.first..s.past] {
        if m.seen[pc] != m.epoch { m.seen[pc] = m.epoch; m.stack.push(pc); }
    }
    let matched = retreat(p, m, class, s.side);
    add_state(m, State { side: m.sides[class], matched: matched, backward: true, .. })
}

fn forward_step(p: const Program&, m: Machine&, s: State, class: i64) -> i32 {
    // New threads come last. All states with the same side share them.
    var fresh = State {};
    if s.searching && s.first < s.past {
        let row = first_row(p, m, s.side, Task.Search);
        if m.table[row+class] == UNKNOWN {
            let next = forward_step_from(p, m, State { side: s.side, searching: true, .. }, class, fresh);
            m.table[row+class] = next;
        }
        fresh = row_state(m, m.table[row+class]);
    }
    forward_step_from(p, m, s, class, fresh)
}

fn forward_step_from(p: const Program&, m: Machine&, s: State, class: i64, fresh: State) -> i32 {
    m.epoch += 1;
    m.targets.clear();
    var next = State { side: m.sides[class], searching: s.searching, .. };
    for i in s.first..s.past {
        next.matched = advance(p, m, m.members[i], s.side, class);
        if next.matched { next.searching = false; break; }
    }
    if next.searching {
        if s.first == s.past { next.matched = advance(p, m, p.entry, s.side, class); }
        else {
            for i in fresh.first..fresh.past { add_target(m, m.members[i]); }
            next.matched = fresh.matched;
        }
        next.searching = !next.matched;
    }
    add_state(m, next)
}

// The entry for a class in the row of a state. This can clear the table, so
// only the row in the result remains valid. Sets m.failed if the pattern
// keeps needing new states.
fn step(p: const Program&, m: Machine&, row: i64, class: i64) -> i64 {
    let at = (row & ROW_MASK)+class;
    if m.table[at] != UNKNOWN { return m.table[at]; }
    let s = row_state(m, row);
    let room = max(MAX_CELLS, 64*p.ops.len);
    if m.table.len < room && m.members.len < room {
        let next = if s.backward { backward_step(p, m, s, class) } else { forward_step(p, m, s, class) };
        m.table[at] = next;
        return next;
    }
    if abs(m.position-m.cleared_at) < 16*m.states.len { m.strikes += 1; }
    m.failed = m.strikes == 3;
    m.cleared_at = m.position;
    m.targets.clear();
    m.targets.append(m.members[s.first..s.past]);
    clear_table(m);
    let kept = add_state(m, s);
    let copy = row_state(m, kept);
    return if s.backward { backward_step(p, m, copy, class) } else { forward_step(p, m, copy, class) };
}
