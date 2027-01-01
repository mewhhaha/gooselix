// The external scanners of the parser. Every one runs on the machine in
// vm.goose. Those of a few languages have a port in Goose, which is several
// times as fast and gives the same tokens and states. The compiler for
// scanners finds out by their source whether a grammar has one of these.
namespace external;
import std;
import tree_sitter.language;
import tree_sitter.lexer;
import tree_sitter.vm;
import tree_sitter.scanners.ports;
import tree_sitter.scanners.html;
import tree_sitter.scanners.yaml;
import tree_sitter.scanners.markdown;
import tree_sitter.scanners.markdown_inline;

// One scanner exists at a time.
var html = html_scanner::State {};
var yaml = yaml_scanner::State {};
var markdown = markdown_scanner::State {};
var markdown_inline = markdown_inline_scanner::State {};

fn create(lang: const language::Language&, s: scanner::Scanner&) {
    match lang.scan_port {
        ports::HTML => html_scanner::create(html),
        ports::YAML => yaml_scanner::create(yaml),
        ports::MARKDOWN => markdown_scanner::create(markdown),
        ports::MARKDOWN_INLINE => markdown_inline_scanner::create(markdown_inline),
        _ => scanner::create(lang,s),
    }
}

fn destroy(lang: const language::Language&, s: scanner::Scanner&) { if lang.scan_port == ports::MACHINE { scanner::destroy(lang,s); } }

// `state` is an external lex state, a row of flags in external_states.
fn scan(lang: const language::Language&, s: scanner::Scanner&, l: sitter::Lexer&, state: i64) -> bool {
    if lang.scan_port == ports::MACHINE { return scanner::scan(lang,s,l,state); }
    let count = lang.external_token_count;
    let valid = lang.external_states[state*count..(state+1)*count];
    match lang.scan_port {
        ports::HTML => html_scanner::scan(html,l,valid),
        ports::YAML => yaml_scanner::scan(yaml,l,valid),
        ports::MARKDOWN => markdown_scanner::scan(markdown,l,valid),
        _ => markdown_inline_scanner::scan(markdown_inline,l,valid),
    }
}

// Writes the state to `out`, which has room for code::BUFFER_SIZE bytes, and
// returns its length.
fn serialize(lang: const language::Language&, s: scanner::Scanner&, out: u8[:]) -> i64 {
    let length = match lang.scan_port {
        ports::HTML => html_scanner::serialize(html,out),
        ports::YAML => yaml_scanner::serialize(yaml,out),
        ports::MARKDOWN => markdown_scanner::serialize(markdown,out),
        ports::MARKDOWN_INLINE => markdown_inline_scanner::serialize(markdown_inline,out),
        _ => scanner::serialize(lang,s,out),
    };
    if length < 0 { s.failed = true; }
    max(length,0)
}

fn deserialize(lang: const language::Language&, s: scanner::Scanner&, bytes: const u8[:]) {
    match lang.scan_port {
        ports::HTML => html_scanner::deserialize(html,bytes),
        ports::YAML => yaml_scanner::deserialize(yaml,bytes),
        ports::MARKDOWN => markdown_scanner::deserialize(markdown,bytes),
        ports::MARKDOWN_INLINE => markdown_inline_scanner::deserialize(markdown_inline,bytes),
        _ => scanner::deserialize(lang,s,bytes),
    }
}
