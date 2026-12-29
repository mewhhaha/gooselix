// A small, source-ordered syntax tree for buffers without a loaded grammar.
// Coordinates are byte gaps, including the exclusive end of every node.
// Anonymous tokens remain visible to sibling and delimiter movements.
namespace hx;

import std;
import core.chars;
import core.line_ending;
import core.match_brackets;
import core.syntax.tree_sitter;

enum NodeKind {
    Document, Token, Identifier, String, Comment, Scope, Expression, Function,
    Class, Declaration, Declarator, Element, Tag, Conditional, ElseClause,
}

struct SyntaxNode {
    start: i64,
    end: i64,
    kind: NodeKind,
    parent: i64 = -1,
    prev: i64 = -1,
    next: i64 = -1,
    first: i64 = -1,
    last: i64 = -1,
    named: bool = true,
    open: i64 = -1,
    close: i64 = -1,
    name: i64 = -1,
    body: i64 = -1,
    test: bool = false,
    native: bool = false,
    error: bool = false,
    open_at: i64 = -1,
}

struct Symbol {
    start: i64,
    end: i64,
    name_start: i64,
    name_end: i64,
    kind: i64,
}

fn node_text(text: const u8[:], nodes: const SyntaxNode[:], idx: i64) -> const u8[:] {
    if idx < 0 { return ""; }
    return text[nodes[idx].start..nodes[idx].end];
}

fn add_node(nodes: SyntaxNode[>..]&, parent: i64, kind: NodeKind, a: i64, b: i64) -> i64 {
    let idx = nodes.len;
    let prev = if parent >= 0 { nodes[parent].last } else { -1 };
    nodes.push(SyntaxNode { start: a, end: b, kind: kind, parent: parent,
                            prev: prev, named: kind != NodeKind.Token, .. });
    if prev >= 0 { nodes[prev].next = idx; }
    else if parent >= 0 { nodes[parent].first = idx; }
    if parent >= 0 { nodes[parent].last = idx; }
    return idx;
}

// Wrap a contiguous list of siblings. Keep indices stable when the node
// array grows, including the links to the previous and following siblings.
fn group_nodes(nodes: SyntaxNode[>..]&, first: i64, last: i64, kind: NodeKind) -> i64 {
    let idx = nodes.len;
    let parent = nodes[first].parent;
    let prev = nodes[first].prev;
    let next = nodes[last].next;
    let group = SyntaxNode { start: nodes[first].start, end: nodes[last].end, kind: kind,
                             parent: parent, prev: prev, next: next, first: first, last: last, .. };
    nodes.push(group);
    if prev >= 0 { nodes[prev].next = idx; }
    else { nodes[parent].first = idx; }
    if next >= 0 { nodes[next].prev = idx; }
    else { nodes[parent].last = idx; }
    nodes[first].prev = -1;
    nodes[last].next = -1;
    var n = first;
    while n >= 0 {
        nodes[n].parent = idx;
        n = nodes[n].next;
    }
    return idx;
}

fn covering_node(nodes: const SyntaxNode[:], a: i64, b: i64, named: bool) -> i64 {
    if nodes[0].native {
        // Native nodes arrive in source preorder. The last node beginning
        // at or before the selection is itself a match or has an ancestor
        // that spans the selection. This avoids scanning all prior siblings.
        var left = 0;
        var right = nodes.len;
        while left < right {
            let mid = left+(right-left)/2;
            if nodes[mid].start <= a { left = mid+1; }
            else { right = mid; }
        }
        var n = max(0,left-1);
        while n > 0 && (nodes[n].end < b || nodes[n].end <= a || (named && !nodes[n].named)) {
            n = nodes[n].parent;
        }
        return n;
    }
    var idx = 0;
    while true {
        var child = nodes[idx].first;
        while child >= 0 {
            let item = nodes[child];
            if item.start > a { return idx; }
            if (!named || item.named) && item.end >= b && (a < item.end || item.start == a) { break; }
            child = item.next;
        }
        if child < 0 { break; }
        idx = child;
    }
    return idx;
}

fn quote_end(text: const u8[:], a: i64, ch: i64) -> i64 {
    var p = next_char(text,a);
    while p < text.len {
        let c, q = decode_char(text,p);
        if c == '\\' { p = next_char(text,q); continue; }
        if c == ch { return p; }
        if c == '\n' && ch != 96 { break; }
        p = q;
    }
    return -1;
}

fn block_comment_end(text: const u8[:], start: i64) -> i64 {
    var p = start + 2;
    var depth = 1;
    while p + 1 < text.len {
        let pair = text[p..p + 2];
        if pair == "/*" { depth += 1; p += 2; }
        else if pair == "*/" {
            depth -= 1;
            p += 2;
            if depth == 0 { return p; }
        } else { p += 1; }
    }
    return text.len;
}

// Rust lifetimes are not single-quoted strings. The boundary after an
// identifier or a repeated apostrophe also distinguishes contractions.
fn apostrophe_literal(text: const u8[:], start: i64) -> bool {
    if char_is_word(char_before(text, start)) && char_before(text, start) != 'b' { return false; }
    if char_before(text,start) == '&' || char_before(text,start) == '<' { return false; }
    var p = start + 1;
    while p < text.len && char_is_word(char_at(text,p)) { p = next_char(text,p); }
    return p == start + 1 || (char_at(text,p) != ':' && char_at(text,p) != '>');
}

fn closure_opener(text: const u8[:], nodes: const SyntaxNode[:], parent: i64, start: i64) -> bool {
    if nodes[parent].open == '|' { return false; }
    let prior = node_text(text, nodes, nodes[parent].last);
    if !(prior == "" || prior == "=" || prior == "(" || prior == "{" || prior == "," ||
         prior == "move" || prior == "return" || prior == ">") { return false; }
    var p = start + 1;
    while p < text.len && text[p] != '\n' && text[p] != ';' {
        if text[p] == '|' { return true; }
        p += 1;
    }
    return false;
}

fn tag_end(text: const u8[:], start: i64) -> i64 {
    var p = start + 1;
    if char_at(text,p) == '/' { p += 1; }
    if !char_is_alphabetic(char_at(text, p)) { return -1; }
    while p < text.len {
        if text[p] == '>' { return p + 1; }
        if text[p] == '<' { break; }
        if text[p] == '"' || text[p] == '\'' {
            p = quote_end(text,p,text[p]);
            if p < 0 { break; }
        }
        p += 1;
    }
    return -1;
}

fn scan_nodes(text: const u8[:], nodes: SyntaxNode[>..]&) {
    var parent = add_node(nodes,-1,NodeKind.Document,0,text.len);
    var p = 0;
    var markup = false;
    while p < text.len {
        let ch, q = decode_char(text,p);
        if char_is_space(ch) { p = q; continue; }
        let following = char_at(text,q);
        if ch == '/' && (following == '/' || following == '*') ||
           ch == '#' && following != '[' && following != '!' {
            let b = if following == '*' && ch == '/' { block_comment_end(text,p) } else { line_end(text,p) };
            let _ = add_node(nodes,parent,NodeKind.Comment,p,b);
            p = b;
            continue;
        }
        if ch == '<' && (markup || nodes.len == 1) {
            let b = tag_end(text,p);
            if b >= 0 {
                markup = true;
                if following == '/' && nodes[parent].kind == NodeKind.Element {
                    let _ = add_node(nodes,parent,NodeKind.Tag,p,b);
                    nodes[parent].end = b;
                    parent = nodes[parent].parent;
                } else {
                    let elem = add_node(nodes,parent,NodeKind.Element,p,b);
                    let _ = add_node(nodes,elem,NodeKind.Tag,p,b);
                    if text[b - 2] != '/' {
                        nodes[elem].end = text.len;
                        parent = elem;
                    }
                }
                p = b;
                continue;
            }
        }
        if ch == '"' || ch == 96 || ch == '\'' && apostrophe_literal(text,p) {
            let end = quote_end(text,p,ch);
            if end >= 0 {
                let b = next_char(text,end);
                let idx = add_node(nodes,parent,NodeKind.String,p,b);
                nodes[idx].open = ch;
                nodes[idx].close = end;
                let _ = add_node(nodes,idx,NodeKind.Token,p,q);
                if q < end { let _ = add_node(nodes,idx,NodeKind.Identifier,q,end); }
                let _ = add_node(nodes,idx,NodeKind.Token,end,b);
                p = b;
                continue;
            }
        }
        if is_open_bracket(ch) && !(ch == '<' && (char_is_space(following) || following == '=')) ||
           ch == '|' && closure_opener(text,nodes,parent,p) {
            parent = add_node(nodes,parent,NodeKind.Scope,p,text.len);
            nodes[parent].open = ch;
            let _ = add_node(nodes,parent,NodeKind.Token,p,q);
        } else if is_close_bracket(ch) || ch == '|' {
            let open, _ = get_pair(ch);
            var pair = parent;
            while pair > 0 && nodes[pair].open != open && nodes[pair].open == '<' {
                pair = nodes[pair].parent;
            }
            if pair > 0 && nodes[pair].open == open && !(ch == '>' && char_before(text,p) == '-') {
                while parent != pair {
                    nodes[parent].end = p;
                    parent = nodes[parent].parent;
                }
                nodes[parent].close = p;
                nodes[parent].end = q;
                let _ = add_node(nodes,parent,NodeKind.Token,p,q);
                parent = nodes[parent].parent;
            } else { let _ = add_node(nodes,parent,NodeKind.Token,p,q); }
        } else if char_is_word(ch) || ch == '$' {
            var end = q;
            while end < text.len && char_is_word(char_at(text,end)) { end = next_char(text,end); }
            let _ = add_node(nodes,parent,NodeKind.Identifier,p,end);
            p = end;
            continue;
        } else {
            let _ = add_node(nodes,parent,NodeKind.Token,p,q);
        }
        p = q;
    }
}

fn declaration_kind(word: const u8[:]) -> NodeKind {
    if word == "fn" || word == "func" || word == "def" || word == "function" ||
       word == "sub" || word == "fun" || word == "proc" { return NodeKind.Function; }
    if word == "class" || word == "struct" || word == "enum" || word == "impl" ||
       word == "interface" || word == "trait" || word == "type" || word == "union" ||
       word == "mod" || word == "namespace" { return NodeKind.Class; }
    if word == "var" || word == "let" || word == "const" || word == "static" { return NodeKind.Declaration; }
    return NodeKind.Token;
}

fn group_arguments(text: const u8[:], nodes: SyntaxNode[>..]&, parent: i64) {
    var first = -1;
    var n = nodes[nodes[parent].first].next;
    while n >= 0 {
        if n == nodes[parent].last && nodes[parent].close >= 0 || node_text(text,nodes,n) == "," {
            if first >= 0 && nodes[n].prev != first {
                let _ = group_nodes(nodes,first,nodes[n].prev,NodeKind.Expression);
            }
            first = -1;
        } else if first < 0 && nodes[n].named { first = n; }
        n = nodes[n].next;
    }
}

fn group_else(text: const u8[:], nodes: SyntaxNode[>..]&, parent: i64) {
    var n = nodes[parent].first;
    while n >= 0 {
        let next = nodes[n].next;
        if next >= 0 && nodes[next].open == '{' && node_text(text,nodes,n) == "else" {
            nodes[n].named = false;
            n = group_nodes(nodes,n,next,NodeKind.ElseClause);
        }
        n = nodes[n].next;
    }
}

fn group_declarations(text: const u8[:], nodes: SyntaxNode[>..]&, parent: i64) {
    var n = nodes[parent].first;
    while n >= 0 {
        let kind = declaration_kind(node_text(text,nodes,n));
        if kind == NodeKind.Token || nodes[n].kind != NodeKind.Identifier { n = nodes[n].next; continue; }
        var name = nodes[n].next;
        if name >= 0 && node_text(text,nodes,name) == "mut" { name = nodes[name].next; }
        if name >= 0 && nodes[name].open == '(' && kind == NodeKind.Function { name = nodes[name].next; }
        if name < 0 || nodes[name].kind != NodeKind.Identifier { n = nodes[n].next; continue; }
        var end = name;
        var body = -1;
        var semicolon = -1;
        while nodes[end].next >= 0 {
            let next = nodes[end].next;
            let token = node_text(text,nodes,next);
            if token == "}" || nodes[next].kind == NodeKind.Tag { break; }
            if token == ";" { semicolon = next; end = next; break; }
            if kind != NodeKind.Declaration && nodes[next].open == '{' {
                end = next;
                body = next;
                break;
            }
            if token == ":" && (kind == NodeKind.Function || kind == NodeKind.Class) {
                let indent = nodes[n].start - line_start(text,nodes[n].start);
                end = next;
                while nodes[end].next >= 0 {
                    let child = nodes[end].next;
                    let p = nodes[child].start;
                    let line = line_start(text,p);
                    if line > nodes[end].end && p - line <= indent { break; }
                    end = child;
                }
                if next != end { body = group_nodes(nodes,nodes[next].next,end,NodeKind.Expression); end = body; }
                break;
            }
            if kind == NodeKind.Declaration && token != "=" &&
               contains(text[nodes[end].end..nodes[next].start],'\n') && node_text(text,nodes,end) != "=" { break; }
            end = next;
        }
        if nodes[parent].kind == NodeKind.Element && kind == NodeKind.Declaration {
            let last = if semicolon >= 0 { nodes[semicolon].prev } else { end };
            if name != last {
                let decl = group_nodes(nodes,name,last,NodeKind.Declarator);
                if semicolon < 0 { end = decl; }
            }
        }
        var start = n;
        var test = false;
        while nodes[start].prev >= 0 {
            let prev = nodes[start].prev;
            let prefix = node_text(text,nodes,prev);
            if prefix == "pub" || prefix == "async" || prefix == "export" ||
               prefix == "public" || prefix == "private" || prefix == "protected" {
                nodes[prev].named = false;
                start = prev;
            } else if nodes[prev].open == '[' && node_text(text,nodes,nodes[prev].prev) == "#" {
                if prefix == "[test]" { test = true; }
                start = nodes[prev].prev;
            } else { break; }
        }
        nodes[n].named = false;
        let item = group_nodes(nodes,start,end,kind);
        nodes[item].name = name;
        nodes[item].body = body;
        nodes[item].test = test;
        n = nodes[item].next;
    }
}

fn native_kind(name: const u8[:], named: bool) -> NodeKind {
    if !named { return NodeKind.Token; }
    if ends_with(name,"comment") { return NodeKind.Comment; }
    if ends_with(name,"identifier") || name == "name" { return NodeKind.Identifier; }
    if name == "string" || ends_with(name,"string_literal") { return NodeKind.String; }
    if starts_with(name,"function_") || starts_with(name,"method_") || name == "macro_definition" ||
       name == "closure_expression" { return NodeKind.Function; }
    if starts_with(name,"class_") || starts_with(name,"struct_") || starts_with(name,"type_") ||
       starts_with(name,"enum_") || starts_with(name,"trait_") || starts_with(name,"interface_") ||
       name == "impl_item" { return NodeKind.Class; }
    if name == "element" || ends_with(name,"_element") { return NodeKind.Element; }
    if name == "const_item" || name == "static_item" || ends_with(name,"_declaration") ||
       name == "variable_declarator" { return NodeKind.Declaration; }
    return NodeKind.Expression;
}

// Adapt the grammar's preorder traversal without discarding anonymous
// children or replacing them with lexical tokens. Parent indices must refer
// to previously emitted nodes. A partial response uses the fallback tree.
fn native_tree(text: const u8[:], source: const ts::Node[:], nodes: SyntaxNode[>..]&,
               keep_raw: bool = false) -> bool {
    if source.len == 0 { return false; }
    for entry,i in source {
        if entry.start < 0 || entry.end > text.len || entry.start > entry.end ||
           (i > 0 && (entry.parent < 0 || entry.parent >= i)) { return false; }
        // If a script body is still an opaque raw node, allow the fallback
        // to expose the embedded statements and their enclosing element.
        if !keep_raw && entry.kind == "raw_text" && i > 0 && source[entry.parent].kind == "script_element" {
            return false;
        }
        let parent = if i == 0 { -1 } else { entry.parent };
        let kind = if i == 0 { NodeKind.Document } else { native_kind(entry.kind,entry.named) };
        let idx = add_node(nodes,parent,kind,entry.start,entry.end);
        nodes[idx].named = entry.named;
        nodes[idx].native = true;
        nodes[idx].error = entry.kind == "ERROR";
        if parent >= 0 {
            if entry.field == "body" { nodes[parent].body = i; }
            if entry.field == "name" || entry.field == "declarator" || entry.field == "pattern" ||
               (entry.field == "type" && nodes[parent].name < 0 && nodes[parent].kind == NodeKind.Class) {
                nodes[parent].name = i;
            }
        }
    }
    for &item in nodes {
        if !item.named || item.first == item.last { continue; }
        let a = nodes[item.first];
        let b = nodes[item.last];
        if a.start == b.start ||
           next_char(text,a.start) != a.end || next_char(text,b.start) != b.end { continue; }
        let ch = char_at(text,a.start);
        let open,close = get_pair(ch);
        if is_open_pair(ch) && char_at(text,b.start) == close {
            item.open = open;
            item.open_at = a.start;
            item.close = b.start;
        }
    }
    return true;
}

fn syntax_tree(text: const u8[:], nodes: SyntaxNode[>..]&) {
    nodes.clear();
    if native_tree(text,ts::nodes(text),nodes) { return; }
    nodes.clear();
    scan_nodes(text,nodes);
    // Children precede their containers in this pass. A complete block can
    // be moved under a declaration without rewriting any of its descendants.
    let len = nodes.len;
    for i in len {
        let parent = len - i - 1;
        let item = nodes[parent];
        if item.kind == NodeKind.Document || item.kind == NodeKind.Element || item.open == '{' {
            group_else(text,nodes,parent);
            group_declarations(text,nodes,parent);
        } else if item.kind == NodeKind.Scope { group_arguments(text,nodes,parent); }
    }
}

fn syntax_symbols(text: const u8[:], out: Symbol[>..]&) {
    var nodes: SyntaxNode[>..] = [];
    syntax_tree(text,nodes);
    for node in nodes {
        if node.name < 0 || (node.kind != NodeKind.Function && node.kind != NodeKind.Class &&
           node.kind != NodeKind.Declaration) { continue; }
        let name = nodes[node.name];
        let kind = if node.kind == NodeKind.Function { 'f' } else if node.kind == NodeKind.Class { 't' } else { 'e' };
        out.push(Symbol { start: node.start, end: node.end, name_start: name.start, name_end: name.end, kind: kind });
    }
    sort(out) { a, b => a.start < b.start };
}
