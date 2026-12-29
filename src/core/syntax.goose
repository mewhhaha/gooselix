// Language lookup from helix-core/src/syntax.rs. The compiled language table
// is generated from the same languages.toml used by the loader.
namespace syntax;
import std;
import core.syntax.config;
import stdx.path;

fn language_id(name: const u8[:]) -> i64 {
    for lang,i in LANGUAGES {
        if lang.name == name || lang.scope == name { return i; }
    }
    return -1;
}

fn language_name(id: i64) -> const u8[:] {
    return if id < 0 { "text" } else { LANGUAGES[id].name };
}

fn glob_matches(pattern: const u8[:], value: const u8[:]) -> bool {
    var star = -1;
    var last = 0;
    var p = 0;
    var i = 0;
    while i < value.len {
        if p < pattern.len && pattern[p] == '*' {
            star = p;
            last = i;
            p += 1;
        } else if p < pattern.len && (pattern[p] == '?' || value[i] == pattern[p]) {
            p += 1;
            i += 1;
        } else if star != -1 {
            p = star+1;
            last += 1;
            i = last;
        } else { return false; }
    }
    while p < pattern.len && pattern[p] == '*' { p += 1; }
    return p == pattern.len;
}

fn member(lines: const u8[:], word: const u8[:]) -> bool {
    if word.len == 0 { return false; }
    var start = 0;
    for i in lines.len+1 {
        if i == lines.len || lines[i] == '\n' {
            if lines[start..i] == word { return true; }
            start = i+1;
        }
    }
    return false;
}

fn detect(name: const u8[:], text: const u8[:]) -> i64 {
    let file = path::basename(name);
    let ext = path::extension(file);
    var found = -1;
    var longest = -1;
    if file.len > 0 {
        for lang,i in LANGUAGES {
            if member(lang.extensions,file) { return i; }
            if found == -1 && member(lang.extensions,ext) { found = i; }
            if lang.globs.len == 0 { continue; }
            for pattern in split(lang.globs,'\n') {
                if pattern.len > longest && (glob_matches(pattern,file) || glob_matches(pattern,name)) {
                    longest = pattern.len;
                    found = i;
                }
            }
        }
    }
    if found < 0 && starts_with(text,"#!") {
        let line,_,_ = split_once(text[2..],'\n');
        for part in split(trim(line),' ') {
            let exe = path::basename(part);
            if exe.len == 0 || exe == "env" || exe[0] == '-' { continue; }
            var end = exe.len;
            while end > 0 && (ascii::is_digit(exe[end-1]) || exe[end-1] == '.') { end -= 1; }
            for lang,i in LANGUAGES {
                if member(lang.shebangs,exe) || member(lang.shebangs,exe[..end]) { return i; }
            }
            break;
        }
    }
    return found;
}
