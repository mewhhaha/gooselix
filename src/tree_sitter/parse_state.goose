// The state of a parse and the comparisons between versions of its stack,
// from Tree-sitter's parser.c, see LICENSE-tree-sitter.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.length;
import tree_sitter.lexer;
import tree_sitter.subtree;
import tree_sitter.stack;
import tree_sitter.reuse;
import tree_sitter.vm;

const MAX_VERSIONS = 6;
const MAX_COST_DIFFERENCE: u32 = 1800;
const OPERATIONS_PER_CHECK = 1000;

struct ReduceAction { symbol: i64, count: i64, dynamic_precedence: i32, production_id: i64 }

root struct Scratch {
    actions: ReduceAction[>..<] = [],
    trees: u64[>..<] = [],
    balance: u64[>..<] = [],
    differences: Range[>..] = [],
    scanner_state: u8[1024] = [0; 1024],    // as the scanner has saved it
}

// The last token read, in case another version needs the same.
struct TokenCache { token: u64 = 0, last_external_token: u64 = 0, byte: u32 = 0 }

struct Parser {
    lang: const language::Language&,
    f: Forest&,
    s: Stack&,
    w: Scratch&,
    scanner: scanner::Scanner&,
    reuse: ReusableNode&,
    lexer: Lexer,
    cache: TokenCache = TokenCache {},
    finished: u64 = 0,
    accept_count: i64 = 0,
    last_position: u32 = 0,     // how far any version has come
    operations: i64 = 0,
    difference: i64 = 0,        // first of w.differences that still matters
    reuses: bool = false,       // parts of an old tree
    reuses_whole: bool = false, // even if they are fragile, see repetition.goose
    cancelled: bool = false,
}

struct VersionStatus { cost: u32, node_count: u32, dynamic_precedence: i32, in_error: bool }

const TAKE_LEFT = 0;
const PREFER_LEFT = 1;
const NO_PREFERENCE = 2;
const PREFER_RIGHT = 3;
const TAKE_RIGHT = 4;

fn compare_versions(a: VersionStatus, b: VersionStatus) -> i64 {
    if a.in_error != b.in_error {
        if b.in_error { return if a.cost < b.cost { TAKE_LEFT } else { PREFER_LEFT }; }
        return if b.cost < a.cost { TAKE_RIGHT } else { PREFER_RIGHT };
    }
    if a.cost < b.cost {
        return if (b.cost-a.cost)*(1+a.node_count) > MAX_COST_DIFFERENCE { TAKE_LEFT } else { PREFER_LEFT };
    }
    if b.cost < a.cost {
        return if (a.cost-b.cost)*(1+b.node_count) > MAX_COST_DIFFERENCE { TAKE_RIGHT } else { PREFER_RIGHT };
    }
    if a.dynamic_precedence > b.dynamic_precedence { return PREFER_LEFT; }
    if b.dynamic_precedence > a.dynamic_precedence { return PREFER_RIGHT; }
    NO_PREFERENCE
}

fn version_status(s: Stack&, version: i64) -> VersionStatus {
    let paused = is_paused(s, version);
    VersionStatus {
        cost: stack_error_cost(s, version)+(if paused { COST_PER_SKIPPED_TREE } else { 0 }),
        node_count: node_count_since_error(s, version),
        dynamic_precedence: stack_dynamic_precedence(s, version),
        in_error: paused || stack_state(s, version) == ERROR_STATE,
    }
}

// Whether a version would be clearly worse than another at this cost.
fn better_version_exists(p: Parser&, version: i64, in_error: bool, cost: u32) -> bool {
    if p.finished != 0 && subtree_error_cost(p.f, p.finished) <= cost { return true; }
    let position = stack_position(p.s, version).bytes;
    let status = VersionStatus {
        cost: cost, node_count: node_count_since_error(p.s, version),
        dynamic_precedence: stack_dynamic_precedence(p.s, version), in_error: in_error,
    };
    for i in version_count(p.s) {
        if i == version || !is_active(p.s, i) || stack_position(p.s, i).bytes < position { continue; }
        let order = compare_versions(status, version_status(p.s, i));
        if order == TAKE_RIGHT { return true; }
        if order == PREFER_RIGHT && can_merge(p.s, p.f, i, version) { return true; }
    }
    false
}

// ---- progress ------------------------------------------------------------

// Counts operations, and tests now and then whether to give up.
fn check_progress(p: Parser&, operations: i64) -> bool {
    p.operations += operations;
    if p.operations >= OPERATIONS_PER_CHECK {
        p.operations = 0;
        if source_expired(p.lexer.source) || forest_full(p.f) { p.cancelled = true; }
    }
    !p.cancelled
}
