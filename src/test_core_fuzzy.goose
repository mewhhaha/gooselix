import os;
import core.fuzzy;
import term.ui.picker_match;

fn score_inputs() {
    var lines: u8[>..] = [];
    var matcher = fuzzy::Matcher {};
    let av = args();
    var positions: i64[>..] = [];
    var result: u8[>..] = [];
    read_stdin(lines);
    for line in split(lines,'\n') {
        let query,label,ok = split_once(line,'\t');
        if !ok { continue; }
        fuzzy::parse(matcher,query);
        if av[1] == "--indices" {
            positions.clear();
            result.clear();
            format(result,fuzzy::indices(matcher,label,positions));
            for p in positions { format(result,",",p); }
            print(result);
        } else { print(fuzzy::score(matcher,label)); }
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
    var matcher = fuzzy::Matcher {};
    var indices: i64[>..] = [];
    fuzzy::parse(matcher,"fn");
    assert(fuzzy::indices(matcher,"Find Number",indices) == 56 && indices == [0,5]);
    indices.clear();
    fuzzy::parse(matcher,"éa a !x");
    assert(fuzzy::indices(matcher,"é🧑🏻‍💻a",indices) >= 0);
    assert(indices == [0,"é🧑🏻‍💻".len]);
    indices.clear();
    assert(fuzzy::indices(matcher,"éax",indices) < 0 && indices.len == 0);
    print("picker tests passed");
}
