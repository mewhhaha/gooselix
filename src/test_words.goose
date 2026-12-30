// Compare incremental changes against full extraction by Helix, including
// the membership of refined fuzzy matches and the word edit at the cursor.
import os;
import std;
import core.completion;
import lsp.word_index;

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    var out: u8[>..] = [];
    var previous: u8[>..] = [];
    for row in split(input,0) {
        let text,patterns,ok = split_once(row,1);
        if !ok { continue; }
        word_index::update(previous,text);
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
