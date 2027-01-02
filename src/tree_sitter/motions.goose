// What the editor wants to know about nodes of one syntax layer: the nodes
// around a selection and the partners of brackets. A question is answered
// next to the tree, so its cost depends on the depth of the tree and not on
// the size of the document. Port of the single-layer parts of helix-core's
// object.rs, match_brackets.rs and surround.rs.
namespace tsworker;

import std;
import core.chars;
import core.match_brackets;
import tree_sitter.cursor;
import tree_sitter.node;
import tree_sitter.worker;

// Every answer is a list of ranges. An empty one means that the layer has
// no such node.
enum Motion {
    Root,
    Expand,         // the next larger node
    Shrink,         // the node, and its first child if it has any
    Next, Previous, // the sibling of the node or of the closest ancestor with one
    Children,       // the node and its named children
    Siblings,       // the same for the closest ancestor with several children
    RootChildren,   // the same for the root if it has several children
    End,            // the named node
    Start,          // the same, and the closest named ancestor that starts earlier
    Bracket,        // the partner of the bracket at the first byte
    NearBracket,    // the same, or a bracket after it or around it
    Pairs,          // the pairs of one kind of bracket around a character, from the inside
}

const MOTIONS = [Motion.Root, Motion.Expand, Motion.Shrink, Motion.Next, Motion.Previous, Motion.Children,
                 Motion.Siblings, Motion.RootChildren, Motion.End, Motion.Start, Motion.Bracket,
                 Motion.NearBracket, Motion.Pairs];

// The same question is asked about many ranges at once.
struct Question { motion: Motion, open: i64 = 0, close: i64 = 0, count: i64 = 0 }

fn encode(question: Question) -> i64[4] {
    var code = 0;
    for motion, i in MOTIONS { if motion == question.motion { code = i; } }
    [code, question.open, question.close, question.count]
}

const MATCH_LIMIT = 16;     // siblings to search for the partner of a bracket
const SURROUND_LIMIT = 64;

// The answer to one question, as positions in the forest.
struct Found { start: i64, end: i64 }
var found: Found[>..] = [];

fn find_range(start: i64, end: i64) { found.push(Found { start: start, end: end }); }
fn find_node(node: sitter::Node) { find_range(sitter::node_start(node), sitter::node_end(forest, node)); }

// Read a question of so many numbers and write its answers. False means that
// the request makes no sense.
fn answer_question(count: i64) -> bool {
    var words: i64[4] = [0; 4];
    if count < words.len || count % 2 != 0 || !receive_numbers(words[..]) || words[0] >= MOTIONS.len { return false; }
    let question = Question { motion: MOTIONS[words[0]], open: words[1], close: words[2], count: words[3] };
    // Brackets and plain text are looked up in one piece of text.
    move_gap(head + tail);
    for _ in (count - words.len) / 2 {
        var range: i64[2] = [0; 2];
        if !receive_numbers(range[..]) || range[0] > range[1] || range[1] > head { return false; }
        if tree.root != 0 && !full { answer_range(question, range[0] + origin, range[1] + origin); }
    }
    true
}

fn answer_range(question: const Question&, start: i64, end: i64) {
    found.clear();
    let root = sitter::root_node(forest, tree);
    match question.motion {
        Root => { find_node(root); },
        RootChildren => {
            sitter::cursor_reset(walker, root);
            if sitter::node_child_count(forest, root) > 1 { find_children(); }
        },
        End => { find_node(named_node(root, start, end)); },
        Start => { find_start(named_node(root, start, end)); },
        Bracket => { find_partner(root, start, false); },
        NearBracket => { find_partner(root, start, true); },
        Pairs => { find_pairs(root, question, start, end); },
        _ => {
            select_node(root, start, end);
            find_relative(question.motion, start, end);
        },
    }
    number(found.len);
    for range in found {
        number(range.start - origin);
        number(range.end - origin);
    }
}

fn named_node(root: sitter::Node, start: i64, end: i64) -> sitter::Node {
    sitter::node_descendant_for_byte_range(forest, lang, root, start, end, false)
}

// ---- nodes around a selection --------------------------------------------

fn current() -> sitter::Node { sitter::cursor_node(forest, lang, walker) }

// Move the walker to the smallest node around a range, as in tree-house's
// reset_to_byte_range.
fn select_node(root: sitter::Node, start: i64, end: i64) {
    sitter::cursor_reset(walker, root);
    loop {
        let node = current();
        if start < sitter::node_start(node) || end > sitter::node_end(forest, node) {
            let _ = sitter::cursor_parent(forest, lang, walker);
            return;
        }
        if sitter::cursor_first_child_for(forest, lang, walker, start) < 0 { return; }
    }
}

fn find_relative(motion: Motion, start: i64, end: i64) {
    match motion {
        Expand => {
            loop {
                let node = current();
                if sitter::node_start(node) != start || sitter::node_end(forest, node) != end {
                    find_node(node);
                    return;
                }
                if !sitter::cursor_parent(forest, lang, walker) { return; }
            }
        },
        Shrink => {
            find_node(current());
            if sitter::cursor_first_child(forest, lang, walker) { find_node(current()); }
        },
        Next => { find_sibling(true); },
        Previous => { find_sibling(false); },
        Children => { find_children(); },
        Siblings => {
            while sitter::cursor_parent(forest, lang, walker) {
                if sitter::node_child_count(forest, current()) > 1 { find_children(); return; }
            }
        },
        _ => {},
    }
}

fn find_sibling(forward: bool) {
    loop {
        let moved = if forward { sitter::cursor_next_sibling(forest, lang, walker) }
                    else { sitter::cursor_previous_sibling(forest, lang, walker) };
        if moved { find_node(current()); return; }
        if !sitter::cursor_parent(forest, lang, walker) { return; }
    }
}

fn find_children() {
    find_node(current());
    var more = sitter::cursor_first_child(forest, lang, walker);
    while more {
        let child = current();
        if sitter::node_is_named(forest, lang, child) { find_node(child); }
        more = sitter::cursor_next_sibling(forest, lang, walker);
    }
}

fn find_start(node: sitter::Node) {
    find_node(node);
    let start = sitter::node_start(node);
    var outer = sitter::node_parent(forest, lang, node);
    while !sitter::is_null(outer) {
        if sitter::node_is_named(forest, lang, outer) && sitter::node_start(outer) < start {
            find_node(outer);
            return;
        }
        outer = sitter::node_parent(forest, lang, outer);
    }
}

// ---- brackets ------------------------------------------------------------

// The character that a node consists of, or -1.
fn only_char(node: sitter::Node, width: i64 = 1) -> i64 {
    let start = sitter::node_start(node);
    if sitter::is_null(node) || sitter::node_end(forest, node) - start != width { return -1; }
    hx::char_at(text[..head], start - origin)
}

fn sibling(node: sitter::Node, forward: bool) -> sitter::Node {
    if forward { sitter::node_next_sibling(forest, lang, node) } else { sitter::node_prev_sibling(forest, lang, node) }
}

// The closest sibling that is the partner of a bracket, or the null node.
// F tells if a sibling is that kind of bracket.
fn partner_among<F>(first: sitter::Node, nested: i64, wanted: i64, forward: bool, limit: i64) -> sitter::Node {
    var depth = 0;
    var node = first;
    for _ in limit {
        if sitter::is_null(node) { break; }
        if F(node, wanted) {
            if depth == 0 { return node; }
            depth -= 1;
        } else if F(node, nested) { depth += 1; }
        node = sibling(node, forward);
    }
    sitter::Node {}
}

fn partner_of(node: sitter::Node, ch: i64, forward: bool) -> sitter::Node {
    let open, close = hx::get_pair(ch);
    partner_among(sibling(node, forward), ch, if forward { close } else { open }, forward, MATCH_LIMIT) { item, want =>
        only_char(item) == want
    }
}

fn find_partner(root: sitter::Node, at: i64, near: bool) {
    var node = sitter::node_descendant_for_byte_range(forest, lang, root, at, at);
    while !sitter::is_null(node) {
        let named = sitter::node_is_named(forest, lang, node);
        let count = sitter::node_child_count(forest, node);
        if named && count >= 2 {
            let first = sitter::node_child(forest, lang, node, 0);
            let last = sitter::node_child(forest, lang, node, count - 1);
            let ch = only_char(first);
            let _, close = hx::get_pair(ch);
            let start = sitter::node_start(first);
            let end = sitter::node_start(last);
            if hx::is_open_pair(ch) && only_char(last) == close && start <= at && at <= end {
                if end == at { find_node(first); return; }
                if near || start == at { find_node(last); return; }
            }
        }
        let ch = only_char(node);
        for forward in [false, true] {
            if !(if forward { hx::is_open_pair(ch) } else { hx::is_close_pair(ch) }) { continue; }
            let partner = partner_of(node, ch, forward);
            if !sitter::is_null(partner) { find_node(partner); return; }
        }
        if near {
            var later = sibling(node, true);
            for _ in MATCH_LIMIT {
                if sitter::is_null(later) { break; }
                let closer = only_char(later);
                if hx::is_close_pair(closer) && !sitter::is_null(partner_of(later, closer, false)) {
                    find_node(later);
                    return;
                }
                later = sibling(later, true);
            }
        } else if named { break; }
        node = sitter::node_parent(forest, lang, node);
    }
    let leaf = named_node(root, at, at + 1);
    if sitter::is_null(leaf) || sitter::node_child_count(forest, leaf) != 0 { return; }
    let start = sitter::node_start(leaf);
    let other = hx::find_matching_bracket_plaintext(text[start - origin..sitter::node_end(forest, leaf) - origin], at - start);
    if other >= 0 { find_range(start + other, start + other + 1); }
}

fn char_width(ch: i64) -> i64 { if ch < 128 { 1 } else if ch < 2048 { 2 } else if ch < 65536 { 3 } else { 4 } }

fn is_delimiter(node: sitter::Node, ch: i64, leaf: bool) -> bool {
    if sitter::node_is_named(forest, lang, node) && !(leaf && sitter::node_child_count(forest, node) == 0) { return false; }
    only_char(node, char_width(ch)) == ch
}

fn scan_siblings(first: sitter::Node, question: const Question&, forward: bool) -> sitter::Node {
    let open = question.open;
    let close = question.close;
    partner_among(first, if forward { open } else { close }, if forward { close } else { open }, forward, SURROUND_LIMIT) {
        item, want => is_delimiter(item, want, false)
    }
}

// Two siblings on both sides of `child`, which is null if the character is
// between the children of its parent.
fn sibling_pair(parent: sitter::Node, child: sitter::Node, question: const Question&, at: i64) -> sitter::Node, sitter::Node {
    let none = sitter::Node {};
    if question.open == question.close { return none, none; }
    var left = none;
    var right = none;
    if !sitter::is_null(child) {
        if is_delimiter(child, question.open, false) {
            return child, scan_siblings(sibling(child, true), question, true);
        }
        if is_delimiter(child, question.close, false) {
            return scan_siblings(sibling(child, false), question, false), child;
        }
        left = sibling(child, false);
        right = sibling(child, true);
    } else {
        sitter::cursor_reset(walker, parent);
        if sitter::cursor_first_child_for(forest, lang, walker, at) < 0 { return none, none; }
        right = current();
        left = sibling(right, false);
    }
    return scan_siblings(left, question, false), scan_siblings(right, question, true);
}

fn find_pairs(root: sitter::Node, question: const Question&, at: i64, end: i64) {
    var child = sitter::Node {};
    var node = sitter::node_descendant_for_byte_range(forest, lang, root, at, end);
    while !sitter::is_null(node) {
        let count = sitter::node_child_count(forest, node);
        if count >= 2 && !sitter::node_is_error(forest, node) {
            var left = sitter::node_child(forest, lang, node, 0);
            var right = sitter::node_child(forest, lang, node, count - 1);
            if !sitter::node_is_named(forest, lang, node) || !is_delimiter(left, question.open, true) ||
               !is_delimiter(right, question.close, true) || !encloses(left, right, at) {
                left, right = sibling_pair(node, child, question, at);
            }
            if encloses(left, right, at) && add_pair(left, right) == question.count { return; }
        }
        child = node;
        node = sitter::node_parent(forest, lang, node);
    }
}

fn encloses(left: sitter::Node, right: sitter::Node, at: i64) -> bool {
    !sitter::is_null(left) && !sitter::is_null(right) && sitter::node_start(left) <= at && at <= sitter::node_start(right)
}

fn add_pair(left: sitter::Node, right: sitter::Node) -> i64 {
    let pair = Found { start: sitter::node_start(left), end: sitter::node_start(right) };
    if !contains(found, pair) { found.push(pair); }
    found.len
}
