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

struct FileTypeGlob { pattern: glob::Pattern, full: bool, language: i64, length: i64 }
var file_types: FileTypeGlob[>..] = [];
var matcher = glob::Set {};
// Own the keys. A config reload can replace the source arena, and
// retaining slices into it would leave the previous index dangling.
struct Entry { start:i64, end:i64, id:i64, next:i64 }
root struct Index {
    heads: i64[1024] = [-1;1024],
    bytes: u8[>..] = [],
    entries: Entry[>..] = [],
}
var by_name = Index {};
var by_extension = Index {};
var by_shebang = Index {};
var indexed = -1;

fn reset(index: Index&) {
    index.entries.clear();
    index.bytes.clear();
    for &head in index.heads { head = -1; }
}

fn lookup(index: const Index&, word: const u8[:]) -> i64 {
    let bucket = (hash(word) & 1023) as i64;
    var n = index.heads[bucket];
    while n >= 0 {
        let entry = index.entries[n];
        if index.bytes[entry.start..entry.end] == word { return entry.id; }
        n = entry.next;
    }
    return -1;
}

fn insert(index: Index&, word: const u8[:], id: i64) {
    let bucket = (hash(word) & 1023) as i64;
    let start = index.bytes.len;
    index.bytes.append(word);
    index.entries.push(Entry { start:start,end:index.bytes.len,id:id,next:index.heads[bucket] });
    index.heads[bucket] = index.entries.len-1;
}

// FileType::deserialize prepends "*/" to relative glob patterns.
// globset's default '*' and '?' may consume path separators, so both
// the added prefix and the user-supplied pattern see the entire path.
fn compile_file_type(g: glob::Set&, pattern: const u8[:], id: i64) -> FileTypeGlob,bool {
    let relative = !starts_with(pattern,"/") && !starts_with(pattern,"*/");
    let length = pattern.len+(if relative { 2 } else { 0 });
    var actual: u8[>..] = [];
    if relative { actual.append("*/"); }
    actual.append(pattern);
    var full = true;
    // A literal filename or a simple suffix needs only the basename.
    let suffix = actual[min(2,actual.len)..];
    if starts_with(actual,"*/") && suffix.len > 0 {
        full = false;
        for c,i in suffix {
            if (i > 0 && c == '*') || c == '?' || c == '[' || c == '{' || c == '}' ||
                    c == '/' || c == '\\' { full = true; break; }
        }
    }
    let code,ok = glob::compile_set(g,if full { actual } else { suffix },glob::Mode.Language);
    return FileTypeGlob { pattern:code, full:full, language:id, length:length },ok;
}

fn index_glob(pattern: const u8[:], id: i64) {
    if pattern.len == 0 { return; }
    let entry,ok = compile_file_type(matcher,pattern,id);
    if ok { file_types.push(entry); }
}

fn file_type_matches(g: glob::Set&, entry: FileTypeGlob, name: const u8[:], file: const u8[:]) -> bool {
    if !entry.full && file.len == name.len { return false; }
    return glob::matches(g,entry.pattern,if entry.full { name } else { file });
}

fn index_languages() {
    if generation == indexed { return; }
    reset(by_name);
    reset(by_extension);
    reset(by_shebang);
    file_types.clear();
    glob::restore(matcher,glob::Mark { code:0,intervals:0,bytes:0 });
    for n in language_count() {
        let i = if profiles.order.len == 0 { n } else { profiles.order[n] };
        let lang = language(i);
        if lookup(by_name,lang.name) < 0 { insert(by_name,lang.name,i); }
        for word in split(lang.extensions,'\n') {
            if word.len > 0 { insert(by_extension,word,i); }
        }
        for word in split(lang.shebangs,'\n') {
            if word.len > 0 { insert(by_shebang,word,i); }
        }
        for pattern in split(lang.globs,'\n') { index_glob(pattern,i); }
    }
    indexed = generation;
}

fn language_id(name: const u8[:]) -> i64 {
    if name.len == 0 { return -1; }
    index_languages();
    return lookup(by_name,name);
}

fn language_name(id: i64) -> const u8[:] {
    return if id < 0 { "text" } else { language(id).name };
}

// A scope such as "source.rust" does not name a language in :lang,
// a Markdown fence or an injection. The loader exposes a separate lookup.
fn language_for_scope(scope: const u8[:]) -> i64 {
    for n in language_count() {
        let id = if profiles.order.len == 0 { n } else { profiles.order[n] };
        if language(id).scope == scope { return id; }
    }
    return -1;
}

var shebang_regex = hxre::Program {};

// An explicit but unregistered interpreter suppresses a fallback
// injection.language property. Keep that case distinct from no match.
fn shebang_marker(text: const u8[:]) -> i64,bool {
    if !starts_with(text,"#!") { return -1,false; }
    if shebang_regex.ops.len == 0 {
        // helix_core::syntax::Loader::language_for_shebang. The env
        // option list only applies after a directory separator.
        let pattern = "\\A#!\\s*(?:\\S*[/\\\\](?:env\\s+(?:\\-\\S+\\s+)*)?)?([^\\s\\.\\d]+)";
        var err: u8[>..] = [];
        if !hxre::compile(shebang_regex,pattern,false,false,err) { return -1,false; }
    }
    var machine = hxre::Machine {};
    let hit = hxre::find_match(shebang_regex,machine,text,0,text.len,true);
    if hit.start < 0 { return -1,false; }
    hxre::capture_slots(machine,hit.trail,shebang_regex.groups.len);
    index_languages();
    return lookup(by_shebang,text[machine.slots[2]..machine.slots[3]]),true;
}

// Path::extension skips trailing separators and current-directory
// components. File type globs above it use the original path bytes.
fn filename_extension(name: const u8[:]) -> const u8[:] {
    var end = name.len;
    while end > 0 {
        if name[end-1] == '/' { end -= 1; }
        else if end >= 2 && name[end-1] == '.' && name[end-2] == '/' { end -= 2; }
        else { break; }
    }
    return path::extension(name[..end]);
}

fn detect(name: const u8[:], text: const u8[:]) -> i64 {
    if name.len == 0 && !starts_with(text,"#!") { return -1; }
    index_languages();
    let file = path::basename(name);
    var found = -1;
    var longest = -1;
    if file.len > 0 {
        for entry in file_types {
            if entry.length >= longest && file_type_matches(matcher,entry,name,file) {
                longest = entry.length;
                found = entry.language;
            }
        }
        if found >= 0 { return found; }
    }
    let id = lookup(by_extension,filename_extension(name));
    if id >= 0 { return id; }
    let interpreter,_ = shebang_marker(text);
    return interpreter;
}
