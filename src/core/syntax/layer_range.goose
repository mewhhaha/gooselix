// tree-house::Syntax::layer_for_byte_range. The end gap participates in
// the layer lookup even though the text selection itself is half-open.
namespace hx;

import core.syntax.layers;
import core.syntax.transport;

fn layer_contains(layer: ts::Layer, spans: const ts::Span[:], pos: i64) -> bool {
    if layer.start > pos || layer.end <= pos { return false; }
    if layer.first == layer.past { return true; }
    // The ranges are sorted and do not overlap.
    var low = layer.first;
    var high = layer.past;
    while low < high {
        let mid = (low+high)/2;
        if spans[mid].end <= pos { low = mid+1; } else { high = mid; }
    }
    low < layer.past && spans[low].start <= pos
}

fn layer_for_range(layers: const ts::Layer[:], spans: const ts::Span[:],
                   start: i64, end: i64) -> i64 {
    if layers.len == 0 { return -1; }
    var selected = 0;
    for layer, i in layers {
        if layer.parent != selected || !layer_contains(layer, spans, start) { continue; }
        if start == end || layer_contains(layer, spans, end) { selected = i; }
    }
    return selected;
}
