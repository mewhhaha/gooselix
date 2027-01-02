// Measure completion refiltering separately from LSP transport and JSON decoding.
import std;
import os;
import core.completion;
import core.fuzzy;
import lsp.storage;
import lsp.completion;
import lsp.services;
import lsp.filter;
import lsp.option_storage;

fn provider(kind: i64, size: i64) {
    var data: u8[>..] = [];
    var options: svc::CachedCompletion[>..] = [];
    for i in size {
        let start = data.len;
        let number = 100000+i;
        if kind == 0 { format(data, "CandidateWord", number, "AlphaBeta"); }
        if kind == 1 { format(data, "CaféWord", number, "ΔeltaBeta"); }
        if kind == 2 { format(data, "示例候補", number, "関数引数"); }
        if kind == 3 {
            if i%4 == 0 { format(data, "CandidateWord", number, "AlphaBeta"); }
            if i%4 == 1 { format(data, "NewClass", number, "AbstractWord"); }
            if i%4 == 2 { format(data, "can_build_", number, "_a_widget"); }
            if i%4 == 3 { format(data, "mod::part::Module", number, "::Candidate"); }
        }
        let span = svc::CompletionSpan { start, data.len };
        options.push(svc::CachedCompletion {
            label: span, filter: span, sort_key: span, kind: 2, preselect: i%577 == 0,
            style: -1, encoded: svc::CompletionSpan { 0, 0 }, .. });
    }
    svc::completion_queues.push(svc::CompletionQueue {});
    assert(svc::commit_queue(svc::completion_queues[0], options, data));
}

// Use the full traceback scorer and a comparison sort outside the
// measured region. Check every provider index, including weak hits.
fn expected_order(query: const u8[:], order: svc::Ranked[>..]&) {
    var matcher = fuzzy::Matcher {};
    completion::prepare_filter(matcher, query);
    let cutoff = (7 + matcher.needle.len * 14) / 3;
    let queue .= svc::completion_queues[0];
    for &entry, i in svc_pool::view(svc::completion_items, queue.items) {
        let raw = fuzzy::score(matcher, svc::cached_field(queue, entry.filter), true);
        if raw < 0 { continue; }
        let score = raw/3;
        order.push(svc::Ranked { score, score <= cutoff, entry.preselect, 0, i as u32, .. });
    }
    sort(order) { a, b => svc::better_completion(a, b) };
}

fn run(kind: i64, size: i64, queries: const (const u8[:])[:]) {
    svc::clear_result();
    svc::update_buffer("", "start", "text", "/", true);
    svc::clear_completion_cache();
    provider(kind, size);
    for q in queries {
        var order: svc::Ranked[>..] = [];
        expected_order(q, order);
        var fastest = 10000000000;
        for pass in 4 {
            svc::clear_result();
            svc::update_buffer("", q, "text", "/", false);
            let queue .= svc::completion_queues[0];
            queue.score_version = -1;
            let at = clock_ns();
            svc::render_completions(q.len, false);
            let elapsed = clock_ns()-at;
            if pass > 0 { fastest = min(fastest, elapsed); }
            assert(svc::menu_count() == order.len);
            for &entry, i in order { assert(svc::menu_item(i).completion_option == entry.order); }
        }
        print("corpus ", kind, " query ", q, " us ", fastest/1000, " hits ", order.len);
    }
    svc::clear_completion_cache();
    svc::dismiss();
}

fn main() {
    let _ = svc::poll();
    svc::set_completion(false, false);
    let n = 50000;
    run(0, n, ["c", "ca", "cand", "cw", "cwa", "cwb", "c1b", "word", "c00", "none"]);
    run(1, n, ["c", "ca", "cafe", "café", "cw", "cwb", "δ", "word", "c00", "none"]);
    run(2, n, ["示", "示例", "候", "示引", "関数", "引数", "示1数", "0", "c", "none"]);
    run(3, n, ["c", "ca", "can", "cw", "cwa", "cwb", "c1b", "word", "c00", "none"]);
}
