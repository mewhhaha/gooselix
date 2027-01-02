// helix-term/src/commands.rs -- two-key jump labels. Candidates alternate
// forward and back from the primary cursor, within the visible lines.
namespace editor;
import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.movement;
import core.selection;
import view.editor;
import term.keymap;
import term.ui.annotations;

fn word_jump(e: Editor&, extend: bool) {
    e.alphabet.clear();
    var i = 0;
    while i < e.config.labels.len {
        let c, p = hx::decode_char(e.config.labels, i);
        if !contains(e.alphabet, c) { e.alphabet.push(c); }
        i = p;
    }
    let limit = e.alphabet.len*e.alphabet.len;
    if limit == 0 { return; }
    let vp = e.tree.nodes[e.tree.focus].vp;
    let start = hx::line_pos(active_text(e), vp.top, e.docs[e.doc].revision);
    let height = if vp.height > 0 { vp.height } else { max(1, e.tree.nodes[e.tree.focus].area.height-1) };
    let end = hx::line_pos(active_text(e), vp.top+height, e.docs[e.doc].revision);
    let pos = cursor(e);
    hx::jump_words(active_text(e), start, end, pos, limit, e.labels);
    e.label_extend = extend;
    // The selection can change before the label is typed, if dot repeats this.
    e.label_origin = e.ranges[e.primary];
    e.label_first = -1;
}

fn clear_labels(e: Editor&) {
    if e.labels.len == 0 { return; }
    if e.tree.focus > 0 { tui::remove_jump_labels(e.tree.nodes[e.tree.focus].vp); }
    e.labels.clear();
}

fn label_key(e: Editor&, key: const u8[:]) {
    let c = keys::character(key);
    let i = position(e.alphabet, c);
    if i < 0 { clear_labels(e); return; }
    if e.label_first < 0 {
        if i*e.alphabet.len <= e.labels.len { e.label_first = i; }
        else { clear_labels(e); }
        return;
    }
    let index = e.label_first*e.alphabet.len+i;
    if index < e.labels.len {
        let main = e.label_origin;
        var r = e.labels[index];
        if !e.label_extend { r = hx::with_direction(r, true); }
        else if r.head > r.anchor { r.anchor = min(hx::lo(main), r.anchor); }
        else { r.anchor = max(hx::hi(main), r.anchor); }
        push_jump(e);
        select(e, r);
    }
    clear_labels(e);
}
