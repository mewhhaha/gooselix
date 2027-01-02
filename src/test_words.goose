// Compare incremental changes against full extraction by Helix, including
// the membership of refined fuzzy matches and the word edit at the cursor.
import os;
import std;
import core.completion;
import core.diff;
import core.fuzzy;
import lsp.word_index;
import lsp.word_pending;
import platform.linux;

fn test_word_windows() {
    // A clipped edge of the second document must never remove the
    // first document's only occurrence of the 50-character token.
    var run: u8[>..] = [];
    run.resize(52, 'a');
    word_index::adjust(run[..50], 1);
    for at in [0, 51] {
        let added = [diff::Change {at, at, at, at+1}];
        let removed = [diff::Change {at, at+1, at, at}];
        word_index::adjust(run[..51], 1);
        word_index::update(run[..51], run, added);
        assert(word_index::count(run[..50]) == 1);
        word_index::update(run, run[..51], removed);
        assert(word_index::count(run[..50]) == 1);
        word_index::adjust(run[..51], -1);
    }
    word_index::adjust(run[..50], -1);

    var old: u8[>..] = [];
    var fresh: u8[>..] = [];
    for n in [50, 60] {
        old.clear();
        fresh.clear();
        old.append("😀");
        for _ in n { old.append("\xcc\x81"); }
        old.append("hello");
        fresh.append("a");
        fresh.append(old[4..]);
        word_index::adjust(old, 1);
        assert(word_index::count("hello") == 1);
        word_index::update(old, fresh, [diff::Change {0, 4, 0, 1}]);
        assert(word_index::words.distinct == 0);
    }

    // Distant changes on the same long line should not cause a full scan.
    old.clear();
    fresh.clear();
    var edits: diff::Change[>..] = [];
    for _ in 16 {
        let a = old.len;
        let b = fresh.len;
        old.append("word ");
        fresh.append("世界語 ");
        edits.push(diff::Change {a, a+4, b, b+9});
        for _ in 1024 {
            old.append("another ");
            fresh.append("another ");
        }
    }
    var visited = 0;
    word_index::edited_windows(old, fresh, edits) { left, right =>
        visited += left.len+right.len;
    };
    assert(visited > 0 && visited < 4096);
    word_index::adjust(old, 1);
    word_index::update(old, fresh, edits);
    assert(word_index::count("word") == 0 && word_index::count("世界語") == 16);
    assert(word_index::count("another") == 16384);
    word_index::adjust(fresh, -1);
    assert(word_index::words.distinct == 0);
}

// The index may already exist, or it may be built from the current
// text after several changes have arrived. Both views must agree.
fn test_word_delay() {
    var text: u8[>..] = [];
    for _ in 1000 { text.append("😀"); }
    assert(!word_delay::significant("", text, []));
    assert(!word_delay::significant(text, "", [diff::Change {0, text.len, 0, 0}]));
    assert(word_delay::significant(text, "X", [diff::Change {0, text.len, 0, 1}]));
    text.append("x");
    assert(!word_delay::defer_change(3, "", text, [], 0));
    assert(word_delay::waiting.deadline < 0);
    assert(word_delay::defer_change(1, "alpha shared", "bravo shared", [], 100));
    assert(word_delay::waiting.deadline == 1100);
    assert(word_delay::defer_change(1, "bravo shared", "charlie shared", [], 900));
    assert(word_delay::waiting.deadline == 1900 && word_delay::waiting.windows.len == 1);
    assert(word_delay::defer_change(2, "shared", "delta", [], 1500));
    assert(word_delay::defer_change(2, "delta", text, [], 2000));
    assert(word_delay::waiting.deadline == 3000 && word_delay::waiting.windows.len == 2);
    // Construct the latest view before reversing each document.
    word_index::adjust("charlie shared", 1);
    word_index::adjust(text, 1);
    word_delay::rewind(2);
    word_delay::rewind(1);
    assert(word_index::count("shared") == 2 && word_index::count("alpha") == 1);
    assert(word_index::words.distinct == 2);
    // Removing document 2 before the deadline cannot remove document 1.
    word_delay::publish(2) { id => id == 2 };
    word_index::adjust(text, -1);
    assert(!word_delay::contains(2) && word_delay::contains(1));
    assert(word_index::count("shared") == 1 && word_delay::waiting.deadline == 3000);
    word_delay::publish() { id => id == 1 };
    assert(word_index::count("alpha") == 0 && word_index::count("charlie") == 1);
    assert(word_delay::waiting.deadline < 0 && word_delay::waiting.data.len == 0);
    word_index::adjust("charlie shared", -1);
    assert(word_index::words.distinct == 0);

    // Check an overlapping change while another document is being edited.
    assert(word_delay::defer_change(-1, "abc", "abc abc", [], 0));
    assert(word_delay::defer_change(5, "abc", "xyz", [], 1));
    assert(word_delay::defer_change(-1, "abc abc", "new abc", [], 2));
    word_index::adjust("new abc", 1);
    word_delay::rewind(-1);
    assert(word_index::count("abc") == 1 && word_index::words.distinct == 1);
    word_delay::replay(-1);
    assert(word_index::count("abc") == 1 && word_index::count("new") == 1);
    word_index::adjust("new abc", -1);
    // A very large paste falls back to immediate publication. The edit
    // preceding it still has to be applied exactly once.
    text.resize(word_delay::MAX_BYTES, 'a');
    assert(!word_delay::defer_change(5, "xyz", text, [], 3));
    word_index::adjust("abc", 1);
    word_delay::publish() { id => id == 5 };
    assert(word_index::count("xyz") == 1 && word_index::words.distinct == 1);
    word_index::adjust("xyz", -1);
    assert(word_index::words.distinct == 0 && word_delay::waiting.data.len == 0);
}

fn wait_for_words() {
    let end = clock_ns()+10000000000;
    while clock_ns() < end {
        if word_work::receive() { return; }
        assert(word_work::pool.pending > 0 && word_work::active());
        let _ = unix::hx_poll(word_work::pool.workers[0].fd, -1, 1, 2);
    }
    abort("word worker timeout");
}

fn test_word_worker() {
    var words: u8[>..] = [];
    for i in 10000 {
        // Long unique labels force several packets per result.
        format(words, "candidate", i, "世界語世界語世界語世界語世界語世界語世界語世界語世界語世界語\n");
    }
    let started = word_work::start() {
        word_index::adjust("second shared", 1);
        word_index::adjust(words, 1);
    };
    assert(started && word_work::active());
    assert(word_work::request("can", 3));
    wait_for_words();
    assert(word_work::pool.answer.len > word_work::MAX_PACKET);
    var n = 0;
    for label in split(word_work::pool.answer, 0) {
        if label.len == 0 { continue; }
        assert(starts_with(label, "candidate"));
        n++;
    }
    assert(n == 10000);
    assert(word_work::request("can", 3));
    word_work::cancel();
    word_work::update("second shared", "renamed shared");
    for _ in 12 { assert(word_work::request("ca", 3)); }
    assert(word_work::request("rena", 2));
    wait_for_words();
    assert(word_work::pool.answer == "renamed\x00");
    assert(word_work::request("seco", 3));
    wait_for_words();
    assert(word_work::pool.answer.len == 0);
    word_work::adjust(words, -1);
    assert(word_work::pool.invalid && !word_work::active());
    word_work::stop(true);
    assert(word_work::pool.exited.len == 0 && !word_work::pool.invalid);
    assert(word_index::words.distinct == 0);
}

// Compare the bounded ranking to a full sort, including frequency and
// byte-order ties, case-sensitive provider scores and Unicode labels.
fn test_word_ranking() {
    var words: u8[>..] = [];
    for i in 4099 {
        let n = (i*313) % 4099;
        let prefix = ["candidate", "Candidate", "candidateβ", "βcandidate", "Candidate_"][i%5];
        format(words, prefix, n, "Word ");
        if i%7 == 0 { format(words, prefix, n, "Word "); }
    }
    word_index::adjust(words, 1);
    assert(word_index::words.distinct == 4099);
    for query in ["can", "cand", "C", "CW", "cw", "β", "βc", "ab", "Word", "12", "none"] {
        for divisor in [2, 3] {
            var ranked: word_index::Candidate[>..] = [];
            var matcher = fuzzy::Matcher {};
            var menu = fuzzy::Matcher {};
            fuzzy::parse(matcher, query, false, false);
            completion::prepare_filter(menu, query);
            for count, i in word_index::words.occurrences {
                if count == 0 { continue; }
                let word = word_index::label(i);
                let raw = fuzzy::score(matcher, word);
                let score = fuzzy::score(menu, word);
                if raw >= 0 && score >= 0 && word != query {
                    ranked.push(word_index::Candidate { i, score/divisor, raw });
                }
            }
            sort(ranked) { a, b =>
                if a.score != b.score { a.score > b.score }
                else if a.provider_score != b.provider_score { a.provider_score < b.provider_score }
                else { word_index::tie(a.slot, b.slot) }
            };
            var position = 0;
            word_index::suggestions(query, divisor) { word =>
                assert(position < ranked.len && word == word_index::label(ranked[position].slot));
                position++;
            };
            assert(position == ranked.len);
        }
    }
    word_index::clear();
}

// Compare every merged page against a serial lookup over identical
// occurrence counts. Includes stale replies, edits and a failed worker.
fn check_page(q: const u8[:], divisor: i64) {
    var expected: u8[>..] = [];
    assert(word_work::request(q, divisor));
    word_index::suggestions(q, divisor) { word => expected.append(word); expected.push(0); };
    wait_for_words();
    assert(word_work::pool.answer == expected);
}

fn test_partitioned_words() {
    var text: u8[>..] = [];
    for i in 8309 {
        let n = (i*37) % 8309;
        let prefix = ["name", "Nama", "nameβ", "Name", "Name_"][n%5];
        format(text, prefix, n, "Shared ");
        if i%4 == 0 { format(text, prefix, n, "Shared "); }
    }
    word_index::adjust(text, 1);
    for total in [2, 3, 4] {
        let started = word_work::start(total) {
            word_index::clear();
            word_index::adjust(text, 1);
        };
        assert(started && word_work::pool.workers.len == total);
        for query in ["name", "naMe", "Nama", "N", "β", "nameβ", "n9s", "123", "missing"] {
            check_page(query, 2);
        }
        assert(word_work::request("nam", 3));
        word_work::cancel();
        word_work::adjust("nameExtra nameExtra", 1);
        word_index::adjust("nameExtra nameExtra", 1);
        for _ in 5 { assert(word_work::request("name", 3)); }
        check_page("name", 3);
        check_page("nameEx", 3);
        word_work::adjust("nameExtra nameExtra", -1);
        word_index::adjust("nameExtra nameExtra", -1);
        check_page("nameEx", 3);
        // Retiring one partition makes the whole result unusable.
        let _ = unix::hx_stop(word_work::pool.workers[1].pid, 1);
        let deadline = clock_ns()+10000000000;
        while word_work::active() && clock_ns() < deadline {
            assert(!word_work::receive());
            if word_work::active() { sleep_ms(1); }
        }
        assert(!word_work::active() && word_work::pool.invalid && word_work::pool.answer.len == 0);
        word_work::stop(true);
        assert(word_work::pool.exited.len == 0);
    }
    word_index::clear();
}

fn main() {
    test_word_ranking();
    test_partitioned_words();
    test_word_worker();
    test_word_windows();
    test_word_delay();
    var input: u8[>..] = [];
    read_stdin(input);
    var out: u8[>..] = [];
    var previous: u8[>..] = [];
    for row in split(input, 0) {
        let text, patterns, ok = split_once(row, 1);
        if !ok { continue; }
        var changes: diff::Change[>..] = [];
        if previous.len < 2048 && text.len < 2048 { diff::compare_ropes(previous, text, changes); }
        word_index::update(previous, text, changes);
        previous.clear();
        previous.append(text);
        out.clear();
        format(out, completion::word_edit(text, text.len).anchor);
        out.push(1);
        for count, i in word_index::words.occurrences {
            if count == 0 { continue; }
            let word = word_index::label(i);
            for _ in count { out.append(word); out.push(2); }
        }
        for pattern in split(patterns, 1) {
            out.push(1);
            word_index::matches(pattern) { word => out.append(word); out.push(2); };
        }
        out.push(0);
        write_stdout(out);
    }
    word_index::adjust(previous, -1);
    assert(word_index::words.distinct == 0);
}
