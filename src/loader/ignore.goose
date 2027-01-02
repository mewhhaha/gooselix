// Ignore sources used by helix-term/src/ui/mod.rs and global search.
// Higher-priority sources win over lower ones regardless of directory
// level. Within one source, a closer or later pattern takes precedence.
namespace walk;

import os;
import loader.glob;
import core.chars;
import platform.linux;
import core.search.compiler;
import core.search.matcher;
import core.search.program;
import view.encoding;
import stdx.path;
import term.settings;

const GLOBAL = 1;
const EXCLUDE = 2;
const GIT = 3;
const IGNORE = 4;
const CUSTOM = 5;

struct Options {
    hidden: bool = false,
    follow: bool = false,
    dedup: bool = false,
    parents: bool = false,
    ignore: bool = false,
    git_ignore: bool = false,
    git_global: bool = false,
    git_exclude: bool = false,
    depth: i64 = -1,
    explorer: bool = false,
    flatten: bool = false,
    all_files: bool = false,
    helix_ignore: bool = true,
}

fn options(c: const editor::Config&, explorer: bool) -> Options {
    if explorer {
        return Options { hidden: c.explorer_hidden, follow: c.explorer_follow_symlinks,
                         dedup: false, parents: c.explorer_parents, ignore: c.explorer_ignore,
                         git_ignore: c.explorer_git_ignore, git_global: c.explorer_git_global,
                         git_exclude: c.explorer_git_exclude, depth: 1, explorer: true, flatten: c.explorer_flatten_dirs, .. };
    }
    return Options { hidden: c.hidden, follow: c.follow_symlinks, dedup: c.deduplicate_links,
                     parents: c.parents, ignore: c.ignore, git_ignore: c.git_ignore, git_global: c.git_global,
                     git_exclude: c.git_exclude, depth: c.max_depth, explorer: false, flatten: false, .. };
}

struct Rule {
    pattern: glob::Pattern,
    base: i64,
    source: i64,
    directory: bool,
    anchored: bool,
    negate: bool,
    // The bytes that a name must start and end with, or 0 for any.
    first: u8,
    last: u8,
}

root struct Rules {
    patterns: glob::Set&,
    list: Rule[>..]&,
    options: Options,
}

fn add_pattern(r: Rules&, raw: const u8[:], base: i64, source: i64) {
    var start = 0;
    var end = raw.len;
    if end > 0 && raw[end - 1] == '\r' { end -= 1; }
    if !ends_with(raw[..end], "\\ ") {
        while end > 0 && hx::char_is_space(hx::char_before(raw, end)) {
            end = hx::prev_char(raw, end);
        }
    }
    if end == 0 || raw[0] == '#' { return; }
    let negate = raw[0] == '!';
    if negate { start += 1; }
    let leading = start < end && raw[start] == '/';
    if leading { start += 1; }
    let directory = start < end && raw[end - 1] == '/';
    if directory {
        end -= 1;
        if start < end && raw[end - 1] == '\\' { end -= 1; }
    }
    if start >= end { return; }
    let spec = raw[start..end];
    let relative = !leading && !contains(spec, '/');
    // GitignoreBuilder prefixes relative globs with "**/". Basename
    // matching is equivalent unless a character class can consume '/'.
    let anchored = !relative || contains(spec, '[');
    var actual: u8[>..] = [];
    if relative && anchored { actual.append("**/"); }
    actual.append(spec);
    if ends_with(actual, "/**") { actual.append("/*"); }
    let pattern, ok = glob::compile_set(r.patterns, actual, glob::Mode.Ignore);
    if !ok { return; }
    let first, last = glob::end_bytes(r.patterns, pattern);
    // An anchored pattern starts with the path instead of the name.
    r.list.push(Rule { pattern: pattern, base: base, source: source, directory: directory,
                       anchored: anchored, negate: negate, first: if anchored { 0 } else { first }, last: last });
}

// Canonicalize every path component for WalkBuilder's symlink filter.
// Merely reading the last link misses targets inside a linked directory.
// The picker still emits names relative to the root supplied by its caller.
fn physical(pathname: const u8[:], out: u8[>..]&) -> bool {
    if !starts_with(pathname, "/") { return false; }
    var rest: u8[>..] = [];
    var target: u8[>..] = [];
    var link: u8[4096] = [0;4096];
    rest.append(pathname);
    out.push('/');
    var p = 1;
    var links = 0;
    while p < rest.len {
        let start = p;
        while p < rest.len && rest[p] != '/' { p += 1; }
        let piece = rest[start..p];
        if piece.len == 0 || piece == "." { p += 1; continue; }
        if piece == ".." {
            let parent = path::parent(out).len;
            out.pop_n(out.len-parent);
            p += 1;
            continue;
        }
        let n = out.len;
        if out.len > 1 { out.push('/'); }
        out.append(piece);
        let len = unix::hx_readlink(out, link[..]);
        if len == -22 { p += 1; continue; }
        if len <= 0 || len >= link.len || links >= 40 { return false; }
        links += 1;
        out.pop_n(out.len-(if link[0] == '/' { 1 } else { n }));
        target.clear();
        target.append(link[..len]);
        target.append(rest[p..]);
        rest.clear();
        rest.append(target);
        p = 0;
    }
    return true;
}

fn read_rules_file(file: const u8[:], out: u8[>..]&) -> bool {
    path::regular(file) && path::load(file, out)
}

fn load_rules(r: Rules&, file: const u8[:], base: i64, source: i64) {
    var data: u8[>..] = [];
    if !read_rules_file(file, data) { return; }
    // GitignoreBuilder reads UTF-8 lines. A malformed line terminates the
    // file without discarding earlier valid patterns.
    var start = 0;
    while starts_with(data[start..], "\xef\xbb\xbf") { start += 3; }
    for line in split(data[start..], '\n') {
        if !encoding::valid_utf8(line) { break; }
        add_pattern(r, line, base, source);
    }
}

fn ignored(r: Rules&, full: const u8[:], name: const u8[:], directory: bool, git_root: i64,
           logical: const u8[:] = "") -> bool {
    var priority = 0;
    var skip = false;
    let first, last = name[0], name[name.len-1];
    for offset in r.list.len {
        let rule .= r.list[r.list.len - offset - 1];
        // Most rules are ruled out by one byte.
        if (rule.last != 0 && rule.last != last) || (rule.first != 0 && rule.first != first) { continue; }
        if rule.source == CUSTOM && rule.base == -1 { continue; }
        if rule.source <= priority || (rule.directory && !directory) { continue; }
        if rule.source <= GIT && (git_root < 0 || (rule.source > GLOBAL && rule.base < git_root)) { continue; }
        let start = if rule.base == 1 { 1 } else { rule.base + 1 };
        let path = if rule.source == GLOBAL && logical.len != 0 { logical } else { full };
        let candidate = if rule.anchored { path[min(start, path.len)..] } else { name };
        if glob::matches(r.patterns, rule.pattern, candidate) {
            skip = !rule.negate;
            priority = rule.source;
            if priority == CUSTOM { break; }
        }
    }
    if priority > 0 { return skip; }
    return r.options.hidden && name.len > 0 && name[0] == '.';
}

fn git_first_line(file: const u8[:], out: u8[>..]&) -> bool {
    if !read_rules_file(file, out) || out.len == 0 { return false; }
    let newline = find(out, "\n");
    if newline >= 0 {
        out.pop_n(out.len-newline);
        if ends_with(out, "\r") { out.pop(); }
    }
    return !contains(out, 0) && encoding::valid_utf8(out);
}

// Match ignore::dir::resolve_git_commondir. A worktree's .git file
// points to its private directory. Only a dot-prefixed commondir entry
// resolves from there, and a missing commondir disables info/exclude.
fn git_excludes(r: Rules&, dir: const u8[:], dot: const u8[:], file: bool) {
    var git: u8[>..] = [];
    var temp: u8[>..] = [];
    if file {
        var contents: u8[>..] = [];
        var shared: u8[>..] = [];
        if !git_first_line(dot, contents) || !starts_with(contents, "gitdir: ") { return; }
        let private_dir = contents[8..];
        path::join(private_dir, "commondir", temp);
        if !git_first_line(temp, shared) { return; }
        if starts_with(shared, ".") { path::join(private_dir, shared, git); }
        else { git.append(shared); }
    } else { git.append(dot); }
    temp.clear();
    path::join(git, "info/exclude", temp);
    load_rules(r, temp, dir.len, EXCLUDE);
}

// The files with rules that a directory may have. Its listing rules them out
// without a look at each.
struct RuleFiles {
    git: bool = true,
    jj: bool = true,
    gitignore: bool = true,
    ignore: bool = true,
    helix: bool = true,
}

fn note_rules(r: RuleFiles&, name: const u8[:]) {
    if name == ".git" { r.git = true; }
    else if name == ".jj" { r.jj = true; }
    else if name == ".gitignore" { r.gitignore = true; }
    else if name == ".ignore" { r.ignore = true; }
    else if name == ".helix" { r.helix = true; }
}

// Return the nearest repository base. Its rules shadow the containing
// repository when walking into a nested worktree.
fn directory_rules(r: Rules&, dir: const u8[:], parent_git: i64, ancestor: bool = false,
                   sources: RuleFiles = RuleFiles {}) -> i64 {
    var git = parent_git;
    var pathbuf: u8[>..] = [];
    if (sources.git || sources.jj) && (r.options.git_ignore || (r.options.git_exclude && !ancestor)) {
        path::join(dir, ".git", pathbuf);
        let meta = path::metadata(pathbuf);
        if meta.exists {
            git = dir.len;
            if r.options.git_exclude && (!ancestor || r.options.parents) {
                git_excludes(r, dir, pathbuf, path::regular(meta));
            }
        } else {
            pathbuf.clear();
            path::join(dir, ".jj", pathbuf);
            if path::metadata(pathbuf).exists { git = dir.len; }
        }
    }
    // With parents disabled, a containing repository still enables local
    // .gitignore and global Git rules without reading ancestor patterns.
    if ancestor && !r.options.parents { return git; }
    if sources.gitignore && r.options.git_ignore && git >= 0 {
        pathbuf.clear();
        path::join(dir, ".gitignore", pathbuf);
        load_rules(r, pathbuf, dir.len, GIT);
    }
    if sources.ignore && r.options.ignore {
        pathbuf.clear();
        path::join(dir, ".ignore", pathbuf);
        load_rules(r, pathbuf, dir.len, IGNORE);
    }
    if !r.options.helix_ignore { return git; }
    // WalkBuilder treats the absolute Helix ignore path as an extra
    // ignore file in every directory. Reuse its compiled instructions.
    var i = 0;
    while i < r.list.len && r.list[i].source == CUSTOM && r.list[i].base == -1 {
        var entry = r.list[i];
        entry.base = dir.len;
        r.list.push(entry);
        i += 1;
    }
    if !sources.helix { return git; }
    pathbuf.clear();
    path::join(dir, ".helix/ignore", pathbuf);
    load_rules(r, pathbuf, dir.len, CUSTOM);
    return git;
}

// The ignore crate reads the first excludesFile line with an ASCII
// case-insensitive regular expression. It accepts optional quotes and
// trims surrounding whitespace, including whitespace inside the quotes.
var excludes_expr = hxre::Program {};
fn configured_excludes(config_file: const u8[:], home: const u8[:], out: u8[>..]&) -> bool {
    var contents: u8[>..] = [];
    if !path::load(config_file, contents) { return false; }
    if excludes_expr.ops.len == 0 {
        var err: u8[>..] = [];
        let pattern = "(?im-u)^\\s*excludesfile\\s*=\\s*\"?\\s*(\\S+?)\\s*\"?\\s*$";
        if !hxre::compile(excludes_expr, pattern, false, false, err, true) { return false; }
    }
    var machine = hxre::Machine {};
    let hit = hxre::find_match(excludes_expr, machine, contents, 0, contents.len, true);
    if hit.start < 0 { return false; }
    hxre::capture_slots(machine, hit.trail, excludes_expr.groups.len);
    let value = contents[machine.slots[2]..machine.slots[3]];
    if !encoding::valid_utf8(value) { return false; }
    if home.len == 0 { out.append(value); }
    else { format_replaced(out, value, "~", home); }
    return true;
}

fn initial_rules(r: Rules&, root: const u8[:], original: const u8[:]) -> i64 {
    var home: u8[>..] = [];
    var xdg: u8[>..] = [];
    var file: u8[>..] = [];
    let _ = env("HOME", home);
    if !env("XDG_CONFIG_HOME", xdg) || xdg.len == 0 { path::join(home, ".config", xdg); }
    if r.options.helix_ignore {
        let _ = path::config_base(file);
        file.append("/helix/ignore");
        load_rules(r, file, -1, CUSTOM);
        file.clear();
    }
    if r.options.git_global {
        var excluded: u8[>..] = [];
        path::join(home, ".gitconfig", file);
        if !configured_excludes(file, home, excluded) {
            file.clear();
            path::join(xdg, "git/config", file);
            if !configured_excludes(file, home, excluded) { path::join(xdg, "git/ignore", excluded); }
        }
        var cwd: u8[>..] = [];
        if path::working_dir(cwd) {
            let prefix = if starts_with(original, cwd) { cwd.len } else { -1 };
            load_rules(r, excluded, prefix, GLOBAL);
        }
    }
    var git = -1;
    if (r.options.parents || r.options.git_ignore) && root.len > 1 {
        git = directory_rules(r, "/", git, true);
        for i in 1..root.len {
            if root[i] == '/' { git = directory_rules(r, root[..i], git, true); }
        }
    }
    return git;
}
