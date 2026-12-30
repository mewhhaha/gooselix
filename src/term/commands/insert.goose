// helix-term/src/commands.rs -- insert mode and the insert submodule.
namespace editor;
import std;
import core.auto_pairs;
import core.chars;
import core.comment;
import core.graphemes;
import core.history;
import core.indent;
import core.line_ending;
import core.movement;
import core.position;
import core.selection;
import core.transaction;
import core.syntax;
import core.syntax.transport;
import core.unicode_tables;
import view.document;
import view.editor;

fn shifted(r: hx::Range, delta: i64) -> hx::Range {
    return hx::range(max(0,r.anchor+delta),max(0,r.head+delta));
}

// A skipped closer can reach one grapheme into the next selection.
// Helix computes the resulting endpoint in Unicode scalars, even when
// the next cursor inserts at that very boundary. Replace that many old
// scalars with the new prefix before converting the endpoint back to bytes.
fn after_pair_skip(text: const u8[:], end: i64, pos: i64, offset: i64, inserted: const u8[:]) -> i64 {
    var past = end-offset;
    var at = 0;
    while past > pos && at < inserted.len {
        past = hx::prev_char(text,past);
        at = hx::next_char(inserted,at);
    }
    return past+offset+at;
}

fn ordinary_insert(r: hx::Range, pos: i64, size: i64) -> hx::Range {
    if r.head > r.anchor && r.anchor < pos { return hx::range(r.anchor,r.head+size); }
    return shifted(r,size);
}

// The insertion point can move when the new scalar changes a nearby
// grapheme boundary. In particular flag pairs can regroup as a unit.
fn stable_target(text: const u8[:], pos: i64, attrs: i64, target: i64) -> bool {
    let prev = hx::char_before(text,pos);
    if prev >= 128 {
        let left = hx::grapheme_attrs(prev);
        if (left&15) == ucd::GCB_PREPEND || ((left&15) == ucd::GCB_ZWJ && (attrs&64) != 0) ||
           (((attrs>>4)&3) == ucd::INCB_CONSONANT && hx::indic_conjunct_before(text,pos)) { return false; }
    }
    if target >= 128 {
        let right = hx::grapheme_attrs(target);
        let gc = right&15;
        if gc == ucd::GCB_EXTEND || gc == ucd::GCB_ZWJ || gc == ucd::GCB_SPACINGMARK ||
           (gc == ucd::GCB_REGIONAL_INDICATOR && (attrs&15) == gc) ||
           ((right&64) != 0 && (attrs&15) == ucd::GCB_ZWJ && hx::pictograph_before(text,pos)) ||
           (((right>>4)&3) == ucd::INCB_CONSONANT && ((attrs>>4)&3) == ucd::INCB_LINKER) { return false; }
    }
    return true;
}

// An interactive command inserts the same key many times. Collapse a
// run when every cursor keeps the same target. In particular, n opening
// delimiters nest n pairs, and consecutive quotes skip every second one.
// A paired space, existing closer or new grapheme boundary can change
// the target. Apply that step individually and reconsider the remainder.
fn insert_run(e: Editor&, ch: i64, n: i64&, dot: bool = false) -> bool {
    let may_pair = e.config.auto_pairs && hx::pair_key(ch,e.config.pairs);
    let lang = e.docs[e.doc].language;
    let dynamic = lang >= 0 && may_pair && ts::available(syntax::language_name(lang));
    let pair,found = hx::auto_pair_for(ch,e.pairs);
    if found && pair.close == ch && e.ranges.len == 1 {
        // A wide forward selection ending at EOF cannot move beyond
        // its final closer. A run of those keys therefore has no effect.
        var current = e.ranges[0];
        while n > 0 && hx::char_at(active_text(e),hx::cursor(active_text(e),current,true)) == ch {
            let next = hx::skip_auto_pair(active_text(e),current,true);
            if next == current { e.ranges[0] = current; return true; }
            if dynamic { return false; }
            current = next;
            n -= 1;
        }
        e.ranges[0] = current;
        if n == 0 { return true; }
        if n == 1 { return false; }
    }
    var unit: u8[>..] = [];
    push_utf8(unit,ch);
    let bytes = unit.len*n;
    var t = hx::Transaction {};
    t.budget = edit_budget(e,true);
    // Each key either consumes an existing closer or adds a scalar.
    // Even in the former case at most the original document can be skipped.
    if !hx::edit_fits(t,max(0,bytes-(if may_pair { active_text(e).len } else { 0 }))) {
        let _ = edit_failure(e,t.failure);
        return true;
    }
    let attrs = hx::grapheme_attrs(ch);
    // A delimiter can change the language at the primary selection.
    if dynamic || (found && (attrs&15) != ucd::GCB_OTHER) { return false; }
    let symmetric = found && pair.open == pair.close;
    var closer: u8[>..] = [];
    if found && pair.open == ch { push_utf8(closer,pair.close); }
    // Decide every cursor before allocating a large run. A later one
    // might need a single step first, for example to skip a closer.
    var tails: i64[>..] = [];
    var total = 0;
    for r in e.ranges {
        let pos = hx::cursor(active_text(e),r,true);
        let target = hx::char_at(active_text(e),pos);
        if !stable_target(active_text(e),pos,attrs,target) { return false; }
        if found && pair.close == ch && target == ch { return false; }
        if !found && hx::char_is_space(ch) && hx::between_auto_pair(active_text(e),pos,e.pairs,true) { return false; }
        let paired = found && ch == pair.open && hx::should_close(active_text(e),pos,pair);
        if symmetric && !paired && !hx::char_is_alphabetic(target) && !hx::char_is_numeric(target) &&
           !hx::char_is_alphabetic(ch) && !hx::char_is_numeric(ch) { return false; }
        // An empty cursor at EOF becomes a forward selection over the
        // new closer. Dot must re-enter Insert to turn it around or
        // append a newline. A lone quote in Insert is the exception,
        // because the next key skips that quote and restores the point.
        if dot && paired && r.anchor == r.head &&
           (!symmetric || e.restore_cursor || e.ranges.len > 1) { return false; }
        if paired && ((hx::grapheme_attrs(pair.close)&15) != ucd::GCB_OTHER ||
                      hx::char_is_alphabetic(pair.close) || hx::char_is_numeric(pair.close)) { return false; }
        let copies = if !paired { 0 } else if symmetric { n%2 } else { n };
        tails.push(copies);
        total += bytes+copies*closer.len;
    }
    if !hx::edit_fits(t,total,e.ranges.len) {
        let _ = edit_failure(e,t.failure);
        return true;
    }
    for r,i in e.ranges {
        let pos = hx::cursor(active_text(e),r,true);
        let copies = tails[i];
        let first = t.data.len;
        hx::repeat_bytes(t.data,unit,n);
        var next = r;
        if copies > 0 {
            hx::repeat_bytes(t.data,closer,copies);
            next = hx::inserted_auto_pair(active_text(e),r,bytes,bytes+closer.len,pos,true);
            if r.head < r.anchor && !hx::is_single_grapheme(active_text(e),r,true) {
                next.anchor += (copies-1)*closer.len;
            }
        } else { next = ordinary_insert(r,pos,bytes); }
        t.selection.push(shifted(next,t.offset));
        hx::change_from(t,pos,pos,first);
    }
    let _ = apply(e,t);
    return true;
}

fn insert_char(e: Editor&, ch: i64, n: i64 = 1) {
    var remaining = n;
    while remaining > 0 {
        refresh_pairs(e,ch);
        if remaining > 1 && insert_run(e,ch,remaining) { return; }
        if !insert_one(e,ch) { return; }
        remaining -= 1;
    }
}

// As in Transaction::change_by_and_with_selection, first map the selection
// through its own edit, then account for earlier cursors' changes.
fn insert_one(e: Editor&, ch: i64) -> bool {
    var t = hx::Transaction {};
    t.budget = edit_budget(e,true);
    var inserted: u8[>..] = [];
    var skipped = false;
    for r in e.ranges {
        inserted.clear();
        let pos = hx::cursor(active_text(e),r,true);
        let pair,handled = hx::auto_pair_insert(active_text(e),r,ch,inserted,e.pairs,pos);
        var next = pair;
        if !handled {
            push_utf8(inserted,ch);
            next = ordinary_insert(r,pos,inserted.len);
        }
        if skipped && inserted.len > 0 {
            let prev .= t.selection[t.selection.len-1];
            prev.anchor = after_pair_skip(active_text(e),prev.anchor,pos,t.offset,inserted);
            prev.head = after_pair_skip(active_text(e),prev.head,pos,t.offset,inserted);
        }
        skipped = inserted.len == 0;
        t.selection.push(shifted(next,t.offset));
        hx::change(t,pos,pos,inserted);
    }
    return apply(e,t);
}

fn insert_mode(e: Editor&, append: bool) {
    e.mode = Mode.Insert;
    if append {
        e.restore_cursor = true;
        let last = e.ranges[e.ranges.len-1];
        if last.anchor != last.head && hx::hi(last) == active_text(e).len {
            var t = hx::Transaction {};
            hx::change(t,active_text(e).len,active_text(e).len,eol(e.docs[e.doc]));
            let _ = apply(e,t);
        }
        for &r in e.ranges {
            r = hx::range(hx::lo(r),hx::next_grapheme(active_text(e),hx::hi(r),true));
        }
    } else {
        for &r in e.ranges { r = hx::range(hx::hi(r),hx::lo(r)); }
    }
    normalize(e);
}

fn try_restore_indent(e: Editor&) {
    let branch = e.docs[e.doc].branch;
    if !branch.pending { return; }
    hx::compose_revision(e.history,branch.current);
    let rev = e.history.revisions[branch.current];
    if rev.end != rev.first+1 { return; }
    let step = e.history.steps[rev.first];
    if step.end != step.first+1 { return; }
    let patch = e.history.patches[step.first];
    if patch.deleted != patch.inserted || patch.old_start == 0 { return; }
    let pos = cursor(e);
    if patch.old_start+patch.end-patch.inserted != pos || pos >= active_text(e).len { return; }
    let start = hx::line_start(active_text(e),pos);
    if start <= patch.old_start || pos != hx::line_end(active_text(e),pos) || pos == start { return; }
    let first = hx::next_grapheme(active_text(e),patch.old_start);
    if !hx::str_is_line_ending(active_text(e)[patch.old_start..first]) { return; }
    var p = first;
    while p < pos {
        if !hx::char_is_whitespace(hx::char_at(active_text(e),p)) { return; }
        p = hx::next_char(active_text(e),p);
    }
    var t = hx::Transaction {};
    hx::delete(t,start,pos);
    let _ = apply(e,t);
}

fn normal_mode(e: Editor&, finish: bool = true) {
    if e.mode == Mode.Normal { return; }
    e.mode = Mode.Normal;
    try_restore_indent(e);
    if e.restore_cursor {
        for &r in e.ranges {
            let head = if r.head > r.anchor { hx::prev_grapheme(active_text(e),r.head,true) } else { hx::hi(r) };
            r = hx::range(hx::lo(r),head);
        }
        normalize(e);
        e.restore_cursor = false;
    }
    if finish && finishing_repeat(e) { checkpoint(e); }
}

fn insert_with_indent(e: Editor&, end_of_line: bool) {
    let ext = e.mode == Mode.Select;
    e.mode = Mode.Insert;
    var t = hx::Transaction {};
    var indent: u8[>..] = [];
    let doc .= e.docs[e.doc];
    var line = hx::LineCursor {};
    var target = 0;
    for r in e.ranges {
        let pos = hx::cursor(active_text(e),r,true);
        let changed = hx::seek_line(active_text(e),line,pos,doc.revision);
        let start = line.start;
        let end = line.end;
        if start == end {
            indent.clear();
            hx::indent_for_empty_line(active_text(e),start,doc.indent,doc.tab_width,doc.language>=0,indent,
                                      e.config.indent_heuristic,doc.revision);
            t.selection.push(hx::point(t.offset+start+indent.len));
            hx::change(t,start,start,indent);
        } else {
            if changed {
                target = if end_of_line { end } else { hx::skip_space(active_text(e),start,end) };
                if !end_of_line && target == end { target = start; }
            }
            t.selection.push(shifted(hx::put_cursor(active_text(e),r,target,ext,true),t.offset));
        }
    }
    let _ = apply(e,t);
}

fn open_lines(e: Editor&, below: bool, comments: bool) {
    let doc .= e.docs[e.doc];
    let tokens = if comments && e.config.continue_comments { comment_tokens(doc) } else { "" };
    var t = hx::Transaction {};
    t.budget = edit_budget(e,true);
    hx::open_lines(active_text(e),e.ranges,below,count(e),eol(doc),doc.indent,doc.tab_width,
                   doc.language >= 0,tokens,t,e.config.indent_heuristic,comments && e.config.continue_comments,doc.revision);
    if apply(e,t) { e.mode = Mode.Insert; }
}

fn add_newline(e: Editor&, below: bool) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e,true);
    let lines = eol(e.docs[e.doc]);
    let n = count(e);
    var line = hx::LineCursor {};
    for r in e.ranges {
        let at = if below { max(hx::lo(r),hx::hi(r)-1) } else { hx::lo(r) };
        let _ = hx::seek_line(active_text(e),line,at,e.docs[e.doc].revision);
        let pos = if below { min(line.lf+1,active_text(e).len) } else { line.start };
        if !hx::edit_fits(t,n*lines.len) { break; }
        let a = t.data.len;
        hx::repeat_bytes(t.data,lines,n);
        hx::change_from(t,pos,pos,a);
    }
    let _ = apply(e,t);
}

fn delete_mapping(pos: i64, left: i64, right: i64) -> i64 {
    if pos < left { pos } else if pos < right { left } else { pos-(right-left) }
}

// Two cursors can backspace across the same selection. Helix computes
// each cursor's destination after its own deletion in Unicode scalars,
// before applying the deletions from later cursors. A later deletion can
// change the UTF-8 width of the character under an earlier cursor.
// Retain only the endpoints used by deletion_offsets. This keeps the
// temporary record the same size as an editor range.
struct Backspace {
    left: i64,
    right: i64,
    anchor: i64,
    head: i64,
}

fn scalar_distance(text: const u8[:], start: i64, end: i64) -> i64 {
    var count = 0;
    var at = min(start,end);
    let limit = min(text.len,max(start,end));
    while at < limit { at = hx::next_char(text,at); count += 1; }
    return if start <= end { count } else { -count };
}

fn deletion_delta(text: const u8[:], op: Backspace, pos: i64) -> i64 {
    if pos <= op.left { return scalar_distance(text,op.left,pos); }
    return scalar_distance(text,op.right,op.right+(pos-op.left));
}

// An untouched gap ends each group. Use its byte offset directly so
// distant cursors never require scanning all the text between them.
fn deletion_offsets(text: const u8[:], ops: const Backspace[:], ranges: hx::Range[:], bases: i64[>..]&) {
    var removed = 0;
    var i = 0;
    while i < ops.len {
        var end = i+1;
        var last = ops[i].right;
        var edge = last+max(0,max(ops[i].anchor,ops[i].head)-ops[i].left);
        var first = ops[i].left;
        while end < ops.len && ops[end].left < edge {
            let op = ops[end];
            first = min(first,op.left);
            edge = max(edge,op.right+max(0,max(op.anchor,op.head)-op.left));
            end += 1;
        }
        let base = first-removed;
        last = first;
        var chars = 0;
        for j in i..end {
            let op = ops[j];
            if end > i+1 {
                let gap = scalar_distance(text,last,op.left);
                let here = chars+gap;
                ranges[j] = hx::range(here+deletion_delta(text,op,op.anchor),
                                      here+deletion_delta(text,op,op.head));
                chars += max(0,gap);
                bases.push(base);
            } else { bases.push(-1); }
            removed += max(0,op.right-max(last,op.left));
            last = max(last,op.right);
        }
        i = end;
    }
}

fn scalar_offset(text: const u8[:], base: i64, delta: i64) -> i64 {
    var at = clamp(base,0,text.len);
    var n = delta;
    while n > 0 && at < text.len { at = hx::next_char(text,at); n -= 1; }
    while n < 0 && at > 0 { at = hx::prev_char(text,at); n += 1; }
    // Selection::new merges overlaps in the unbounded coordinates.
    // Only ensure_invariants clips the resulting ranges to the file.
    return at+max(n,0);
}

fn backspace(e: Editor&) {
    refresh_pairs(e,-1);
    var t = hx::Transaction {};
    let doc .= e.docs[e.doc];
    var last = 0;
    var removed = 0;
    var ops: Backspace[>..] = [];
    var intersects = false;
    var indent = hx::DedentCursor {};
    for r in e.ranges {
        let pos = hx::cursor(active_text(e),r,true);
        let dedent = hx::dedent_at(active_text(e),pos,doc.indent,doc.tab_width,indent,doc.revision);
        var left = if dedent >= 0 { dedent } else { hx::offset_graphemes(active_text(e),pos,-count(e),true) };
        var right = pos;
        var next = hx::range(delete_mapping(r.anchor,left,right),delete_mapping(r.head,left,right));
        if pos > 0 && dedent < 0 {
            let deletion,selection,handled = hx::auto_pair_delete(active_text(e),r,e.pairs,pos);
            if handled { left = hx::lo(deletion); right = hx::hi(deletion); next = selection; }
        }
        if e.ranges.len > 1 {
            if ops.len > 0 && left-removed < hx::hi(t.selection[ops.len-1]) { intersects = true; }
            ops.push(Backspace { left:left, right:right, anchor:next.anchor, head:next.head });
        }
        t.selection.push(shifted(next,-removed));
        removed += max(0,right-max(last,left));
        last = max(last,right);
        hx::delete(t,left,right);
    }
    if !intersects { let _ = apply(e,t); return; }
    var bases: i64[>..] = [];
    var positions: hx::Range[>..] = [];
    positions.append(t.selection);
    deletion_offsets(active_text(e),ops,positions[..],bases);
    let primary = e.primary;
    if !apply(e,t) { return; }
    for &r,i in positions {
        if bases[i] < 0 { continue; }
        r = hx::range(scalar_offset(active_text(e),bases[i],r.anchor),scalar_offset(active_text(e),bases[i],r.head));
    }
    e.ranges.clear();
    e.ranges.append(positions);
    e.primary = primary;
    hx::normalize(e.ranges,e.primary);
    normalize(e);
}

fn delete_in_insert(e: Editor&, cmd: const u8[:], repeated: bool = false) {
    var t = hx::Transaction {};
    let forward = cmd == "delete_char_forward" || cmd == "delete_word_forward" || cmd == "kill_to_line_end";
    let word = cmd == "delete_word_backward" || cmd == "delete_word_forward";
    let count = count(e);
    // Keep an unnormalized motion for every original cursor. Adjacent
    // deletions may overlap, but each still moves its own selection.
    var destinations: hx::Range[>..] = [];
    if e.ranges.len > 1 {
        if word {
            destinations.append(e.ranges);
            hx::move_words(active_text(e),destinations,count,forward,forward,hx::WORD,false);
        } else if cmd == "delete_char_forward" && count > 1 {
            destinations.append(e.ranges);
            hx::move_ranges_horizontally(active_text(e),destinations,count,false);
        }
    }
    var line = hx::LineCursor {};
    var first = 0;
    var newline = false;
    for &r,i in e.ranges {
        let pos = hx::cursor(active_text(e),r,true);
        var left = pos;
        var right = pos;
        if cmd == "kill_to_line_start" {
            if hx::seek_line(active_text(e),line,pos,e.docs[e.doc].revision) {
                first = hx::skip_space(active_text(e),line.start,line.end);
            }
            let start = line.start;
            left = if pos == start { hx::prev_grapheme(active_text(e),start) } else if first < pos { first } else { start };
        } else if cmd == "kill_to_line_end" {
            let _ = hx::seek_line(active_text(e),line,pos,e.docs[e.doc].revision);
            right = if line.end == pos { min(active_text(e).len,line.lf+1) } else { line.end };
        } else if word {
            let dest = if destinations.len > 0 { destinations[i] }
                       else { hx::move_word(active_text(e),r,count,forward,forward,hx::WORD,false) };
            if forward { right = hx::hi(dest); } else { left = min(pos,hx::lo(dest)); }
        } else if destinations.len > 0 { right = destinations[i].head; }
        else { right = hx::offset_graphemes(active_text(e),pos,count,true); }
        hx::delete(t,left,right);
        if forward && r.head > r.anchor {
            // A grouped append-mode Delete reaches the character after
            // the entire run. Keep the one-key extension in e.ranges
            // so undo restores the same selection as the first key.
            if repeated {
                t.selection.push(hx::range(r.anchor,hx::next_grapheme(active_text(e),right,true)-(right-pos)));
            }
            newline = newline || right == active_text(e).len;
            r.head = if r.head == active_text(e).len { r.head+1 } else { hx::next_grapheme(active_text(e),r.head,true) };
        }
    }
    // The extended heads can now intersect a neighbouring cursor.
    // Helix constructs a new Selection before mapping through deletion.
    if forward { hx::normalize(e.ranges,e.primary); normalize(e); }
    if newline { hx::change(t,active_text(e).len,active_text(e).len,eol(e.docs[e.doc])); }
    let _ = apply(e,t);
}

fn tab_jumps(e: const Editor&) -> bool {
    if !e.config.tab_smart { return false; }
    var line = hx::LineCursor {};
    var checked = 0;
    for r in e.ranges {
        let pos = hx::cursor(active_text(e),r,true);
        if hx::seek_line(active_text(e),line,pos,e.docs[e.doc].revision) { checked = line.start; }
        if hx::skip_space(active_text(e),checked,pos) < pos { return true; }
        checked = pos;
    }
    return false;
}

fn insert_command(e: Editor&, cmd: const u8[:], tabs: i64 = 1) -> bool {
    // A mapped sequence can leave and re-enter Insert on one key.
    // The dispatcher commits history using the final mode of the event.
    if cmd == "normal_mode" { normal_mode(e,false); }
    else if cmd == "insert_mode" || cmd == "append_mode" { insert_mode(e,cmd == "append_mode"); }
    else if cmd == "insert_at_line_start" || cmd == "insert_at_line_end" { insert_with_indent(e,cmd == "insert_at_line_end"); }
    else if cmd == "open_below" || cmd == "open_above" { open_lines(e,cmd == "open_below",true); }
    else if cmd == "add_newline_above" || cmd == "add_newline_below" { add_newline(e,cmd == "add_newline_below"); }
    else if cmd == "commit_undo_checkpoint" { checkpoint(e); }
    else if cmd == "delete_char_backward" { backspace(e); }
    else if cmd == "delete_char_forward" || cmd == "delete_word_backward" || cmd == "delete_word_forward" ||
            cmd == "kill_to_line_start" || cmd == "kill_to_line_end" { delete_in_insert(e,cmd); }
    else if cmd == "insert_newline" || cmd == "smart_tab" || cmd == "insert_tab" || cmd == "indent" || cmd == "unindent" {
        var t = hx::Transaction {};
        t.budget = edit_budget(e,cmd != "insert_newline");
        if cmd == "insert_newline" { refresh_pairs(e,-1); }
        let doc .= e.docs[e.doc];
        if cmd == "insert_newline" {
            let tokens = if e.config.continue_comments { comment_tokens(doc) } else { "" };
            hx::insert_newline(active_text(e),e.ranges,eol(doc),doc.indent,doc.tab_width,
                            doc.language >= 0,tokens,e.pairs,t,e.config.indent_heuristic,e.config.continue_comments,doc.revision,true);
            // Selection::new merges overlaps in the computed coordinates
            // before ensure_invariants clips the endpoints to EOF.
            t.primary = e.primary;
            hx::normalize(t.selection,t.primary);
        } else if cmd == "indent" || cmd == "unindent" {
            hx::indent_lines(active_text(e),e.ranges,if cmd == "indent" { count(e) } else { -count(e) },
                             doc.indent,doc.tab_width,t);
            if e.mode == Mode.Select { e.mode = Mode.Normal; }
        } else { hx::insert_tab(active_text(e),e.ranges,tabs,doc.indent,t,true); }
        let _ = apply(e,t);
    } else { return false; }
    return true;
}
