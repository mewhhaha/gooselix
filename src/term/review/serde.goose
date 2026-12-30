// helix-term/src/review/store.rs. Accept v1 comments and v2 review sessions.
// JSON object keys and omission of absent optional fields follow the original
// serde definitions, so both versions of the editor can use the sidecar.
namespace review;

import term.review.model;
import term.review.schema;
import lsp.jsonrpc;

fn invalid(err: u8[>..]&, key: const u8[:]) {
    if err.len == 0 { format(err, "Invalid review sidecar: missing or invalid field '", key, "'"); }
}

fn read_string(s: Store&, node: json::Node?, key: const u8[:], err: u8[>..]&, optional: bool = false) -> Field {
    let v .= json::member(node, key);
    if optional && !rpc::nonnull(v) { return Field {}; }
    let raw, ok = json::as_string(v);
    if !ok { invalid(err, key); return Field {}; }
    put(s, raw)
}

fn read_number(node: json::Node?, key: const u8[:], err: u8[>..]&) -> u64 {
    let n, ok = json::as_i64(json::member(node, key));
    if !ok { invalid(err, key); return 0; }
    n as! u64
}

fn read_bool(node: json::Node?, key: const u8[:], err: u8[>..]&, optional: bool = false) -> bool {
    let value .= json::member(node, key);
    if optional && value == null { return false; }
    let b, ok = json::as_bool(value);
    if !ok { invalid(err, key); }
    b
}

fn elements(node: json::Node?, key: const u8[:], err: u8[>..]&, optional: bool = false) -> json::Node? {
    let list .= json::member(node, key);
    if optional && list == null { return null; }
    if !rpc::array(list) { invalid(err, key); return null; }
    return rpc::first(list);
}

fn read_snapshot(s: Store&, node: json::Node?, err: u8[>..]&) -> Snapshot {
    Snapshot {
        target_commit: read_string(s, node, "target_commit", err, true),
        base_commit: read_string(s, node, "base_commit", err, true),
        head_commit: read_string(s, node, "head_commit", err, true),
        content_hash: read_string(s, node, "content_hash", err),
        base_content_hash: read_string(s, node, "base_content_hash", err, true),
    }
}

fn read_anchor(s: Store&, node: json::Node?, err: u8[>..]&) -> Anchor {
    let range .= json::member(node, "range");
    let side = rpc::string(node, "side");
    if side != "base" && side != "current" { invalid(err, "side"); }
    Anchor {
        base: side == "base", reference: read_string(s, node, "reference", err, true),
        start: read_number(range, "start", err), end: read_number(range, "end", err),
        quote: read_string(s, node, "quote", err), prefix: read_string(s, node, "prefix", err),
        suffix: read_string(s, node, "suffix", err),
        selection_hash: read_string(s, node, "selection_hash", err, true),
    }
}

fn read_session(s: Store&, node: json::Node?, err: u8[>..]&) {
    let start = s.aliases.len;
    var alias .= elements(node, "aliases", err, true);
    while alias {
        let field = put(s, rpc::text(alias));
        s.aliases.push(field);
        alias .= alias.next;
    }
    let entry = Session {
        id: read_string(s, node, "id", err), target: read_string(s, node, "target", err),
        branch: read_string(s, node, "branch", err, true), pr: read_string(s, node, "pr", err, true),
        aliases_start: start, aliases_end: s.aliases.len,
        editor_only: read_bool(node, "editor_only", err, true),
        snapshot: read_snapshot(s, json::member(node, "snapshot"), err),
        created_at: read_number(node, "created_at", err), updated_at: read_number(node, "updated_at", err),
    };
    s.reviews.push(entry);
}

fn read_thread(s: Store&, node: json::Node?, err: u8[>..]&) {
    let first = s.messages.len;
    var item .= elements(node, "messages", err);
    while item {
        let msg = Message {
            id: read_number(item, "id", err), author: read_string(s, item, "author", err),
            created_at: read_number(item, "created_at", err), updated_at: read_number(item, "updated_at", err),
            text: read_string(s, item, "text", err),
        };
        s.messages.push(msg);
        item .= item.next;
    }
    let value = Thread {
        id: read_number(node, "id", err), review_id: read_string(s, node, "review_id", err),
        anchor: read_anchor(s, json::member(node, "anchor"), err),
        original_anchor: read_anchor(s, json::member(node, "original_anchor"), err),
        anchor_content_hash: read_string(s, node, "anchor_content_hash", err, true),
        snapshot: read_snapshot(s, json::member(node, "snapshot"), err),
        resolved: read_bool(node, "resolved", err),
        first: first, past: s.messages.len,
    };
    s.threads.push(value);
}

fn read_legacy(s: Store&, root: json::Node?, err: u8[>..]&) {
    let head = put(s, "HEAD");
    let unknown = put(s, "unknown");
    let empty = put(s, "");
    let snapshot = Snapshot { content_hash: empty, .. };
    var comment .= elements(root, "comments", err);
    while comment {
        let id = read_number(comment, "id", err);
        if id == MAX_ID { err.append("Review IDs exhausted"); return; }
        let anchor = read_anchor(s, json::member(comment, "anchor"), err);
        let target = if anchor.reference.a < 0 { head } else { anchor.reference };
        var entry = new_session(s, target, Field {}, Field {}, snapshot);
        entry.editor_only = true;
        if session(s, text(s, entry.id)) < 0 { s.reviews.push(entry); }
        if s.active.a < 0 || same(s, target, head) { s.active = entry.id; }
        s.next_id = max(s.next_id, id + 1);
        let content = read_string(s, comment, "text", err);
        let first = s.messages.len;
        s.messages.push(Message { id, unknown, 0, 0, content });
        s.threads.push(Thread {
            id: id, review_id: entry.id, anchor: anchor, original_anchor: anchor,
            snapshot: snapshot, first: first, past: first + 1, ..
        });
        comment .= comment.next;
    }
}

fn from_bytes(s: Store&, bytes: const u8[:], err: u8[>..]&) -> bool {
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, error = json::parse(bytes, parsed, decoded);
    if error.len != 0 { review_schema::syntax_error(bytes, error, err); return false; }
    review_schema::retain_unsigned(bytes, parsed);
    if !review_schema::valid(bytes, root, "Version", err) { return false; }
    let version = read_number(root, "version", err);
    if version == 1 && !review_schema::valid(bytes, root, "Legacy", err) { return false; }
    if version == 2 && !review_schema::valid(bytes, root, "ReviewSidecar", err) { return false; }
    if err.len > 0 { return false; }
    if version == 1 { read_legacy(s, root, err); }
    else if version == 2 {
        s.next_id = read_number(root, "next_id", err);
        s.active = read_string(s, root, "active_review", err, true);
        var review .= elements(root, "reviews", err);
        while review { read_session(s, review, err); review .= review.next; }
        var thread .= elements(root, "threads", err);
        while thread { read_thread(s, thread, err); thread .= thread.next; }
    } else { format(err, "Unsupported review sidecar version ", version); return false; }
    return err.len == 0 && validate(s, err);
}

fn write_field(s: const Store&, out: u8[>..]&, name: const u8[:], value: Field) {
    if value.a < 0 { return; }
    if out.len > 0 && out[out.len - 1] != '{' { out.push(','); }
    json::format_key(out, name);
    opt_str(s, out, value);
}

fn write_snapshot(s: const Store&, out: u8[>..]&, snapshot: Snapshot) {
    out.push('{');
    write_field(s, out, "target_commit", snapshot.target_commit);
    write_field(s, out, "base_commit", snapshot.base_commit);
    write_field(s, out, "head_commit", snapshot.head_commit);
    write_field(s, out, "content_hash", snapshot.content_hash);
    write_field(s, out, "base_content_hash", snapshot.base_content_hash);
    out.push('}');
}

fn write_session(s: const Store&, out: u8[>..]&, entry: Session) {
    out.push('{');
    write_field(s, out, "id", entry.id);
    if entry.aliases_start != entry.aliases_end {
        out.append(",\"aliases\":[");
        for i in entry.aliases_start..entry.aliases_end {
            if i != entry.aliases_start { out.push(','); }
            opt_str(s, out, s.aliases[i]);
        }
        out.push(']');
    }
    write_field(s, out, "target", entry.target);
    if entry.editor_only { out.append(",\"editor_only\":true"); }
    write_field(s, out, "branch", entry.branch);
    write_field(s, out, "pr", entry.pr);
    out.append(",\"snapshot\":");
    write_snapshot(s, out, entry.snapshot);
    format(out, ",\"created_at\":", entry.created_at, ",\"updated_at\":", entry.updated_at, "}");
}

fn write_reviews(s: const Store&, out: u8[>..]&) {
    out.push('[');
    for entry, i in s.reviews {
        if i > 0 { out.push(','); }
        write_session(s, out, entry);
    }
    out.push(']');
}

fn write_anchor(s: const Store&, out: u8[>..]&, anchor: Anchor) {
    format(out, "{\"side\":\"", if anchor.base { "base" } else { "current" }, "\"");
    write_field(s, out, "reference", anchor.reference);
    format(out, ",\"range\":{\"start\":", anchor.start, ",\"end\":", anchor.end, "}");
    write_field(s, out, "quote", anchor.quote);
    write_field(s, out, "prefix", anchor.prefix);
    write_field(s, out, "suffix", anchor.suffix);
    write_field(s, out, "selection_hash", anchor.selection_hash);
    out.push('}');
}

fn write_thread(s: const Store&, out: u8[>..]&, entry: Thread) {
    format(out, "{\"id\":", entry.id);
    write_field(s, out, "review_id", entry.review_id);
    out.append(",\"anchor\":");
    write_anchor(s, out, entry.anchor);
    out.append(",\"original_anchor\":");
    write_anchor(s, out, entry.original_anchor);
    write_field(s, out, "anchor_content_hash", entry.anchor_content_hash);
    out.append(",\"snapshot\":");
    write_snapshot(s, out, entry.snapshot);
    out.append(",\"resolved\":");
    json::format_bool(out, entry.resolved);
    out.append(",\"messages\":[");
    for i in entry.first..entry.past {
        if i != entry.first { out.push(','); }
        let m = s.messages[i];
        format(out, "{\"id\":", m.id);
        write_field(s, out, "author", m.author);
        format(out, ",\"created_at\":", m.created_at, ",\"updated_at\":", m.updated_at);
        write_field(s, out, "text", m.text);
        out.push('}');
    }
    out.append("]}");
}

fn to_bytes(s: const Store&, out: u8[>..]&) {
    format(out, "{\"version\":2,\"next_id\":", s.next_id, ",\"active_review\":");
    opt_str(s, out, s.active);
    out.append(",\"reviews\":");
    write_reviews(s, out);
    out.append(",\"threads\":[");
    for entry, i in s.threads {
        if i > 0 { out.push(','); }
        write_thread(s, out, entry);
    }
    out.append("]}");
}

fn indent(out: u8[>..]&, depth: i64) {
    out.push('\n');
    for _ in depth { out.append("  "); }
}

// Format compact output from our writers. Keep key order for sidecars and
// sort CLI object keys like serde_json::Value. No changes inside quoted text.
recursive fn pretty_value(node: json::Node?, out: u8[>..]&, depth: i64, sorted: bool) {
    let object = rpc::object(node);
    if !object && !rpc::array(node) {
        let n, ok = json::as_i64(node);
        if ok { format_uint(out, n as! u64); }
        else { rpc::value(out, node); }
        return;
    }
    out.push(if object { '{' } else { '[' });
    var item .= rpc::first(node);
    if item {
        var previous: json::Node? = null;
        while item {
            var next .= item.next;
            if sorted && object {
                var candidate .= rpc::first(node);
                var best: json::Node? = null;
                while candidate {
                    if (previous == null || compare(json_key(previous), candidate.key) < 0) &&
                       (best == null || compare(candidate.key, json_key(best)) < 0) {
                        best .= candidate;
                    }
                    candidate .= candidate.next;
                }
                if best == null { break; }
                item .= best;
                next .= best;
            }
            if previous != null { out.push(','); }
            indent(out, depth + 1);
            if object {
                json::format_string(out, json_key(item));
                out.append(": ");
            }
            pretty_value(item, out, depth + 1, sorted);
            previous .= item;
            item .= next;
        }
        indent(out, depth);
    }
    out.push(if object { '}' } else { ']' });
}

fn json_key(node: json::Node?) -> const u8[:] {
    guard node else { return ""; }
    node.key
}

fn pretty(bytes: const u8[:], out: u8[>..]&, sorted: bool) -> bool {
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, error = json::parse(bytes, parsed, decoded);
    if error.len != 0 { return false; }
    review_schema::retain_unsigned(bytes, parsed);
    pretty_value(root, out, 0, sorted);
    out.push('\n');
    true
}
