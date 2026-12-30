import os;
import core.fuzzy;
import term.ui.picker_match;

fn score_inputs() {
    var lines: u8[>..] = [];
    var matcher = fuzzy::Matcher {};
    let av = args();
    matcher.prefer_prefix = av[1] == "--prefix" || av[1] == "--prefix-indices";
    var positions: i64[>..] = [];
    var result: u8[>..] = [];
    read_stdin(lines);
    for line in split(lines,'\n') {
        let query,label,ok = split_once(line,'\t');
        if !ok { continue; }
        let paths = av[1] == "--path-indices";
        fuzzy::parse(matcher,query,paths);
        if av[1] == "--indices" || av[1] == "--prefix-indices" || paths {
            positions.clear();
            result.clear();
            let score = fuzzy::indices(matcher,label,positions);
            if !paths { assert(fuzzy::score(matcher,label) == score); }
            format(result,if paths { fuzzy::score(matcher,label) } else { score });
            for p in positions { format(result,",",p); }
            print(result);
        } else { print(fuzzy::score(matcher,label)); }
    }
}

fn main() {
    if arg_count() > 1 { score_inputs(); return; }
    stream_tests();
    rank_tests();
    cancel_tests();
    var prefix = fuzzy::Matcher { prefer_prefix:true, .. };
    fuzzy::parse(prefix,"md");
    assert(fuzzy::score(prefix,"Moby Dick") == 64);
    assert(fuzzy::score(prefix,"Though I cannot tell why it was exactly that those stage managers, the Fates, put me down for this shabby part of a whaling voyage") == 58);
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
            actual.push(pick::Match { idx:idx,start:i,end:i+1,score:score,length:length });
        }
        expected.append(actual);
        sort(expected) { a,b => pick::precedes(a,b) };
        pick::rank(actual);
        assert(actual == expected);
    }
}

fn cancel_tests() {
    var choices: u8[>..] = [];
    var candidates: i64[>..] = [];
    var out: u8[>..] = [];
    var expected: i64[>..] = [];
    var labels: u8[>..] = [];
    for i in 5000 {
        if i > 0 { choices.push('\n'); }
        format(choices,"project",i%97,if i%3 == 0 { "/src/" } else { "/build/" },"child",i,".rs");
    }
    // Replacing an unfinished query must discard all its private scores.
    assert(pick::filter_step(choices,"src",candidates,out,true,true,1));
    assert(pick::filter_pending() && pick::scored_rows() == 64 && candidates.len == 0);
    assert(pick::filter_step(choices,"build",candidates,out,false,true,1));
    assert(pick::scored_rows() == 64);
    var ticks = 1;
    while pick::filter_step(choices,"build",candidates,out,false,true,1) {
        ticks += 1;
        assert(candidates.len == 0 && out.len == 0 && ticks < 80);
    }
    assert(!pick::filter_pending() && pick::scored_rows() == 5000);
    pick::filter(choices,"build",expected,labels,true,true);
    assert(candidates == expected && out == labels);

    // A rescore of appended rows keeps the last snapshot on screen.
    for i in 2500 { format(choices,"\nbuild",i); }
    assert(pick::filter_step(choices,"build",candidates,out,false,true,1));
    assert(candidates == expected && out == labels);
    pick::filter_changes(choices,"build",candidates,out,false);
    pick::filter(choices,"build",expected,labels,true,true);
    assert(candidates == expected && out == labels);
    assert(pick::filter_step(choices,"src",candidates,out,false,true,1));
    pick::cancel_filter();
    assert(!pick::filter_pending() && pick::scored_rows() == 0);
    pick::filter_changes("src\nelsewhere","src",candidates,out,false);
    assert(candidates == [0] && out == "src");
}

fn stream_tests() {
    var candidates: i64[>..] = [];
    var out: u8[>..] = [];
    var expected: i64[>..] = [];
    var labels: u8[>..] = [];
    var choices: u8[>..] = [];
    let rows = ["a very long item","abc","ab","a","a/b","a/b.c:42","a/b.c:41","Aa","abc",
                "猫/a/b","src/π/é.erl","a/b/c","abd","aa/aa","🧑🏻‍💻","Ba","a","ab","0a"];
    for query in ["a","b","a b","a !b","^ab","42$","'猫","","  ","!nope","Á"] {
        choices.clear();
        for i in 12 {
            for j in i%5+1 {
                if choices.len > 0 { choices.push('\n'); }
                choices.append(rows[(i*7+j)%rows.len]);
            }
            pick::filter_changes(choices,query,candidates,out,i == 0);
            pick::filter(choices,query,expected,labels,true,true);
            assert(candidates == expected && out == labels);
        }
    }
    // Changing the query or the scoring mode must invalidate all scores.
    pick::filter_changes(choices,"a",candidates,out,false);
    pick::filter(choices,"a",expected,labels,true,true);
    assert(candidates == expected && out == labels);
    pick::filter_changes(choices,"a",candidates,out,false,false);
    pick::filter(choices,"a",expected,labels);
    assert(candidates == expected && out == labels);
    pick::filter_changes("a\nb\nc","a",candidates,out,false);
    assert(out == "a" && candidates == [0]);
    pick::filter_changes("a\nb\nca","a",candidates,out,false);
    assert(out == "a\nca" && candidates == [0,2]);
}
