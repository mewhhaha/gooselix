// helix-core/src/syntax.rs. Match the longest file type glob, then the
// extension, then the shebang. Later definitions win equal-priority ties.
namespace syntax;
import std;
import core.search.compiler;
import core.search.matcher;
import core.syntax.config;
import core.syntax.languages;
import loader.glob;
import stdx.path;
import stdx.token_list;

struct FileTypeGlob {
    pattern: glob::Pattern,
    full: bool,
    language: i64,
    length: i64,
    next: i64 = -1,
}
// File globs have one of three kinds of required literals. Index
// suffixes by their final two bytes and other literals by a pair that
// must occur somewhere in the path. Only patterns with no such pair
// need checking for every path. Collisions just add candidates.
root struct FileTypes {
    globs: FileTypeGlob[>..] = [],
    suffixes: i64[512] = [-1; 512],
    fragments: i64[512] = [-1; 512],
    unindexed: i64 = -1,
    visited: i64[512] = [0; 512],   // by the latest search
    searches: i64 = 0,
}
var file_types = FileTypes {};
var matcher = glob::Set {};     // for all of them
// Own the keys. A config reload can replace the source arena, and
// retaining slices into it would leave the previous index dangling.
struct Entry { start: i64, end: i64, id: i64, next: i64 }
root struct Index {
    generation: i64 = -1,
    heads: i64[1024] = [0;1024], // one more than the place in entries
    bytes: u8[>..] = [],
    entries: Entry[>..] = [],
}
var by_name = Index {};
var by_extension = Index {};
var by_shebang = Index {};

// Clears an index that was made for other language settings.
fn outdated(index: Index&) -> bool {
    if index.generation == generation { return false; }
    index.generation = generation;
    index.entries.clear();
    index.bytes.clear();
    for &head in index.heads { head = 0; }
    true
}

fn lookup(index: const Index&, word: const u8[:]) -> i64 {
    let bucket = (hash(word) & 1023) as i64;
    var n = index.heads[bucket];
    while n > 0 {
        let entry = index.entries[n-1];
        if index.bytes[entry.start..entry.end] == word { return entry.id; }
        n = entry.next;
    }
    -1
}

fn insert(index: Index&, word: const u8[:], id: i64) {
    let bucket = (hash(word) & 1023) as i64;
    let start = index.bytes.len;
    index.bytes.append(word);
    index.entries.push(Entry { start: start, end: index.bytes.len, id: id, next: index.heads[bucket] });
    index.heads[bucket] = index.entries.len;
}

fn insert_all(index: Index&, words: const u8[:], id: i64) {
    var at = 0;
    while at < words.len { insert(index, token_list::next(words, at), id); }
}

// FileType::deserialize prepends "*/" to relative glob patterns.
// globset's default '*' and '?' may consume path separators, so both
// the added prefix and the user-supplied pattern see the entire path.
fn compile_file_type(g: glob::Set&, pattern: const u8[:], id: i64) -> FileTypeGlob, bool {
    let relative = !starts_with(pattern, "/") && !starts_with(pattern, "*/");
    let length = pattern.len+(if relative { 2 } else { 0 });
    var actual: u8[>..] = [];
    if relative { actual.append("*/"); }
    actual.append(pattern);
    var full = true;
    // A literal filename or a simple suffix needs only the basename.
    let suffix = actual[min(2, actual.len)..];
    if starts_with(actual, "*/") && suffix.len > 0 {
        full = false;
        for c, i in suffix {
            if (i > 0 && c == '*') || c == '?' || c == '[' || c == '{' || c == '}' ||
                    c == '/' || c == '\\' { full = true; break; }
        }
    }
    let code, ok = glob::compile_set(g, if full { actual } else { suffix }, glob::Mode.Default);
    return FileTypeGlob { pattern: code, full: full, language: id, length: length, .. }, ok;
}

fn pair_hash(a: u8, b: u8) -> i64 { ((a as i64)*131 ^ b) & 511 }

fn index_glob(pattern: const u8[:], id: i64) {
    var entry, ok = compile_file_type(matcher, pattern, id);
    if !ok { return; }
    let literal, suffix = glob::required_literal(matcher, entry.pattern);
    let index = file_types.globs.len;
    if literal.len < 2 {
        entry.next = file_types.unindexed;
        file_types.unindexed = index;
    } else {
        let n = pair_hash(literal[literal.len-2], literal[literal.len-1]);
        if suffix {
            entry.next = file_types.suffixes[n];
            file_types.suffixes[n] = index;
        } else {
            entry.next = file_types.fragments[n];
            file_types.fragments[n] = index;
        }
    }
    file_types.globs.push(entry);
}

fn file_type_matches(g: glob::Set&, entry: FileTypeGlob, name: const u8[:], file: const u8[:]) -> bool {
    if !entry.full && file.len == name.len { return false; }
    glob::matches(g, entry.pattern, if entry.full { name } else { file })
}

// Each index is built when it is first needed.
fn index_names() {
    if !outdated(by_name) { return; }
    for n in language_count() {
        let id = configured_id(n);
        let name = language(id).name;
        if lookup(by_name, name) < 0 { insert(by_name, name, id); }
    }
}

fn index_shebangs() {
    if !outdated(by_shebang) { return; }
    for n in language_count() {
        let id = configured_id(n);
        insert_all(by_shebang, language(id).shebangs, id);
    }
}

fn index_file_types() {
    if !outdated(by_extension) { return; }
    file_types.globs.clear();
    for &head in file_types.suffixes { head = -1; }
    for &head in file_types.fragments { head = -1; }
    file_types.unindexed = -1;
    glob::restore(matcher, glob::Mark { code: 0, intervals: 0, bytes: 0 });
    for n in language_count() {
        let id = configured_id(n);
        let lang = language(id);
        insert_all(by_extension, lang.extensions, id);
        var at = 0;
        while at < lang.globs.len { index_glob(token_list::next(lang.globs, at), id); }
    }
}

fn language_id(name: const u8[:]) -> i64 {
    if name.len == 0 { return -1; }
    index_names();
    lookup(by_name, name)
}

fn language_name(id: i64) -> const u8[:] {
    if id < 0 { "text" } else { language(id).name }
}

// A scope such as "source.rust" does not name a language in :lang,
// a Markdown fence or an injection. The loader exposes a separate lookup.
fn language_for_scope(scope: const u8[:]) -> i64 {
    for n in language_count() {
        let id = configured_id(n);
        if language(id).scope == scope { return id; }
    }
    -1
}

var shebang_regex = hxre::Program {};

// An explicit but unregistered interpreter suppresses a fallback
// injection.language property. Keep that case distinct from no match.
fn shebang_marker(text: const u8[:]) -> i64, bool {
    if !starts_with(text, "#!") { return -1, false; }
    if shebang_regex.ops.len == 0 {
        // helix_core::syntax::Loader::language_for_shebang. The env
        // option list only applies after a directory separator.
        let pattern = "\\A#!\\s*(?:\\S*[/\\\\](?:env\\s+(?:\\-\\S+\\s+)*)?)?([^\\s\\.\\d]+)";
        var err: u8[>..] = [];
        if !hxre::compile(shebang_regex, pattern, false, false, err) { return -1, false; }
    }
    var machine = hxre::Machine {};
    let hit = hxre::find_match(shebang_regex, machine, text, 0, text.len, true);
    if hit.start < 0 { return -1, false; }
    hxre::capture_slots(machine, hit.trail, shebang_regex.groups.len);
    index_shebangs();
    return lookup(by_shebang, text[machine.slots[2]..machine.slots[3]]), true;
}

// Path::extension skips trailing separators and current-directory
// components. File type globs above it use the original path bytes.
fn filename_extension(name: const u8[:]) -> const u8[:], bool {
    var end = name.len;
    while end > 0 {
        if name[end-1] == '/' { end -= 1; }
        else if end >= 2 && name[end-1] == '.' && name[end-2] == '/' { end -= 2; }
        else { break; }
    }
    // An extension of "" matches "file." but not "file", "." or "..".
    let file = path::basename(name[..end]);
    let dot = path::last_separator(file, '.');
    if dot < 1 || file == ".." { return "", false; }
    return file[dot+1..], true;
}

// GlobSet reports matches in definition order. max_by_key takes
// the last of the longest matches, independently of our bucket order.
fn match_candidates(first: i64, best: i64&, name: const u8[:], file: const u8[:]) {
    var n = first;
    while n >= 0 {
        let size = file_types.globs[n].length;
        let prior = if best < 0 { -1 } else { file_types.globs[best].length };
        if (size > prior || (size == prior && n > best)) &&
                file_type_matches(matcher, file_types.globs[n], name, file) { best = n; }
        n = file_types.globs[n].next;
    }
}

fn detect(name: const u8[:], text: const u8[:]) -> i64 {
    if name.len == 0 && !starts_with(text, "#!") { return -1; }
    index_file_types();
    let file = path::basename(name);
    var found = -1;
    match_candidates(file_types.unindexed, found, name, file);
    if name.len >= 2 {
        let tail = pair_hash(name[name.len-2], name[name.len-1]);
        match_candidates(file_types.suffixes[tail], found, name, file);
        file_types.searches += 1;
        for i in 1..name.len {
            let n = pair_hash(name[i-1], name[i]);
            if file_types.fragments[n] >= 0 && file_types.visited[n] != file_types.searches {
                file_types.visited[n] = file_types.searches;
                match_candidates(file_types.fragments[n], found, name, file);
            }
        }
    }
    if found >= 0 { return file_types.globs[found].language; }
    let ext, present = filename_extension(name);
    if present {
        let id = lookup(by_extension, ext);
        if id >= 0 { return id; }
    }
    let interpreter, _ = shebang_marker(text);
    interpreter
}
