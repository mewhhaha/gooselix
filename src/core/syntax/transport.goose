// A bounded pool of forked children owns the parsers, one grammar each. A
// child receives only text and query byte strings, and returns serialized
// syntax data. Plain editing needs none.
namespace ts;
import os;
import core.syntax;
import core.line_ending;
import core.syntax.query;
import core.syntax.query_check;
import platform.process;
import platform.worker;
import platform.linux;
import stdx.path;
import loader.grammar;
import loader.runtime;
import tree_sitter.worker;
import core.syntax.patience;

const MAX_PAYLOAD = 33554432;
const MAX_SOURCE = 1073741824;
const MAX_PARSERS = 6;
const MAX_SIBLINGS = 300000;
// Marks numbers of a request, see tree_sitter/worker.goose.
const HIGH_BIT = 2147483648;
const KEEP_SOURCE = 4294967295;
// The socket to a worker has room for this much and a query, so that a send
// need not wait until the worker reads.
const MAX_SENT = 131072;
const PREVIEW_REVISION_BASE = 4611686018427387904;
const DOCUMENT = 0;
const INJECTION = 1;
const TRANSIENT = 2;
// The document with a suggestion of the completion menu.
const PREVIEW = 3;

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
    if role == PREVIEW && revision == completion_snapshot && completion_source >= 0 { return completion_source; }
    revision
}

// A missing grammar is a property of the installed runtime. A timeout or
// closed parser pipe can be specific to one input. Avoid immediately
// retrying it for each query slot, without disabling other documents. The
// editor stands still while a stuck parser has its time, so each failure in
// a row doubles the wait before the next attempt.
struct ParserFailure {
    language: i64 = -1,
    role: i64, document: i64, revision: i64, until: i64 = 0, delay: i64 = 0,
}
const RETRY_NS = 5000000000;
const LAST_RETRY_NS = 80000000000;
var parser_failures: ParserFailure[>..] = [];

fn failure_of(language: i64, role: i64, document: i64, revision: i64) -> i64 {
    for &entry,i in parser_failures {
        if entry.role == role && entry.language == language && entry.document == document &&
           (document >= 0 || entry.revision == revision) { return i; }
    }
    -1
}

fn remember_failure(language: i64, role: i64, revision: i64, delay_ns: i64 = RETRY_NS) {
    let document = if role == DOCUMENT { document_for(revision) } else { -1 };
    delay_parser(language,role,document,failure_revision(role,revision),delay_ns);
}

fn delay_parser(language: i64, role: i64, document: i64, revision: i64, delay_ns: i64) {
    let known = failure_of(language,role,document,revision);
    let delay = if known < 0 { delay_ns }
        else { max(delay_ns,min(parser_failures[known].delay*2,LAST_RETRY_NS)) };
    let entry = ParserFailure { language: language, role: role, document: document, revision: revision,
                                until: clock_ns()+delay, delay: delay };
    if known >= 0 { parser_failures[known] = entry; return; }
    if parser_failures.len < MAX_PARSERS*2 { parser_failures.push(entry); return; }
    var oldest = 0;
    for &item,i in parser_failures { if item.until < parser_failures[oldest].until { oldest = i; } }
    parser_failures[oldest] = entry;
}

fn parser_delayed(language: i64, role: i64, document: i64, revision: i64) -> bool {
    let known = failure_of(language,role,document,revision);
    known >= 0 && parser_failures[known].until > clock_ns()
}

fn forget_failure(p: const Parser&, revision: i64) {
    if parser_failures.len == 0 { return; }
    let known = failure_of(p.language,p.role,p.document,failure_revision(p.role,revision));
    if known < 0 { return; }
    parser_failures[known] = parser_failures[parser_failures.len-1];
    parser_failures.pop_n(1);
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

// Each worker retains one incremental tree. Macro token trees, fenced
// examples and picker previews can have the same language as the open
// buffer. Keep them from replacing the document's tree on every scroll.
fn parser_role(revision: i64, injected: bool = false) -> i64 {
    if injected { return INJECTION; }
    if revision >= PREVIEW_REVISION_BASE && revision == completion_snapshot { return PREVIEW; }
    if revision < 0 || revision >= PREVIEW_REVISION_BASE { return TRANSIENT; }
    DOCUMENT
}

struct Span { start: i64, end: i64, named: bool = false, sequence: i64 = -1 }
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
    asked: Question = Question { .. },
}

var parsers: Parser[>..] = [];
var reply: u8[>..] = [];
// Parts of replies that are still incomplete.
struct Piece { handle: i64, start: i64, end: i64 }
enum Arrival { Waiting, Complete, Broken }
var pieces: Piece[>..] = [];
var arrived: u8[>..] = [];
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
    forget_replies();
    last_error.clear();
    children.clear();
    reply.clear();
}

fn shutdown() {
    invalidate();
    for p in parsers { if p.handle > 0 { retire(p.handle); } }
    parsers.clear();
    // A caller that exits next would leave them to init. A killed worker
    // is gone within milliseconds.
    unix::reap_children(retired,true);
}

fn source_limit() -> i64 { min(unix::document_limit(),MAX_SOURCE) }

fn resolve_grammar(id: i64) -> const u8[:] {
    let profile = syntax::language(id);
    return if profile.grammar.len > 0 { profile.grammar } else { profile.name };
}

fn grammar_path(name: const u8[:], out: u8[>..]&) -> bool {
    if !grammar::identifier(name) { return false; }
    var relative: u8[>..] = [];
    format(relative,"grammars/",name,".tsg");
    runtime::locate(relative,out)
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
    if grammar_path(resolve_grammar(language),path) { return true; }
    if parsers.len < 512 {
        parsers.push(Parser { language: language, handle: -1, .. });
    }
    false
}

// Start a worker on its first request. The child gets the source with the
// memory of the editor, which would have to wait while it sends a large one.
fn start_worker(language: i64, header: const u8[:], source: const u8[:], rest: const u8[:]) -> i64 {
    var file: u8[>..] = [];
    if !grammar_path(resolve_grammar(language),file) { return -1; }
    unix::reap_children(retired);
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid < 0 { return pid; }
    if pid == 0 {
        if interactive { tsworker::parse_ns = BACKGROUND_PARSE_NS; }
        tsworker::run(fd[0],file,header,source,rest);
    }
    let handle = proc::track(proc::Child { pid: pid, io: fd[0], err: -1, .. });
    // Another process can have left a part of a reply under this number.
    forget_pieces(handle);
    handle
}

// A worker has nothing to save, and one that hangs would not end by itself.
var retired: i64[>..] = [];

fn retire(handle: i64) {
    forget_pieces(handle);
    if !proc::alive(handle) { return; }
    let pid = proc::children[handle-1].pid;
    proc::release(handle);
    unix::retire_child(retired,pid);
}

fn parser_for(language: const u8[:], role: i64 = DOCUMENT, revision: i64 = -1) -> i64 {
    parser_for(syntax::language_id(language),role,revision)
}

fn parser_for(language: i64, role: i64 = DOCUMENT, revision: i64 = -1) -> i64 {
    if language < 0 { return -1; }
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
            if p.role >= TRANSIENT && (oldest_preview < 0 || p.used < parsers[oldest_preview].used) {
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
    var file: u8[>..] = [];
    let installed = grammar_path(resolve_grammar(language),file);
    if id < 0 { id = parsers.len; parsers.push(Parser {}); }
    if installed && live >= MAX_PARSERS && oldest >= 0 {
        // A hover or picker can cycle through many unrelated languages.
        // Recycle a preview before dropping another buffer's syntax tree.
        if role >= TRANSIENT && oldest_preview >= 0 { oldest = oldest_preview; }
        // A single Markdown viewport may contain more languages than
        // our pool permits. Retain its host during that traversal.
        if role != DOCUMENT && oldest == recent_document {
            oldest = -1;
            for &p,i in parsers {
                if i == recent_document || p.handle <= 0 { continue; }
                if oldest < 0 || p.used < parsers[oldest].used { oldest = i; }
            }
        }
        retire(parsers[oldest].handle);
        parsers[oldest].handle = 0;
        parsers[oldest].asked = Question { .. };
    }
    // The request that needs this parser starts its worker.
    let handle = if installed { 0 } else { -1 };
    parsers[id] = Parser { language: language, role: role, document: document, handle: handle, used: clock_ns(), .. };
    return if installed { id } else { -1 };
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

// Take what has arrived for the outstanding request of a parser. A reply can
// be larger than the socket's buffer, and its worker can stop at any point.
fn collect(p: Parser&) -> Arrival {
    let limit = min(MAX_PAYLOAD+8,unix::document_limit());
    loop {
        let start = arrived.len;
        let n = proc::receive(p.handle,arrived);
        if n < 0 { return Arrival.Broken; }
        if n == 0 { return Arrival.Waiting; }
        pieces.push(Piece { handle: p.handle, start: start, end: start+n });
        if p.asked.size == 0 {
            if n < 8 { return Arrival.Broken; }
            p.asked.size = 8+path::number(arrived,start+4,4);
        }
        p.asked.got += n;
        if p.asked.size > limit || p.asked.got > p.asked.size { return Arrival.Broken; }
        if p.asked.got < p.asked.size { continue; }
        let status = path::number(arrived,first_piece(p.handle),4);
        if status < tsworker::EARLY { return Arrival.Complete; }
        if status-tsworker::EARLY >= KINDS.len { return Arrival.Broken; }
        keep_early(p,KINDS[status-tsworker::EARLY]);
        p.asked.size = 0;
        p.asked.got = 0;
    }
}

fn first_piece(handle: i64) -> i64 {
    for piece in pieces { if piece.handle == handle { return piece.start; } }
    0
}

// Move the parts of a reply into REPLY.
fn assemble(handle: i64) {
    reply.clear();
    for piece in pieces { if piece.handle == handle { reply.append(arrived[piece.start..piece.end]); } }
    forget_pieces(handle);
}

fn forget_pieces(handle: i64) {
    var count = 0;
    for piece in pieces {
        if piece.handle == handle { continue; }
        pieces[count] = piece;
        count += 1;
    }
    pieces.pop_n(pieces.len-count);
    if count == 0 { arrived.clear(); }
}

// End the outstanding request of a parser with its reply. A failure to
// parse closes the worker, and anything else only fails this request.
fn finish(p: Parser&, arrival: Arrival) -> bool {
    let asked = p.asked;
    let flag = 1 << asked.slot;
    p.asked = Question { .. };
    if arrival != Arrival.Complete {
        discard(p,asked.source);
        format(last_error,"Unable to parse ",syntax::language_name(p.language)," with Tree-sitter");
        return false;
    }
    wasted_ns = 0;
    assemble(p.handle);
    let status = path::number(reply,0,4);
    if status == 0 {
        let known = (p.loaded & flag) != 0;
        p.loaded |= flag;
        forget_failure(p,asked.source);
        var error: u8[>..] = [];
        if known || asked.slot == 0 || asked.slot >= KINDS.len || check_query(KINDS[asked.slot],error) { return true; }
        p.unavailable |= flag;
        format(last_error,syntax::language_name(p.language),"/",kind_name(KINDS[asked.slot]),".scm: ",error);
        return false;
    }
    if status == 1 {
        // A timed-out tree would have to be reparsed for every query
        // slot. Allow the same recovery window as a closed pipe.
        discard(p,asked.source,if interactive { BACKGROUND_RETRY_NS } else { RETRY_NS });
        format(last_error,"Tree-sitter timed out parsing ",syntax::language_name(p.language));
    } else if status == 2 {
        p.unavailable |= flag;
        var r = Read {};
        let code = number(r);
        let offset = number(r);
        format(last_error,syntax::language_name(p.language),"/",kind_name(KINDS[asked.slot]),".scm error ",code," at byte ",offset);
    } else { format(last_error,"Tree-sitter status ",status); }
    p.revision = -1;
    p.layer_id = -1;
    false
}

fn discard(p: Parser&, revision: i64, delay_ns: i64 = RETRY_NS) {
    retire(p.handle);
    // The document can have a newer revision by now.
    if p.document >= 0 {
        delay_parser(p.language,p.role,p.document,revision,delay_ns);
    } else { remember_failure(p.language,p.role,revision,delay_ns); }
    p.handle = 0;
    p.revision = -1;
    p.layer_id = -1;
    p.asked = Question { .. };
}

// Text revisions are unique within an editor session. Views retain
// lexical and local-variable checkpoints independently of the parser
// pool. Follow a short chain of transactions across skipped redraws,
// even if transactions for another document are interleaved.
const RECENT_EDITS = 128;
struct SourceEdit {
    before: i64, revision: i64, old_size: i64, size: i64, first: i64, tail: i64,
}
var recent_edits: SourceEdit[RECENT_EDITS] = [SourceEdit { .. }; RECENT_EDITS];
var edit_count: i64 = 0;

// Collect the edits between two revisions in order. Return false if some
// of them are not known.
fn edits_between(before: i64, revision: i64, size: i64, out: SourceEdit[>..]&) -> bool {
    if before < 0 || revision < 0 { return false; }
    let begin = out.len;
    var wanted = revision;
    var length = size;
    for i in min(edit_count,RECENT_EDITS) {
        let edit .= recent_edits[(edit_count-1-i)%RECENT_EDITS];
        if edit.revision != wanted { continue; }
        if edit.size != length { break; }
        out.push(edit);
        wanted = edit.before;
        length = edit.old_size;
        if wanted == before { reverse(out[begin..]); return true; }
    }
    out.pop_n(out.len-begin);
    false
}

fn unchanged_prefix(before: i64, revision: i64, old_size: i64, size: i64) -> i64 {
    var edits: SourceEdit[>..] = [];
    if !edits_between(before,revision,size,edits) || edits[0].old_size != old_size { return -1; }
    var keep = size;
    for &edit in edits { keep = min(keep,edit.first); }
    keep
}

fn record_edit(before: i64, revision: i64, old_size: i64, size: i64, first: i64, tail: i64) {
    recent_edits[edit_count%RECENT_EDITS] = SourceEdit { before,revision,old_size,size,first,tail };
    edit_count += 1;
}

// An editor transaction preserves every byte before the first edit
// and after the last edit. Across a burst, intersect those regions.
// The tree in the worker still belongs to p.revision until the next
// query actually sends the changed span and receives a reply.
fn advance_document(before: i64, revision: i64, old_size: i64, size: i64, first: i64, tail: i64) {
    if before < 0 || revision < 0 || revision == before ||
       first < 0 || tail < 0 || first+tail > min(old_size,size) { return; }
    record_edit(before,revision,old_size,size,first,tail);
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

// An idle worker reads at once, and only a broken one lets its socket fill up.
fn post(handle: i64, bytes: const u8[:]) -> bool {
    proc::send(handle,bytes,cancel_fd,if interactive { SEND_NS } else { REPLY_NS })
}

// A text to parse, which can be a part of a document: an injection layer with
// its ranges, or the whole. Queries about the same revision or the same layer
// reuse its tree.
struct Source {
    language: i64,
    text: const u8[:],
    revision: i64 = -1,
    base: i64 = 0,                  // where the text starts in the document
    ranges: const Span[:] = no_ranges, // what belongs to the text, or all of it
    layer: i64 = -1,                // identity of an immutable layer
    injected: bool = false,
}

enum Ask {
    Nodes { first: i64, past: i64 },        // around these bytes
    Branch { at: i64, siblings: i64 },      // the ancestors of a byte with their children
    Captures { kind: Kind, first: i64, past: i64 },
    Motions,                                // the question of the request, see tree_sitter/motions.goose
}

// The slot and the two numbers that stand for it in a request.
fn encode(ask: Ask) -> i64, i64, i64 {
    match ask {
        Nodes n => { return 0,n.first,n.past; },
        // The source limit keeps bit 31 of a position free.
        Branch b => { return 0,b.at,HIGH_BIT+min(MAX_SIBLINGS,b.siblings); },
        Captures c => { return slot(c.kind),c.first,c.past; },
        Motions => { return tsworker::MOTION_SLOT,0,0; },
    }
}

fn request(source: const Source&, ask: Ask, question: const u8[:] = "") -> bool {
    last_error.clear();
    if cancelled() || (patient && stopped) { return false; }
    let id,first,past = encode(ask);
    let text = source.text;
    if first < 0 || first > text.len || (past < HIGH_BIT && (past < first || past > text.len)) ||
       text.len > source_limit() || source.base > source_limit()-text.len { return false; }
    var key = 0;
    if keyed(source.revision,source.layer) {
        key = request_key([source.language,id,first,past,source.revision,source.layer,text.len],no_ranges,question);
        if recall(key) { return true; }
    }
    let index = parser_for(source.language,parser_role(source.revision,source.injected),source.revision);
    if index < 0 { return false; }
    let p .= parsers[index];
    if p.asked.since > 0 {
        if !settle(p) { return false; }
        if key != 0 && recall(key) { return true; }
    }
    let flag = 1 << id;
    if (p.unavailable & flag) != 0 { return false; }
    var delivery = delivery_to(p,source);
    // A new worker does not know the old text and has no queries yet.
    if p.handle > 0 && delivery.size > MAX_SENT {
        retire(p.handle);
        p.handle = 0;
        p.loaded = 0;
        delivery = Delivery { mode: Transfer.Whole, size: delivery.size };
    }
    var payload: u8[>..] = [];
    if question.len > 0 { payload.append(question); }
    else if id != 0 && (p.loaded & flag) == 0 {
        if !read_query(syntax::language_name(source.language),KINDS[id],payload) {
            p.unavailable |= flag;
            return false;
        }
    }
    let early = if delivery.mode == Transfer.Whole && shows_early(source) { visible } else { Early {} };
    var header: u8[>..] = [];
    for n in [if early.past > 0 { HIGH_BIT+id } else { id },first,past] { put_u32(header,n); }
    var rest: u8[>..] = [];
    var sent = text[..0];
    match delivery.mode {
        Kept => { for n in [KEEP_SOURCE,payload.len,0] { put_u32(header,n); } },
        Change => {
            let start = p.change.first;
            sent = text[start..text.len-p.change.tail];
            for n in [HIGH_BIT+sent.len,payload.len,0] { put_u32(header,n); }
            // Tree-sitter counts LF rows and byte columns. Both points before
            // the replacement are identical in the old and new snapshots.
            let row = hx::line_number(text,start,source.revision);
            let line = if hx::lines_indexed(text.len,source.revision) { hx::line_pos(text,row,source.revision) }
                       else { hx::line_start(text,start) };
            for n in [p.source_size,start,p.change.tail,row,start-line] { put_u32(header,n); }
        },
        Whole => {
            sent = text;
            for n in [text.len,payload.len] { put_u32(header,n); }
            if !put_ranges(header,rest,source) { return false; }
            if early.past > 0 { put_early_look(rest,source.language,early); }
        },
    }
    rest.append(payload);
    var ok = false;
    if p.handle == 0 {
        p.handle = start_worker(source.language,header,text,rest);
        ok = p.handle > 0;
    } else { ok = post(p.handle,header) && (sent.len == 0 || post(p.handle,sent)) && post(p.handle,rest); }
    if !ok {
        discard(p,source.revision);
        format(last_error,"Unable to parse ",syntax::language_name(source.language)," with Tree-sitter");
        return false;
    }
    // The worker holds this source from here on, also while the editor
    // no longer waits for the reply.
    if delivery.mode != Transfer.Kept {
        p.source_size = text.len;
        p.change = SourceChange {};
    }
    p.layer_id = source.layer;
    p.revision = if source.ranges.len == 0 { source.revision } else { -1 };
    p.asked = Question { key: key, slot: id, source: source.revision, since: clock_ns(), early: early, .. };
    let arrival = await_reply(p);
    if arrival == Arrival.Waiting { return false; }
    ok = finish(p,arrival);
    if ok && key != 0 { keep_reply(key); }
    ok
}

// Whether a frame needs colors long before the parser reaches the end.
fn shows_early(source: const Source&) -> bool {
    patient && !source.injected && source.ranges.len == 0 && visible.past > 0 &&
    source.text.len > max(EARLY_SIZE,2*visible.past)
}

fn put_early_look(out: u8[>..]&, language: i64, early: Early) {
    var queries: u8[>..] = [];
    let name = syntax::language_name(language);
    let _ = read_query(name,Kind.Highlights,queries);
    let split = queries.len;
    let _ = read_query(name,Kind.Locals,queries);
    for n in [early.from,early.first,early.past,split,queries.len-split] { put_u32(out,n); }
    out.append(queries);
}

// What a worker needs to know about the text: nothing if it has parsed it
// before, or the bytes between the unchanged ends.
enum Transfer { Kept, Change, Whole }
struct Delivery { mode: Transfer, size: i64 }

fn delivery_to(p: const Parser&, source: const Source&) -> Delivery {
    let size = source.text.len;
    // A single immutable injection layer can need highlights, locals,
    // rainbows, and indentation. The included ranges belong to the same
    // parsed tree throughout, even if the outer buffer has no revision.
    if p.handle > 0 && ((source.revision >= 0 && p.revision == source.revision && source.ranges.len == 0) ||
                        (source.layer >= 0 && p.layer_id == source.layer)) {
        return Delivery { mode: Transfer.Kept, size: 0 };
    }
    let change = p.change;
    if p.handle > 0 && p.role == DOCUMENT && p.revision >= 0 && source.revision >= 0 &&
       change.revision == source.revision && change.size == size && source.ranges.len == 0 && source.base == 0 {
        return Delivery { mode: Transfer.Change, size: size-change.tail-change.first };
    }
    Delivery { mode: Transfer.Whole, size: size+source.ranges.len*8 }
}

// Give embedded parsers absolute document offsets without transmitting
// any source outside this layer. tree-house gives each injection explicit
// ranges, even a single one, and the parser treats their ends differently
// from the end of a document.
fn put_ranges(header: u8[>..]&, rest: u8[>..]&, source: const Source&) -> bool {
    let whole = source.injected && source.ranges.len == 0;
    let count = if whole { 1 } else { source.ranges.len };
    put_u32(header,if source.injected { HIGH_BIT+count } else { count });
    if source.injected { put_u32(rest,source.base); }
    if whole { put_u32(rest,0); put_u32(rest,source.text.len); }
    var last = source.base;
    for span in source.ranges {
        if span.start < last || span.end < span.start || span.end > source.base+source.text.len { return false; }
        put_u32(rest,span.start-source.base);
        put_u32(rest,span.end-source.base);
        last = span.end;
    }
    true
}

