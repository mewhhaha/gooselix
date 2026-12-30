// helix-core/src/syntax.rs. Match the longest file type glob, then the
// extension, then the shebang. Later definitions win equal-priority ties.
namespace syntax;
import std;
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
        insert(by_name,lang.name,i);
        if lang.scope.len > 0 && lookup(by_name,lang.scope) < 0 { insert(by_name,lang.scope,i); }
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

fn shebang(text: const u8[:]) -> i64 {
    if !starts_with(text,"#!") { return -1; }
    let line,_,_ = split_once(text[2..],'\n');
    var p = 0;
    while p < line.len {
        while p < line.len && is_space(line[p]) { p += 1; }
        var start = p;
        while p < line.len && !is_space(line[p]) {
            if line[p] == '/' || line[p] == '\\' { start = p+1; }
            p += 1;
        }
        let exe = line[start..p];
        if exe.len == 0 || exe == "env" || exe[0] == '-' { continue; }
        var end = 0;
        while end < exe.len && !ascii::is_digit(exe[end]) && exe[end] != '.' { end += 1; }
        return lookup(by_shebang,exe[..end]);
    }
    return -1;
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
        let id = lookup(by_extension,path::extension(file));
        if id >= 0 { return id; }
    }
    return shebang(text);
}
