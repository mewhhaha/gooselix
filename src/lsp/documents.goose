// An open text document belongs to the language server until didClose,
// even while a different editor buffer has focus. Retain one UTF-8 snapshot
// per inactive document so edits and diagnostics never consult stale disk data.
namespace svc;

import loader.toml_tree;
import lsp.language_options;

import slice_pool;
import platform.linux;
import stdx.pool;
import stdx.token_list;
import stdx.fs;
import view.encoding;
import lsp.client;
import loader.language_config;
import loader.language_snapshot;
import lsp.document_highlight;
import lsp.state;
import lsp.word_pending;
import core.diagnostic;
import vcs.diff.worker;

struct SavedSpan { a: i64 = 0, b: i64 = 0 }
// A part of DOCUMENT_TEXT, or the editor's text in one of its slots.
struct TextSpan { a: i64 = 0, b: i64 = 0, slot: i64 = -1 }
struct PullState {
    previous: SavedSpan = SavedSpan {}, has_previous: bool = false,
    deadline: i64 = -1, pending: i64 = 0,
}

struct DocumentRequests {
    deadline: i64 = -1, need_links: bool = false, need_colors: bool = false,
    links: i64 = 0, colors: i64 = 0,
}

struct Association {
    id: i64 = 0, priority: i64 = 0, features: i64 = lsp::ALL_FEATURES,
    pull: PullState = PullState {},
    details: DocumentRequests = DocumentRequests {},
}

var association_pool = slice_pool<Association> {};

struct OpenDocument {
    // Unnamed buffers share text storage and the dictionary, but never
    // have a file URI, Git baseline or language-server association.
    scratch: i64 = -1,
    cwd: SavedSpan = SavedSpan {}, file: SavedSpan = SavedSpan {}, uri: SavedSpan = SavedSpan {},
    language: SavedSpan = SavedSpan {}, language_id: SavedSpan = SavedSpan {},
    root: SavedSpan = SavedSpan {}, named_root: bool = false,
    project: SavedSpan = SavedSpan {}, local: bool = false, servers: bool = true,
    // The version is unique among all documents and never leaves the editor.
    // Servers see the number of edits, like Helix's Document::version.
    text: TextSpan = TextSpan {}, version: i64 = -1, number: i64 = 0,
    providers: svc_pool::Span = svc_pool::Span {},
    indexed: bool = false, words: i64 = -1, paths: i64 = -1, trigger: i64 = 0,
    severity: i64 = 4, persistent: SavedSpan = SavedSpan {},
    git: vcs::Cache = vcs::Cache {},
}

var document_bytes = slice_pool<u8> {};
var document_text = slice_pool<u8> {};
var documents: OpenDocument[>..] = [];
var foreground: i64 = -1;
var active_scratch: i64 = -1;

fn word_document() -> i64 {
    if foreground >= 0 { return foreground; }
    active_scratch
}

fn scratch_index(owner: i64) -> i64 {
    if owner < 0 { return -1; }
    for doc, i in documents { if doc.scratch == owner { return i; } }
    -1
}

fn scratch_owner() -> i64 {
    if active_scratch < 0 { return -1; }
    documents[active_scratch].scratch
}

fn prune_scratches<F>() {
    for doc, i in documents {
        if doc.scratch >= 0 && !F(doc.scratch) { release_document(i); }
    }
}

var word_completion = true;
var background_completion = false;
fn index_enabled(doc: OpenDocument) -> bool {
    if doc.words >= 0 { return doc.words == 1; }
    word_completion
}

fn indexed_words(index: i64) -> bool {
    if index < 0 { return word_work::active(); }
    documents[index].indexed
}

fn publish_words(index: i64 = word_delay::ALL) {
    word_delay::publish(index) { id => indexed_words(id) };
}

fn expire_words(now: i64) {
    if word_delay::deadline >= 0 && now >= word_delay::deadline { publish_words(); }
}

// Most documents have no index until the first completion. Callers that
// must first produce the old text can ask whether anything reads it.
fn tracks_words(index: i64) -> bool {
    indexed_words(index) || (background_completion &&
        (if index < 0 { word_completion } else { index_enabled(documents[index]) }))
}

fn track_words(index: i64, old: const u8[:], fresh: const u8[:], edits: const diff::Change[:] = []) {
    if background_completion {
        let now = rpc::now();
        expire_words(now);
        let enabled = if index < 0 { word_completion } else { index_enabled(documents[index]) };
        if enabled && word_delay::defer_change(index, old, fresh, edits, now) { return; }
        publish_words(index);
    }
    if indexed_words(index) { word_work::update(old, fresh, edits); }
}

// Words only depend on the text close to an edit. Retain enough of it that
// whatever a cut splits is either the same on both sides or longer than
// the longest word. The texts can then be taken as wholes.
let WORD_CONTEXT = 4096;
// Copying this much is as fast as looking for the end of a word.
let WORD_GAP = 256;

// No word and no character crosses a place between a space and ASCII text.
inline fn word_cut(text: const u8[:], at: i64) -> bool {
    text[at-1] <= ' ' && text[at] < 128 && text[at-1] != '\r'
}

// A word that reaches across this many ASCII bytes is too long as well.
let LONG_WORD = word_index::MAX_WORD_LEN+2;

fn context_start(at: i64) -> i64 {
    let first = max(0, at-WORD_CONTEXT);
    let text = hx::text_between(hx::live, first, at);
    var run = 0;
    for i in 1..text.len {
        let p = text.len-i;
        if word_cut(text, p) { return first+p; }
        run = if text[p] < 128 { run+1 } else { 0 };
        if run > LONG_WORD { return first+p+1; }
    }
    live_floor(first)
}

fn context_end(at: i64, limit: i64) -> i64 {
    let past = min(limit, at+WORD_CONTEXT);
    let text = hx::text_between(hx::live, at, past);
    var run = 0;
    for p in 1..text.len {
        if word_cut(text, p) { return at+p; }
        run = if text[p-1] < 128 { run+1 } else { 0 };
        if run > LONG_WORD { return at+p-1; }
    }
    live_floor(past)
}

fn live_floor(at: i64) -> i64 {
    var p = at;
    while p > 0 && p < hx::live.size && (live_byte(p) & 192) == 128 { p--; }
    p
}

fn edit_context(old: u8[>..]&, fresh: u8[>..]&, edits: diff::Change[>..]&) {
    let size = hx::live.size;
    var at = 0;
    var i = 0;
    while i < current_changes.len {
        // Changes with little text between them share one copy of it.
        var last = i;
        var next = size;
        while last+1 < current_changes.len {
            next = current_changes[last+1].a;
            if next-current_changes[last].b > WORD_GAP { break; }
            last++;
            next = size;
        }
        let start = current_changes[i].a;
        let end = current_changes[last].b;
        let first = if start-at <= WORD_GAP { at } else { max(at, context_start(start)) };
        let past = if next-end <= WORD_GAP { next } else { context_end(end, next) };
        let shift = fresh.len-first;
        hx::append_range(hx::live, first, past, fresh);
        at = first;
        for h, k in current_changes[i..last+1] {
            old.append(fresh[at+shift..h.a+shift]);
            let from = old.len;
            old.append(removed_bytes(i+k));
            edits.push(diff::Change { from, old.len, h.a+shift, h.b+shift });
            at = h.b;
        }
        old.append(fresh[at+shift..]);
        at = past;
        i = last+1;
    }
}

fn track_edit(index: i64, text: const u8[:]) {
    if current_changes.len == 0 { track_words(index, snapshot_text(), text); return; }
    var old: u8[>..] = [];
    var fresh: u8[>..] = [];
    var edits: diff::Change[>..] = [];
    edit_context(old, fresh, edits);
    track_words(index, old, fresh, edits);
}

fn retain_bytes(text: const u8[:]) -> SavedSpan {
    if text.len == 0 { return SavedSpan {}; }
    let bytes = alloc_copy(document_bytes, text);
    let at = document_bytes.items.range_index(bytes);
    SavedSpan { at, at + bytes.len }
}

fn stored(span: SavedSpan) -> const u8[:] { document_bytes.items[span.a..span.b] }

fn release_bytes(span: SavedSpan) {
    if span.b > span.a { free_slice(document_bytes, document_bytes.items[span.a..span.b]); }
}

fn stored(span: TextSpan) -> const u8[:] {
    if span.slot >= 0 { hx::front_text(hx::slot(span.slot)) } else { document_text.items[span.a..span.b] }
}

fn release_bytes(span: TextSpan) {
    if span.b > span.a { free_slice(document_text, document_text.items[span.a..span.b]); }
}

// File names and server metadata must not consume the editor's open-text
// budget. Retain the old snapshot intact if the incoming text would exceed
// that budget. This can happen briefly during a multi-document operation.
fn store_snapshot(index: i64, text: const u8[:], limit: i64 = unix::document_limit(), edited: bool = false) -> bool {
    if text.len > limit { return false; }
    if text.len > limit - document_text.items.len {
        var available = limit - text.len;
        for doc, i in documents {
            if i != index { available -= doc.text.b - doc.text.a; }
        }
        if available < 0 { return false; }
    }
    let old = documents[index].text;
    if index != word_document() && (edited || documents[index].indexed) { track_words(index, stored(old), text); }
    release_bytes(old);
    copy_text(index, text, limit);
    true
}

// There is room for TEXT next to all others, and the old one is released.
fn copy_text(index: i64, text: const u8[:], limit: i64) {
    documents[index].text = TextSpan {};
    if text.len == 0 { return; }
    if pooled::fits(document_text, text.len, limit) {
        let span = alloc_copy(document_text, text);
        let at = document_text.items.range_index(span);
        documents[index].text = TextSpan { at, at + span.len };
        return;
    }

    // All the documents fit, but no single free run is large enough.
    // Repack live spans together, keeping document IDs and versions stable.
    var packed: u8[>..] = [];
    for &doc, i in documents {
        let start = packed.len;
        if i == index { packed.append(text); }
        else if doc.text.slot >= 0 { continue; }
        else { packed.append(stored(doc.text)); }
        doc.text = TextSpan { start, packed.len };
    }
    recycle_all(document_text);
    let used = min(document_text.items.len, packed.len);
    if used > 0 { let _ = alloc_copy(document_text, packed[..used]); }
    if used < packed.len { let _ = alloc_copy(document_text, packed[used..]); }
}

fn document_index(path: const u8[:]) -> i64 {
    if path.len == 0 { return -1; }
    for doc, i in documents { if stored(doc.file) == path { return i; } }
    -1
}

fn document_snapshot(index: i64, encoding: lsp::OffsetEncoding, starts: i64[>..]&) -> lsp::Document {
    if index == foreground { return lsp::Document { snapshot_text(), snapshot_rows(), encoding }; }
    let text = stored(documents[index].text);
    lsp::index_document(text, starts);
    lsp::Document { text, starts, encoding }
}

fn new_document(path: const u8[:], cwd: const u8[:], lang: const u8[:], user: const toml::Tree&, version: i64,
                local: bool = false, servers: bool = true, scratch: i64 = -1) -> i64 {
    var uri: u8[>..] = [];
    lsp::encode_uri(path, uri);
    let language_id = lsp::language_id(user, lang);
    let words, paths, trigger = completion_options(user, lang);
    var persistent: u8[>..] = [];
    let severity = diagnostic_options(user, lang, persistent);
    var project: u8[>..] = [];
    if local { let _ = langconfig::service_project(cwd, path, project); }
    let doc = OpenDocument {
        cwd: retain_bytes(cwd), file: retain_bytes(path), uri: retain_bytes(uri),
        language: retain_bytes(lang), language_id: retain_bytes(language_id),
        project: retain_bytes(project), local: local, servers: servers,
        version: version, words: words, paths: paths, trigger: trigger,
        severity: severity, persistent: retain_bytes(persistent), ..
    };
    register_document(doc, scratch)
}

// Retain the same slot and debounce history across a first save. At this
// point an unnamed buffer owns only its language, cwd and text snapshot.
fn register_document(doc: OpenDocument, scratch: i64) -> i64 {
    if scratch >= 0 {
        assert(documents[scratch].scratch >= 0 && scratch != active_scratch);
        let old = documents[scratch];
        if !index_enabled(doc) { index_document_words(scratch, false); }
        release_bytes(old.language);
        release_bytes(old.cwd);
        let indexed = documents[scratch].indexed;
        documents[scratch] = doc;
        documents[scratch].text = old.text;
        documents[scratch].indexed = indexed;
        return scratch;
    }
    for existing, i in documents {
        if existing.version < 0 { documents[i] = doc; return i; }
    }
    documents.push(doc);
    documents.len - 1
}

fn replace_bytes(span: SavedSpan&, text: const u8[:]) {
    if stored(span) == text { return; }
    let old = span;
    span = retain_bytes(text);
    release_bytes(old);
}

// Document::set_language, for a document that stays open.
fn configure_document(index: i64, language: const u8[:], user: const toml::Tree&) {
    let doc .= documents[index];
    replace_bytes(doc.language, language);
    replace_bytes(doc.language_id, lsp::language_id(user, language));
    doc.words, doc.paths, doc.trigger = completion_options(user, language);
    var persistent: u8[>..] = [];
    doc.severity = diagnostic_options(user, language, persistent);
    replace_bytes(doc.persistent, persistent);
}

fn open_scratch(owner: i64, language: const u8[:], cwd: const u8[:], local: bool, version: i64) -> i64 {
    let index = scratch_index(owner);
    if index >= 0 {
        let doc = documents[index];
        if stored(doc.language) == language && stored(doc.cwd) == cwd && doc.local == local { return index; }
    }
    var user = toml::Tree {};
    if language.len > 0 { lsp::language_config(cwd, "", local, user); }
    let words, paths, trigger = completion_options(user, language);
    let doc = OpenDocument {
        scratch: owner, cwd: retain_bytes(cwd), language: retain_bytes(language), local: local,
        servers: false, version: version, words: words, paths: paths, trigger: trigger, ..
    };
    register_document(doc, index)
}

fn index_document_words(index: i64, enable: bool) {
    let doc = documents[index];
    if !enable { publish_words(index); }
    if doc.indexed == enable || doc.version < 0 { return; }
    let delta = if enable { 1 } else { -1 };
    if index == word_document() { word_work::adjust(snapshot_text(), delta); }
    else { word_work::adjust(stored(doc.text), delta); }
    if enable { word_delay::rewind(index, !word_work::active()); }
    documents[index].indexed = enable;
}

fn release_document(index: i64) {
    remove_highlights(index);
    forget_cursors(index);
    index_document_words(index, false);
    let doc = documents[index];
    release_bytes(doc.cwd);
    release_bytes(doc.file);
    release_bytes(doc.uri);
    release_bytes(doc.language);
    release_bytes(doc.language_id);
    release_bytes(doc.root);
    release_bytes(doc.project);
    release_bytes(doc.text);
    release_bytes(doc.persistent);
    for link in providers(doc) { release_bytes(link.pull.previous); }
    svc_pool::release(association_pool, documents[index].providers);
    vcs::release_cache(documents[index].git);
    documents[index] = OpenDocument {};
    if index == foreground { foreground = -1; }
    if index == active_scratch { active_scratch = -1; }
}

fn close_documents() {
    for i in documents.len { release_document(i); }
    documents.clear();
}

fn file_permitted(file: const u8[:]) -> bool {
    let index = document_index(file);
    return index < 0 || documents[index].servers;
}

fn providers(doc: OpenDocument) -> Association[:] {
    svc_pool::view(association_pool, doc.providers)
}

fn associated(doc: OpenDocument, provider: i64) -> bool {
    if provider <= 0 { return false; }
    for link in providers(doc) { if provider == link.id { return true; } }
    false
}

fn associate(index: i64, provider: i64, priority: i64 = 0, features: i64 = lsp::ALL_FEATURES) {
    var slot = -1;
    for link, i in providers(documents[index]) {
        if slot < 0 && link.id == 0 { slot = i; }
        if link.id == provider { slot = i; break; }
    }
    if slot < 0 {
        let link = Association { id: provider, priority: priority, features: features, .. };
        svc_pool::push(association_pool, documents[index].providers, link);
        return;
    }
    let link .= providers(documents[index])[slot];
    link.id = provider;
    link.priority = priority;
    link.features = features;
}

fn forget_provider(provider: i64, replacement: i64 = 0) {
    if provider <= 0 { return; }
    remove_highlights(-1, provider);
    for doc in documents {
        for &link in providers(doc) {
            if link.id != provider { continue; }
            release_bytes(link.pull.previous);
            link = Association { id: replacement, priority: link.priority, features: link.features, .. };
        }
    }
}

// helix-lsp/src/lib.rs::Registry::stop keeps a tombstone for a stopped
// server name. It applies to future documents and all workspace instances,
// including those which were unfocused when the command ran.
var stopped_servers: u8[>..] = [];

fn blocked(name: const u8[:]) -> bool {
    token_list::includes(stopped_servers, name)
}

fn block_provider(name: const u8[:]) {
    if !blocked(name) { token_list::add(stopped_servers, name); }
}

fn unblock_provider(name: const u8[:]) {
    var keep: u8[>..] = [];
    var at = 0;
    while at < stopped_servers.len {
        let entry = token_list::next(stopped_servers, at);
        if entry != name { token_list::add(keep, entry); }
    }
    stopped_servers.clear();
    stopped_servers.append(keep);
}

fn cached_text(path: const u8[:], out: u8[>..]&) -> bool {
    let index = document_index(path);
    if index < 0 { return false; }
    if index == foreground { out.append(snapshot_text()); }
    else { out.append(stored(documents[index].text)); }
    true
}

fn read_target(file: const u8[:], out: u8[>..]&) -> bool {
    if cached_text(file, out) { return true; }
    let metadata = path::metadata(file);
    if !path::regular(metadata) || !disk::read(file, metadata, out) { return false; }
    var encoding_name: u8[>..] = [];
    var bom = false;
    return encoding::decode_in_place(out, "", encoding_name, bom);
}
