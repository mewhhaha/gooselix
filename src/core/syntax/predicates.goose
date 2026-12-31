// Interpret TSQuery predicate steps after the native tree walk. Matches stay
// in cursor order, but are linked by pattern so each regular expression is
// compiled only once per query, independent of how many nodes it matches.
namespace ts;
import std;
import core.syntax;
import core.line_ending;
import platform.linux;
import core.syntax.transport;
import core.search.matcher;
import core.search.compiler;

struct Step { kind: i64, id: i64 = -1, text: const u8[:] = "" }
struct RawCapture {
    id: i64, start: i64, end: i64, kind: const u8[:],
    child_first: i64, child_end: i64, subtree: i64 = 1, omit: bool = false,
    parent_start: i64 = 0, parent_subtree: i64 = -1,
}
struct Group {
    pattern: i64, first: i64, past: i64, next: i64, keep: bool = true,
    range_start: i64 = -1, range_end: i64 = -1,
}
struct Pattern {
    first: i64, past: i64, tail: i64 = -1,
    injection: i64 = -1, header: bool = false, inherit: bool = true,
    range: const u8[:] = "",
    combined: bool = false, include_children: bool = false, include_unnamed: bool = false,
    negative_local: bool = false,
}

fn argument(raw: const RawCapture[:], g: Group, id: i64) -> i64 {
    for i in g.first..g.past { if raw[i].id == id { return i; } }
    -1
}

fn is_one_of(word: const u8[:], args: const Step[:]) -> bool {
    for arg in args { if word == arg.text { return true; } }
    false
}

fn integer(s: const u8[:]) -> i64 {
    var value = 0;
    for c in s { if ascii::is_digit(c) && value < 10000000 { value = value * 10 + c - '0'; } }
    return if starts_with(s,"-") { -value } else { value };
}

fn has_break(text: const u8[:], first: i64, past: i64) -> bool { find(text[first..past],"\n") >= 0 }

// Indent queries observe a hypothetical line break at `newline` before the
// editor has inserted it into the source document.
fn predicate(text: const u8[:], raw: RawCapture[:], group: Group&, op: const u8[:],
             args: const Step[:], regex: const hxre::Program&, machine: hxre::Machine&, newline: i64) -> bool {
    if op == "make-range!" && args.len >= 3 {
        let start = argument(raw,group,args[1].id);
        let end = argument(raw,group,args[2].id);
        if start >= 0 && end >= 0 {
            group.range_start = raw[start].start;
            group.range_end = raw[end].end;
        }
        return true;
    }
    if args.len == 0 || args[0].kind != 1 { return true; }
    let other = if args.len > 1 && args[1].kind == 1 { argument(raw,group,args[1].id) } else { -1 };
    let value = if other >= 0 { text[raw[other].start..raw[other].end] }
        else if args.len > 1 { args[1].text } else { "" };
    if op == "select-adjacent!" && other >= 0 {
        // Go backwards through the documentation run. A blank line
        // separates earlier comments from the definition being tagged.
        var start = raw[other].start;
        for j in group.past-group.first {
            let item .= raw[group.past-j-1];
            if item.id != args[0].id { continue; }
            if (item.end < start && hx::count_newlines(text[item.end..start],start-item.end) > 1) ||
               (item.start > start && has_break(text,start,item.start)) { item.omit = true; }
            else { start = item.start; }
        }
        return true;
    }
    let negative = starts_with(op,"not-");
    for i in group.first..group.past {
        let c .= raw[i];
        if c.id != args[0].id { continue; }
        let word = text[c.start..c.end];
        var pass = true;
        if op == "match?" || op == "not-match?" {
            pass = hxre::find_match(regex,machine,word,0,word.len,false).start >= 0;
        } else if op == "eq?" || op == "not-eq?" { pass = word == value; }
        else if op == "kind-eq?" || op == "not-kind-eq?" { pass = c.kind == value; }
        else if op == "any-of?" || op == "not-any-of?" { pass = is_one_of(word,args[1..]); }
        else if op == "same-line?" || op == "not-same-line?" {
            let first = if other >= 0 { min(c.start,raw[other].start) } else { 0 };
            let last = if other >= 0 { max(c.start,raw[other].start) } else { 0 };
            pass = other >= 0 && !(first < newline && newline <= last) && !has_break(text,first,last);
        } else if op == "one-line?" || op == "not-one-line?" {
            pass = !(c.start < newline && newline < c.end) && !has_break(text,c.start,c.end);
        }
        else if op == "strip!" && args.len >= 2 {
            // Shipped tag queries remove comment delimiters at the
            // boundaries. Keep the remaining byte range in source space.
            let prefix = hxre::find_match(regex,machine,word,0,word.len,false);
            if prefix.start == 0 { c.start += prefix.end; }
            let suffix = hxre::find_match(regex,machine,word,max(0,prefix.end),word.len,false);
            if prefix.start > 0 && prefix.end == word.len { c.end -= prefix.end-prefix.start; }
            else if suffix.start >= 0 && suffix.end == word.len {
                c.end = max(c.start,c.end-(suffix.end-suffix.start));
            }
        } else if op == "trim!" {
            while c.start < c.end && is_space(text[c.start]) { c.start += 1; }
            while c.end > c.start && is_space(text[c.end-1]) { c.end -= 1; }
        } else if op == "offset!" && args.len == 5 {
            c.start = clamp(c.start + integer(args[2].text),0,text.len);
            c.end = clamp(c.end + integer(args[4].text),c.start,text.len);
        } else { continue; }
        if pass == negative { return false; }
    }
    true
}

fn apply_predicates(text: const u8[:], raw: RawCapture[:], groups: Group[:],
                    patterns: Pattern[:], steps: const Step[:], newline: i64) {
    var regex = hxre::Program {};
    var machine = hxre::Machine {};
    var error: u8[>..] = [];
    for &pattern in patterns {
        if pattern.tail < 0 { continue; }
        var i = pattern.first;
        while i < pattern.past {
            let op = steps[i].text;
            i += 1;
            let begin = i;
            while i < pattern.past && steps[i].kind != 0 { i += 1; }
            let args = steps[begin..i];
            i += 1;
            if op == "set!" && args.len > 0 {
                let key = args[0].text;
                if key == "injection.combined" { pattern.combined = true; }
                if key == "injection.include-children" || key == "rainbow.include-children" {
                    pattern.include_children = true;
                }
                if key == "injection.include-unnamed-children" { pattern.include_unnamed = true; }
                if args.len > 1 {
                    let value = args[1].text;
                    if key == "injection.language" { pattern.injection = syntax::language_id(value); }
                    if key == "scope" { pattern.header = value == "header"; }
                    if key == "local.scope-inherits" { pattern.inherit = value != "false"; }
                }
                continue;
            }
            if op == "is-not?" && args.len > 0 && args[0].text == "local" {
                pattern.negative_local = true;
                continue;
            }
            if op == "make-range!" && args.len >= 3 { pattern.range = args[0].text; }
            if (op == "match?" || op == "not-match?" || op == "strip!") && args.len >= 2 {
                error.clear();
                let _ = hxre::compile(regex,args[1].text,false,false,error);
            }
            var item = pattern.tail;
            while item >= 0 {
                let group .= groups[item];
                if group.keep { group.keep = predicate(text,raw,group,op,args,regex,machine,newline); }
                item = group.next;
            }
        }
    }
}

fn metadata(r: Read&, names: const u8[:][>..]&, patterns: Pattern[>..]&, steps: Step[>..]&) -> bool {
    let step_limit = unix::document_limit()/32;
    let count = number(r);
    if count > 65536 { return false; }
    for _ in count {
        names.push(bytes(r));
        if r.failed { return false; }
    }
    let total = number(r);
    if total > 65536 { return false; }
    for _ in total {
        let first = steps.len;
        let n = number(r);
        if n > 65536 || n > step_limit-steps.len { return false; }
        for _ in n {
            let kind = number(r);
            if kind == 2 { steps.push(Step { kind: kind, text: bytes(r), .. }); }
            else if kind == 1 { steps.push(Step { kind: kind, id: number(r), .. }); }
            else if kind == 0 { steps.push(Step { kind: kind, .. }); }
            else { return false; }
            if r.failed { return false; }
        }
        patterns.push(Pattern { first: first, past: steps.len, .. });
    }
    !r.failed
}

fn matches(text: const u8[:], names: const u8[:][>..]&, patterns: Pattern[>..]&,
           raw: RawCapture[>..]&, groups: Group[>..]&, order: i64[>..]&,
           injection: bool, base: i64, newline: i64,
           ranked: bool = false, parents: bool = false) -> bool {
    children.clear();
    var steps: Step[>..] = [];
    var r = Read {};
    if !metadata(r,names,patterns,steps) { return false; }
    // RawCapture contains a borrowed kind slice, so bytes_of cannot be
    // applied to it. Budget eleven 64-bit words per raw record.
    let budget = unix::document_limit();
    let raw_limit = min(300000,budget/88);
    let group_limit = min(300000,budget/56);
    let span = [Span { .. }];
    let child_limit = budget/bytes_of(span).len;
    while r.at < reply.len {
        let id = number(r);
        let descriptor = number(r);
        var count = descriptor;
        if ranked {
            // Store cursor order separately so a quantified capture list
            // and its predicates need to be decoded and evaluated once.
            count = descriptor & 65535;
            let selected = descriptor >> 16;
            if order.len >= 300000 || r.failed { return false; }
            if (id & 0x80000000) != 0 {
                let prior = id & 0x7fffffff;
                if count != 0 || prior >= groups.len || selected >= groups[prior].past-groups[prior].first {
                    return false;
                }
                order.push((prior << 16) | selected);
                continue;
            }
            if selected >= count { return false; }
            order.push((groups.len << 16) | selected);
        }
        if id >= patterns.len || count > 65535 || groups.len >= group_limit || raw.len+count > raw_limit { return false; }
        let first = raw.len;
        for _ in count {
            var item = RawCapture { id: number(r), start: number(r), end: number(r),
                                    kind: bytes(r),
                                    child_first: children.len, child_end: children.len, .. };
            if ranked || parents { item.subtree = number(r); }
            if parents {
                item.parent_start = number(r)+base;
                item.parent_subtree = number(r);
            }
            if injection {
                let length = number(r);
                if length > 1000000 || length > child_limit-children.len { return false; }
                for _ in length {
                    let child = Span { start: number(r) + base, end: number(r) + base, named: number(r) != 0, .. };
                    if r.failed || child.start > child.end || child.end > base + text.len { return false; }
                    children.push(child);
                }
                item.child_end = children.len;
            }
            if r.failed || item.id >= names.len || item.start > item.end || item.end > text.len { return false; }
            raw.push(item);
        }
        groups.push(Group { pattern: id, first: first, past: raw.len, next: patterns[id].tail, .. });
        patterns[id].tail = groups.len - 1;
    }
    if r.failed { return false; }
    apply_predicates(text,raw,groups,patterns,steps,newline);
    true
}
