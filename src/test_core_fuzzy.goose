import os;
import core.fuzzy;
import term.ui.picker_match;

fn score_inputs() {
    var lines: u8[>..] = [];
    var matcher = fuzzy::Matcher {};
    read_stdin(lines);
    for line in split(lines,'\n') {
        let query,label,ok = split_once(line,'\t');
        if !ok { continue; }
        fuzzy::parse(matcher,query);
        print(fuzzy::score(matcher,label));
    }
}

fn main() {
    if arg_count() > 1 { score_inputs(); return; }
    var candidates: i64[>..] = [];
    var out: u8[>..] = [];
    pick::filter("hello\nworld\nhi","h",candidates,out);
    assert(out == "hi\nhello");
    assert(candidates.len == 2 && candidates[0] == 2 && candidates[1] == 0);
    pick::filter("hello\nworld\nhi\n","h",candidates,out,false);
    assert(out == "hello\nhi");
    pick::filter("café\nCAFE\ncafe\ncafeine","^cafe$",candidates,out);
    assert(out == "café\nCAFE\ncafe");
    pick::filter("café\nCAFE\ncafe","café",candidates,out);
    assert(out == "café");
    pick::filter("src/main.rs\nsrc/main.c\nsrc/old/file.rs\nlib.rs","^src !old .rs$",candidates,out);
    assert(out == "src/main.rs");
    pick::filter("hello world\nhello-world\nhello_world","'hello\\ world",candidates,out);
    assert(out == "hello world");
    pick::filter("a\n\nboo\n","",candidates,out);
    assert(out == "a\n\nboo" && candidates.len == 3);
    pick::filter("foo\nFoobar\nfool","Fo",candidates,out);
    assert(out == "Foobar");
    pick::filter("!foo\nbar\nfoo","\\!foo",candidates,out);
    assert(out == "!foo");
    assert(fuzzy::fuzzy_match("fn","fn") == 62);
    assert(fuzzy::fuzzy_match("fn","f_n") == 57);
    assert(fuzzy::fuzzy_match("fn","Find Number") == 56);
    print("picker tests passed");
}
