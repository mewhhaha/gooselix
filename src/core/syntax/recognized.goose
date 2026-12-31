// Whether a buffer without a parsed syntax tree still has lexical colors.
namespace syntax;
import core.syntax.config;
import core.syntax.languages;
import core.syntax.tree_sitter;

// The built-in profiles are colored by the lexer while a grammar is missing.
// A user-defined language only has its configured parser.
// In particular an arbitrary file extension must not imply C-like syntax.
fn recognized(id: i64) -> bool {
    if id < 0 { return false; }
    if id < LANGUAGES.len && language(id).grammar == LANGUAGES[id].grammar { return true; }
    ts::available(id)
}
