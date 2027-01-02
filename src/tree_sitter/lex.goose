// Runs the automata that cc/automata.goose compiles from ts_lex and
// ts_lex_keywords. Each state maps the lookahead character to a class and
// the class to a move.
namespace lex;
import std;
import tree_sitter.language;
import tree_sitter.lexer;

const EOF_COLUMN = 128;
const BAD_COLUMN = 129;

// The class of a character that has no column of its own.
fn wide_class(lang: const language::Language&, set: i64, ch: i64) -> i64 {
    var low: i64 = lang.lex_wide_at[set];
    var high: i64 = lang.lex_wide_at[set+1];
    while high-low > 1 {
        let middle = (low+high) >> 1;
        if lang.lex_wide_start[middle] <= ch { low = middle; } else { high = middle; }
    }
    lang.lex_wide_class[low]
}

fn run(lang: const language::Language&, l: sitter::Lexer&, first: i64) -> bool {
    let code = lang.lex_code[..];
    let columns = lang.lex_columns[..];
    var state = first;
    var result = false;
    var left = lang.lex_state_at.len;
    loop {
        let at: i64 = lang.lex_state_at[state];
        let head = code[at];
        if head & 0xffff != language::ERROR {
            result = true;
            l.result_symbol = head & 0xffff;
            sitter::mark_end(l);
        }
        let set: i64 = head >> 16;
        let ch: i64 = l.lookahead;
        var class = 0;
        if ch >= 128 { class = wide_class(lang, set, ch); }
        else {
            var column = if ch > 0 { ch } else if ch < 0 { BAD_COLUMN } else { 0 };
            if ch == 0 && sitter::eof(l) {
                column = EOF_COLUMN;
                // The input does not go on there. A damaged grammar can
                // move in a circle.
                left -= 1;
                if left < 0 { return result; }
            }
            class = columns[set*language::LEX_COLUMNS+column];
        }
        let move = code[at+1+class];
        if move == language::LEX_NONE { return result; }
        state = move & 0x7fffffff;
        sitter::advance(l, move >= language::LEX_SKIP);
    }
}

fn lex(lang: const language::Language&, l: sitter::Lexer&, state: i64) -> bool { run(lang, l, state) }

fn lex_keywords(lang: const language::Language&, l: sitter::Lexer&) -> bool { run(lang, l, lang.lex_states) }
