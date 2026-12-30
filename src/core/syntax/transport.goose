// Wtime cannot dlopen native libraries. A bounded pool of children owns
// the native parser handles. Each receives only text and query byte strings,
// and returns serialized syntax data. No helper is needed for plain editing.
namespace ts;
import os;
import core.syntax;
import core.line_ending;
import core.syntax.query;
import platform.process;
import platform.linux;
import stdx.path;
import loader.grammar;

const MAX_PAYLOAD = 33554432;
const MAX_SOURCE = 1073741824;
const MAX_PARSERS = 6;
const PREVIEW_REVISION_BASE = 4611686018427387904;
const DOCUMENT = 0;
const INJECTION = 1;
const TRANSIENT = 2;

// A document id survives edits. Revision numbers themselves are globally
// unique. Remember the last visible and edited documents so a caller
// passing only a revision can still find the corresponding parser.
struct DocumentRevision { document: i64, revision: i64, seen: i64 }
var documents: DocumentRevision[>..] = [];
var binding_serial: i64 = 0;

// A completion preview is a separate tree for each candidate, but it
// keeps the same underlying source until an actual edit. Group retries
// by that immutable revision. The original document and picker previews
// continue to use their independent parser slots and failure histories.
var completion_snapshot: i64 = -1;
var completion_source: i64 = -1;

fn bind_completion(snapshot: i64, source: i64) {
    completion_snapshot = snapshot;
    completion_source = source;
}

fn failure_revision(role: i64, revision: i64) -> i64 {
    if role == TRANSIENT && revision >= PREVIEW_REVISION_BASE &&
       revision == completion_snapshot && completion_source >= 0 { return completion_source; }
    revision
}

// A missing grammar is a property of the installed runtime. A timeout or
// closed parser pipe can be specific to one input. Avoid immediately
// retrying it for each query slot, without disabling other documents.
struct ParserFailure {
    language: i64 = -1,
    role: i64, document: i64, revision: i64, until: i64,
}
var parser_failures: ParserFailure[>..] = [];

fn remember_failure(language: i64, role: i64, revision: i64) {
    let entry = ParserFailure { language: language, role: role, document: if role == DOCUMENT { document_for(revision) } else { -1 },
                                revision: failure_revision(role,revision), until: clock_ns()+5000000000, .. };
    if parser_failures.len < MAX_PARSERS*2 { parser_failures.push(entry); return; }
    var oldest = 0;
    for &item,i in parser_failures { if item.until < parser_failures[oldest].until { oldest = i; } }
    parser_failures[oldest] = entry;
}

fn parser_delayed(language: i64, role: i64, document: i64, revision: i64) -> bool {
    if parser_failures.len == 0 { return false; }
    let now = clock_ns();
    var i = 0;
    while i < parser_failures.len {
        if parser_failures[i].until <= now {
            parser_failures[i] = parser_failures[parser_failures.len-1];
            parser_failures.pop_n(1);
            continue;
        }
        let entry .= parser_failures[i];
        if entry.role == role && entry.language == language && entry.document == document &&
           (document >= 0 || entry.revision == revision) { return true; }
        i += 1;
    }
    false
}

fn bind_document(document: i64, revision: i64) {
    if document < 0 || revision < 0 || revision >= PREVIEW_REVISION_BASE { return; }
    binding_serial += 1;
    let update = DocumentRevision { document: document, revision: revision, seen: binding_serial };
    var oldest = 0;
    for &entry,i in documents {
        if entry.document == document { entry = update; return; }
        if entry.seen < documents[oldest].seen { oldest = i; }
    }
    if documents.len < MAX_PARSERS*4 { documents.push(update); }
    else { documents[oldest] = update; }
}

fn document_for(revision: i64) -> i64 {
    if revision < 0 || revision >= PREVIEW_REVISION_BASE { return -1; }
    for &entry in documents { if entry.revision == revision { return entry.document; } }
    -1
}

// Each helper retains one incremental tree. Macro token trees, fenced
// examples and picker previews can have the same language as the open
// buffer. Keep them from replacing the document's tree on every scroll.
fn parser_role(revision: i64, injected: bool = false) -> i64 {
    if injected { return INJECTION; }
    if revision < 0 || revision >= PREVIEW_REVISION_BASE { return TRANSIENT; }
    DOCUMENT
}

struct Span { start: i64, end: i64, named: bool = false }
var no_ranges: Span[>..] = [];
var children: Span[>..] = [];
struct SourceChange {
    revision: i64 = -1,
    size: i64 = 0,
    first: i64 = 0,
    tail: i64 = 0,
}

struct Parser {
    source_size: i64 = -1,
    change: SourceChange = SourceChange {},
    language: i64 = -1,
    role: i64 = DOCUMENT,
    document: i64 = -1,
    handle: i64 = 0,
    used: i64 = 0,
    revision: i64 = -1,
    layer_id: i64 = -1,
    loaded: i64 = 0,
    unavailable: i64 = 0,
}

var parsers: Parser[>..] = [];
var helper: u8[>..] = [];
var checked: bool = false;
struct Origin { row: i64 = 0, column: i64 = 0 }
var source_limit: i64 = 0;
var incremental: bool = false;
var capture_order: bool = false;
var document_coordinates: bool = false;
var subtree_sizes: bool = false;
var rainbow_parents: bool = false;
var legacy_node_seek: bool = false;
var reply: u8[>..] = [];
var last_error: u8[>..] = [];
var generation: i64 = 0;
// In a preview or tag worker, EOF or a replacement cancels a stale query.
// The ordinary editor and library entry points have no cancellation fd.
var cancel_fd: i64 = -1;

fn cancelled() -> bool { cancel_fd >= 0 && unix::hx_poll(cancel_fd,-1,1,0) > 0 }

// End an editor session without discarding grammar libraries and compiled
// query slots. New documents can safely start their revision sequence over.
// A configuration reload still calls shutdown to unload changed queries.
fn invalidate() {
    generation += 1;
    bind_completion(-1,-1);
    documents.clear();
    edit_count = 0;
    parser_failures.clear();
    for &parser in parsers {
        parser.document = -1;
        parser.change = SourceChange {};
        parser.source_size = -1;
        parser.revision = -1;
        parser.layer_id = -1;
    }
    last_error.clear();
    children.clear();
    reply.clear();
}

fn shutdown() {
    invalidate();
    for p in parsers { if p.handle > 0 { proc::close(p.handle); } }
    parsers.clear();
    helper.clear();
    checked = false;
    source_limit = 0;
}

fn installed() -> bool {
    if !checked {
        checked = true;
        incremental = false;
        capture_order = false;
        document_coordinates = false;
        rainbow_parents = false;
        subtree_sizes = false;
        legacy_node_seek = false;
        if grammar::runtime(helper) {
            let base = helper.len;
            // Older parsers remain usable until the next -g build.
            for name in [grammar::EXECUTABLE,grammar::EDIT_EXECUTABLE,grammar::CAPTURE_EXECUTABLE,
                         grammar::POSITION_EXECUTABLE,grammar::PARENT_EXECUTABLE,
                         grammar::PREVIOUS_EXECUTABLE,grammar::LEGACY_EXECUTABLE] {
                helper.pop_n(helper.len-base);
                format(helper,"/grammars/",name);
                if unix::hx_access(helper,1) == 0 {
                    let current = name == grammar::EXECUTABLE;
                    source_limit = min(unix::document_limit(),if current { MAX_SOURCE } else { MAX_PAYLOAD });
                    incremental = current || name == grammar::EDIT_EXECUTABLE;
                    capture_order = incremental || name == grammar::CAPTURE_EXECUTABLE;
                    document_coordinates = capture_order || name == grammar::POSITION_EXECUTABLE;
                    rainbow_parents = document_coordinates || name == grammar::PARENT_EXECUTABLE;
                    subtree_sizes = name != grammar::LEGACY_EXECUTABLE;
                    legacy_node_seek = !rainbow_parents;
                    return true;
                }
            }
        }
        helper.clear();
    }
    helper.len > 0
}

fn resolve_grammar(id: i64) -> const u8[:] {
    let profile = syntax::language(id);
    return if profile.grammar.len > 0 { profile.grammar } else { profile.name };
}

fn library_path(name: const u8[:], args: u8[>..]&) -> bool {
    if !grammar::identifier(name) || !installed() { return false; }
    format(args,path::parent(helper),"/",name,".so");
    if file_exists(args) { return true; }
    args.clear();
    if !grammar::configuration(args) { return false; }
    format(args,"/helix/runtime/grammars/",name,".so");
    file_exists(args)
}

// Finding injection candidates should not evict the host parser before
// any of the winning candidates have actually been queried.
fn available(language: const u8[:]) -> bool { available(syntax::language_id(language)) }

fn available(language: i64) -> bool {
    if language < 0 { return false; }
    var failed = false;
    for &parser in parsers {
        if parser.language != language { continue; }
        if parser.handle >= 0 { return true; }
        failed = true;
    }
    if failed { return false; }
    var path: u8[>..] = [];
    if library_path(resolve_grammar(language),path) { return true; }
    if parsers.len < 512 {
        parsers.push(Parser { language: language, handle: -1, .. });
    }
    false
}

fn start(language: i64) -> i64 {
    let name = resolve_grammar(language);
    var args: u8[>..] = [];
    if !library_path(name,args) { return -1; }
    args.append("\0tree_sitter_");
    for ch in name { args.push(if ch == '-' { '_' } else { ch }); }
    return proc::spawn(helper,args,"");
}

fn parser_for(language: const u8[:], role: i64 = DOCUMENT, revision: i64 = -1) -> i64 {
    parser_for(syntax::language_id(language),role,revision)
}

fn parser_for(language: i64, role: i64 = DOCUMENT, revision: i64 = -1) -> i64 {
    if language < 0 || !installed() { return -1; }
    let document = if role == DOCUMENT { document_for(revision) } else { -1 };
    let source = failure_revision(role,revision);
    if parser_delayed(language,role,document,source) { return -1; }
    if source != revision && parser_delayed(language,DOCUMENT,document_for(source),source) { return -1; }
    var live = 0;
    var oldest = -1;
    var oldest_preview = -1;
    var recent_document = -1;
    var id = -1;
    var idle = -1;
    var failed = false;
    for &p,i in parsers {
        if p.language == language && p.role == role {
            if p.handle < 0 { failed = true; continue; }
            if p.handle == 0 { id = i; continue; }
            if p.document == document || (revision >= 0 && p.revision == revision) {
                if document >= 0 { p.document = document; }
                p.used = clock_ns();
                return i;
            }
            if p.document < 0 || revision < 0 {
                if idle < 0 || p.used > parsers[idle].used { idle = i; }
            }
        }
        if p.handle > 0 {
            live += 1;
            if oldest < 0 || p.used < parsers[oldest].used { oldest = i; }
            if p.role == TRANSIENT && (oldest_preview < 0 || p.used < parsers[oldest_preview].used) {
                oldest_preview = i;
            }
            if p.role == DOCUMENT && (recent_document < 0 || p.used > parsers[recent_document].used) {
                recent_document = i;
            }
        }
    }
    // At capacity, keep a victim's compiled queries when it serves
    // the same grammar. The next request will supply the new source.
    if idle < 0 && live >= MAX_PARSERS && oldest >= 0 &&
       parsers[oldest].language == language && parsers[oldest].role == role {
        idle = oldest;
    }
    if idle >= 0 {
        if document >= 0 { parsers[idle].document = document; }
        parsers[idle].used = clock_ns();
        return idle;
    }
    if failed { return -1; }
    let h = start(language);
    if id < 0 { id = parsers.len; parsers.push(Parser {}); }
    if h > 0 && live >= MAX_PARSERS && oldest >= 0 {
        // A hover or picker can cycle through many unrelated languages.
        // Recycle a preview before dropping another buffer's syntax tree.
        if role == TRANSIENT && oldest_preview >= 0 { oldest = oldest_preview; }
        // A single Markdown viewport may contain more languages than
        // our pool permits. Retain its host during that traversal.
        if role != DOCUMENT && oldest == recent_document {
            oldest = -1;
            for &p,i in parsers {
                if i == recent_document || p.handle <= 0 { continue; }
                if oldest < 0 || p.used < parsers[oldest].used { oldest = i; }
            }
        }
        proc::close(parsers[oldest].handle);
        parsers[oldest].handle = 0;
    }
    parsers[id] = Parser { language: language, role: role, document: document, handle: h, used: clock_ns(), .. };
    return if h > 0 { id } else { -1 };
}

fn put_u32(data: u8[>..]&, value: i64) {
    for i in 4 { data.push(((value >> (i*8)) & 255) as u8); }
}

struct Read {
    at: i64 = 8,
    failed: bool = false,
}

fn number(r: Read&) -> i64 {
    if r.at + 4 > reply.len { r.failed = true; return 0; }
    let n = path::number(reply,r.at,4);
    r.at += 4;
    n
}

fn bytes(r: Read&) -> const u8[:] {
    let n = number(r);
    if r.at + n > reply.len { r.failed = true; return ""; }
    r.at += n;
    reply[r.at-n..r.at]
}

fn receive(handle: i64) -> bool {
    reply.clear();
    let deadline = clock_ns() + 2000000000;
    let limit = min(MAX_PAYLOAD+8,unix::document_limit());
    var size = -1;
    while clock_ns() < deadline {
        let n = proc::receive(handle,reply,limit);
        if n < 0 { return false; }
        if size < 0 && reply.len >= 8 {
            size = 8 + path::number(reply,4,4);
            if size > limit { return false; }
        }
        if size >= 0 && reply.len >= size { return size == reply.len; }
        if n == 0 {
            let ready = unix::hx_poll(proc::children[handle-1].io,cancel_fd,1,25);
            if ready > 0 && (ready & 2) != 0 { return false; }
        }
    }
    false
}

// Text revisions are unique within an editor session. Views retain
// lexical and local-variable checkpoints independently of the parser
// pool. Follow a short chain of transactions across skipped redraws,
// even if transactions for another document are interleaved.
const RECENT_EDITS = 128;
struct SourceEdit {
    before: i64, revision: i64, old_size: i64, size: i64, first: i64,
}
var recent_edits: SourceEdit[RECENT_EDITS] = [SourceEdit { .. }; RECENT_EDITS];
var edit_count: i64 = 0;

fn unchanged_prefix(before: i64, revision: i64, old_size: i64, size: i64) -> i64 {
    if before < 0 || revision < 0 { return -1; }
    var wanted = revision;
    var length = size;
    var keep = size;
    for i in min(edit_count,RECENT_EDITS) {
        let edit .= recent_edits[(edit_count-1-i)%RECENT_EDITS];
        if edit.revision != wanted { continue; }
        if edit.size != length { return -1; }
        keep = min(keep,edit.first);
        wanted = edit.before;
        length = edit.old_size;
        if wanted == before { return if length == old_size { keep } else { -1 }; }
    }
    -1
}

// An editor transaction preserves every byte before the first edit
// and after the last edit. Across a burst, intersect those regions.
// The tree in the helper still belongs to p.revision until the next
// query actually sends the changed span and receives a reply.
fn advance_document(before: i64, revision: i64, old_size: i64, size: i64, first: i64, tail: i64) {
    if before < 0 || revision < 0 || revision == before ||
       first < 0 || tail < 0 || first+tail > min(old_size,size) { return; }
    recent_edits[edit_count%RECENT_EDITS] = SourceEdit { before,revision,old_size,size,first };
    edit_count += 1;
    if !incremental { return; }
    for &p in parsers {
        if p.handle <= 0 || p.role != DOCUMENT || p.revision < 0 { continue; }
        if p.change.revision == before && p.change.size == old_size {
            p.change.first = min(p.change.first,first);
            p.change.tail = min(p.change.tail,tail);
        } else if p.revision == before && p.source_size == old_size {
            p.change.first = first;
            p.change.tail = tail;
        } else { continue; }
        p.change.size = size;
        p.change.revision = revision;
    }
}

fn request_ranges(language: i64, text: const u8[:], kind: const u8[:],
           first: i64, past: i64, revision: i64, ranges: const Span[:], base: i64, layer_id: i64 = -1,
           branch_limit: i64 = -1, injected: bool = false, origin: Origin = Origin {}) -> bool {
    last_error.clear();
    if cancelled() { return false; }
    let id = slot(kind);
    if id < 0 || first < 0 || first > past || past > text.len { return false; }
    if !installed() || text.len > source_limit { return false; }
    let index = parser_for(language,parser_role(revision,injected),revision);
    if index < 0 { return false; }
    let p .= parsers[index];
    let flag = 1 << id;
    if (p.unavailable & flag) != 0 { return false; }
    var query: u8[>..] = [];
    if id != 0 && (p.loaded & flag) == 0 {
        if !read_query(syntax::language_name(language),kind,query) {
            p.unavailable |= flag;
            return false;
        }
    }
    // A single immutable injection layer can need highlights, locals,
    // rainbows, and indentation. The included ranges belong to the same
    // parsed tree throughout, even if the outer buffer has no revision.
    let reuse = (revision >= 0 && p.revision == revision && ranges.len == 0) ||
                (layer_id >= 0 && p.layer_id == layer_id);
    let change = p.change;
    let patch = incremental && !reuse && p.role == DOCUMENT && p.revision >= 0 &&
                revision >= 0 && change.revision == revision && change.size == text.len &&
                ranges.len == 0 && base == 0 && change.first+change.tail > 20;
    let start = if patch { change.first } else { 0 };
    let end = if patch { text.len-change.tail } else { text.len };
    var header: u8[>..] = [];
    put_u32(header,id);
    put_u32(header,first);
    // The source limit keeps bit 31 free for a branch request in
    // slot zero and a replacement in the source length field.
    put_u32(header,if id == 0 && branch_limit >= 0 { 2147483648 + min(300000,branch_limit) } else { past });
    put_u32(header,if reuse { 4294967295 } else if patch { 2147483648 + end-start } else { text.len });
    put_u32(header,query.len);
    // Give embedded parsers absolute document coordinates without
    // transmitting any source outside this layer. Even a single included
    // range needs an explicit start when the first token is not byte zero.
    let shifted = document_coordinates && injected && !reuse && base > 0;
    var encoded: u8[>..] = [];
    if shifted {
        if base > source_limit-text.len { return false; }
        put_u32(header,2147483648+max(1,ranges.len));
        put_u32(encoded,base);
        put_u32(encoded,origin.row);
        put_u32(encoded,origin.column);
        if ranges.len == 0 { put_u32(encoded,0); put_u32(encoded,text.len); }
    } else { put_u32(header,if reuse { 0 } else { ranges.len }); }
    if patch {
        // Tree-sitter counts LF rows and byte columns. Both points before
        // the replacement are identical in the old and new snapshots.
        let row = hx::line_number(text,start,revision);
        let line = if hx::lines_indexed(text.len,revision) { hx::line_pos(text,row,revision) }
                   else { hx::line_start(text,start) };
        put_u32(header,p.source_size);
        put_u32(header,start);
        put_u32(header,change.tail);
        put_u32(header,row);
        put_u32(header,start-line);
    }
    var last = base;
    for span in ranges {
        if reuse { break; }
        if span.start < last || span.end < span.start || span.end > base + text.len { return false; }
        put_u32(encoded,span.start - base);
        put_u32(encoded,span.end - base);
        last = span.end;
    }
    let handle = p.handle;
    if !proc::send(handle,header,cancel_fd) || (!reuse && !proc::send(handle,text[start..end],cancel_fd)) ||
       !proc::send(handle,encoded,cancel_fd) || !proc::send(handle,query,cancel_fd) || !receive(handle) {
        proc::close(handle);
        remember_failure(language,p.role,revision);
        p.handle = 0;
        p.revision = -1;
        p.layer_id = -1;
        format(last_error,"Unable to parse ",syntax::language_name(language)," with Tree-sitter");
        return false;
    }
    let status = path::number(reply,0,4);
    if status != 0 {
        if status == 1 {
            // A timed-out tree would have to be reparsed for every query
            // slot. Allow the same recovery window as a closed pipe.
            proc::close(handle);
            remember_failure(language,p.role,revision);
            p.handle = 0;
            format(last_error,"Tree-sitter timed out parsing ",syntax::language_name(language));
        } else if status == 2 {
            p.unavailable |= flag;
            var r = Read {};
            let code = number(r);
            let offset = number(r);
            format(last_error,syntax::language_name(language),"/",kind,".scm error ",code," at byte ",offset);
        } else { format(last_error,"Tree-sitter status ",status); }
        p.revision = -1;
        p.layer_id = -1;
        return false;
    }
    if !reuse {
        p.source_size = text.len;
        p.change = SourceChange {};
    }
    p.loaded |= flag;
    p.layer_id = layer_id;
    p.revision = if ranges.len == 0 { revision } else { -1 };
    true
}

fn request(language: const u8[:], text: const u8[:], kind: const u8[:],
           first: i64, past: i64, revision: i64 = -1) -> bool {
    return request_ranges(syntax::language_id(language),text,kind,first,past,revision,no_ranges,0);
}
