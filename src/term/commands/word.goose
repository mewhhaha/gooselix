// helix-term/src/commands.rs -- two-key jump labels. Candidates alternate
// forward and back from the primary cursor, within the visible lines.
namespace editor;
import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.selection;
import view.editor;
import term.keymap;

fn word_jump(e: Editor&, extend: bool) {
    e.alphabet.clear();
    var i = 0;
    while i < e.config.labels.len {
        let c,p = hx::decode_char(e.config.labels,i);
        if !contains(e.alphabet,c) { e.alphabet.push(c); }
        i = p;
    }
    let limit = e.alphabet.len*e.alphabet.len;
    if limit == 0 { return; }
    let vp = e.tree.nodes[e.tree.focus].vp;
    let start = hx::line_pos(e.text,vp.top,e.docs[e.doc].revision);
    let end = hx::line_pos(e.text,vp.top+max(1,vp.height),e.docs[e.doc].revision);
    let pos = cursor(e);
    var words: hx::Range[>..] = [];
    var split = 0;
    i = start;
    while i < end {
        let ch,next = hx::decode_char(e.text,i);
        if !hx::char_is_word(ch) { i = next; continue; }
        let first = i;
        i = next;
        while i < end && hx::char_is_word(hx::char_at(e.text,i)) { i = hx::next_char(e.text,i); }
        if hx::next_grapheme(e.text,first) >= i || (first <= pos && i > pos) { continue; }
        if i <= pos { split += 1; }
        words.push(hx::range(first,i));
    }
    e.labels.clear();
    for off in max(split,words.len-split) {
        if e.labels.len < limit && split+off < words.len { e.labels.push(words[split+off]); }
        if e.labels.len < limit && off < split { e.labels.push(hx::flip(words[split-off-1])); }
    }
    e.label_extend = extend;
    e.label_first = -1;
}

fn label_key(e: Editor&, key: const u8[:]) {
    let c = keys::character(key);
    let i = position(e.alphabet,c);
    if i < 0 { e.labels.clear(); return; }
    if e.label_first < 0 {
        if i*e.alphabet.len < e.labels.len { e.label_first = i; }
        else { e.labels.clear(); }
        return;
    }
    let index = e.label_first*e.alphabet.len+i;
    if index < e.labels.len {
        let main = e.ranges[e.primary];
        var r = e.labels[index];
        if !e.label_extend { r = hx::with_direction(r,true); }
        else if r.head > r.anchor { r.anchor = min(hx::lo(main),r.anchor); }
        else { r.anchor = max(hx::hi(main),r.anchor); }
        push_jump(e);
        select(e,r);
    }
    e.labels.clear();
}
