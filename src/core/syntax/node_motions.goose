// Questions about many ranges at once. Each goes to the parser of the layer
// that has the range, which answers all questions about that layer together.
namespace hx;

import std;
import core.selection;
import core.syntax.layer_map;
import core.syntax.layers;
import core.syntax.transport;
import tree_sitter.motions;

// A range to ask about, and then its answers. Nothing is asked for a layer of
// -1, which is also the result if neither the layer nor an outer one has a
// tree. Such a job keeps its earlier answers.
struct Job { layer: i64, start: i64, end: i64, first: i64 = 0, past: i64 = 0 }
// All answers that a command has received.
var answers: ts::Span[>..] = [];

// The socket to a parser has room for a request with so many ranges.
const ASKED_RANGES = 8192;

// Start a command with a question about each selection.
fn ask(text: const u8[:], ranges: const Range[:], motion: tsworker::Motion, jobs: Job[>..]&) {
    answers.clear();
    for r in ranges { jobs.push(Job { layer: layer_at(text, lo(r), hi(r)), start: lo(r), end: hi(r), .. }); }
    ask(text, tsworker::Question { motion: motion, .. }, jobs);
}

fn answers_to(job: Job) -> const ts::Span[:] { answers[job.first..job.past] }

// A layer without a tree leaves its questions to the layer around it.
fn ask(text: const u8[:], question: tsworker::Question, jobs: Job[:]) {
    var queue: i64[>..] = [];
    for &job, i in jobs {
        if job.layer < 0 { continue; }
        job.first = 0;
        job.past = 0;
        queue.push(i);
    }
    var later: i64[>..] = [];
    while queue.len > 0 {
        sort(queue) { a, b => jobs[a].layer < jobs[b].layer };
        later.clear();
        var at = 0;
        while at < queue.len {
            let layer = jobs[queue[at]].layer;
            var end = at+1;
            while end < queue.len && end-at < ASKED_RANGES && jobs[queue[end]].layer == layer { end += 1; }
            if !ask_layer(text, question, layer, jobs, queue[at..end]) {
                for i in queue[at..end] {
                    jobs[i].layer = layer_map.layers[layer].parent;
                    if jobs[i].layer >= 0 { later.push(i); }
                }
            }
            at = end;
        }
        queue.clear();
        queue.append(later);
    }
}

fn ask_layer(text: const u8[:], question: tsworker::Question, id: i64, jobs: Job[:], chosen: const i64[:]) -> bool {
    let layer = layer_map.layers[id];
    var numbers: u8[>..] = [];
    for n in tsworker::encode(question) { ts::put_u32(numbers, n); }
    for i in chosen {
        ts::put_u32(numbers, jobs[i].start-layer.start);
        ts::put_u32(numbers, jobs[i].end-layer.start);
    }
    let source = ts::layer_source(layer, layer_map.spans, text, layer_map.revision);
    if !ts::request(source, ts::Ask.Motions, numbers) { return false; }
    var r = ts::Read {};
    for i in chosen {
        jobs[i].first = answers.len;
        for _ in ts::number(r) {
            if r.failed { return false; }
            answers.push(ts::Span { start: layer.start+ts::number(r), end: layer.start+ts::number(r), .. });
        }
        jobs[i].past = answers.len;
    }
    !r.failed
}
