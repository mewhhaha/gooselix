// gix-attributes 0.33 and the attribute stack of gix-worktree 0.54. Only
// the names that filters and diffs ask for are kept. See LICENSE-gitoxide.
namespace git;

import std;
import git.config;
import git.files;
import git.glob;
import git.ignore;
import git.mapping;
import git.store;
import platform.linux;
import stdx.path;

// The names that the editor needs come first in the table.
let SELECTED = 7;
let ATTR_CRLF = 0;
let ATTR_IDENT = 1;
let ATTR_FILTER = 2;
let ATTR_EOL = 3;
let ATTR_TEXT = 4;
let ATTR_ENCODING = 5;
let ATTR_DIFF = 6;

enum State { Unspecified, Set, Unset, Value }

// The value of a macro stays in words, that of a pattern in text.
struct Assignment { name: i64, state: State, macro: bool = false, start: i64 = 0, end: i64 = 0 }

struct AttributePattern { glob: Glob, first: i64, count: i64 }

struct Macro { first: i64 = 0, count: i64 = 0 }

// A name and the assignments it expands to if it is a macro. A new
// definition is not in use at once: see refresh_macros.
struct AttributeName { start: i64, end: i64, next: i64, known: bool = false, defined: Macro = Macro {}, used: Macro = Macro {}, filled: i64 = 0 }

let NAME_BUCKETS = 1024;

root struct AttributeStack {
    text: u8[>..] = [],
    patterns: AttributePattern[>..] = [],
    assignments: Assignment[>..] = [],
    lists: PatternList[>..] = [],
    // Lengths of the current directory and its parents.
    levels: i64[>..] = [],
    dir: u8[>..] = [],
    data: u8[>..] = [],
    // Names, macros and their values stay valid when a directory ends.
    names: AttributeName[>..] = [],
    words: u8[>..] = [],
    buckets: i64[NAME_BUCKETS] = [-1;NAME_BUCKETS],
    macros: Assignment[>..] = [],
    // The names in valid lines, and how many there were at the last refresh.
    known: i64 = 0,
    refreshed: i64 = 0,
    pending: Assignment[>..] = [],
    generation: i64 = 0,
    result: Assignment[SELECTED] = [Assignment { name: 0, state: State.Unspecified };SELECTED],
    common: u8[>..] = [],
    fold: bool = false,
}

fn attribute_name(s: AttributeStack&, text: const u8[:]) -> i64 {
    let slot = (hash(text)%NAME_BUCKETS) as i64;
    var id = s.buckets[slot];
    while id >= 0 {
        let n = s.names[id];
        if s.words[n.start..n.end] == text { return id; }
        id = n.next;
    }
    let start = s.words.len;
    s.words.append(text);
    s.names.push(AttributeName { start: start, end: s.words.len, next: s.buckets[slot] });
    s.buckets[slot] = s.names.len-1;
    return s.names.len-1;
}

fn valid_attribute(name: const u8[:]) -> bool {
    if name.len > 0 && name[0] == '-' { return false; }
    for c in name { if !config_name_byte(c) && c != '.' && c != '_' { return false; } }
    true
}

// Undo the C quoting of a pattern. Return the end of the quoted part.
fn unquote_c(line: const u8[:], out: u8[>..]&) -> i64 {
    var i = 1;
    if line.len < 2 { return -1; }
    while i < line.len {
        let c = line[i];
        i++;
        if c == '"' { return i; }
        if c != '\\' { out.push(c); continue; }
        if i == line.len { return -1; }
        let e = line[i];
        i++;
        if e == 'n' { out.push('\n'); }
        else if e == 'r' { out.push('\r'); }
        else if e == 't' { out.push('\t'); }
        else if e == 'a' { out.push(7); }
        else if e == 'b' { out.push(8); }
        else if e == 'v' { out.push(11); }
        else if e == 'f' { out.push(12); }
        else if e == '"' || e == '\\' { out.push(e); }
        else if e >= '0' && e <= '3' {
            if i+2 > line.len { return -1; }
            var value = (e as i64)-'0';
            for d in line[i..i+2] {
                if d < '0' || d > '7' { return -1; }
                value = value*8 + (d-'0');
            }
            out.push(value as u8);
            i += 2;
        } else { return -1; }
    }
    i
}

fn learn_name(s: AttributeStack&, id: i64) {
    if !s.names[id].known { s.known++; }
    s.names[id].known = true;
}

// Parse the assignments after a pattern. One invalid name drops the line.
fn parse_assignments(s: AttributeStack&, text: const u8[:], macro: bool,
                     out: Assignment[>..]&, words: u8[>..]&) -> bool {
    let first = out.len;
    var at = 0;
    while at < text.len {
        // bstr::fields separates words at any Unicode whitespace.
        let blank = whitespace_length(text[at..]);
        if blank > 0 { at += blank; continue; }
        let start = at;
        while at < text.len && whitespace_length(text[at..]) == 0 { at++; }
        var word = text[start..at];
        let equal = index(word, '=');
        var name = if equal < 0 { word } else { word[..equal] };
        var state = if equal < 0 { State.Set } else { State.Value };
        if starts_with(name, "-") { state = State.Unset; name = name[1..]; }
        else if starts_with(name, "!") { state = State.Unspecified; name = name[1..]; }
        if !valid_attribute(name) { return false; }
        var a = Assignment { name: attribute_name(s, name), state: state, macro: macro };
        if state == State.Value {
            a.start = words.len;
            words.append(word[equal+1..]);
            a.end = words.len;
        }
        out.push(a);
    }
    for a in out[first..] { learn_name(s, a.name); }
    true
}

// White_Space code points of Unicode in UTF-8.
fn whitespace_length(text: const u8[:]) -> i64 {
    let c = text[0];
    if c == ' ' || (c >= 9 && c <= 13) { return 1; }
    if c < 0x80 { return 0; }
    if starts_with(text, "\xc2\x85") || starts_with(text, "\xc2\xa0") { return 2; }
    if text.len < 3 { return 0; }
    let three = text[..3];
    if three == "\xe1\x9a\x80" || three == "\xe2\x81\x9f" || three == "\xe3\x80\x80" { return 3; }
    let d = text[2];
    if c == 0xe2 && text[1] == 0x80 && (d <= 0x8a || d == 0xa8 || d == 0xa9 || d == 0xaf) { return 3; }
    0
}

fn attribute_room(s: AttributeStack&, bytes: i64) -> bool {
    let limit = unix::document_limit();
    return s.text.len+bytes <= limit && s.words.len+bytes*2 <= limit && s.names.len*96+bytes*96 <= limit &&
           s.assignments.len*48+bytes*48 <= limit && s.macros.len*48+bytes*48 <= limit;
}

fn add_attribute_patterns(s: AttributeStack&, text: const u8[:], dir: const u8[:], macros: bool) -> bool {
    if !attribute_room(s, text.len+dir.len+1) { return false; }
    let start = s.text.len;
    s.text.append(dir);
    if dir.len > 0 { s.text.push('/'); }
    s.lists.push(PatternList { text: start, base: s.text.len, globs: s.patterns.len });
    var unquoted: u8[>..] = [];
    var at = bom_length(text);
    while at < text.len {
        var line = next_line(text, at);
        var i = 0;
        while i < line.len && (line[i] == ' ' || line[i] == '\t' || line[i] == '\r') { i++; }
        // Only blanks leave the line alone and it then has an empty pattern.
        if i == line.len || line[i] == '#' { continue; }
        line = line[i..];
        unquoted.clear();
        var end = 0;
        if line[0] == '"' {
            end = unquote_c(line, unquoted);
            if end < 0 { continue; }
        } else {
            while end < line.len && line[end] != ' ' && line[end] != '\t' && line[end] != '\r' { end++; }
            unquoted.append(line[..end]);
        }
        if starts_with(unquoted, "[attr]") {
            if valid_attribute(unquoted[6..]) { add_macro(s, unquoted[6..], line[end..], macros); }
            continue;
        }
        let g, ok = parse_glob(unquoted);
        if !ok || g.negative { continue; }
        let first = s.assignments.len;
        if !parse_assignments(s, line[end..], false, s.assignments, s.text) {
            s.assignments.pop_n(s.assignments.len-first);
            continue;
        }
        s.patterns.push(AttributePattern { glob: add_glob(s.text, g, unquoted), first: first, count: s.assignments.len-first });
    }
    true
}

// The latest definition of a macro applies to every file. Directories
// below the root cannot define one.
fn add_macro(s: AttributeStack&, name: const u8[:], text: const u8[:], allowed: bool) {
    if !allowed { return; }
    let first = s.macros.len;
    if !parse_assignments(s, text, true, s.macros, s.words) { s.macros.pop_n(s.macros.len-first); return; }
    let id = attribute_name(s, name);
    learn_name(s, id);
    s.names[id].defined = Macro { first: first, count: s.macros.len-first };
}

// Like gix, notice new definitions of macros only together with a name
// that no file had before, and never one without assignments.
fn refresh_macros(s: AttributeStack&) {
    if s.known == s.refreshed { return; }
    s.refreshed = s.known;
    for i in s.names.len {
        let name .= s.names[i];
        if name.defined.count > 0 { name.used = name.defined; }
    }
}

fn load_attribute_file(s: AttributeStack&, file: const u8[:]) -> bool {
    s.data.clear();
    let status = read_all(file, s.data);
    return missing_file(status) || (status == 0 && add_attribute_patterns(s, s.data, "", true));
}

// Load the patterns outside the worktree. info/attributes comes later
// because the root directory may override only its macros.
fn open_attributes(s: AttributeStack&, c: const Config&, common_dir: const u8[:]) -> bool {
    s.text.clear();
    s.patterns.clear();
    s.assignments.clear();
    s.lists.clear();
    s.levels.clear();
    s.dir.clear();
    s.names.clear();
    s.words.clear();
    s.macros.clear();
    s.known = 0;
    s.refreshed = 0;
    s.common.clear();
    s.common.append(common_dir);
    for i in NAME_BUCKETS { s.buckets[i] = -1; }
    for name in ["crlf", "ident", "filter", "eol", "text", "working-tree-encoding", "diff"] { let _ = attribute_name(s, name); }
    s.fold = config_flag(c, "core.ignoreCase", false);
    if !add_attribute_patterns(s, "[attr]binary -diff -merge -text", "", true) { return false; }
    var file: u8[>..] = [];
    if !env("GIT_ATTR_NOSYSTEM", file) && !load_attribute_file(s, "/etc/gitattributes") { return false; }
    file.clear();
    let configured, ok = config_path(c, "core.attributesFile", file);
    if !ok { return false; }
    return !(configured || xdg_file("attributes", file)) || load_attribute_file(s, file);
}

fn push_attribute_directory(s: AttributeStack&, repo: Repo&, map: const BlobMap&, dir: const u8[:]) -> bool {
    let root = s.levels.len == 0;
    s.dir.clear();
    s.dir.append(dir);
    var file: u8[>..] = [];
    if repo.has_work_dir { file.append(repo.work_dir); }
    file.push('/');
    let start = file.len;
    path::join(dir, ".gitattributes", file);
    s.data.clear();
    // Git never follows a link here. The index has the file of a bare
    // repository and of a worktree without a copy.
    let status = if repo.has_work_dir { read_all(file, s.data, false) } else { ENOENT };
    if status != 0 {
        if !missing_file(status) { return false; }
        s.data.clear();
        let mapped = find_blob(map, file[start..]);
        if mapped >= 0 && !read_mapped(repo, map, mapped, s.data) { return false; }
    }
    if !add_attribute_patterns(s, s.data, dir, root) { return false; }
    file.clear();
    path::join(s.common, "info/attributes", file);
    if root && !load_attribute_file(s, file) { return false; }
    // Only now, so that the next attempt fails as well if this one did.
    s.levels.push(dir.len);
    true
}

fn pop_attribute_directory(s: AttributeStack&) {
    let list = s.lists[s.lists.len-1];
    if list.globs < s.patterns.len {
        s.assignments.pop_n(s.assignments.len-s.patterns[list.globs].first);
        s.patterns.pop_n(s.patterns.len-list.globs);
    }
    s.text.pop_n(s.text.len-list.text);
    s.lists.pop_n(1);
    s.levels.pop_n(1);
}

fn enter_attributes(s: AttributeStack&, repo: Repo&, map: const BlobMap&, dir: const u8[:]) -> bool {
    if s.levels.len == 0 && !push_attribute_directory(s, repo, map, "") { return false; }
    while s.levels.len > 1 && !path::in_tree(dir, s.dir[..s.levels[s.levels.len-1]]) { pop_attribute_directory(s); }
    var at = s.levels[s.levels.len-1];
    while at < dir.len {
        at++;
        let start = at;
        while at < dir.len && dir[at] != '/' { at++; }
        // As in gix, a path of a damaged index does not lead out.
        if dir[start..at] == ".." || !push_attribute_directory(s, repo, map, dir[..at]) { return false; }
    }
    true
}

// Assign the names of one pattern that no earlier pattern decided. Later
// assignments of a line win. A macro expands only when it is set.
fn fill_attributes(s: AttributeStack&, p: AttributePattern) {
    s.pending.clear();
    s.pending.append(s.assignments[p.first..p.first+p.count]);
    while s.pending.len > 0 {
        let a = s.pending[s.pending.len-1];
        s.pending.pop_n(1);
        let name .= s.names[a.name];
        if name.filled == s.generation { continue; }
        name.filled = s.generation;
        if a.name < SELECTED { s.result[a.name] = a; }
        if a.state == State.Set { s.pending.append(s.macros[name.used.first..name.used.first+name.used.count]); }
    }
}

// Find the selected attributes of a path relative to the worktree. They
// stay in result until the next call.
fn find_attributes(s: AttributeStack&, repo: Repo&, map: const BlobMap&, file: const u8[:], directory: bool = false) -> bool {
    let name = path::last_separator(file, '/')+1;
    if !enter_attributes(s, repo, map, file[..max(0, name-1)]) { return false; }
    refresh_macros(s);
    s.generation++;
    for i in SELECTED { s.result[i] = Assignment { name: i, state: State.Unspecified }; }
    var end = s.patterns.len;
    for n in s.lists.len {
        let list = s.lists[s.lists.len-1-n];
        let base = list.base-list.text;
        let last = end;
        end = list.globs;
        if file.len < base || !same_name(s.text[list.text..list.base], file[..base], s.fold) { continue; }
        let rest = file[base..];
        for k in last-list.globs {
            let p = s.patterns[last-1-k];
            if glob_matches(p.glob, s.text[p.glob.start..p.glob.end], rest, name-base, directory, s.fold) { fill_attributes(s, p); }
        }
    }
    true
}

fn attribute_state(s: const AttributeStack&, name: i64) -> State { s.result[name].state }

fn attribute_value(s: const AttributeStack&, name: i64) -> const u8[:] {
    let a = s.result[name];
    if a.state != State.Value { return ""; }
    return if a.macro { s.words[a.start..a.end] } else { s.text[a.start..a.end] };
}
