// The syntax layers of the document that commands work on. The children of a
// layer are found when a position inside it is looked up, so a command in a
// large document only parses the injections around its cursors.
namespace hx;

import std;
import core.line_ending;
import core.selection;
import core.syntax.layers;
import core.syntax.transport;
import core.syntax.tree_sitter;

// How far to look for injections around a position, after the first one of a
// layer. A command that goes on looks further ahead each time.
const NEAR = 512;
const FAR = 65536;
// More cursors than this share one search.
const FEW_CURSORS = 8;

// The children of a layer that were found in a part of it, sorted by start.
struct LayerWindow {
    from: i64, until: i64,
    first: i64, past: i64,
    next: i64,                  // an earlier window of the same layer, or -1
}

root struct LayerMap {
    revision: i64 = -1,
    size: i64 = -1,
    language: i64 = -1,
    generation: i64 = -1,
    epoch: i64 = -1,
    serial: i64 = 0,            // changes with the text
    layers: ts::Layer[>..] = [],
    spans: ts::Span[>..] = [],
    windows: LayerWindow[>..] = [],
    latest: i64[>..] = [],      // window by layer, or -1
}
var layer_map = LayerMap {};

// Start over unless this is the same revision of the same document.
fn map_layers(text: const u8[:], revision: i64, language: i64 = ts::active) {
    let m .= layer_map;
    if revision >= 0 && m.revision == revision && m.size == text.len && m.epoch == line_epoch &&
       m.language == language && m.generation == ts::generation { return; }
    m.revision = revision;
    m.size = text.len;
    m.epoch = line_epoch;
    m.language = language;
    m.generation = ts::generation;
    m.serial += 1;
    m.layers.clear();
    m.spans.clear();
    m.windows.clear();
    m.latest.clear();
    if text.len > ts::source_limit() || ts::parser_for(language, ts::parser_role(revision), revision) < 0 { return; }
    ts::push_root(m.layers, language, text, revision);
    m.latest.push(-1);
}

fn map_layers(text: const u8[:], revision: i64, ranges: const Range[:]) {
    map_layers(text, revision);
    if ranges.len <= FEW_CURSORS || layer_map.layers.len == 0 { return; }
    var from = text.len;
    var until = 0;
    for r in ranges { from = min(from, lo(r)); until = max(until, lo(r)); }
    if window_at(0, from) < 0 || window_at(0, from) != window_at(0, until) {
        let _ = search_layer(text, 0, from, min(text.len, until+1));
    }
}

fn window_at(layer: i64, pos: i64) -> i64 {
    let end = layer_map.layers[layer].end;
    var i = layer_map.latest[layer];
    while i >= 0 {
        let w .= layer_map.windows[i];
        if w.from <= pos && (pos < w.until || w.until == end) { return i; }
        i = w.next;
    }
    -1
}

fn search_layer(text: const u8[:], layer: i64, from: i64, until: i64) -> i64 {
    let m .= layer_map;
    let first = m.layers.len;
    // Try again with the next command.
    if !ts::find_children(m.layers, layer, m.spans, text, from, until, m.revision) { m.revision = -1; }
    m.latest.resize(m.layers.len, -1);
    m.windows.push(LayerWindow { from: from, until: until, first: first, past: m.layers.len, next: m.latest[layer] });
    m.latest[layer] = m.windows.len-1;
    m.latest[layer]
}

fn child_layers(text: const u8[:], layer: i64, pos: i64) -> const ts::Layer[:], i64 {
    var i = window_at(layer, pos);
    if i < 0 {
        let item = layer_map.layers[layer];
        let latest = layer_map.latest[layer];
        var from = pos;
        var until = pos+1;
        if latest >= 0 {
            let w = layer_map.windows[latest];
            from = max(item.start, pos-NEAR);
            until = pos+clamp(w.until-w.from, NEAR, FAR);
        }
        i = search_layer(text, layer, from, min(item.end, until));
    }
    let w = layer_map.windows[i];
    return layer_map.layers[w.first..w.past], w.first;
}

fn layer_contains(layer: ts::Layer, spans: const ts::Span[:], pos: i64) -> bool {
    if layer.start > pos || layer.end <= pos { return false; }
    if layer.first == layer.past { return true; }
    // The ranges are sorted and do not overlap.
    let own = spans[layer.first..layer.past];
    let i = lower_bound(own) { it.end <= pos };
    i < own.len && own[i].start <= pos
}

// The innermost layer that has both bytes, or -1 without a parser. The
// end gap takes part in the lookup, although a selection is half-open.
fn layer_at(text: const u8[:], start: i64, end: i64) -> i64 {
    if layer_map.layers.len == 0 { return -1; }
    var at = 0;
    loop {
        let children, first = child_layers(text, at, start);
        var inner = -1;
        for child, i in children {
            if child.start > start { break; }
            if layer_contains(child, layer_map.spans, start) &&
               (start == end || layer_contains(child, layer_map.spans, end)) { inner = first+i; break; }
        }
        if inner < 0 { return at; }
        at = inner;
    }
}

// The layer that replaces the children of a node, or -1. An injection takes
// part only if one of its ranges covers the whole node.
fn layer_in_node(text: const u8[:], layer: i64, start: i64, end: i64) -> i64 {
    if layer < 0 { return -1; }
    let children, first = child_layers(text, layer, start);
    for child, i in children {
        if child.start > start { break; }
        for span in layer_map.spans[child.first..child.past] {
            if span.start <= start && span.end > start && span.end >= end { return first+i; }
        }
    }
    -1
}
