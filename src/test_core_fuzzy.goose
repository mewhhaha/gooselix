import os;
import core.chars;
import core.fuzzy;
import core.completion;
import term.ui.picker_match;

fn rank_inputs() {
    var lines: u8[>..] = [];
    var choices: u8[>..] = [];
    var candidates: i64[>..] = [];
    var filtered: u8[>..] = [];
    var result: u8[>..] = [];
    read_stdin(lines);
    for line in split(lines, '\n') {
        let query, batch, ok = split_once(line, '\t');
        if !ok { continue; }
        for label in split(batch, '\t') {
            if label.len == 0 { continue; }
            if choices.len > 0 { choices.push('\n'); }
            choices.append(label);
        }
        while pick::filter_step(choices, query, candidates, filtered, false, true, 1) {}
        result.clear();
        for idx, i in candidates {
            if i > 0 { result.push(','); }
            format(result, idx);
        }
        print(result);
    }
}

fn mappings() {
    var output: u8[>..] = [];
    for ch in 0..0x110000 {
        if ch >= 0xd800 && ch <= 0xdfff { continue; }
        let folded = fuzzy::case_fold(ch);
        let normalized = fuzzy::normalize(ch);
        if folded != ch || normalized != ch {
            format(output, ch, "\t", folded, "\t", normalized, "\n");
        }
    }
    write_stdout(output);
}

fn score_inputs() {
    var lines: u8[>..] = [];
    var matcher = fuzzy::Matcher {};
    var previous: u8[>..] = [];
    let av = args();
    if av[1] == "--mappings" { mappings(); return; }
    if av[1] == "--ranking" { rank_inputs(); return; }
    matcher.prefer_prefix = av[1] == "--prefix" || av[1] == "--prefix-indices";
    var positions: i64[>..] = [];
    var result: u8[>..] = [];
    read_stdin(lines);
    for line in split(lines, '\n') {
        let query, label, ok = split_once(line, '\t');
        if !ok { continue; }
        if av[1] == "--completion" {
            if !matcher.completion || query != previous {
                completion::prepare_filter(matcher, query);
                previous.clear();
                previous.append(query);
            }
            let fast = completion::filter_score(matcher, label);
            assert(fast == fuzzy::score(matcher, label));
            print(fast);
            continue;
        }
        let paths = av[1] == "--path-indices";
        fuzzy::parse(matcher, query, paths);
        if av[1] == "--indices" || av[1] == "--prefix-indices" || paths {
            positions.clear();
            result.clear();
            let score = fuzzy::indices(matcher, label, positions);
            if !paths { assert(fuzzy::score(matcher, label) == score); }
            format(result, if paths { fuzzy::score(matcher, label) } else { score });
            for p in positions { format(result, ",", p); }
            print(result);
        } else { print(fuzzy::score(matcher, label)); }
    }
}

// Compare cached scalar properties and cluster boundaries with the
// general scorer. Adjacent labels share a matcher, including after a
// change in normalization, path or case options.
fn unicode_tests() {
    var m = fuzzy::Matcher {};
    var reference = fuzzy::Matcher {};
    var label: u8[>..] = [];
    fn compare() {
        let atom = m.atoms[0];
        let bases = fuzzy::prepare_one(m, label, atom);
        fuzzy::prepare(reference, label, false);
        assert(m.chars == reference.chars && m.bonus == reference.bonus);
        var ascii = true;
        for c, i in reference.chars {
            if c >= 128 { ascii = false; }
            let ch = if atom.normalize { fuzzy::normalize(c) } else { c };
            assert(m.normalized[i] == (if atom.fold { fuzzy::case_fold(ch) } else { ch }));
        }
        assert(bases == ascii && reference.chars.len == m.normalized.len);
    }
    fuzzy::parse(m, "a");
    for cp in 0..0x110000 {
        if cp >= 0xd800 && cp <= 0xdfff { continue; }
        label.clear();
        label.push('a');
        push_utf8(label, cp);
        label.append("β");
        compare();
    }
    let parts = ["x", "_", "\r", "\n", ":", ",", "/", "Φ", "φ", "ς", "Σ", "中", "ß", "é", "É", "猫", "東京",
                 "🇯🇵", "🇮", "👩‍💻", "🏽", "👍", "ب", "क्ष", "क", "्", "é", "́", "️", "‍", "각", "악", "1"];
    for query in ["a", "xé", "xÉ", "é", "él", "a猫", "Σ", "σ", "ς", "👩", "👍", "é", "e", "1", "中"] {
        for mode in 4 {
            m.prefer_prefix = mode%2 == 0;
            fuzzy::parse(m, query, mode >= 2, false);
            reference.paths = m.paths;
            for a in parts {
                for b in parts {
                    label.clear();
                    label.append(a);
                    label.append(b);
                    label.append(query);
                    label.append(a);
                    compare();
                    if !m.paths {
                        let fast = fuzzy::score(m, label);
                        let n = m.length;
                        assert(fuzzy::score(m, label, true) == fast && (fast < 0 || m.length == n));
                    }
                }
            }
        }
    }
}

// Compare the single-character path with traceback for every starting
// lane and a high-bit byte or CR on either side of an eight-byte boundary.
fn single_tests() {
    var m = fuzzy::Matcher {};
    var label: u8[>..] = [];
    for needle in ["a", "A", "_", ".", "/", "0", "á", "é", "猫"] {
        for mode in 4 {
            m.prefer_prefix = mode%2 == 0;
            fuzzy::parse(m, needle, mode >= 2, false);
            for offset in 24 {
                for tail in ["xyzA", "xz.a", "abc\r\n", "α猫", "́a", "🎨", "é", ""] {
                    label.clear();
                    label.resize(offset, 'f');
                    label.append(needle);
                    label.append(tail);
                    label.append("AA_xa.9988273/abb");
                    let fast = fuzzy::score(m, label);
                    let n = m.length;
                    assert(fuzzy::score(m, label, true) == fast && (fast < 0 || m.length == n));
                }
            }
        }
    }
}

// Picker rows have already been split on LF, so each CR is a complete
// grapheme. Test every lane of the ASCII shortcut, including CR next to
// combining marks and transitions between ASCII and non-ASCII text.
fn single_line_tests() {
    var m = fuzzy::Matcher {};
    var label: u8[>..] = [];
    for needle in ["x", "z", "a", "A", "ab", "_", "x9", "4m", "n", "/", "F", "é", "猫", "́a", "xyz"] {
        for mode in 4 {
            m.prefer_prefix = mode%2 == 0;
            fuzzy::parse(m, needle, mode >= 2, false);
            for offset in 24 {
                for tail in ["xy\rzA", "ab", "A", "α猫", "́a", "é", "", "xyz", "d\r\rbody"] {
                    label.clear();
                    label.resize(offset, 'f');
                    label.push('\r');
                    label.append(tail);
                    label.append("AA_xa.9988273/abb");
                    let fast = fuzzy::score(m, label, false, true);
                    let length = m.length;
                    assert(fuzzy::score(m, label) == fast && (fast < 0 || m.length == length));
                }
            }
        }
    }
    fuzzy::parse(m, "Type", true);
    assert(fuzzy::score(m, "X\r\nType") >= 0 && m.length == 6);
}

// The display scorer records a full traceback. Compare it with the
// sparse scorer used to filter off-screen labels, reusing one matcher
// through query, prefix and path changes.
fn sparse_tests() {
    var seed = rng { s: 71053 };
    var m = fuzzy::Matcher {};
    var label: u8[>..] = [];
    var query: u8[>..] = [];
    for i in 4096 {
        let letters = if i%7 == 0 { "aaA" } else { "abAB0123/.;_ " };
        query.clear();
        let size = if i%64 == 0 { 62+rand_int(seed, 5) } else { 1+rand_int(seed, 8) };
        for _ in size { query.push(letters[rand_int(seed, letters.len)]); }
        m.prefer_prefix = i%2 == 0;
        fuzzy::parse(m, query, i%3 == 0, false);
        for j in 3 {
            label.clear();
            for c in query {
                if j == 0 {
                    for _ in rand_int(seed, 6) { label.push(letters[rand_int(seed, letters.len)]); }
                }
                label.push(c);
            }
            for _ in rand_int(seed, 32) { label.push(letters[rand_int(seed, letters.len)]); }
            if j == 2 { label.append(if i%5 == 0 { "\r\n" } else { "á世界" }); }
            label.append(query);
            let fast = fuzzy::score(m, label);
            let length = m.length;
            assert(fuzzy::score(m, label, true) == fast && m.length == length);
        }
    }
}

// Score whole lists with random patterns of several atoms, and compare
// with the scorer that records a traceback for each label alone.
fn row_tests() {
    var seed = rng { s: 90127 };
    var m = fuzzy::Matcher {};
    var rows: u8[>..] = [];
    var query: u8[>..] = [];
    var found: pick::Match[>..] = [];
    let parts = ["a", "b", "A", "B", "c", "/", "_", ".", "-", "1", "2", " ", "\r", "", "\0", "@", "`", "K", "s",
                 "é", "é", "ſ", "K", "猫", "👩‍💻"];
    for i in 6000 {
        let plain = if i%3 == 0 { parts.len } else { 19 };
        rows.clear();
        for _ in 1+rand_int(seed, 12) {
            for _ in rand_int(seed, if i%16 == 0 { 90 } else { 24 }) { rows.append(parts[rand_int(seed, plain)]); }
            rows.push('\n');
        }
        if i%2 == 0 { rows.pop_n(1); }
        query.clear();
        for atom in 1+rand_int(seed, 3) {
            if atom > 0 { query.push(' '); }
            query.append(["", "", "", "^", "'", "!", "!^"][rand_int(seed, 7)]);
            let size = if i%50 == 0 { 30 } else { 4 };
            for _ in 1+rand_int(seed, size) { query.append(parts[rand_int(seed, if i%5 == 0 { parts.len } else { 11 })]); }
            if rand_int(seed, 6) == 0 { query.push('$'); }
        }
        m.prefer_prefix = i%4 == 1;
        fuzzy::parse(m, query, i%2 == 0);
        found.clear();
        let _, count = pick::score_rows(m, rows, 0, 0, found);
        var at = 0;
        var row = 0;
        var hit = 0;
        for label in split(rows, '\n') {
            if row == count { break; }
            let score = fuzzy::score(m, label, true);
            if score >= 0 {
                assert(found[hit].idx == row && found[hit].score == score);
                assert(found[hit].start == at && found[hit].end == at+label.len);
                assert(m.atoms.len == 0 || found[hit].length == m.length);
                hit += 1;
            }
            at += label.len+1;
            row += 1;
        }
        assert(hit == found.len);
    }
}

// Repeated non-ASCII prefixes can tie a later highest-scoring path.
// Compare the score shortcut with full traceback both inside and
// outside the optimal matcher's fixed-size scratch space.
fn prefix_scores() {
    var m = fuzzy::Matcher {};
    var label: u8[>..] = [];
    for query in ["a0", "ー字", "foo", "δλ", "cafe", "éÑ", "Σß", "ςς", "12", "áß", " :", "()", "/foo"] {
        for mode in 4 {
            m.prefer_prefix = mode%2 == 0;
            fuzzy::parse(m, query, mode >= 2, false);
            for size in [0, 1, 16, 128, 16384] {
                label.clear();
                label.append(query);
                for _ in size { label.append("x"); }
                label.append("猫 /");
                label.append(query);
                let result = fuzzy::score(m, label);
                let length = m.length;
                assert(fuzzy::score(m, label, true) == result && m.length == length);
            }
        }
    }
}

fn menu_prefixes() {
    var m = fuzzy::Matcher {};
    var label: u8[>..] = [];
    completion::prepare_filter(m, "cafe");
    assert(completion::filter_score(m, "CaféWord") == 122 && m.menu_prefix == "Café");
    assert(completion::filter_score(m, "Caféπ") == 122);
    completion::prepare_filter(m, "示");
    assert(m.menu_prefix.len == 0);
    assert(completion::filter_score(m, "示例") == 36 && m.menu_prefix == "示例");
    assert(completion::filter_score(m, "示") == 44);
    assert(completion::filter_score(m, "示́") == 44);
    completion::prepare_filter(m, "K");
    assert(completion::filter_score(m, "Kδ") == 36 && m.menu_prefix.len == 0);
    assert(completion::filter_score(m, "Ka") == -1);
    completion::prepare_filter(m, "ab");
    assert(completion::filter_score(m, "ábδ") == 70 && m.menu_prefix.len == 0);
    assert(completion::filter_score(m, "áb") < 70);
    let parts = ["a", "A", "b", "á", "ß", "ſ", "ẞ", "İ", "e", "É", "é", "Σ", "ς", "δ", "ǆ", "猫", "👩‍⚕️", "👍", "ー", "क्ष",
                 "1", "_", "/", " ", "\t", "\r", "\n", "́"];
    var pattern: u8[>..] = [];
    for a in parts {
        for b in parts {
            pattern.clear();
            format(pattern, a, b);
            for query in [a, pattern[..]] {
                completion::prepare_filter(m, query);
                for tail in ["", "aa", "/a", "µ", "́", "️", "🐝", "ςẞ", "い\r\n", "🏽", "‍क", "é", "foo𝒇"] {
                    label.clear();
                    format(label, pattern, tail);
                    let fast = completion::filter_score(m, label);
                    assert(fast == fuzzy::score(m, label, true));
                }
            }
        }
    }
}

fn main() {
    if arg_count() > 1 { score_inputs(); return; }
    single_tests();
    unicode_tests();
    single_line_tests();
    sparse_tests();
    row_tests();
    prefix_scores();
    menu_prefixes();
    stream_tests();
    rank_tests();
    cancel_tests();
    refine_tests();
    sliced_ranking_tests();
    var prefix = fuzzy::Matcher { prefer_prefix: true, .. };
    fuzzy::parse(prefix, "md");
    assert(fuzzy::score(prefix, "Moby Dick") == 64);
    assert(fuzzy::score(prefix, "Though I cannot tell why it was exactly that those stage managers, the Fates, put me down for this shabby part of a whaling voyage") == 58);
    var candidates: i64[>..] = [];
    var out: u8[>..] = [];
    pick::filter("hello\nworld\nhi", "h", candidates, out);
    assert(out == "hi\nhello");
    assert(candidates.len == 2 && candidates[0] == 2 && candidates[1] == 0);
    pick::filter("hello\nworld\nhi\n", "h", candidates, out, false);
    assert(out == "hello\nhi");
    pick::filter("café\nCAFE\ncafe\ncafeine", "^cafe$", candidates, out);
    assert(out == "café\nCAFE\ncafe");
    pick::filter("café\nCAFE\ncafe", "café", candidates, out);
    assert(out == "café");
    pick::filter("src/main.rs\nsrc/main.c\nsrc/old/file.rs\nlib.rs", "^src !old .rs$", candidates, out);
    assert(out == "src/main.rs");
    pick::filter("hello world\nhello-world\nhello_world", "'hello\\ world", candidates, out);
    assert(out == "hello world");
    pick::filter("a\n\nboo\n", "", candidates, out);
    assert(out == "a\n\nboo" && candidates.len == 3);
    pick::filter("foo\nFoobar\nfool", "Fo", candidates, out);
    assert(out == "Foobar");
    pick::filter("!foo\nbar\nfoo", "\\!foo", candidates, out);
    assert(out == "!foo");
    assert(fuzzy::fuzzy_match("fn", "fn") == 62);
    assert(fuzzy::fuzzy_match("fn", "f_n") == 57);
    assert(fuzzy::fuzzy_match("fn", "Find Number") == 56);
    var matcher = fuzzy::Matcher {};
    var indices: i64[>..] = [];
    fuzzy::parse(matcher, "fn");
    assert(fuzzy::indices(matcher, "Find Number", indices) == 56 && indices == [0, 5]);
    indices.clear();
    fuzzy::parse(matcher, "éa a !x");
    assert(fuzzy::indices(matcher, "é🧑🏻‍💻a", indices) >= 0);
    assert(indices == [0, "é🧑🏻‍💻".len]);
    indices.clear();
    assert(fuzzy::indices(matcher, "éax", indices) < 0 && indices.len == 0);
    print("picker tests passed");
}

fn rank_tests() {
    var actual: pick::Match[>..] = [];
    var expected: pick::Match[>..] = [];
    for mode in 5 {
        actual.clear();
        expected.clear();
        for i in 2000 {
            let idx = if mode == 4 { 2000-i } else { i };
            let score = if mode == 0 { 0 } else { ((i*613)%23) << (mode*8) };
            let length = if mode == 1 { 1 } else { ((i*19)%201) << (mode*7) };
            actual.push(pick::Match { idx: idx, start: i, end: i+1, score: score, length: length });
        }
        expected.append(actual);
        sort(expected) { a, b => pick::precedes(a, b) };
        pick::rank(actual);
        assert(actual == expected);
    }
}

fn sliced_ranking_tests() {
    var labels: u8[>..] = [];
    var candidates: i64[>..] = [];
    var filtered: u8[>..] = [];
    var expected: i64[>..] = [];
    var text: u8[>..] = [];
    for i in 20000 {
        if i > 0 { labels.push('\n'); }
        format(labels, "project", i%97, if i%3 == 0 { "/src/" } else { "/build/" }, "child", i, ".rs");
    }
    // A one-nanosecond deadline forces every histogram, scatter, and
    // output chunk to resume. Published prefixes already have final ranks.
    for query in ["c", "ch", "chi", "child"] {
        pick::filter(labels, query, expected, text, true, true);
        var sorted = false;
        var emitted = false;
        var ticks = 0;
        while pick::filter_step(labels, query, candidates, filtered, false, true, 1) {
            ticks += 1;
            assert(ticks < 400);
            if pick::scored_rows() == 20000 && candidates.len == 0 { sorted = true; }
            if candidates.len > 0 {
                emitted = true;
                assert(candidates == expected[..candidates.len]);
                assert(filtered == text[..filtered.len]);
            }
        }
        assert(sorted && emitted && candidates == expected && filtered == text);
    }
    // Appended hits outrank the old rows. Retain a selected row well
    // down the list even while the new order is being formatted.
    let old = candidates[0];
    for i in 12288 { format(labels, "\nchild/", i); }
    pick::filter(labels, "child", expected, text, true, true);
    var changed = false;
    var steps = 0;
    while pick::filter_step(labels, "child", candidates, filtered, false, true, 1, 9000) {
        steps += 1;
        assert(candidates.len > 9000 && steps < 400);
        if candidates[0] != old {
            changed = true;
            assert(candidates == expected[..candidates.len]);
            assert(filtered == text[..filtered.len]);
        }
    }
    assert(changed && candidates == expected && filtered == text);
    // Replace a query during a partial sort, then again during publication.
    assert(pick::filter_step(labels, "rs", candidates, filtered, true, true, 1));
    while pick::scored_rows() < 32288 {
        assert(pick::filter_step(labels, "rs", candidates, filtered, false, true, 1));
    }
    assert(pick::filter_step(labels, "c", candidates, filtered, false, true, 1));
    while candidates.len == 0 { assert(pick::filter_step(labels, "c", candidates, filtered, false, true, 1)); }
    pick::filter_changes(labels, "build", candidates, filtered, false);
    pick::filter(labels, "build", expected, text, true, true);
    assert(candidates == expected && filtered == text);
}

fn cancel_tests() {
    var choices: u8[>..] = [];
    var candidates: i64[>..] = [];
    var out: u8[>..] = [];
    var expected: i64[>..] = [];
    var labels: u8[>..] = [];
    for i in 5000 {
        if i > 0 { choices.push('\n'); }
        format(choices, "project", i%97, if i%3 == 0 { "/src/" } else { "/build/" }, "child", i, ".rs");
    }
    // Replacing an unfinished query must discard all its private scores.
    assert(pick::filter_step(choices, "src", candidates, out, true, true, 1));
    assert(pick::filter_pending() && pick::scored_rows() == 64 && candidates.len == 0);
    assert(pick::filter_step(choices, "build", candidates, out, false, true, 1));
    assert(pick::scored_rows() == 64);
    var ticks = 1;
    while pick::filter_step(choices, "build", candidates, out, false, true, 1) {
        ticks += 1;
        assert(candidates.len == 0 && out.len == 0 && ticks < 80);
    }
    assert(!pick::filter_pending() && pick::scored_rows() == 5000);
    pick::filter(choices, "build", expected, labels, true, true);
    assert(candidates == expected && out == labels);

    // A rescore of appended rows keeps the last snapshot on screen.
    for i in 2500 { format(choices, "\nbuild", i); }
    assert(pick::filter_step(choices, "build", candidates, out, false, true, 1));
    assert(candidates == expected && out == labels);
    pick::filter_changes(choices, "build", candidates, out, false);
    pick::filter(choices, "build", expected, labels, true, true);
    assert(candidates == expected && out == labels);
    assert(pick::filter_step(choices, "src", candidates, out, false, true, 1));
    pick::cancel_filter();
    assert(!pick::filter_pending() && pick::scored_rows() == 0);
    pick::filter_changes("src\nelsewhere", "src", candidates, out, false);
    assert(candidates == [0] && out == "src");
}

fn refine_tests() {
    var choices: u8[>..] = [];
    var candidates: i64[>..] = [];
    var out: u8[>..] = [];
    var expected: i64[>..] = [];
    var labels: u8[>..] = [];
    for i in 4096 {
        if i > 0 { choices.push('\n'); }
        format(choices, "project", i%97, if i%3 == 0 { "/src/" } else { "/build/" }, "child", i, ".rs");
    }
    pick::filter_changes(choices, "src", candidates, out, true);
    assert(candidates.len == 1366);
    // Re-evaluate only previously matching source rows, in rank order.
    // New labels from the walk must still be examined once.
    for i in 32 { format(choices, "\nsrc/child", i); }
    var steps = 0;
    while pick::filter_step(choices, "src/c", candidates, out, false, true, 1) {
        steps += 1;
        assert(steps < 30 && out.len == 0);
    }
    assert(steps == 21 && pick::scored_rows() == 4128);
    pick::filter(choices, "src/c", expected, labels, true, true);
    assert(candidates == expected && out == labels);

    // A replacement while narrowing cannot reuse partially compacted rows.
    assert(pick::filter_step(choices, "src/ch", candidates, out, false, true, 1));
    pick::filter_changes(choices, "src/chi", candidates, out, false);
    pick::filter(choices, "src/chi", expected, labels, true, true);
    assert(candidates == expected && out == labels);
    // Extending a negative atom may admit choices the shorter query hid.
    pick::filter_changes(choices, "!src", candidates, out, false);
    assert(candidates.len == 2730);
    pick::filter_changes(choices, "!srcx", candidates, out, false);
    assert(candidates.len == 4128);
    // Extending a query with no survivors may still match newly added rows.
    pick::filter_changes(choices, "example", candidates, out, false);
    assert(candidates.len == 0);
    choices.append("\nexample.py");
    pick::filter_changes(choices, "example.", candidates, out, false);
    assert(out == "example.py" && candidates == [4128]);
}

fn stream_tests() {
    var candidates: i64[>..] = [];
    var out: u8[>..] = [];
    var expected: i64[>..] = [];
    var labels: u8[>..] = [];
    var choices: u8[>..] = [];
    let rows = ["a very long item", "abc", "ab", "a", "a/b", "a/b.c:42", "a/b.c:41", "Aa", "abc",
                "猫/a/b", "src/π/é.erl", "a/b/c", "abd", "aa/aa", "🧑🏻‍💻", "Ba", "a", "ab", "0a"];
    for query in ["a", "b", "a b", "a !b", "^ab", "42$", "'猫", "", "  ", "!nope", "Á"] {
        choices.clear();
        for i in 12 {
            for j in i%5+1 {
                if choices.len > 0 { choices.push('\n'); }
                choices.append(rows[(i*7+j)%rows.len]);
            }
            pick::filter_changes(choices, query, candidates, out, i == 0);
            pick::filter(choices, query, expected, labels, true, true);
            assert(candidates == expected && out == labels);
        }
    }
    // Changing the query or the scoring mode must invalidate all scores.
    pick::filter_changes(choices, "a", candidates, out, false);
    pick::filter(choices, "a", expected, labels, true, true);
    assert(candidates == expected && out == labels);
    pick::filter_changes(choices, "a", candidates, out, false, false);
    pick::filter(choices, "a", expected, labels);
    assert(candidates == expected && out == labels);
    pick::filter_changes("a\nb\nc", "a", candidates, out, false);
    assert(out == "a" && candidates == [0]);
    pick::filter_changes("a\nb\nca", "a", candidates, out, false);
    assert(out == "a\nca" && candidates == [0, 2]);
}
