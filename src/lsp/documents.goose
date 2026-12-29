// An open text document belongs to the language server until didClose,
// even while a different editor buffer has focus. Retain one UTF-8 snapshot
// per inactive document so edits and diagnostics never consult stale disk data.
namespace svc;

import slice_pool;
import lsp.client;
import lsp.state;

struct SavedSpan { a: i64 = 0, b: i64 = 0 }
struct OpenDocument {
    cwd: SavedSpan = SavedSpan {}, file: SavedSpan = SavedSpan {}, uri: SavedSpan = SavedSpan {},
    language: SavedSpan = SavedSpan {}, language_id: SavedSpan = SavedSpan {},
    text: SavedSpan = SavedSpan {}, version: i64 = -1,
    providers: i64[5] = [0; 5],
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

fn new_document(path: const u8[:], cwd: const u8[:], lang: const u8[:], user: const u8[:], version: i64) -> i64 {
    var uri: u8[>..] = [];
    lsp::encode_uri(path, uri);
    var language_id: u8[>..] = [];
    if !toml::decode(lsp::language_option(user, lang, "language-id"), language_id) {
        language_id.append(lsp::language(lang).id);
    }
    let doc = OpenDocument {
        cwd: retain_bytes(cwd), file: retain_bytes(path), uri: retain_bytes(uri),
        language: retain_bytes(lang), language_id: retain_bytes(language_id),
        version: version, ..
    };
    for existing, i in documents {
        if existing.version < 0 { documents[i] = doc; return i; }
    }
    documents.push(doc);
    documents.len - 1
}

fn release_document(index: i64) {
    let doc = documents[index];
    release_bytes(doc.cwd);
    release_bytes(doc.file);
    release_bytes(doc.uri);
    release_bytes(doc.language);
    release_bytes(doc.language_id);
    release_bytes(doc.text);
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
        for &id in doc.providers {
            if id == provider { id = replacement; }
        }
    }
}

fn cached_text(path: const u8[:], out: u8[>..]&) -> bool {
    let index = document_index(path);
    if index < 0 { return false; }
    if index == foreground { out.append(buffer.text); }
    else { out.append(stored(documents[index].text)); }
    true
}
