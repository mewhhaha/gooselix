// Compare serial word completion with the persistent background index.
import os;
import std;
import lsp.word_worker;
import lsp.word_index;
import platform.linux;

fn corpus(text: u8[>..]&, n: i64) {
    for i in n {
        format(text, "CandidateWord", i, "AlphaBeta\n");
        if i%20 == 0 { format(text, "CandidateWord", i, "AlphaBeta\n"); }
    }
}

fn wait() {
    let end = clock_ns()+60000000000;
    while clock_ns() < end {
        if word_work::receive() { return; }
        assert(word_work::pool.pending > 0);
        let _ = unix::hx_poll(word_work::pool.workers[0].fd, -1, 1, 1);
    }
    abort("timeout");
}

fn main() {
    var text: u8[>..] = [];
    var result: u8[>..] = [];
    corpus(text, 150000);
    let at = clock_ns();
    word_index::adjust(text, 1);
    assert(word_index::words.distinct == 150000);
    print("index ms ", (clock_ns()-at)/1000000);
    var raw: u8[>..] = [];
    let _ = env("GOOSE_HELIX_BENCH_WORKERS", raw);
    let count, ok = parse_int(raw);
    let started = word_work::start(if ok { count } else { 2 }) {
        word_index::clear();
        word_index::adjust(text, 1);
    };
    assert(started);
    print("workers ", word_work::pool.workers.len);
    assert(word_work::request("missing", 3));
    wait();
    for q in ["cand", "CWA", "cw123", "word", "C99B", "ab", "not_present"] {
        var fastest = 10000000000;
        var worker = 10000000000;
        for _ in 3 {
            word_index::cached.generation = -1;
            result.clear();
            let start = clock_ns();
            word_index::suggestions(q, 3) { label =>
                result.append(label); result.push(0);
            };
            fastest = min(fastest, clock_ns()-start);
            let second = clock_ns();
            assert(word_work::request(q, 3));
            wait();
            worker = min(worker, clock_ns()-second);
            assert(result == word_work::pool.answer);
        }
        print(q, " serial ", fastest/1000, " us, background ", worker/1000, " us, bytes ", result.len, " checksum ", result.hash());
    }
    word_work::stop(true);
}
