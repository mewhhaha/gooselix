// helix-term/src/application/event_batch.rs.
// Poll supplies a stream of ready byte chunks. Look ahead by
// at most one event. Leave the first non-key in the queue when it forms
// a presentation boundary, and return to poll for incomplete input.
namespace editor;
import std;
import view.input;

// Keys that are ready within this time share one frame.
const KEY_BATCH_NS = 8000000;
// How long the start of a report waits for its rest. Nobody types that fast.
const PREFIX_NS = 20000000;

root struct TerminalEvents {
    bytes: u8[>..] = [],
    offset: i64 = 0,
    pending: bool = false,
    decoder: tui::InputDecoder = tui::InputDecoder {},
    key: u8[>..] = [],
    size: i64 = 0,
    // When the last byte came, and when a lone Escape counted as a key.
    last_byte: i64 = 0,
    escaped_at: i64 = -PREFIX_NS,
}

fn next_ready(input: TerminalEvents&, final: bool) -> bool {
    if input.size > 0 { return true; }
    if !input.pending { return false; }
    input.size = tui::decode(input.decoder, input.bytes[input.offset..], final, input.key);
    if input.size > 0 { return true; }
    // Only compact the byte buffer at a read boundary. In particular,
    // prompts dispatch one event per frame without shifting the rest.
    if input.offset > 0 {
        let rest = input.bytes.len-input.offset;
        input.bytes[..rest].move_from(input.bytes[input.offset..]);
        input.bytes.pop_n(input.offset);
        input.offset = 0;
    }
    input.pending = false;
    false
}

fn consume_event(input: TerminalEvents&) {
    input.offset += input.size;
    input.size = 0;
    if input.offset == input.bytes.len {
        input.bytes.clear();
        input.offset = 0;
        input.pending = false;
    }
}

fn batchable_event(name: const u8[:]) -> bool {
    // Empty names are protocol replies or ignored events. Coalesce probe
    // replies so capability negotiation triggers a single repaint.
    name != "paste" && name != "focus" && name != "blur" && !starts_with(name, "mouse-")
}
