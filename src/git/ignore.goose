// gix-ignore 0.21 and the exclude stack of gix-worktree 0.54. Patterns
// come from core.excludesFile, info/exclude and the .gitignore files on
// the way to a path. See LICENSE-gitoxide.
namespace git;

import std;
import git.config;
import git.files;
import git.glob;
import git.mapping;
import git.store;
import platform.linux;
import stdx.path;

// Patterns of one file. The text starts with the directory they are
// relative to, which ends in a slash unless it is the root.
struct PatternList { text: i64, base: i64, globs: i64 }

// The pattern that decided over a directory applies to its content.
struct IgnoreLevel { length: i64, matched: i64 }

root struct IgnoreStack {
    text: u8[>..] = [],
    globs: Glob[>..] = [],
    lists: PatternList[>..] = [],
    levels: IgnoreLevel[>..] = [],
    dir: u8[>..] = [],
    data: u8[>..] = [],
    globals: i64 = 0,
    fold: bool = false,
    precious: bool = false,
}

fn trim_ignore_line(line: const u8[:]) -> const u8[:] {
    var end = line.len;
    var spaces = -1;
    var i = 0;
    while i < line.len {
        if line[i] == ' ' { if spaces < 0 { spaces = i; } i++; continue; }
        spaces = -1;
        if line[i] == '\\' {
            i++;
            if i == line.len { return line; }
        }
        i++;
    }
    if spaces >= 0 { end = spaces; }
    line[..end]
}

fn add_glob(text: u8[>..]&, g: Glob, line: const u8[:]) -> Glob {
    var result = g;
    result.start = text.len;
    text.append(line[g.start..g.end]);
    result.end = text.len;
    result
}

fn add_ignore_patterns(s: IgnoreStack&, text: const u8[:], dir: const u8[:]) -> bool {
    let limit = unix::document_limit();
    if s.text.len + dir.len + 1 + text.len > limit { return false; }
    let start = s.text.len;
    s.text.append(dir);
    if dir.len > 0 { s.text.push('/'); }
    s.lists.push(PatternList { text: start, base: s.text.len, globs: s.globs.len });
    var at = bom_length(text);
    while at < text.len {
        let source = next_line(text, at);
        if source.len == 0 || source[0] == '#' { continue; }
        var line = source;
        let precious = s.precious && line[0] == '$';
        if precious { line = line[1..]; }
        else if line.len > 1 && line[1] == '$' {
            if line[0] == '!' { continue; }
            if line[0] == '\\' { line = line[1..]; }
        }
        line = trim_ignore_line(line);
        let g, ok = parse_glob(line, !precious);
        if !ok { continue; }
        if (s.globs.len+1)*64 > limit { return false; }
        s.globs.push(add_glob(s.text, g, line));
    }
    true
}

fn load_ignore_file(s: IgnoreStack&, file: const u8[:]) -> bool {
    s.data.clear();
    let status = read_all(file, s.data);
    return missing_file(status) || (status == 0 && add_ignore_patterns(s, s.data, ""));
}

// Load the patterns that apply to the whole worktree.
fn open_ignores(s: IgnoreStack&, c: const Config&, common_dir: const u8[:]) -> bool {
    s.text.clear();
    s.globs.clear();
    s.lists.clear();
    s.levels.clear();
    s.dir.clear();
    s.fold = config_flag(c, "core.ignoreCase", false);
    s.precious = config_flag(c, "gitoxide.parsePrecious", false);
    var file: u8[>..] = [];
    let configured, ok = config_path(c, "core.excludesFile", file);
    if !ok { return false; }
    if (configured || xdg_file("ignore", file)) && !load_ignore_file(s, file) { return false; }
    file.clear();
    path::join(common_dir, "info/exclude", file);
    if !load_ignore_file(s, file) { return false; }
    s.globals = s.lists.len;
    true
}

fn list_globs(s: IgnoreStack&, list: i64) -> i64 {
    return if list+1 < s.lists.len { s.lists[list+1].globs } else { s.globs.len };
}

// Newer lists and later patterns come first.
fn find_ignore(s: IgnoreStack&, file: const u8[:], directory: bool) -> i64 {
    let name = path::last_separator(file, '/')+1;
    for n in s.lists.len {
        let id = s.lists.len-1-n;
        let list = s.lists[id];
        let base = list.base-list.text;
        if file.len < base || !same_name(s.text[list.text..list.base], file[..base], s.fold) { continue; }
        let rest = file[base..];
        let end = list_globs(s, id);
        for k in end-list.globs {
            let at = end-1-k;
            let g = s.globs[at];
            if glob_matches(g, s.text[g.start..g.end], rest, max(0, name-base), directory, s.fold) { return at; }
        }
    }
    -1
}

fn push_ignore_directory(s: IgnoreStack&, repo: Repo&, map: const BlobMap&, dir: const u8[:]) -> bool {
    let matched = find_ignore(s, dir, true);
    s.dir.clear();
    s.dir.append(dir);
    var file: u8[>..] = [];
    file.append(repo.work_dir);
    file.push('/');
    let start = file.len;
    path::join(dir, ".gitignore", file);
    let mapped = find_blob(map, file[start..]);
    s.data.clear();
    // Sparse checkouts read the committed file. Its name must not be a link.
    let status = read_all(file, s.data, mapped < 0);
    if status != 0 {
        if !missing_file(status) { return false; }
        s.data.clear();
        if mapped >= 0 && !read_mapped(repo, map, mapped, s.data) { return false; }
    }
    if !add_ignore_patterns(s, s.data, dir) { return false; }
    s.levels.push(IgnoreLevel { length: dir.len, matched: matched });
    true
}

fn pop_ignore_directory(s: IgnoreStack&) {
    let list = s.lists[s.lists.len-1];
    s.globs.pop_n(s.globs.len-list.globs);
    s.text.pop_n(s.text.len-list.text);
    s.lists.pop_n(1);
    s.levels.pop_n(1);
}

// Make the patterns of a directory and its parents current.
fn enter_ignores(s: IgnoreStack&, repo: Repo&, map: const BlobMap&, dir: const u8[:]) -> bool {
    while s.levels.len > 0 {
        let length = s.levels[s.levels.len-1].length;
        if path::in_tree(dir, s.dir[..length]) || length == 0 { break; }
        pop_ignore_directory(s);
    }
    if s.levels.len == 0 && !push_ignore_directory(s, repo, map, "") { return false; }
    var at = s.levels[s.levels.len-1].length;
    while at < dir.len {
        at++;
        while at < dir.len && dir[at] != '/' { at++; }
        if !push_ignore_directory(s, repo, map, dir[..at]) { return false; }
    }
    true
}

// The parent directory of file must be current. A pattern for one of the
// directories above takes precedence, unless it is negative.
fn ignored(s: IgnoreStack&, file: const u8[:], directory: bool) -> bool {
    var parent = -1;
    for n in s.levels.len {
        parent = s.levels[s.levels.len-1-n].matched;
        if parent >= 0 { break; }
    }
    if parent >= 0 && !s.globs[parent].negative { return true; }
    let found = find_ignore(s, file, directory);
    return found >= 0 && !s.globs[found].negative;
}
