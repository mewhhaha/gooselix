// Scopes. A name maps to its innermost symbol, which remembers the one it
// hides. Tags live in a table of their own except that C++ also accepts
// them as type names.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.types;

fn declare(u: Unit&, kind: SymbolKind, word: i64, ty: i64, value: i64) -> i64 {
    let index = u.symbols.len;
    let previous = if word < 0 { -1 } else if kind == SymbolKind.Tag { u.tag_of[word] } else { u.symbol_of[word] };
    u.symbols.push(Symbol { kind: kind, word: word, ty: ty, value: value,
                            previous: previous, scope: u.scope });
    if word >= 0 && kind == SymbolKind.Tag { u.tag_of[word] = index; }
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
        if symbol.kind == SymbolKind.Tag { u.tag_of[symbol.word] = symbol.previous; }
        else { u.symbol_of[symbol.word] = symbol.previous; }
    }
    u.visible.pop_n(u.visible.len-count);
    u.scope -= 1;
}

fn lookup(u: const Unit&, word: i64) -> i64 { u.symbol_of[word] }

// Names after `namespace::` do not see the ones of classes and functions.
fn lookup_token(u: const Unit&, token: Token) -> i64 {
    let nearest = u.symbol_of[token.word];
    if token.flags & QUALIFIED == 0 { return nearest; }
    var i = nearest;
    while i >= 0 && u.symbols[i].scope > 0 { i = u.symbols[i].previous; }
    if i >= 0 { i } else { nearest }
}

fn new_local(u: Unit&, ty: i64, word: i64 = -1) -> i64 {
    u.locals.push(Local { ty: ty, word: word, .. });
    u.locals.len-1
}

fn new_label(u: Unit&) -> i64 {
    u.label_count += 1;
    u.label_living.push(u.living);
    u.label_count-1
}
