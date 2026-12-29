// Port of helix-core/src/object.rs and the syntax-backed movements from
// movement.rs, textobject.rs, match_brackets.rs and surround.rs.
namespace hx;

import std;
import core.chars;
import core.graphemes;
import core.match_brackets;
import core.selection;
import core.structure;
import core.syntax.tree_sitter;
import core.syntax.textobject_cache;
import core.surround;
import core.textobject;

fn node_range(node: SyntaxNode, forward: bool) -> Range {
    with_direction(range(node.start,node.end),forward)
}

fn expand_selection(text: const u8[:], r: Range) -> Range {
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    var n = covering_node(nodes,lo(r),hi(r),false);
    while n > 0 && nodes[n].start == lo(r) && nodes[n].end == hi(r) { n = nodes[n].parent; }
    return node_range(nodes[n], r.head >= r.anchor);
}

fn shrink_selection(text: const u8[:], r: Range) -> Range {
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    var n = covering_node(nodes,lo(r),hi(r),false);
    if nodes[n].first >= 0 { n = nodes[n].first; }
    return node_range(nodes[n],r.head >= r.anchor);
}

fn select_sibling(text: const u8[:], r: Range, forward: bool) -> Range {
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    var n = covering_node(nodes,lo(r),hi(r),false);
    while n > 0 {
        let sibling = if forward { nodes[n].next } else { nodes[n].prev };
        if sibling >= 0 { n = sibling; break; }
        n = nodes[n].parent;
    }
    return node_range(nodes[n],forward);
}

fn select_children(text: const u8[:], ranges: Range[>..]&, primary: i64&, siblings: bool) {
    var nodes: SyntaxNode[>..] = [];
    var result: Range[>..] = [];
    syntax_tree(text,nodes);
    for r in ranges {
        var n = covering_node(nodes,lo(r),hi(r),false);
        if siblings {
            n = nodes[n].parent;
            while n >= 0 && nodes[n].first == nodes[n].last { n = nodes[n].parent; }
        }
        let count = result.len;
        if n >= 0 {
            var child = nodes[n].first;
            while child >= 0 {
                if nodes[child].named { result.push(node_range(nodes[child],r.head >= r.anchor)); }
                child = nodes[child].next;
            }
        }
        if count == result.len { result.push(r); }
    }
    ranges.clear();
    ranges.append(result);
    normalize(ranges,primary);
}

fn select_all_children(text: const u8[:], ranges: Range[>..]&, primary: i64&) {
    select_children(text,ranges,primary,false);
}

fn select_all_siblings(text: const u8[:], ranges: Range[>..]&, primary: i64&) {
    select_children(text,ranges,primary,true);
}

fn move_parent_node_end(text: const u8[:], r: Range, forward: bool, extend: bool) -> Range {
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    let idx = covering_node(nodes,lo(r),hi(r),true);
    var head = if forward { nodes[idx].end } else { nodes[idx].start };
    if !forward && head == cursor(text,r) {
        var n = nodes[idx].parent;
        while n >= 0 && (!nodes[n].named || nodes[n].start >= head) { n = nodes[n].parent; }
        if n >= 0 { head = nodes[n].start; }
    }
    if !extend { return with_direction(range(head,next_char(text,head)),r.head >= r.anchor); }
    if head >= r.anchor { head = next_char(text,head); }
    return range(r.anchor,head);
}

fn node_scalar(text: const u8[:], node: SyntaxNode) -> i64 {
    if node.end <= node.start || node.end != next_char(text,node.start) { return -1; }
    return char_at(text,node.start);
}

fn scan_siblings(text: const u8[:], nodes: const SyntaxNode[:], from: i64,
                 nest: i64, target: i64, forward: bool, anonymous: bool) -> i64 {
    var depth = 0;
    var n = from;
    let limit = if anonymous { 64 } else { 16 };
    for _ in limit {
        if n < 0 { break; }
        let item = nodes[n];
        if !anonymous || !item.named {
            let c = node_scalar(text,item);
            if c == target {
                if depth == 0 { return item.start; }
                depth -= 1;
            } else if c == nest { depth += 1; }
        }
        n = if forward { item.next } else { item.prev };
    }
    return -1;
}

fn matching_in_tree(text: const u8[:], nodes: const SyntaxNode[:], pos: i64, fuzzy: bool) -> i64 {
    if pos < 0 || pos >= text.len || (!fuzzy && !is_valid_pair(char_at(text,pos))) { return -1; }
    var n = covering_node(nodes,pos,next_char(text,pos),false);
    let leaf = nodes[n];
    while n >= 0 {
        let item = nodes[n];
        if item.close >= 0 {
            if item.close == pos { return item.start; }
            if fuzzy || item.start == pos { return item.close; }
        }
        // A tuple pattern such as Some(value) has a type before the
        // opening parenthesis. These delimiters are siblings of the value.
        let ch = node_scalar(text,item);
        if is_valid_pair(ch) && (ch != '|' || (item.parent >= 0 && nodes[item.parent].open == ch)) {
            let open,close = get_pair(ch);
            if ch == close {
                let left = scan_siblings(text,nodes,item.prev,close,open,false,false);
                if left >= 0 { return left; }
            }
            if ch == open {
                let right = scan_siblings(text,nodes,item.next,open,close,true,false);
                if right >= 0 { return right; }
            }
        }
        if fuzzy {
            var next = item.next;
            for _ in 16 {
                if next < 0 { break; }
                let candidate = node_scalar(text,nodes[next]);
                if is_close_pair(candidate) && (candidate != '|' || (item.parent >= 0 && nodes[item.parent].open == candidate)) {
                    let open,close = get_pair(candidate);
                    if scan_siblings(text,nodes,nodes[next].prev,close,open,false,false) >= 0 {
                        return nodes[next].start;
                    }
                }
                next = nodes[next].next;
            }
        } else if item.named { break; }
        n = item.parent;
    }
    if leaf.first < 0 && leaf.named {
        let other = find_matching_bracket_plaintext(text[leaf.start..leaf.end],pos - leaf.start);
        if other >= 0 { return leaf.start + other; }
    }
    return -1;
}

fn matching_bracket(text: const u8[:], pos: i64, fuzzy: bool) -> i64 {
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    return matching_in_tree(text,nodes,pos,fuzzy);
}

fn find_matching_bracket(text: const u8[:], pos: i64) -> i64 {
    matching_bracket(text,pos,false)
}

fn find_matching_bracket_fuzzy(text: const u8[:], pos: i64) -> i64 {
    matching_bracket(text,pos,true)
}

// A closest-pair search starts at the exclusive end of the range, so
// repeating a selection expands outwards. A typed delimiter instead starts
// at the block cursor, even when it is on the delimiter itself.
fn find_pairs_syntax(text: const u8[:], r: Range, ch: i64, count: i64) -> i64, i64 {
    if ch >= 0 && !is_valid_pair(ch) { return find_pairs(text,r,ch,count); }
    if ch >= 0 && (text.len < 2 || hi(r) >= text.len) { return -1,-1; }
    let open,close = get_pair(ch);
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    var remaining = max(count,1);
    if ch < 0 {
        var p = hi(r);
        while p < text.len {
            let first = matching_in_tree(text,nodes,p,true);
            if first < 0 { break; }
            let second = matching_in_tree(text,nodes,first,false);
            if second < 0 { break; }
            let a = min(first,second);
            let b = max(first,second);
            if a <= lo(r) && b >= prev_char(text,hi(r)) {
                remaining -= 1;
                if remaining == 0 { return a,b; }
            }
            p = next_grapheme(text,max(p,b));
        }
        return -1,-1;
    }
    let pos = cursor(text,r);
    var n = covering_node(nodes,pos,next_char(text,pos),false);
    var found = false;
    var child = -1;
    while n >= 0 {
        let item = nodes[n];
        var a = -1;
        var b = -1;
        if item.open == open && item.close >= pos {
            a = item.start;
            b = item.close;
        } else if item.first != item.last && open != close {
            var right = child;
            if right < 0 {
                right = item.first;
                while right >= 0 && nodes[right].end <= pos { right = nodes[right].next; }
            }
            var left = if right < 0 { item.last } else { nodes[right].prev };
            if child >= 0 && !nodes[child].named {
                let c = node_scalar(text,nodes[child]);
                if c == open { left = child; }
                if c != close { right = nodes[child].next; }
            } else if child >= 0 { right = nodes[child].next; }
            a = scan_siblings(text,nodes,left,close,open,false,true);
            b = scan_siblings(text,nodes,right,open,close,true,true);
        }
        if a >= 0 && a <= pos && b >= pos {
            found = true;
            remaining -= 1;
            if remaining == 0 { return a,b; }
        }
        child = n;
        n = item.parent;
    }
    if !found { return find_pairs(text,r,ch,count); }
    return -1,-1;
}

fn textobject_pair_syntax(text: const u8[:], r: Range, ch: i64, around: bool, count: i64) -> Range {
    let a,b = find_pairs_syntax(text,r,ch,count);
    return pair_range(text,r,a,b,around);
}

// The fallback captures the same three kinds of extents used by the
// runtime textobject queries. A movement capture takes precedence over
// around and inside, in that order.
fn structural_captures(text: const u8[:], nodes: const SyntaxNode[:], ch: i64,
                       around: bool, hits: Range[>..]&) {
    for node in nodes {
        if (ch == 'f' && node.kind == NodeKind.Function) || (ch == 'T' && node.test) ||
           (ch == 't' && node.kind == NodeKind.Class) {
            if around { hits.push(node_range(node,true)); }
            else if node.body >= 0 { hits.push(node_range(nodes[node.body],true)); }
        } else if ch == 'x' && node.kind == NodeKind.Element {
            if around { hits.push(node_range(node,true)); }
            else if node.first != node.last { hits.push(range(nodes[node.first].end,nodes[node.last].start)); }
        } else if ch == 'c' && node.kind == NodeKind.Comment {
            if !around || node_text(text,nodes,node.prev).len == 0 || nodes[node.prev].kind != NodeKind.Comment {
                var end = node.end;
                var next = node.next;
                while around && next >= 0 && nodes[next].kind == NodeKind.Comment {
                    end = nodes[next].end;
                    next = nodes[next].next;
                }
                hits.push(range(node.start,end));
            }
        } else if node.named && node.parent >= 0 && (ch == 'a' || ch == 'e') {
            let open = nodes[node.parent].open;
            if ch == 'a' && (open == '(' || open == '<' || open == '|') {
                var end = node.end;
                if around && node_text(text,nodes,node.next) == "," { end = nodes[node.next].end; }
                hits.push(range(node.start,end));
            } else if ch == 'e' && around && (open == '[' || open == '(') {
                hits.push(node_range(node,true));
            }
        }
    }
}

fn object_name(ch: i64) -> const u8[:] {
    if ch == 'f' { return "function"; }
    if ch == 't' { return "class"; }
    if ch == 'a' { return "parameter"; }
    if ch == 'T' { return "test"; }
    if ch == 'c' { return "comment"; }
    if ch == 'x' { return "xml-element"; }
    if ch == 'e' { return "entry"; }
    return "";
}

// Multiple nodes under the same query match and capture name form a
// single extent, for example a Rust function together with its attributes.
fn query_objects(captures: const ts::Capture[:], ch: i64, mode: i64, hits: Range[>..]&) -> bool {
    if captures.len == 0 { return false; }
    let base = object_name(ch);
    var group = -1;
    var priority = -1;
    for cap in captures {
        let name,suffix,ok = split_once(cap.name,'.');
        if !ok || name != base { continue; }
        let rank = if suffix == "movement" { 2 } else if suffix == "around" { 1 } else if suffix == "inside" { 0 } else { -1 };
        if rank < 0 || (mode >= 0 && rank != mode) || rank < priority { continue; }
        if rank > priority {
            hits.clear();
            priority = rank;
        }
        if hits.len > 0 && group == cap.group {
            let last = hits.len - 1;
            hits[last] = extend_range(hits[last],cap.start,cap.end);
        } else { hits.push(range(cap.start,cap.end)); }
        group = cap.group;
    }
    return true;
}

fn object_captures(text: const u8[:], ch: i64, mode: i64, hits: Range[>..]&) {
    if query_objects(ts::objects(text),ch,mode,hits) { return; }
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    structural_captures(text,nodes,ch,mode != 0,hits);
    if mode < 0 && hits.len == 0 { structural_captures(text,nodes,ch,false,hits); }
}

fn object_at(text: const u8[:], pos: i64, ch: i64, mode: i64) -> Range {
    let key = ObjectKey { layer:layer_at_object(pos),ch:ch,mode:mode };
    let hit,found = cached_object(key,pos);
    if found { return hit; }
    var hits: Range[>..] = [];
    if key.layer >= 0 {
        // A known injection can own this position without providing a
        // textobject query. Its parent language must not supply a capture.
        let _ = layer_objects(text,key,object_name(ch),hits);
    } else {
        var nodes: SyntaxNode[>..] = [];
        syntax_tree(text,nodes);
        structural_captures(text,nodes,ch,mode != 0,hits);
        if mode < 0 && hits.len == 0 { structural_captures(text,nodes,ch,false,hits); }
    }
    return record_object(key,hits,pos);
}

fn textobject_syntax(text: const u8[:], r: Range, ch: i64, around: bool, revision: i64 = -1) -> Range {
    prepare_object_cache(text,revision);
    let best = object_at(text,cursor(text,r),ch,if around { 1 } else { 0 });
    if best.anchor < 0 || best.head >= text.len { return r; }
    return best;
}

// Resolve the language at the new cursor for every step. Forward motions
// compare starts and backward motions compare ends, outermost on ties.
fn goto_object(text: const u8[:], r: Range, ch: i64, delta: i64, revision: i64 = -1) -> Range {
    prepare_object_cache(text,revision);
    var current = r;
    for _ in abs(delta) {
        let best = object_at(text,cursor(text,current),ch,if delta > 0 { -1 } else { -2 });
        if best.anchor < 0 || best.head >= text.len || best == current { break; }
        current = best;
    }
    return current;
}

fn get_surround_pos_syntax(text: const u8[:], ranges: const Range[:], ch: i64,
                           count: i64, positions: i64[>..]&) -> bool {
    var result: i64[>..] = [];
    for r in ranges {
        let a,b = find_pairs_syntax(text,r,ch,count);
        if a < 0 || b < 0 || contains(result,a) || contains(result,b) { return false; }
        result.push(a);
        result.push(b);
    }
    positions.append(result);
    return true;
}
