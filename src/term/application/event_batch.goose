// helix-term/src/application/event_batch.rs.
// Poll supplies a stream of ready byte chunks. Look ahead by
// at most one event. Leave the first non-key in the queue when it forms
// a presentation boundary, and return to poll for incomplete input.
namespace editor;
import std;
import core.auto_pairs;
import lsp.completion;
import lsp.connections;
import term.keymap;
import view.editor;
import view.input;

// Keys that are ready within this time share one frame.
const KEY_BATCH_NS = 8000000;

root struct TerminalEvents {
    bytes: u8[>..] = [],
    offset: i64 = 0,
    pending: bool = false,
    decoder: tui::InputDecoder = tui::InputDecoder {},
    key: u8[>..] = [],
    size: i64 = 0,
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

fn is_letter(c: u8) -> bool { ascii::is_alnum(c) || c == '_' }

// Insert mode can take the letters that are ready after one as part of its
// edit, if no key, menu or server has to see the text in between.
fn read_ahead(e: Editor&, input: const TerminalEvents&) {
    e.typed_ahead.clear();
    if input.key.len != 1 || !is_letter(input.key[0]) || e.mode != Mode.Insert || e.prefix.len > 0 ||
       e.pending != keys::Waiting.None || e.labels.len > 0 || e.recording >= 0 || svc::placeholder_pending ||
       svc::attached() || svc::awaiting_local_completion() || !plain_letter(e, input.key[0]) { return; }
    for c in input.bytes[input.offset+input.size..] {
        if !is_letter(c) || !plain_letter(e, c) { break; }
        e.typed_ahead.push(c);
    }
}

fn plain_letter(e: const Editor&, c: u8) -> bool {
    let key = [c];
    !keys::bound(e.config, Mode.Insert, "", key) && !(e.config.auto_pairs && hx::pair_key(c, e.config.pairs))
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
