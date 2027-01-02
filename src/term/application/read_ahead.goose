// Insert mode can take the letters that are ready after one as part of its
// edit, if no key, menu or server has to see the text in between.
namespace editor;
import std;
import core.auto_pairs;
import lsp.completion;
import lsp.connections;
import term.keymap;
import term.application.event_batch;
import view.editor;

fn is_letter(c: u8) -> bool { ascii::is_alnum(c) || c == '_' }

fn read_ahead(e: Editor&, input: const TerminalEvents&) {
    e.typed_ahead.clear();
    if input.key.len != 1 || !is_letter(input.key[0]) || e.mode != Mode.Insert || e.prefix.len > 0 ||
       e.pending != keys::Waiting.None || e.labels.len > 0 || e.recording >= 0 || svc::snippet_state.pending ||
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
