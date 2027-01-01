// Tree-sitter syntax and query results use UTF-8 byte offsets, like the rest
// of the editor. Returned slices are valid until the next parser operation.
namespace ts;
import std;
import core.syntax;
import platform.linux;
import core.syntax.transport;
import core.syntax.predicates;

struct Node {
    start: i64,
    end: i64,
    parent: i64,
    named: bool,
    empty_at_point: bool = false,
    after_empty: bool = false,
    has_children: bool = false,
    child_for_byte: bool = false, // branch requests only, for the current byte
    subtree: i64 = 1, // all descendants and the node itself, also those not listed
    kind: u8[..96] = "",
    field: u8[..64] = "",
}

struct Capture {
    start: i64,
    end: i64,
    name: u8[..96] = "",
    group: i64,
    pattern: i64 = 0,
    injection: i64 = -1,
    header: bool = false,
    inherit: bool = true,
    combined: bool = false,
    include_children: bool = false,
    negative_local: bool = false,
    include_unnamed: bool = false,
    child_first: i64 = 0,
    child_end: i64 = 0,
    subtree: i64 = 1,
    parent_start: i64 = 0,
    parent_subtree: i64 = -1,
}

fn capture_limit() -> i64 {
    let exemplar = [Capture { .. }];
    unix::document_limit()/bytes_of(exemplar).len
}

fn append_capture(out: Capture[>..]&, name: const u8[:], start: i64, end: i64,
                  group: i64, id: i64, pattern: const Pattern&,
                  child_first: i64 = 0, child_end: i64 = 0, subtree: i64 = 1,
                  parent_start: i64 = 0, parent_subtree: i64 = -1) {
    if name.len == 0 || name.len > 96 { return; }
    var value = Capture { start: start, end: end, group: group, pattern: id,
        injection: pattern.injection, header: pattern.header, inherit: pattern.inherit,
        combined: pattern.combined, include_children: pattern.include_children,
        negative_local: pattern.negative_local, include_unnamed: pattern.include_unnamed,
        child_first: child_first, child_end: child_end, subtree: subtree,
        parent_start: parent_start, parent_subtree: parent_subtree, .. };
    value.name.append(name);
    out.push(value);
}

fn query_ranges(language: i64, text: const u8[:], kind: const u8[:], first: i64, past: i64,
         out: Capture[>..]&, revision: i64, ranges: const Span[:], base: i64, newline: i64 = -1,
         layer_id: i64 = -1, injected: bool = false) -> bool {
    if !request_ranges(language,text,kind,first,past,revision,ranges,base,layer_id,-1,injected) { return false; }
    var names: const u8[:][>..] = [];
    var patterns: Pattern[>..] = [];
    var raw: RawCapture[>..] = [];
    var groups: Group[>..] = [];
    var order: i64[>..] = [];
    if !matches(text,names,patterns,raw,groups,order,kind == "injections",base,newline-base,
                kind == "highlights" || kind == "rainbows",kind == "rainbows") { return false; }
    // A caller can accumulate several layers in one array. Keep all
    // earlier layers intact when a new one exceeds the reserve.
    let saved = out.len;
    let limit = capture_limit();
    let ordered = order.len > 0;
    let count = if ordered { order.len } else { groups.len };
    for n in count {
        let i = if ordered { order[n] >> 16 } else { n };
        let group = groups[i];
        if !group.keep { continue; }
        let pattern .= patterns[group.pattern];
        let begin = if ordered { group.first + (order[n] & 65535) } else { group.first };
        let end = if ordered { begin + 1 } else { group.past };
        for j in begin..end {
            let c = raw[j];
            if c.omit { continue; }
            if out.len >= limit { out.pop_n(out.len-saved); return false; }
            append_capture(out,names[c.id],base+c.start,base+c.end,n,group.pattern,pattern,
                           c.child_first,c.child_end,c.subtree,c.parent_start,c.parent_subtree);
        }
        if group.range_start >= 0 && group.range_end >= group.range_start {
            if out.len >= limit { out.pop_n(out.len-saved); return false; }
            append_capture(out,pattern.range,base+group.range_start,base+group.range_end,n,group.pattern,pattern);
        }
    }
    true
}

fn query(language: const u8[:], text: const u8[:], kind: const u8[:], first: i64, past: i64,
         out: Capture[>..]&, revision: i64 = -1) -> bool {
    return query_ranges(syntax::language_id(language),text,kind,first,past,out,revision,no_ranges,0);
}
