// An open text document belongs to the language server until didClose,
// even while a different editor buffer has focus. Retain one UTF-8 snapshot
// per inactive document so edits and diagnostics never consult stale disk data.
namespace svc;

import slice_pool;
import lsp.client;
import lsp.state;
import lsp.word_index;
import core.diagnostic;
import vcs.diff.worker;

struct SavedSpan { a: i64 = 0, b: i64 = 0 }
struct PullState {
    previous: SavedSpan = SavedSpan {}, has_previous: bool = false,
    deadline: i64 = -1, pending: i64 = 0,
}

struct LinkState { deadline: i64 = -1, pending: i64 = 0 }

struct OpenDocument {
    cwd: SavedSpan = SavedSpan {}, file: SavedSpan = SavedSpan {}, uri: SavedSpan = SavedSpan {},
    language: SavedSpan = SavedSpan {}, language_id: SavedSpan = SavedSpan {},
    text: SavedSpan = SavedSpan {}, blocked: SavedSpan = SavedSpan {}, version: i64 = -1,
    providers: i64[5] = [0; 5],
    pulls: PullState[5] = [PullState {}; 5],
    links: LinkState[5] = [LinkState {}; 5],
    indexed: bool = false, words: i64 = -1, paths: i64 = -1, trigger: i64 = 0,
    severity: i64 = 4, persistent: SavedSpan = SavedSpan {},
    git: vcs::Cache = vcs::Cache {},
}

var document_bytes = slice_pool<u8> {};
var documents: OpenDocument[>..] = [];
var foreground: i64 = -1;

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

fn document_index(path: const u8[:]) -> i64 {
    if path.len == 0 { return -1; }
    for doc, i in documents { if stored(doc.file) == path { return i; } }
    -1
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

fn new_document(path: const u8[:], cwd: const u8[:], lang: const u8[:], user: const u8[:], version: i64) -> i64 {
    var uri: u8[>..] = [];
    lsp::encode_uri(path, uri);
    var language_id: u8[>..] = [];
    if !toml::decode(lsp::language_option(user, lang, "language-id"), language_id) {
        language_id.append(lsp::language(lang).id);
    }
    let words, paths, trigger = completion_options(user, lang);
    var persistent: u8[>..] = [];
    let severity = diagnostic_options(user, lang, persistent);
    let doc = OpenDocument {
        cwd: retain_bytes(cwd), file: retain_bytes(path), uri: retain_bytes(uri),
        language: retain_bytes(lang), language_id: retain_bytes(language_id),
        version: version, words: words, paths: paths, trigger: trigger,
        severity: severity, persistent: retain_bytes(persistent), ..
    };
    for existing, i in documents {
        if existing.version < 0 { documents[i] = doc; return i; }
    }
    documents.push(doc);
    documents.len - 1
}

fn index_document_words(index: i64, enable: bool) {
    let doc = documents[index];
    if doc.indexed == enable || doc.version < 0 { return; }
    let delta = if enable { 1 } else { -1 };
    if index == foreground { word_index::adjust(buffer.text, delta); }
    else { word_index::adjust(stored(doc.text), delta); }
    documents[index].indexed = enable;
}

fn release_document(index: i64) {
    index_document_words(index, false);
    let doc = documents[index];
    release_bytes(doc.cwd);
    release_bytes(doc.file);
    release_bytes(doc.uri);
    release_bytes(doc.language);
    release_bytes(doc.language_id);
    release_bytes(doc.text);
    release_bytes(doc.blocked);
    release_bytes(doc.persistent);
    for state in doc.pulls { release_bytes(state.previous); }
    vcs::release_cache(documents[index].git);
    documents[index] = OpenDocument {};
    if index == foreground { foreground = -1; }
}

fn close_documents() {
    for i in documents.len { release_document(i); }
    documents.clear();
}

fn associated(doc: OpenDocument, provider: i64) -> bool {
    if provider <= 0 { return false; }
    for id in doc.providers { if provider == id { return true; } }
    false
}

fn associate(index: i64, provider: i64) {
    if associated(documents[index], provider) { return; }
    for &id in documents[index].providers {
        if id == 0 { id = provider; return; }
    }
}

fn forget_provider(provider: i64, replacement: i64 = 0) {
    if provider <= 0 { return; }
    for &doc in documents {
        for &id, i in doc.providers {
            if id != provider { continue; }
            id = replacement;
            release_bytes(doc.pulls[i].previous);
            doc.pulls[i] = PullState {};
            doc.links[i] = LinkState {};
        }
    }
}

// An explicit :lsp-stop removes the server from the affected documents.
// Merely changing focus must not start that process again.
fn blocked(doc: OpenDocument, name: const u8[:]) -> bool {
    if name.len == 0 { return false; }
    for entry in split(stored(doc.blocked), '\x00') { if entry == name { return true; } }
    false
}

fn block_provider(provider: i64, name: const u8[:]) {
    if name.len == 0 { return; }
    for doc, i in documents {
        if !associated(doc, provider) || blocked(doc, name) { continue; }
        var entries: u8[>..] = [];
        entries.append(stored(doc.blocked));
        entries.append(name);
        entries.push(0);
        release_bytes(doc.blocked);
        documents[i].blocked = retain_bytes(entries);
    }
}

fn unblock_providers(only: const u8[:]) {
    for doc, i in documents {
        if doc.blocked.a == doc.blocked.b { continue; }
        var entries: u8[>..] = [];
        for entry in split(stored(doc.blocked), '\x00') {
            if entry.len == 0 { continue; }
            var restart = only.len == 0;
            for name in split(only, ' ') { if name == entry { restart = true; break; } }
            if !restart { entries.append(entry); entries.push(0); }
        }
        release_bytes(doc.blocked);
        documents[i].blocked = retain_bytes(entries);
    }
}

fn cached_text(path: const u8[:], out: u8[>..]&) -> bool {
    let index = document_index(path);
    if index < 0 { return false; }
    if index == foreground { out.append(buffer.text); }
    else { out.append(stored(documents[index].text)); }
    true
}
