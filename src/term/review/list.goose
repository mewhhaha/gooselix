// helix-term/src/review.rs. Resolve current anchors in one search and base
// anchors in one search per review. A missing historical base must not hide
// comments on current text.
namespace review;

import term.review.commands;

fn thread_status(entry: Thread, found: Location) -> const u8[:] {
    if entry.resolved { return "resolved"; }
    if found.outcome == Outcome.BaseUnavailable { return "base_unavailable"; }
    if found.outcome == Outcome.SearchExhausted { return "search_exhausted"; }
    if found.outcome != Outcome.Found { return "outdated"; }
    if entry.anchor.base {
        if !found.diff_available { return "diff_unavailable"; }
        if !found.visible { return "outside_diff"; }
    }
    "open"
}

fn write_list_item(s: const Store&, out: u8[>..]&, entry: Thread, found: Location) {
    out.append("{\"thread\":");
    write_thread(s, out, entry);
    out.append(",\"status\":");
    json::format_string(out, thread_status(entry, found));
    out.append(",\"relocated\":");
    let located = found.outcome == Outcome.Found;
    let original = entry.original_anchor;
    json::format_bool(out, located && ((found.start as u64) != original.start || (found.end as u64) != original.end));
    out.append(",\"location\":");
    if located {
        format(out, "{\"range\":{\"start\":", found.start, ",\"end\":", found.end,
               "},\"start_line\":", found.start_line, ",\"end_line\":", found.end_line,
               ",\"start_column\":", found.start_column, "}");
    } else { out.append("null"); }
    out.push('}');
}

fn locate_base(args: const Arguments&, s: const Store&, entry: Session, input: const u8[:],
               name: const u8[:], selected: const i64[:], results: Location[:], errors: u8[>..]&) {
    var base: u8[>..] = [];
    var err: u8[>..] = [];
    if !base_text(args, s, entry, name, base, err) {
        if errors.len > 0 { errors.push(','); }
        json::format_key(errors, text(s, entry.id));
        json::format_string(errors, err);
        for id in selected { results[id].outcome = Outcome.BaseUnavailable; }
        return;
    }
    var index = Index {};
    index_text(base, index);
    locate_threads(s, base, index, selected, results);
    var hunks: vcs::Hunk[>..] = [];
    var checked = false;
    var ready = false;
    for id in selected {
        if s.threads[id].resolved || results[id].outcome != Outcome.Found { continue; }
        if !checked { ready = vcs::diff_hunks(base, input, hunks); checked = true; }
        results[id].diff_available = ready;
        results[id].visible = ready && base_line_visible(base, index, hunks, results[id].start);
    }
}

fn list(args: const Arguments&, path: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    var s = Store {};
    if !load(path, s, err) { return false; }
    if has(args, "review") && has(args, "all") { return fail(err, "Use --review or --all"); }
    var review = -1;
    if !has(args, "all") && (has(args, "review") || active(s) >= 0) {
        review = selected_review(s, args, err);
        if review < 0 { return false; }
    }
    var input: u8[>..] = [];
    var name: u8[>..] = [];
    if !source_text(args.source, input, name, err) { return false; }
    var results: Location[>..] = [];
    results.resize(s.threads.len, Location {});
    var matching: i64[>..] = [];
    var current: i64[>..] = [];
    var by_base: i64[>..] = [];
    for entry, i in s.threads {
        if review >= 0 && !same(s, entry.review_id, s.reviews[review].id) { continue; }
        matching.push(i);
        if entry.anchor.base { by_base.push(i); }
        else { current.push(i); }
    }
    if current.len > 0 {
        var index = Index {};
        index_text(input, index);
        locate_threads(s, input, index, current, results);
    }
    var errors: u8[>..] = [];
    sort(by_base) { a, b => compare(text(s, s.threads[a].review_id), text(s, s.threads[b].review_id)) < 0 };
    var p = 0;
    while p < by_base.len {
        let id = s.threads[by_base[p]].review_id;
        var end = p + 1;
        while end < by_base.len && same(s, id, s.threads[by_base[end]].review_id) { end++; }
        let base = session(s, text(s, id));
        if base < 0 { return fail(err, "Review session is missing"); }
        locate_base(args, s, s.reviews[base], input, name, by_base[p..end], results, errors);
        p = end;
    }
    out.append("{\"source\":");
    json::format_string(out, args.source);
    out.append(",\"active_review\":");
    opt_str(s, out, s.active);
    out.append(",\"reviews\":");
    write_reviews(s, out);
    out.append(",\"threads\":[");
    for id, i in matching {
        if i > 0 { out.push(','); }
        write_list_item(s, out, s.threads[id], results[id]);
    }
    format(out, "],\"base_errors\":{", errors, "}}");
    true
}
