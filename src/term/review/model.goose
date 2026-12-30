// helix-term/src/review/store.rs. Strings are immutable spans in a sidecar
// arena. Thread snapshots and original anchors survive later session starts.
namespace review;

import term.review.arguments;
import stdx.wtime.digest;
import dictionary;

struct Snapshot {
    target_commit: Field = Field {}, base_commit: Field = Field {}, head_commit: Field = Field {},
    content_hash: Field = Field {}, base_content_hash: Field = Field {},
}

struct Session {
    id: Field, target: Field, branch: Field = Field {}, pr: Field = Field {},
    aliases_start: i64 = 0, aliases_end: i64 = 0, editor_only: bool = false,
    snapshot: Snapshot, created_at: u64, updated_at: u64,
}

struct Anchor {
    base: bool, reference: Field = Field {},
    start: u64, end: u64, quote: Field, prefix: Field, suffix: Field,
    selection_hash: Field = Field {},
}

struct Message { id: u64, author: Field, created_at: u64, updated_at: u64, text: Field }

struct Thread {
    id: u64, review_id: Field,
    anchor: Anchor, original_anchor: Anchor, anchor_content_hash: Field = Field {},
    snapshot: Snapshot, resolved: bool = false,
    first: i64, past: i64,
}

root struct Store {
    data: u8[>..] = [],
    aliases: Field[>..] = [],
    reviews: Session[>..] = [],
    active: Field = Field {},
    threads: Thread[>..] = [],
    messages: Message[>..] = [],
    next_id: u64 = 1, dirty: bool = false,
}

let MAX_ID: u64 = 18446744073709551615;

fn timestamp() -> u64 { max(0, time_ns() / 1000000000) as u64 }

fn text(s: const Store&, v: Field) -> const u8[:] { field(s.data, v) }

fn put(s: Store&, v: const u8[:]) -> Field { store(s.data, v) }

fn same(s: const Store&, a: Field, b: Field) -> bool {
    (a.a < 0) == (b.a < 0) && text(s, a) == text(s, b)
}

fn digest(s: Store&, bytes: const u8[:]) -> Field {
    let n = s.data.len;
    wrt::sha256_hex(bytes, s.data);
    Field { n, s.data.len }
}

fn opt_str(s: const Store&, out: u8[>..]&, value: Field) {
    if value.a < 0 { out.append("null"); }
    else { json::format_string(out, text(s, value)); }
}

fn new_session(s: Store&, target: Field, branch: Field, pr: Field, snapshot: Snapshot) -> Session {
    // PR identities stay stable through branch renames. Detached reviews are
    // scoped to a specific HEAD and named branches survive new commits.
    var identity: u8[>..] = [];
    identity.push('[');
    opt_str(s, identity, target);
    identity.push(',');
    if pr.a >= 0 { opt_str(s, identity, pr); }
    else {
        opt_str(s, identity, branch);
        identity.push(',');
        opt_str(s, identity, if branch.a < 0 { snapshot.head_commit } else { Field {} });
    }
    identity.push(']');
    let id = digest(s, identity);
    let now = timestamp();
    Session { id: id, target: target, branch: branch, pr: pr, snapshot: snapshot, created_at: now, updated_at: now, .. }
}

fn validate(s: const Store&, err: u8[>..]&) -> bool {
    var reviews = dictionary<const u8[:], bool> {};
    for review in s.reviews {
        let id = text(s, review.id);
        if id.len == 0 || !reviews.insert(id, true) { return fail(err, "Invalid or duplicate reviews"); }
    }
    if s.active.a >= 0 && reviews.get(text(s, s.active)) == null { return fail(err, "Unknown active review"); }
    var aliases = dictionary<const u8[:], bool> {};
    for review in s.reviews {
        for alias in s.aliases[review.aliases_start..review.aliases_end] {
            let id = text(s, alias);
            if id.len == 0 || reviews.get(id) != null || !aliases.insert(id, true) {
                return fail(err, "Invalid or ambiguous review alias");
            }
        }
    }
    var threads = dictionary<u64, bool> {};
    var messages = dictionary<u64, bool> {};
    for thread in s.threads {
        if thread.id <= 0 || !threads.insert(thread.id, true) || reviews.get(text(s, thread.review_id)) == null {
            return fail(err, "Invalid or duplicate review threads");
        }
        let anchor = thread.original_anchor;
        if thread.first >= thread.past || thread.anchor.start > thread.anchor.end || anchor.start > anchor.end {
            return fail(err, "Invalid review thread anchor");
        }
        for message in s.messages[thread.first..thread.past] {
            if message.id <= 0 || message.id >= s.next_id || !messages.insert(message.id, true) {
                return fail(err, "Invalid or duplicate review message IDs");
            }
        }
    }
    true
}

fn session(s: const Store&, id: const u8[:]) -> i64 {
    for review, i in s.reviews {
        if text(s, review.id) == id { return i; }
        for alias in s.aliases[review.aliases_start..review.aliases_end] {
            if text(s, alias) == id { return i; }
        }
    }
    -1
}

fn active(s: const Store&) -> i64 {
    if s.active.a < 0 { return -1; }
    session(s, text(s, s.active))
}

fn selected_review(s: const Store&, args: const Arguments&, err: u8[>..]&) -> i64 {
    let index = if has(args, "review") { session(s, option(args, "review")) } else { active(s) };
    if index < 0 { err.append("No matching review; use hx review start FILE --target REF first"); }
    index
}

fn thread(s: const Store&, id: u64) -> i64 {
    for entry, i in s.threads { if entry.id == id { return i; } }
    -1
}

fn message_thread(s: const Store&, id: u64) -> i64, i64 {
    for entry, i in s.threads {
        for n in entry.first..entry.past { if s.messages[n].id == id { return i, n; } }
    }
    return -1, -1;
}

fn same_snapshot(s: const Store&, a: Snapshot, b: Snapshot) -> bool {
    same(s, a.target_commit, b.target_commit) && same(s, a.base_commit, b.base_commit) &&
    same(s, a.head_commit, b.head_commit) && same(s, a.content_hash, b.content_hash) &&
    same(s, a.base_content_hash, b.base_content_hash)
}

fn same_aliases(s: const Store&, a: Session, b: Session) -> bool {
    if a.aliases_end - a.aliases_start != b.aliases_end - b.aliases_start { return false; }
    for i in a.aliases_end - a.aliases_start {
        if !same(s, s.aliases[a.aliases_start + i], s.aliases[b.aliases_start + i]) { return false; }
    }
    true
}

fn append_alias(s: Store&, entry: Session&, id: Field) {
    for k in entry.aliases_start..entry.aliases_end { if same(s, s.aliases[k], id) { return; } }
    s.aliases.push(id);
    entry.aliases_end++;
}

fn adopt(s: Store&, new: Session&, old: Session, legacy: bool) {
    new.created_at = min(new.created_at, old.created_at);
    new.editor_only = new.editor_only && old.editor_only;
    for k in old.aliases_start..old.aliases_end { append_alias(s, new, s.aliases[k]); }
    if legacy {
        append_alias(s, new, old.id);
        for i in s.threads.len {
            if same(s, s.threads[i].review_id, old.id) { s.threads[i].review_id = new.id; }
        }
    }
}

fn select(s: Store&, candidate: Session) -> i64 {
    let known = session(s, text(s, candidate.id));
    if known >= 0 && !same(s, s.reviews[known].id, candidate.id) {
        if !same(s, s.active, s.reviews[known].id) { s.active = s.reviews[known].id; s.dirty = true; }
        return known;
    }
    var entry = candidate;
    entry.aliases_start = s.aliases.len;
    entry.aliases_end = s.aliases.len;
    var legacy = -1;
    for old, i in s.reviews {
        if same(s, old.id, entry.id) || !same(s, old.target, entry.target) || !same(s, old.pr, entry.pr) { continue; }
        if old.branch.a >= 0 {
            if same(s, old.branch, entry.branch) { legacy = i; break; }
        } else if old.snapshot.head_commit.a < 0 ||
                  (entry.branch.a < 0 && same(s, old.snapshot.head_commit, entry.snapshot.head_commit)) {
            legacy = i;
            break;
        }
    }
    if legacy >= 0 {
        adopt(s, entry, s.reviews[legacy], true);
        for i in legacy + 1..s.reviews.len { s.reviews[i - 1] = s.reviews[i]; }
        s.reviews.pop_n(1);
        s.dirty = true;
    }
    var index = session(s, text(s, entry.id));
    if index >= 0 {
        let old = s.reviews[index];
        adopt(s, entry, old, false);
        if !same_snapshot(s, old.snapshot, entry.snapshot) || !same(s, old.branch, entry.branch) ||
           old.editor_only != entry.editor_only || old.created_at != entry.created_at || !same_aliases(s, old, entry) {
            s.reviews[index] = entry;
            s.dirty = true;
        }
    } else {
        index = s.reviews.len;
        s.reviews.push(entry);
        s.dirty = true;
    }
    if !same(s, s.active, entry.id) { s.active = entry.id; s.dirty = true; }
    index
}

fn allocate_id(s: Store&, err: u8[>..]&) -> u64 {
    if s.next_id == MAX_ID { err.append("Review IDs exhausted"); return 0; }
    let id = s.next_id;
    s.next_id++;
    s.dirty = true;
    id
}

fn append_message(s: Store&, id: u64, author: const u8[:], body: const u8[:]) {
    let name = put(s, author);
    let content = put(s, body);
    let now = timestamp();
    s.messages.push(Message { id, name, now, now, content });
}

fn add(s: Store&, index: i64, anchor: Anchor, name: const u8[:], body: const u8[:], err: u8[>..]&) -> i64 {
    let id = allocate_id(s, err);
    if err.len > 0 { return -1; }
    let review = s.reviews[index];
    let start = s.messages.len;
    append_message(s, id, name, body);
    s.threads.push(Thread {
        id: id, review_id: review.id, anchor: anchor, original_anchor: anchor,
        snapshot: review.snapshot, first: start, past: start + 1, ..
    });
    s.threads.len - 1
}

fn reply(s: Store&, index: i64, name: const u8[:], body: const u8[:], err: u8[>..]&) -> u64 {
    let id = allocate_id(s, err);
    if err.len > 0 { return 0; }
    let entry = s.threads[index];
    if entry.past != s.messages.len {
        s.threads[index].first = s.messages.len;
        for i in entry.first..entry.past { s.messages.push(s.messages[i]); }
    }
    append_message(s, id, name, body);
    s.threads[index].past = s.messages.len;
    s.threads[index].resolved = false;
    id
}

fn set_text(s: Store&, index: i64, value: const u8[:]) {
    if text(s, s.messages[index].text) != value {
        let content = put(s, value);
        s.messages[index].text = content;
        s.messages[index].updated_at = timestamp();
        s.dirty = true;
    }
}

fn resolve(s: Store&, index: i64, done: bool) {
    if s.threads[index].resolved != done { s.threads[index].resolved = done; s.dirty = true; }
}

fn remove(s: Store&, index: i64, message: i64) {
    for i in message + 1..s.threads[index].past { s.messages[i - 1] = s.messages[i]; }
    s.threads[index].past--;
    if s.threads[index].past == s.threads[index].first {
        for i in index + 1..s.threads.len { s.threads[i - 1] = s.threads[i]; }
        s.threads.pop_n(1);
    }
    if s.threads.len == 0 {
        var count = 0;
        for review in s.reviews {
            if review.editor_only { continue; }
            s.reviews[count] = review;
            count++;
        }
        s.reviews.pop_n(s.reviews.len - count);
        if active(s) < 0 { s.active = if count > 0 { s.reviews[0].id } else { Field {} }; }
    }
    s.dirty = true;
}
