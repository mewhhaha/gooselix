// Calls the ports of external scanners, which are several times as fast as
// the machine in vm.goose and give the same tokens and states. The compiler
// for scanners finds out by their source whether a grammar has one of these.
namespace external;
import std;
import tree_sitter.lexer;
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

fn create(port: i64) {
    match port {
        ports::HTML => html_scanner::create(html),
        ports::YAML => yaml_scanner::create(yaml),
        ports::MARKDOWN => markdown_scanner::create(markdown),
        _ => markdown_inline_scanner::create(markdown_inline),
    }
}

// `valid` has a flag for each token.
fn scan(port: i64, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    match port {
        ports::HTML => html_scanner::scan(html, l, valid),
        ports::YAML => yaml_scanner::scan(yaml, l, valid),
        ports::MARKDOWN => markdown_scanner::scan(markdown, l, valid),
        _ => markdown_inline_scanner::scan(markdown_inline, l, valid),
    }
}

// Writes the state to `out`, which has room for code::BUFFER_SIZE bytes.
// Returns its length, or -1 if the state does not fit.
fn serialize(port: i64, out: u8[:]) -> i64 {
    match port {
        ports::HTML => html_scanner::serialize(html, out),
        ports::YAML => yaml_scanner::serialize(yaml, out),
        ports::MARKDOWN => markdown_scanner::serialize(markdown, out),
        _ => markdown_inline_scanner::serialize(markdown_inline, out),
    }
}

fn deserialize(port: i64, bytes: const u8[:]) {
    match port {
        ports::HTML => html_scanner::deserialize(html, bytes),
        ports::YAML => yaml_scanner::deserialize(yaml, bytes),
        ports::MARKDOWN => markdown_scanner::deserialize(markdown, bytes),
        _ => markdown_inline_scanner::deserialize(markdown_inline, bytes),
    }
}
