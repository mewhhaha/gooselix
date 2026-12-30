// An open text document belongs to the language server until didClose,
// even while a different editor buffer has focus. Retain one UTF-8 snapshot
// per inactive document so edits and diagnostics never consult stale disk data.
namespace svc;

import slice_pool;
import platform.linux;
import stdx.pool;
import lsp.client;
import loader.language_config;
import lsp.document_highlight;
import lsp.state;
import lsp.word_pending;
import core.diagnostic;
import vcs.diff.worker;

struct SavedSpan { a: i64 = 0, b: i64 = 0 }
struct TextSpan { a: i64 = 0, b: i64 = 0 }
struct PullState {
    previous: SavedSpan = SavedSpan {}, has_previous: bool = false,
    deadline: i64 = -1, pending: i64 = 0,
}

struct DocumentRequests {
    deadline: i64 = -1, need_links: bool = false, need_colors: bool = false,
    links: i64 = 0, colors: i64 = 0,
}

struct Association {
    id: i64 = 0, priority: i64 = 0,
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
    project: SavedSpan = SavedSpan {}, local: bool = false, servers: bool = true, bound: bool = false,
    text: TextSpan = TextSpan {}, version: i64 = -1,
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
    for doc,i in documents { if doc.scratch == owner { return i; } }
    -1
}

fn scratch_owner() -> i64 {
    if active_scratch < 0 { return -1; }
    documents[active_scratch].scratch
}

fn prune_scratches<F>() {
    for doc,i in documents {
        if doc.scratch >= 0 && !F(doc.scratch) { release_document(i); }
    }
}

var word_completion = true;
var background_words = false;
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

fn track_words(index: i64, old: const u8[:], fresh: const u8[:], edits: const diff::Change[:] = []) {
    if background_words {
        let now = rpc::now();
        expire_words(now);
        let enabled = if index < 0 { word_completion } else { index_enabled(documents[index]) };
        if enabled && word_delay::defer_change(index,old,fresh,edits,now) { return; }
        publish_words(index);
    }
    if indexed_words(index) { word_work::update(old,fresh,edits); }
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

fn stored(span: TextSpan) -> const u8[:] { document_text.items[span.a..span.b] }

fn release_bytes(span: TextSpan) {
    if span.b > span.a { free_slice(document_text, document_text.items[span.a..span.b]); }
}

// File names and server metadata must not consume the editor's open-text
// budget. Retain the old snapshot intact if the incoming text would exceed
// that budget. This can happen briefly during a multi-document operation.
fn store_snapshot(index: i64, text: const u8[:], limit: i64 = unix::document_limit(), edited: bool = false) -> bool {
    let old = documents[index].text;
    if text.len > limit { return false; }
    if text.len > limit - document_text.items.len {
        var available = limit - text.len;
        for doc, i in documents {
            if i != index { available -= doc.text.b - doc.text.a; }
        }
        if available < 0 { return false; }
    }
    if index != word_document() && (edited || documents[index].indexed) { track_words(index,stored(old),text); }
    release_bytes(old);
    documents[index].text = TextSpan {};
    if text.len == 0 { return true; }
    if pooled::fits(document_text, text.len, limit) {
        let span = alloc_copy(document_text, text);
        let at = document_text.items.range_index(span);
        documents[index].text = TextSpan { at, at + span.len };
        return true;
    }

    // All the documents fit, but no single free run is large enough.
    // Repack live spans together, keeping document IDs and versions stable.
    var packed: u8[>..] = [];
    for &doc, i in documents {
        let start = packed.len;
        if i == index { packed.append(text); }
        else { packed.append(stored(doc.text)); }
        doc.text = TextSpan { start, packed.len };
    }
    recycle_all(document_text);
    let used = min(document_text.items.len, packed.len);
    if used > 0 { let _ = alloc_copy(document_text, packed[..used]); }
    if used < packed.len { let _ = alloc_copy(document_text, packed[used..]); }
    true
}

fn document_index(path: const u8[:]) -> i64 {
    if path.len == 0 { return -1; }
    for doc, i in documents { if stored(doc.file) == path { return i; } }
    -1
}

fn document_snapshot(index: i64, encoding: lsp::OffsetEncoding, starts: i64[>..]&) -> lsp::Document {
    if index == foreground { return lsp::Document { snapshot_text(), buffer.starts, encoding }; }
    let text = stored(documents[index].text);
    lsp::index_document(text, starts);
    lsp::Document { text, starts, encoding }
}

fn toggle(value: const u8[:]) -> i64 {
    if value == "true" { return 1; }
    if value == "false" { return 0; }
    -1
}

fn completion_options(user: const u8[:], lang: const u8[:]) -> i64, i64, i64 {
    let path = toggle(lsp::language_option(user, lang, "path-completion"));
    let options = lsp::language_option(user, lang, "word-completion");
    var words = toggle(lsp::language_option(user, lang, "word-completion.enable"));
    if words < 0 { words = toggle(toml::field(options, "enable")); }
    var raw = lsp::language_option(user, lang, "word-completion.trigger-length");
    if raw.len == 0 { raw = toml::field(options, "trigger-length"); }
    let trigger, ok = parse_int(raw);
    let minimum = if ok && trigger > 0 && trigger <= 255 { trigger } else { lsp::language(lang).word_trigger };
    return words, path, minimum;
}

fn diagnostic_options(user: const u8[:], lang: const u8[:], persistent: u8[>..]&) -> i64 {
    if !toml::array(lsp::language_option(user, lang, "persistent-diagnostic-sources"), persistent, 0) {
        persistent.append(lsp::language(lang).persistent_diagnostics);
    }
    var severity: u8[>..] = [];
    let _ = toml::decode(lsp::language_option(user, lang, "diagnostic-severity"), severity);
    for level in 1..5 { if severity == diagnostic::label(level) { return level; } }
    4
}

fn new_document(path: const u8[:], cwd: const u8[:], lang: const u8[:], user: const u8[:], version: i64,
                local: bool = false, servers: bool = true, scratch: i64 = -1) -> i64 {
    var uri: u8[>..] = [];
    lsp::encode_uri(path, uri);
    var language_id: u8[>..] = [];
    if !toml::decode(lsp::language_option(user, lang, "language-id"), language_id) {
        language_id.append(lsp::language(lang).id);
    }
    let words, paths, trigger = completion_options(user, lang);
    var persistent: u8[>..] = [];
    let severity = diagnostic_options(user, lang, persistent);
    var project: u8[>..] = [];
    if local { langconfig::project_config(cwd, path, project); }
    let doc = OpenDocument {
        cwd: retain_bytes(cwd), file: retain_bytes(path), uri: retain_bytes(uri),
        language: retain_bytes(lang), language_id: retain_bytes(language_id),
        project: retain_bytes(project), local: local, servers: servers,
        version: version, words: words, paths: paths, trigger: trigger,
        severity: severity, persistent: retain_bytes(persistent), ..
    };
    register_document(doc,scratch)
}

// Retain the same slot and debounce history across a first save. At this
// point an unnamed buffer owns only its language, cwd and text snapshot.
fn register_document(doc: OpenDocument, scratch: i64) -> i64 {
    if scratch >= 0 {
        assert(documents[scratch].scratch >= 0 && scratch != active_scratch);
        let old = documents[scratch];
        if !index_enabled(doc) { index_document_words(scratch,false); }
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

fn open_scratch(owner: i64, language: const u8[:], cwd: const u8[:], local: bool, version: i64) -> i64 {
    let index = scratch_index(owner);
    if index >= 0 {
        let doc = documents[index];
        if stored(doc.language) == language && stored(doc.cwd) == cwd && doc.local == local { return index; }
    }
    var user: u8[>..] = [];
    if language.len > 0 { lsp::language_config(cwd,"",local,user); }
    let words,paths,trigger = completion_options(user,language);
    let doc = OpenDocument {
        scratch:owner, cwd:retain_bytes(cwd), language:retain_bytes(language), local:local,
        servers:false, version:version, words:words, paths:paths, trigger:trigger, ..
    };
    register_document(doc,index)
}

fn index_document_words(index: i64, enable: bool) {
    let doc = documents[index];
    if !enable { publish_words(index); }
    if doc.indexed == enable || doc.version < 0 { return; }
    let delta = if enable { 1 } else { -1 };
    if index == word_document() { word_work::adjust(snapshot_text(), delta); }
    else { word_work::adjust(stored(doc.text), delta); }
    if enable { word_delay::rewind(index,!word_work::active()); }
    documents[index].indexed = enable;
}

fn release_document(index: i64) {
    remove_highlights(index);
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

fn associate(index: i64, provider: i64, priority: i64 = 0) {
    var slot = -1;
    for link, i in providers(documents[index]) {
        if slot < 0 && link.id == 0 { slot = i; }
        if link.id == provider { slot = i; break; }
    }
    if slot < 0 {
        let link = Association { id: provider, priority: priority, .. };
        svc_pool::push(association_pool, documents[index].providers, link);
        return;
    }
    let link .= providers(documents[index])[slot];
    link.id = provider;
    link.priority = priority;
}

fn forget_provider(provider: i64, replacement: i64 = 0) {
    if provider <= 0 { return; }
    remove_highlights(-1, provider);
    for doc in documents {
        for &link in providers(doc) {
            if link.id != provider { continue; }
            release_bytes(link.pull.previous);
            link = Association { id: replacement, priority: link.priority, .. };
        }
    }
}

// helix-lsp/src/lib.rs::Registry::stop keeps a tombstone for a stopped
// server name. It applies to future documents and all workspace instances,
// including those which were unfocused when the command ran.
var stopped_servers: u8[>..] = [];

fn blocked(name: const u8[:]) -> bool {
    if name.len == 0 { return false; }
    for entry in split(stopped_servers, '\x00') { if entry == name { return true; } }
    false
}

fn block_provider(name: const u8[:]) {
    if name.len == 0 || blocked(name) { return; }
    stopped_servers.append(name);
    stopped_servers.push(0);
}

fn unblock_provider(name: const u8[:]) {
    var keep: u8[>..] = [];
    for entry in split(stopped_servers, '\x00') {
        if entry.len == 0 || entry == name { continue; }
        keep.append(entry);
        keep.push(0);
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
