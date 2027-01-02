// helix-core/src/syntax.rs, Loader::language_for_match. Direct IDs
// win. Otherwise each expression supplies its first leftmost match,
// then the loader picks the longest result in configuration order.
namespace ts;
import std;
import core.syntax;
import core.syntax.languages;
import core.search.compiler;
import core.search.program;
import core.search.matcher;

struct InjectionMatch { language: i64 = -1, start: i64 = 0, length: i64 = 0 }
struct Alias { name: u8[..96] = "", result: InjectionMatch = InjectionMatch {} }
struct InjectionPattern {
    language: i64,
    starts: u64,
    start: i64 = -1,
    length: i64 = 0,
    rank: i64 = -1,
}
struct LabelOutput {
    pattern: i64,
    next: i64 = -1,
    before: i64 = -1,
    before_flags: i64 = 0,
    after: i64 = -1,
    after_flags: i64 = 0,
}
struct LabelPath {
    pc: i64,
    output: LabelOutput,
    bytes: u8[..96] = "",
}
// The injection-regex of all languages, and the labels that were looked up.
root struct Labels {
    generation: i64 = -1,       // of the languages
    aliases: Alias[>..] = [],
    patterns: InjectionPattern[>..] = [],
    regexes: i64[>..] = [],     // patterns that are not in the trie
    first: i64[256] = [0; 256], // states of the trie after one byte
    outputs: LabelOutput[>..] = [],
    matches: i64[>..] = [],
}
var labels = Labels {};
var label_trie = hxre::Program {};

// Most injection patterns describe small ordered sets of ASCII words.
// Walk compiled branches in the same order as the Thompson matcher.
// Reject nullable, cyclic, oversized or unsupported expressions as a
// whole so they use the regular matcher with its original priorities.
fn label_paths(p: const hxre::Program&, index: i64, words: LabelPath[>..]&, total: i64&) -> bool {
    if p.byte_mode || p.ops.len > 256 { return false; }
    var todo: LabelPath[..32] = [];
    todo.push(LabelPath { pc:p.entry, output:LabelOutput { pattern:index, .. }, .. });
    var steps = 0;
    let first = words.len;
    while todo.len > 0 {
        var path = todo.pop();
        loop {
            steps += 1;
            if steps > 384 { return false; }
            let op = p.ops[path.pc];
            path.pc = op.next;
            if op.kind == hxre::Kind.Accept {
                if path.bytes.len == 0 || words.len-first >= 32 { return false; }
                total += path.bytes.len;
                if total > 8192 { return false; }
                words.push(path);
                break;
            }
            if op.kind == hxre::Kind.Save { continue; }
            if op.kind == hxre::Kind.Split {
                if todo.len == todo.cap { return false; }
                var other = path;
                other.pc = op.value;
                todo.push(other);
                continue;
            }
            if op.kind == hxre::Kind.Look {
                if path.bytes.len == 0 && path.output.before < 0 {
                    path.output.before = op.value;
                    path.output.before_flags = op.flags;
                } else if path.bytes.len > 0 && path.output.after < 0 {
                    path.output.after = op.value;
                    path.output.after_flags = op.flags;
                } else { return false; }
                continue;
            }
            if path.output.after >= 0 || path.bytes.len == path.bytes.cap { return false; }
            if op.kind == hxre::Kind.Literal {
                if (op.flags & hxre::IGNORE_CASE) != 0 || op.value >= 128 { return false; }
                path.bytes.push(op.value as u8);
            } else if op.kind == hxre::Kind.Class {
                let set = p.sets[op.value];
                if set.first == set.past { return false; }
                for span in p.ranges[set.first..set.past] {
                    if span.high > 128 || span.high-span.low > todo.cap-todo.len { return false; }
                    for symbol in span.low..span.high {
                        var other = path;
                        other.bytes.push(symbol as u8);
                        todo.push(other);
                    }
                }
                break;
            } else { return false; }
        }
    }
    words.len > first
}

fn injection_patterns() {
    labels.aliases.clear();
    labels.aliases.resize(512, Alias {});
    labels.patterns.clear();
    labels.outputs.clear();
    labels.matches.clear();
    labels.regexes.clear();
    var regex = hxre::Program {};
    var err: u8[>..] = [];
    var words: LabelPath[>..] = [];
    var total = 0;
    for n in syntax::language_count() {
        let i = syntax::configured_id(n);
        let pattern = syntax::language(i).injection_regex;
        if pattern.len == 0 { continue; }
        err.clear();
        if !syntax::compile_injection(regex, pattern, err) { continue; }
        let first = words.len;
        var size = total;
        let indexed = label_paths(regex, labels.patterns.len, words, size);
        var starts: u64 = 0;
        if indexed { total = size; }
        else {
            words.pop_n(words.len-first);
            labels.regexes.push(labels.patterns.len);
            if regex.filter_start || regex.prefixes.len > 0 || regex.symbols.len > 0 {
                for yes, b in regex.leading { if yes { starts |= 1 << (b&63); } }
            }
        }
        labels.patterns.push(InjectionPattern { language:i, starts:starts, .. });
    }
    hxre::begin_prefixes(label_trie, total);
    for &path, rank in words {
        var state = 0;
        for b in path.bytes { state = hxre::extend_prefix(label_trie, state, b, rank); }
        var result = path.output;
        result.next = label_trie.prefixes[state].terminal;
        label_trie.prefixes[state].terminal = rank;
        labels.outputs.push(result);
    }
    hxre::prefix_links(label_trie);
    for &state, b in labels.first { state = hxre::prefix_step(label_trie, 0, b); }
    labels.generation = syntax::generation;
}

// Multiple languages may share a terminal, and a later end position
// can correspond to an earlier start or a higher-priority alternative.
fn scan_labels(name: const u8[:]) {
    var state = 0;
    for b, i in name {
        state = if state == 0 { labels.first[b] } else { hxre::prefix_step(label_trie, state, b) };
        if state == 0 { continue; }
        var id = label_trie.prefixes[state].output;
        while id != 0 {
            let prefix = label_trie.prefixes[id];
            let start = i+1-prefix.depth;
            var rank = prefix.terminal;
            while rank >= 0 {
                let item = labels.outputs[rank];
                if (item.before < 0 || hxre::check_assertion(name, start, item.before, item.before_flags)) &&
                   (item.after < 0 || hxre::check_assertion(name, i+1, item.after, item.after_flags)) {
                    let p .= labels.patterns[item.pattern];
                    if p.start < 0 { labels.matches.push(item.pattern); }
                    if p.start < 0 || start < p.start || (start == p.start && rank < p.rank) {
                        p.start = start;
                        p.length = prefix.depth;
                        p.rank = rank;
                    }
                }
                rank = item.next;
            }
            id = label_trie.prefixes[prefix.failure].output;
        }
    }
}

fn injection_language(name: const u8[:]) -> i64 {
    injection_match(name).language
}

fn injection_match(name: const u8[:]) -> InjectionMatch {
    // Fence info strings can include long option lists. Match the whole
    // label without retaining oversized strings in the hot alias table.
    if name.len == 0 { return InjectionMatch {}; }
    let id = syntax::language_id(name);
    if id >= 0 { return InjectionMatch { language:id, length:name.len, .. }; }
    if labels.generation != syntax::generation { injection_patterns(); }
    // Keep accepting new aliases after a file with many distinct fences.
    var slot = -1;
    if name.len <= labels.aliases[0].name.cap {
        let first = (hash(name)&511) as i64;
        slot = first;
        for offset in 4 {
            let i = (first+offset)&511;
            if labels.aliases[i].name.len == 0 { slot = i; break; }
            if labels.aliases[i].name == name { return labels.aliases[i].result; }
        }
    }

    // Only visit expressions with an actual match or ones that require
    // the full regex engine. Break equal-length ties by the merged order,
    // regardless of the order in which the hits were discovered.
    scan_labels(name);
    var best = InjectionMatch {};
    var winner = labels.patterns.len;
    for i in labels.matches {
        let p .= labels.patterns[i];
        if p.length > best.length || (p.length == best.length && i < winner) {
            best = InjectionMatch { language:p.language, start:p.start, length:p.length };
            winner = i;
        }
        p.start = -1;
    }
    labels.matches.clear();
    if labels.regexes.len > 0 {
        var bytes: u64 = 0;
        for b in name { bytes |= 1 << (b&63); }
        var regex = hxre::Program {};
        var machine = hxre::Machine {};
        var err: u8[>..] = [];
        for i in labels.regexes {
            if best.length == name.len && winner < i { break; }
            let p = labels.patterns[i];
            if p.starts != 0 && (p.starts&bytes) == 0 { continue; }
            err.clear();
            if !syntax::compile_injection(regex, syntax::language(p.language).injection_regex, err) { continue; }
            let hit = hxre::find_match(regex, machine, name, 0, name.len, false);
            if hit.start < 0 || hit.end <= hit.start { continue; }
            let length = hit.end-hit.start;
            if length > best.length || (length == best.length && i < winner) {
                best = InjectionMatch { language:p.language, start:hit.start, length:length };
                winner = i;
            }
        }
    }
    if slot >= 0 {
        labels.aliases[slot].name.clear();
        labels.aliases[slot].name.append(name);
        labels.aliases[slot].result = best;
    }
    best
}
