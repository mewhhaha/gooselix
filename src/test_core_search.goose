// Random patterns and texts. Every scan that skips text or uses the table
// has to give the matches of the general matcher, which does neither.
import std;
import core.chars;
import core.search.compiler;
import core.search.machine;
import core.search.matcher;
import core.search.program;

const ATOMS: const u8[:][54] = [
    "a", "b", "ab", "aab", "k", "s", "ks", "é", "ß", "猫", "🦆", "\\n", "\\r\\n", "7", "-", "_",
    ".", ".", "(?s:.)", "[ab]", "[^a]", "[^\\n]", "[a-s]", "[é猫]", "\\w", "\\W", "\\d", "\\s", "\\S", "\\p{L}",
    "\\b", "\\b", "\\B", "^", "$", "\\A", "\\z", "\\b{start}", "\\b{end}", "\\b{start-half}", "\\b{end-half}",
    "(?i:k)", "(?i:as)", "(?i-u:k)", "(?i:É)", "(?-u:\\w)", "(?-u:\\b)", "(?-u:\\B)", "(?m-s:^)", "(?-m:^)", "(?-m:$)",
    "[[:upper:]]", "B", "",
];
const PIECES: const u8[:][26] = [
    "a", "a", "a", "b", "b", "ab", "aab", "k", "K", "s", "S", "ſ", "K", "é", "É", "ß", "ẞ", "猫", "🦆",
    "\n", "\r\n", "\r", " ", "7", "-", "_",
];
const REPEATS: const u8[:][10] = ["*", "+", "?", "*?", "+?", "??", "{2}", "{1,3}", "{0,2}?", "{3,}"];

fn piece(seed: rng&, out: u8[>..]&) {
    out.append(ATOMS[rand_int(seed, ATOMS.len)]);
}

// Nested groups come from wrapping what is there already.
fn random_pattern(seed: rng&, out: u8[>..]&) {
    for _ in 1+rand_int(seed, 5) {
        let kind = rand_int(seed, 12);
        if kind < 7 { piece(seed, out); continue; }
        if kind == 7 && out.len > 0 { out.push('|'); continue; }
        var inner: u8[>..] = [];
        for i in 1+rand_int(seed, 3) {
            if i > 0 && rand_int(seed, 2) == 0 { inner.push('|'); }
            piece(seed, inner);
        }
        if kind == 8 { inner.append(out); out.clear(); }
        format(out, if rand_int(seed, 2) == 0 { "(" } else { "(?:" }, inner, ")");
        if kind > 8 { out.append(REPEATS[rand_int(seed, REPEATS.len)]); }
    }
}

fn random_text(seed: rng&, size: i64, broken: bool, out: u8[>..]&) {
    out.clear();
    let first = rand_int(seed, PIECES.len-4);
    let count = 4+rand_int(seed, PIECES.len-first-4);
    for _ in size {
        if broken && rand_int(seed, 12) == 0 { out.push(128 | rand_int(seed, 128) as u8); continue; }
        out.append(PIECES[if rand_int(seed, 8) == 0 { rand_int(seed, PIECES.len) } else { first+rand_int(seed, count) }]);
    }
}

// The program without anything that a scan can use to skip text.
fn make_plain(p: hxre::Program&) {
    p.needles.clear();
    p.exact = false;
    p.filter_start = false;
    p.anchored = false;
    p.end_window = -1;
    p.min_bytes = 0;
    p.run.atom = -1;
}

fn use_table(p: const hxre::Program&, m: hxre::Machine&, yes: bool) {
    m.program = p.id;
    m.uses = if yes { 15 } else { 16 };
    m.failed = !yes;
}

fn compare_scans(seed: rng&, pattern: const u8[:], p: const hxre::Program&, m: hxre::Machine&,
                 plain: const hxre::Program&, slow: hxre::Machine&, text: const u8[:]) {
    var from = rand_int(seed, text.len+1);
    var to = rand_int(seed, text.len+1);
    if rand_int(seed, 2) == 0 { from = 0; }
    if rand_int(seed, 2) == 0 { to = text.len; }
    from = hx::floor_char(text, from);
    // The end can lie inside of a scalar.
    to = max(from, if rand_int(seed, 4) == 0 { to } else { hx::floor_char(text, to) });
    var it = hxre::Iter { at: from, .. };
    // Long texts choose between the needles. Here chance does.
    if p.needles.len > 1 { it.sought = from; it.measured = true; it.needle = p.needles[rand_int(seed, p.needles.len)]; }
    var reference = hxre::Iter { at: from, .. };
    let deadline = rand_int(seed, 2);
    let capture = p.groups.len > 1 && rand_int(seed, 2) == 0;
    loop {
        var hit = hxre::next_match(p, m, text, it, to, capture, deadline);
        while hit.paused() { hit = hxre::next_match(p, m, text, it, to, capture, deadline); }
        let expected = hxre::next_match(plain, slow, text, reference, to, capture);
        if capture && hit.found() {
            hxre::capture_slots(m, hit.trail, p.groups.len);
            hxre::capture_slots(slow, expected.trail, p.groups.len);
        }
        if hit.start != expected.start || hit.end != expected.end || it.at != reference.at ||
           (capture && hit.found() && m.slots != slow.slots) {
            print("pattern ", pattern, "\ntext ", text, "\nfrom ", from, " to ", to, ": ", hit, " instead of ", expected, "\n");
            assert(false);
        }
        if !hit.found() { return; }
    }
}

fn random_scans(count: i64) {
    var seed = rng { s: 20270101 };
    var p = hxre::Program {};
    var plain = hxre::Program {};
    var m = hxre::Machine {};
    var slow = hxre::Machine {};
    var pattern: u8[>..] = [];
    var text: u8[>..] = [];
    var err: u8[>..] = [];
    for n in count {
        pattern.clear();
        if n%5 == 0 { pattern.append("(?i)"); }
        random_pattern(seed, pattern);
        let crlf = n%3 == 0;
        let broken = n%4 == 0;
        err.clear();
        if !hxre::compile(p, pattern, false, crlf, err, broken) { continue; }
        assert(hxre::compile(plain, pattern, false, crlf, err, broken));
        make_plain(plain);
        use_table(p, m, n%7 != 0);
        use_table(plain, slow, false);
        for i in 6 {
            random_text(seed, if i == 0 { 1500 } else { 1+rand_int(seed, 40) }, broken, text);
            compare_scans(seed, pattern, p, m, plain, slow, text);
        }
    }
    print(count, " random patterns passed\n");
}

fn main() {
    random_scans(20000);
}
