// Compare incremental changes against full extraction by Helix, including
// the membership of refined fuzzy matches and the word edit at the cursor.
import os;
import std;
import core.completion;
import core.diff;
import lsp.word_index;

fn test_word_windows() {
    // A clipped edge of the second document must never remove the
    // first document's only occurrence of the 50-character token.
    var run: u8[>..] = [];
    run.resize(52,'a');
    word_index::adjust(run[..50],1);
    for at in [0,51] {
        let added = [diff::Change {at,at,at,at+1}];
        let removed = [diff::Change {at,at+1,at,at}];
        word_index::adjust(run[..51],1);
        word_index::update(run[..51],run,added);
        assert(word_index::count(run[..50]) == 1);
        word_index::update(run,run[..51],removed);
        assert(word_index::count(run[..50]) == 1);
        word_index::adjust(run[..51],-1);
    }
    word_index::adjust(run[..50],-1);

    var old: u8[>..] = [];
    var fresh: u8[>..] = [];
    for n in [50,60] {
        old.clear();
        fresh.clear();
        old.append("😀");
        for _ in n { old.append("\xcc\x81"); }
        old.append("hello");
        fresh.append("a");
        fresh.append(old[4..]);
        word_index::adjust(old,1);
        assert(word_index::count("hello") == 1);
        word_index::update(old,fresh,[diff::Change {0,4,0,1}]);
        assert(word_index::distinct == 0);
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
        edits.push(diff::Change {a,a+4,b,b+9});
        for _ in 1024 {
            old.append("another ");
            fresh.append("another ");
        }
    }
    var visited = 0;
    word_index::edited_windows(old,fresh,edits) { left, right =>
        visited += left.len+right.len;
    };
    assert(visited > 0 && visited < 4096);
    word_index::adjust(old,1);
    word_index::update(old,fresh,edits);
    assert(word_index::count("word") == 0 && word_index::count("世界語") == 16);
    assert(word_index::count("another") == 16384);
    word_index::adjust(fresh,-1);
    assert(word_index::distinct == 0);
}

fn main() {
    test_word_windows();
    var input: u8[>..] = [];
    read_stdin(input);
    var out: u8[>..] = [];
    var previous: u8[>..] = [];
    for row in split(input,0) {
        let text,patterns,ok = split_once(row,1);
        if !ok { continue; }
        var changes: diff::Change[>..] = [];
        if previous.len < 2048 && text.len < 2048 { diff::compare_ropes(previous,text,changes); }
        word_index::update(previous,text,changes);
        previous.clear();
        previous.append(text);
        out.clear();
        format(out,completion::word_edit(text,text.len).anchor);
        out.push(1);
        for count,i in word_index::occurrences {
            if count == 0 { continue; }
            let word = word_index::label(i);
            for _ in count { out.append(word); out.push(2); }
        }
        for pattern in split(patterns,1) {
            out.push(1);
            word_index::matches(pattern) { word => out.append(word); out.push(2); };
        }
        out.push(0);
        write_stdout(out);
    }
    word_index::adjust(previous,-1);
    assert(word_index::distinct == 0);
}
