// Port of helix-core/src/object.rs and the syntax-backed movements from
// movement.rs, textobject.rs, match_brackets.rs and surround.rs.
namespace hx;

import std;
import core.syntax.node_range;
import dictionary;
import core.chars;
import core.graphemes;
import core.match_brackets;
import core.selection;
import core.structure;
import core.syntax.tree_sitter;
import core.syntax.cursor;
import core.syntax.textobject_cache;
import core.surround;
import core.textobject;

fn node_range(node: SyntaxNode, forward: bool) -> Range {
    with_direction(range(node.start,node.end),forward)
}

fn expand_selection(text: const u8[:], r: Range, revision: i64 = -1) -> Range {
    prepare_object_cache(text,revision);
    var layer = layer_for_object_range(lo(r),hi(r));
    var local = true;
    while true {
        let nodes = cursor_tree(text,layer,lo(r));
        var n = if local { covering_node(nodes,lo(r),hi(r),false) } else { 0 };
        while n > 0 && nodes[n].start == lo(r) && nodes[n].end == hi(r) { n = nodes[n].parent; }
        if n > 0 || nodes[n].start != lo(r) || nodes[n].end != hi(r) || layer <= 0 {
            return node_range(nodes[n],r.head >= r.anchor);
        }
        local = false;
        layer = cursor_parent_layer(layer);
    }
    return r;
}

fn shrink_selection(text: const u8[:], r: Range, revision: i64 = -1) -> Range {
    prepare_object_cache(text,revision);
    var layer = layer_for_object_range(lo(r),hi(r));
    let nodes = cursor_tree(text,layer,lo(r));
    let n = covering_node(nodes,lo(r),hi(r),false);
    let node = nodes[n];
    let direct = if node.first >= 0 { nodes[node.first] } else { node };
    var sub = cursor_child_layer(layer,node);
    if sub >= 0 {
        let child = cursor_tree(text,sub,node.start);
        if sub != layer { return node_range(child[0],r.head >= r.anchor); }
    }
    return node_range(direct,r.head >= r.anchor);
}

fn select_sibling(text: const u8[:], r: Range, forward: bool, revision: i64 = -1) -> Range {
    prepare_object_cache(text,revision);
    var layer = layer_for_object_range(lo(r),hi(r));
    let nodes = cursor_tree(text,layer,lo(r));
    var n = covering_node(nodes,lo(r),hi(r),false);
    while n > 0 {
        let sibling = if forward { nodes[n].next } else { nodes[n].prev };
        if sibling >= 0 { return node_range(nodes[sibling],forward); }
        n = nodes[n].parent;
    }
    if layer > 0 {
        layer = 0;
        let root = cursor_tree(text,layer,lo(r));
        return node_range(root[0],forward);
    }
    return node_range(nodes[0],forward);
}

fn child_ranges(text: const u8[:], r: Range, siblings: bool, result: Range[>..]&) {
    var layer = layer_for_object_range(lo(r),hi(r));
    var local = true;
    while true {
        let nodes = cursor_tree(text,layer,lo(r),true);
        var n = if local { covering_node(nodes,lo(r),hi(r),false) } else { 0 };
        if siblings {
            if local { n = nodes[n].parent; }
            while n >= 0 && nodes[n].first == nodes[n].last { n = nodes[n].parent; }
            if n < 0 {
                if layer <= 0 { break; }
                layer = cursor_parent_layer(layer);
                local = false;
                continue;
            }
        }
        let count = result.len;
        let node = nodes[n];
        var child = node.first;
        while child >= 0 {
            if nodes[child].named { result.push(node_range(nodes[child],r.head >= r.anchor)); }
            child = nodes[child].next;
        }
        var sub = cursor_child_layer(layer,node);
        if sub >= 0 {
            let nested = cursor_tree(text,sub,node.start);
            if sub != layer {
                result.pop_n(result.len-count);
                if nested[0].named { result.push(node_range(nested[0],r.head >= r.anchor)); }
            }
        }
        if count < result.len { return; }
        break;
    }
    result.push(r);
}

fn select_children(text: const u8[:], ranges: Range[>..]&, primary: i64&, siblings: bool,
                   revision: i64 = -1) {
    prepare_object_cache(text,revision);
    var result: Range[>..] = [];
    for r in ranges { child_ranges(text,r,siblings,result); }
    ranges.clear();
    ranges.append(result);
    normalize(ranges,primary);
}

fn select_all_children(text: const u8[:], ranges: Range[>..]&, primary: i64&, revision: i64 = -1) {
    select_children(text,ranges,primary,false,revision);
}

fn select_all_siblings(text: const u8[:], ranges: Range[>..]&, primary: i64&, revision: i64 = -1) {
    select_children(text,ranges,primary,true,revision);
}

fn move_parent_node_end(text: const u8[:], r: Range, forward: bool, extend: bool,
                        revision: i64 = -1) -> Range {
    prepare_object_cache(text,revision);
    var layer = layer_for_object_range(lo(r),hi(r));
    let nodes = cursor_tree(text,layer,lo(r));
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
    var n = if nodes[0].native { descendant(nodes,pos,pos) }
            else { covering_node(nodes,pos,next_char(text,pos),false) };
    while n >= 0 {
        let item = nodes[n];
        let open_at = if item.open_at >= 0 { item.open_at } else { item.start };
        if item.close >= pos && open_at <= pos && (!item.native || item.open < 128) {
            if item.close == pos { return open_at; }
            if fuzzy || open_at == pos { return item.close; }
        }
        // A tuple pattern such as Some(value) has a type before the
        // opening parenthesis. These delimiters are siblings of the value.
        let ch = node_scalar(text,item);
        let pipes = item.native || (item.parent >= 0 && nodes[item.parent].open == '|');
        if is_valid_pair(ch) && (!item.native || ch < 128) && (ch != '|' || pipes) {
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
                if is_close_pair(candidate) && (!item.native || candidate < 128) && (candidate != '|' || pipes) {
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
    let leaf = nodes[covering_node(nodes,pos,pos+1,true)];
    if leaf.first < 0 && leaf.named && pos >= leaf.start && pos < leaf.end {
        let other = find_matching_bracket_plaintext(text[leaf.start..leaf.end],pos - leaf.start);
        if other >= 0 { return leaf.start + other; }
    }
    return -1;
}

fn match_at_cursor(text: const u8[:], pos: i64, fuzzy: bool) -> i64 {
    var layer = layer_at_object(pos);
    let nodes = cursor_tree(text,layer,pos);
    return matching_in_tree(text,nodes,pos,fuzzy);
}

fn matching_bracket(text: const u8[:], pos: i64, fuzzy: bool, revision: i64 = -1) -> i64 {
    prepare_object_cache(text,revision);
    return match_at_cursor(text,pos,fuzzy);
}

fn find_matching_bracket(text: const u8[:], pos: i64, revision: i64 = -1) -> i64 {
    matching_bracket(text,pos,false,revision)
}

fn find_matching_bracket_fuzzy(text: const u8[:], pos: i64, revision: i64 = -1) -> i64 {
    matching_bracket(text,pos,true,revision)
}

// A closest-pair search starts at the exclusive end of the range, so
// repeating a selection expands outwards. A typed delimiter instead starts
// at the block cursor, even when it is on the delimiter itself.
fn pairs_at_cursor(text: const u8[:], r: Range, ch: i64, count: i64) -> i64, i64 {
    if ch >= 0 && (next_char(text,0) == text.len || hi(r) >= text.len) { return -1,-1; }
    if ch >= 0 && !is_valid_pair(ch) {
        let pos = cursor(text,r);
        if char_at(text,pos) != ch { return find_pairs(text,r,ch,count); }
        let other = match_at_cursor(text,pos,true);
        if other < 0 { return -1,-1; }
        return min(pos,other),max(pos,other);
    }
    let open,close = get_pair(ch);
    var remaining = max(count,1);
    if ch < 0 {
        var p = hi(r);
        // The second search may choose an earlier identical delimiter.
        // Follow the resulting pair even when that moves us backwards.
        // Remember one checkpoint to detect cycles in ambiguous quotes.
        var checkpoint = p;
        var checkpoint_count = remaining;
        var span = 0;
        var period = 1;
        while p < text.len {
            let first = match_at_cursor(text,p,true);
            if first < 0 { break; }
            let second = match_at_cursor(text,first,false);
            if second < 0 { break; }
            let a = min(first,second);
            let b = max(first,second);
            if a <= lo(r) && b >= prev_char(text,hi(r)) {
                remaining -= 1;
                if remaining == 0 { return a,b; }
            }
            p = next_grapheme(text,b);
            span += 1;
            if p == checkpoint {
                let found = checkpoint_count-remaining;
                if found == 0 { break; }
                remaining = (remaining-1)%found+1;
            }
            if span == period {
                checkpoint = p;
                checkpoint_count = remaining;
                period *= 2;
                span = 0;
            }
        }
        return -1,-1;
    }
    let pos = cursor(text,r);
    var layer = layer_for_object_range(pos,next_char(text,pos));
    var pairs: Range[>..] = [];
    while true {
        let nodes = cursor_tree(text,layer,pos);
        collect_pairs(text,nodes,layer,pos,open,close,remaining,pairs);
        if pairs.len == remaining {
            let pair = pairs[remaining-1];
            return pair.anchor,pair.head;
        }
        if layer <= 0 { break; }
        layer = cursor_parent_layer(layer);
    }
    if pairs.len > 0 { return -1,-1; }
    if open == close && char_at(text,pos) == open {
        let other = match_at_cursor(text,pos,true);
        if other < 0 { return -1,-1; }
        return min(pos,other),max(pos,other);
    }
    return find_pairs(text,r,ch,count);
}

// Explicit surround accepts named leaves at the edges of a node,
// but skips named wrappers such as HCL object_start and object_end.
// The native flag covers children omitted by a bounded branch request.
fn surround_delimiter(node: SyntaxNode) -> bool {
    !node.named || (node.first < 0 && !node.has_children)
}

// Walk each injection from the innermost toward its host. The same
// delimiter pair can be exposed by two layers or by nested wrapper nodes.
fn collect_pairs(text: const u8[:], nodes: const SyntaxNode[:], layer: i64, pos: i64,
                 open: i64, close: i64, count: i64, pairs: Range[>..]&) {
    var n = covering_node(nodes,pos,next_char(text,pos),false);
    var child = -1;
    while n >= 0 {
        let item = nodes[n];
        var a = -1;
        var b = -1;
        let left_edge = if item.open_at >= 0 { item.open_at } else { item.start };
        if !item.error && item.open == open && left_edge <= pos && item.close >= pos &&
           (!item.native || (item.first != item.last && surround_delimiter(nodes[item.first]) &&
                             surround_delimiter(nodes[item.last]))) {
            a = left_edge;
            b = item.close;
        } else if !item.error && item.first != item.last && open != close {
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
            if child < 0 && a >= 0 && b >= 0 && !cursor_can_descend(text,layer,pos,item) { a = -1; }
        }
        if a >= 0 && a <= pos && b >= pos && !contains(pairs,range(a,b)) {
            pairs.push(range(a,b));
            if pairs.len == count { return; }
        }
        child = n;
        n = item.parent;
    }
}

fn find_pairs_syntax(text: const u8[:], r: Range, ch: i64, count: i64,
                     revision: i64 = -1) -> i64, i64 {
    prepare_object_cache(text,revision);
    return pairs_at_cursor(text,r,ch,count);
}

fn textobject_pair_syntax(text: const u8[:], r: Range, ch: i64, around: bool, count: i64,
                          revision: i64 = -1) -> Range {
    let a,b = find_pairs_syntax(text,r,ch,count,revision);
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
        let rank = capture_rank(suffix);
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
        let _ = layer_objects(text,key,hits);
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

// Validate the full selection before publishing any delimiter positions.
// mr shows those delimiters while waiting for the replacement character.
// A failed first key must leave the following key free for the next command.
fn surround_positions(text: const u8[:], ranges: const Range[:], ch: i64,
                      count: i64, positions: i64[>..]&, syntax: bool, revision: i64 = -1) -> const u8[:] {
    var pairs: Range[>..] = [];
    if syntax { prepare_object_cache(text,revision); }
    else { plain_pairs(text,ranges,ch,count,pairs); }
    var seen = dictionary<i64,bool> {};
    var result: i64[>..] = [];
    for r,i in ranges {
        if ch >= 0 {
            if next_char(text,0) == text.len { return "Surround pair not found around all cursors"; }
            if hi(r) >= text.len { return "Cursor range exceeds text length"; }
        }
        var a = -1;
        var b = -1;
        if syntax { a,b = pairs_at_cursor(text,r,ch,count); }
        else { a = pairs[i].anchor; b = pairs[i].head; }
        if a < 0 || b < 0 {
            let open,close = get_pair(ch);
            let pos = cursor(text,r);
            if ch >= 0 && open == close && char_at(text,pos) == ch &&
               (!syntax || match_at_cursor(text,pos,true) < 0) {
                return "Cursor on ambiguous surround pair";
            }
            return "Surround pair not found around all cursors";
        }
        if !seen.insert(a,true) || !seen.insert(b,true) {
            return "Cursors overlap for a single surround pair range";
        }
        result.push(a);
        result.push(b);
    }
    positions.append(result);
    return "";
}

fn get_surround_pos_syntax(text: const u8[:], ranges: const Range[:], ch: i64,
                           count: i64, positions: i64[>..]&, revision: i64 = -1) -> bool {
    surround_positions(text,ranges,ch,count,positions,true,revision).len == 0
}
