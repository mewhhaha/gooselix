// Scopes. A name maps to its innermost symbol, which remembers the one it
// hides. Tags live in a table of their own except that C++ also accepts
// them as type names.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.types;

const LOCAL_SYMBOL = 0;     // value: local
const GLOBAL_SYMBOL = 1;    // value: address, -1 before its definition
const FUNCTION_SYMBOL = 2;  // value: function
const TYPE_SYMBOL = 3;
const CONSTANT_SYMBOL = 4;  // value
const TAG_SYMBOL = 5;
const FIELD_SYMBOL = 6;     // value: member of the class around this scope
const METHOD_SYMBOL = 7;    // value: function
const TEMPLATE_SYMBOL = 8;  // value: template
const CAPTURE_SYMBOL = 9;   // value: member of the lambda around this scope

fn declare(u: Unit&, kind: i64, word: i64, ty: i64, value: i64) -> i64 {
    let index = u.symbols.len as i32;
    let previous: i32 = if word < 0 { -1 } else if kind == TAG_SYMBOL { u.tag_of[word] } else { u.symbol_of[word] };
    u.symbols.push(Symbol { kind: kind as i32, word: word as i32, ty: ty as i32, value: value,
                            previous: previous, scope: u.scope as i32 });
    if word >= 0 && kind == TAG_SYMBOL { u.tag_of[word] = index; }
    else if word >= 0 { u.symbol_of[word] = index; }
    if u.scope > 0 { u.visible.push(index); }
    index
}

fn enter_scope(u: Unit&) { u.scope += 1; }

fn leave_scope(u: Unit&) {
    var count = u.visible.len;
    while count > 0 && u.symbols[u.visible[count-1]].scope == u.scope {
        count -= 1;
        let symbol .= u.symbols[u.visible[count]];
        if symbol.word < 0 { continue; }
        if symbol.kind == TAG_SYMBOL { u.tag_of[symbol.word] = symbol.previous; }
        else { u.symbol_of[symbol.word] = symbol.previous; }
    }
    u.visible.pop_n(u.visible.len-count);
    u.scope -= 1;
}

fn lookup(u: const Unit&, word: i64) -> i64 { u.symbol_of[word] }

// Names after `namespace::` do not see the ones of classes and functions.
fn lookup_token(u: const Unit&, token: Token) -> i64 {
    let nearest: i64 = u.symbol_of[token.word];
    if token.flags & QUALIFIED == 0 { return nearest; }
    var i = nearest;
    while i >= 0 && u.symbols[i].scope > 0 { i = u.symbols[i].previous; }
    if i >= 0 { i } else { nearest }
}

fn new_local(u: Unit&, ty: i64, word: i64 = -1) -> i64 {
    u.locals.push(Local { ty: ty as i32, word: word as i32, .. });
    u.locals.len-1
}

fn new_label(u: Unit&) -> i64 {
    u.label_count += 1;
    u.label_living.push(u.living as i32);
    u.label_count-1
}
