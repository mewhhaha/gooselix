// gix-config 0.58 and the configuration cache of gix 0.85: Git's layered
// configuration, include directives, environment overrides and value types.
// See LICENSE-gitoxide.
namespace git;

import std;
import os;
import git.files;
import git.glob;
import platform.linux;
import stdx.path;

enum ConfigSource { System, Git, User, Local, Worktree, Env, Override }

// Names and values are spans of Config::bytes. The entries of a section
// form a list because GIT_CONFIG_KEY_* can return to an earlier section.
struct ConfigSection {
    name: i64,
    name_end: i64,
    sub: i64 = 0,
    sub_end: i64 = -1,
    file: i64 = 0,
    file_end: i64 = 0,
    first: i64 = -1,
    last: i64 = -1,
    source: ConfigSource = ConfigSource.Local,
    trusted: bool = true,
}

struct ConfigEntry { key: i64, key_end: i64, value: i64, value_end: i64, implicit: bool, next: i64 = -1 }

root struct Config {
    bytes: u8[>..] = [],
    sections: ConfigSection[>..] = [],
    entries: ConfigEntry[>..] = [],
    failure: u8[>..] = [],
}

let INCLUDE_DEPTH: i64 = 10;
// Files that include each other more than once multiply at every level.
let INCLUDE_LIMIT = 1 << 22;
// What a file counts for besides its size, because each one moves sections.
let INCLUDE_COST = 1 << 10;
let LARGEST: i64 = 0x7fffffffffffffff;

fn clear_config(c: Config&) {
    c.bytes.clear();
    c.sections.clear();
    c.entries.clear();
    c.failure.clear();
}

fn section_name(c: const Config&, s: ConfigSection) -> const u8[:] { c.bytes[s.name..s.name_end] }
fn has_subsection(s: ConfigSection) -> bool { s.sub_end >= 0 }
fn subsection_name(c: const Config&, s: ConfigSection) -> const u8[:] {
    return if s.sub_end < 0 { "" } else { c.bytes[s.sub..s.sub_end] };
}
fn section_file(c: const Config&, s: ConfigSection) -> const u8[:] { c.bytes[s.file..s.file_end] }

// Configuration of the repository itself needs a trusted workspace before
// it can name programs or files to read. The user's own files do not.
fn trusted_section(s: ConfigSection) -> bool {
    s.trusted || (s.source != ConfigSource.Local && s.source != ConfigSource.Worktree)
}

fn skip_blanks(text: const u8[:], at: i64&) -> bool {
    let start = at;
    while at < text.len && (text[at] == ' ' || text[at] == '\t') { at++; }
    at > start
}

fn skip_lines(text: const u8[:], at: i64&) {
    while at < text.len {
        if text[at] == '\n' { at++; }
        else if text[at] == '\r' && at+1 < text.len && text[at+1] == '\n' { at += 2; }
        else { return; }
    }
}

fn skip_comment(text: const u8[:], at: i64&) {
    if at == text.len || (text[at] != '#' && text[at] != ';') { return; }
    while at < text.len && text[at] != '\n' { at++; }
}

fn ascii_letter(c: u8) -> bool { (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') }
fn ascii_digit(c: u8) -> bool { c >= '0' && c <= '9' }
fn config_name_byte(c: u8) -> bool { ascii_letter(c) || ascii_digit(c) || c == '-' }

// Every array has a region of its own. Reject a file before one of them
// could run out of space and abort the editor.
fn config_room(c: const Config&, bytes: i64) -> bool {
    let limit = unix::document_limit();
    return c.bytes.len + bytes <= limit && (c.entries.len+1)*64 <= limit && (c.sections.len+1)*128 <= limit;
}

// gix_config::value::normalize: remove quotes, then resolve escapes. A
// value split over several lines is joined before this step.
fn append_normalized(raw: const u8[:], out: u8[>..]&) {
    var text = raw;
    let start = out.len;
    while text.len >= 3 && text[0] == '"' && text[text.len-1] == '"' && text[text.len-2] != '\\' {
        text = text[1..text.len-1];
    }
    if text == "\"\"" { return; }
    var i = 0;
    while i < text.len {
        let c = text[i];
        i++;
        if c == '"' { continue; }
        if c != '\\' { out.push(c); continue; }
        if i == text.len { return; }
        let escaped = text[i];
        i++;
        if escaped == 'n' { out.push('\n'); }
        else if escaped == 't' { out.push('\t'); }
        else if escaped == 'b' { if out.len > start { out.pop_n(1); } }
        else { out.push(escaped); }
    }
}

// Append the undecoded value to raw. Continuation lines and trailing
// whitespace are already removed. A final empty line replaces the value.
fn parse_value(text: const u8[:], at: i64&, raw: u8[>..]&) -> bool {
    var i = at;
    var start = at;
    var quoted = false;
    raw.clear();
    while i < text.len {
        let c = text[i];
        if c == '\n' || (!quoted && (c == ';' || c == '#')) { break; }
        if c == '"' { quoted = !quoted; i++; continue; }
        if c != '\\' { i++; continue; }
        let slash = i;
        i++;
        if i == text.len {
            raw.append(text[start..slash]);
            at = text.len;
            return true;
        }
        if text[i] == '\r' {
            i++;
            if i == text.len || text[i] != '\n' { return false; }
        }
        let escaped = text[i];
        i++;
        if escaped == '\n' {
            raw.append(text[start..slash]);
            start = i;
        } else if escaped != 'n' && escaped != 't' && escaped != '\\' && escaped != 'b' && escaped != '"' {
            return false;
        }
    }
    if quoted { return false; }
    if i == start { raw.clear(); at = i; return true; }
    while i > start && ascii_blank(text[i-1]) { i--; }
    raw.append(text[start..i]);
    at = i;
    true
}

fn push_entry(c: Config&, section: i64, key: const u8[:], value: const u8[:], implicit: bool, encoded: bool) {
    let name = c.bytes.len;
    c.bytes.append(key);
    let start = c.bytes.len;
    if encoded { append_normalized(value, c.bytes); } else { c.bytes.append(value); }
    let id = c.entries.len;
    c.entries.push(ConfigEntry { key: name, key_end: start, value: start, value_end: c.bytes.len, implicit: implicit });
    let s .= c.sections[section];
    if s.last < 0 { s.first = id; } else { c.entries[s.last].next = id; }
    s.last = id;
}

fn parse_pair(c: Config&, section: i64, text: const u8[:], at: i64&, raw: u8[>..]&) -> bool {
    if at == text.len || !ascii_letter(text[at]) { return true; }
    let start = at;
    while at < text.len && config_name_byte(text[at]) { at++; }
    let key = text[start..at];
    let spaced = skip_blanks(text, at);
    raw.clear();
    var implicit = !spaced;
    if at < text.len && text[at] == '=' {
        at++;
        implicit = false;
        let _ = skip_blanks(text, at);
        if !parse_value(text, at, raw) { return false; }
    }
    if !config_room(c, key.len+raw.len) { return false; }
    // Git accepts pairs before the first header. No lookup can reach them.
    if section >= 0 { push_entry(c, section, key, raw, implicit, true); }
    true
}

fn parse_header(c: Config&, text: const u8[:], at: i64&, source: ConfigSource, trusted: bool, file: i64, file_end: i64) -> bool {
    if at == text.len || text[at] != '[' { return false; }
    let start = at + 1;
    var i = start;
    while i < text.len && (config_name_byte(text[i]) || text[i] == '.') { i++; }
    let name = text[start..i];
    if !config_room(c, text.len-start) || i == text.len { return false; }
    var s = ConfigSection { name: c.bytes.len, name_end: 0, file: file, file_end: file_end, source: source, trusted: trusted };
    if text[i] == ']' {
        if name.len == 0 { return false; }
        let dot = index(name, '.');
        c.bytes.append(if dot < 0 { name } else { name[..dot] });
        s.name_end = c.bytes.len;
        if dot >= 0 {
            s.sub = c.bytes.len;
            c.bytes.append(name[dot+1..]);
            s.sub_end = c.bytes.len;
        }
        at = i + 1;
    } else {
        if !skip_blanks(text, i) || i == text.len || text[i] != '"' { return false; }
        i++;
        c.bytes.append(name);
        s.name_end = c.bytes.len;
        s.sub = c.bytes.len;
        while i < text.len && text[i] != '"' {
            if text[i] == '\\' { i++; }
            if i == text.len || text[i] == '\n' { return false; }
            c.bytes.push(text[i]);
            i++;
        }
        s.sub_end = c.bytes.len;
        if i+1 >= text.len || text[i+1] != ']' { return false; }
        at = i + 2;
    }
    c.sections.push(s);
    true
}

fn parse_failure(c: Config&, file: const u8[:], text: const u8[:], at: i64) -> bool {
    var line = 1;
    for b in text[..min(at, text.len)] { if b == '\n' { line++; } }
    c.failure.clear();
    format(c.failure, "Invalid Git configuration in ", file, " on line ", line);
    false
}

// Append the sections of one file to c. The caller owns text. It must
// not point into c.
fn parse_config(c: Config&, text: const u8[:], file: const u8[:], source: ConfigSource, trusted: bool) -> bool {
    if !config_room(c, file.len) { return parse_failure(c, file, text, 0); }
    let name = c.bytes.len;
    c.bytes.append(file);
    let end = c.bytes.len;
    var raw: u8[>..] = [];
    var at = bom_length(text);
    var section = -1;
    loop {
        let before = at;
        let _ = skip_blanks(text, at);
        skip_lines(text, at);
        if !parse_pair(c, section, text, at, raw) { return parse_failure(c, file, text, at); }
        skip_comment(text, at);
        if at > before { continue; }
        if at == text.len { return true; }
        if !parse_header(c, text, at, source, trusted, name, end) { return parse_failure(c, file, text, at); }
        section = c.sections.len-1;
    }
}

// Unreadable files count as empty ones. Files that do not fit in memory
// stop the operation because their settings could change its result.
fn read_config(c: Config&, file: const u8[:], source: ConfigSource, trusted: bool) -> bool {
    var text: u8[>..] = [];
    let status = read_all(file, text);
    if status == EFBIG { return parse_failure(c, file, "", 0); }
    return status < 0 || parse_config(c, text, file, source, trusted);
}

// A key is section.name or section.subsection.name.
struct ConfigKey { dot: i64, last: i64 }

fn split_key(key: const u8[:]) -> ConfigKey {
    ConfigKey { dot: index(key, '.'), last: path::last_separator(key, '.') }
}

fn section_matches(c: const Config&, s: ConfigSection, key: const u8[:], k: ConfigKey) -> bool {
    if has_subsection(s) != (k.last > k.dot) || !same_name(section_name(c, s), key[..k.dot]) { return false; }
    return k.last == k.dot || subsection_name(c, s) == key[k.dot+1..k.last];
}

fn last_entry(c: const Config&, s: ConfigSection, name: const u8[:]) -> i64 {
    var found = -1;
    var id = s.first;
    while id >= 0 {
        let e = c.entries[id];
        if same_name(c.bytes[e.key..e.key_end], name) { found = id; }
        id = e.next;
    }
    found
}

// The last value of a section. A key without "=" has no value.
fn section_value(c: const Config&, s: ConfigSection, name: const u8[:]) -> const u8[:], bool {
    let id = last_entry(c, s, name);
    if id < 0 || c.entries[id].implicit { return "", false; }
    return c.bytes[c.entries[id].value..c.entries[id].value_end], true;
}

fn config_string(c: const Config&, key: const u8[:], trusted: bool = false) -> const u8[:], bool {
    let k = split_key(key);
    for n in c.sections.len {
        let s = c.sections[c.sections.len-1-n];
        if (trusted && !trusted_section(s)) || !section_matches(c, s, key, k) { continue; }
        let value, ok = section_value(c, s, key[k.last+1..]);
        if ok { return value, true; }
    }
    return "", false;
}

fn parse_i64(text: const u8[:]) -> i64, bool {
    var at = 0;
    var negative = false;
    if text.len > 1 && (text[0] == '-' || text[0] == '+') { negative = text[0] == '-'; at = 1; }
    if at == text.len { return 0, false; }
    var n = 0;
    for c in text[at..] {
        if !ascii_digit(c) { return 0, false; }
        // Count down because the smallest number has no positive counterpart.
        let d = (c as i64) - '0';
        if n < (-LARGEST - 1 + d)/10 { return 0, false; }
        n = n*10 - d;
    }
    if !negative && n < -LARGEST { return 0, false; }
    return if negative { n } else { -n }, true;
}

fn parse_boolean(text: const u8[:]) -> bool, bool {
    if same_name(text, "yes") || same_name(text, "on") || same_name(text, "true") { return true, true; }
    if text.len == 0 || same_name(text, "no") || same_name(text, "off") || same_name(text, "false") { return false, true; }
    let n, ok = parse_i64(text);
    return n != 0, ok;
}

fn parse_integer(text: const u8[:]) -> i64, bool {
    let n, ok = parse_i64(text);
    if ok { return n, true; }
    if text.len < 2 { return 0, false; }
    let unit = folded(text[text.len-1], true);
    let shift = if unit == 'k' { 10 } else if unit == 'm' { 20 } else if unit == 'g' { 30 } else { 0 };
    let value, valid = parse_i64(text[..text.len-1]);
    let factor = 1 << shift;
    if shift == 0 || !valid || value > LARGEST/factor || value < -LARGEST/factor - 1 { return 0, false; }
    return value*factor, true;
}

enum Setting { Missing, Invalid, Off, On }

fn config_bool(c: const Config&, key: const u8[:]) -> Setting {
    let k = split_key(key);
    for n in c.sections.len {
        let s = c.sections[c.sections.len-1-n];
        if !section_matches(c, s, key, k) { continue; }
        let id = last_entry(c, s, key[k.last+1..]);
        if id < 0 { continue; }
        let e = c.entries[id];
        if e.implicit { return Setting.On; }
        let value, ok = parse_boolean(c.bytes[e.value..e.value_end]);
        return if !ok { Setting.Invalid } else if value { Setting.On } else { Setting.Off };
    }
    Setting.Missing
}

// gix ignores an invalid boolean in favour of false, not of the default.
fn config_flag(c: const Config&, key: const u8[:], fallback: bool) -> bool {
    let value = config_bool(c, key);
    return if value == Setting.Missing { fallback } else { value == Setting.On };
}

fn environment_text(name: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    env(name, out)
}

// The home directory of a user name, or of uid without one.
fn passwd_home(name: const u8[:], uid: i64, out: u8[>..]&) -> bool {
    var text: u8[>..] = [];
    if read_all("/etc/passwd", text) < 0 { return false; }
    for line in split(text, '\n') {
        var i = 0;
        var hit = false;
        for field in split(line, ':') {
            if i == 0 { hit = uid < 0 && field == name; }
            if i == 2 && uid >= 0 { let n, ok = parse_i64(field); hit = ok && n == uid; }
            if i == 5 && hit { out.append(field); return true; }
            i++;
        }
    }
    false
}

fn home_directory(out: u8[>..]&) -> bool { env("HOME", out) || passwd_home("", unix::hx_euid(), out) }

// gix_config::Path. The prefix ~name/ consults the user database and
// %(prefix)/ is the directory of the running program.
fn interpolate_path(value: const u8[:], out: u8[>..]&) -> bool {
    var name = value;
    if starts_with(name, ":(optional)") { name = name[11..]; }
    if name.len == 0 { return false; }
    if starts_with(name, "%(prefix)/") {
        var program: u8[4096] = [0;4096];
        let n = unix::hx_readlink("/proc/self/exe", program[..]);
        if n <= 0 || n == program.len { return false; }
        path::join(path::parent(program[..n]), name[10..], out);
        return true;
    }
    let slash = index(name, '/');
    if name[0] != '~' || slash < 0 { out.append(name); return true; }
    var home: u8[>..] = [];
    if slash == 1 { if !home_directory(home) { return false; } }
    else if !passwd_home(name[1..slash], -1, home) { return false; }
    path::join(home, name[slash+1..], out);
    true
}

// A file outside the repository, such as core.excludesFile. Only trusted
// sections can choose one. The second result reports a path that cannot
// be interpolated. Empty values and missing optional files are not set.
fn config_path(c: const Config&, key: const u8[:], out: u8[>..]&) -> bool, bool {
    let value, ok = config_string(c, key, true);
    if !ok || value.len == 0 || value == ":(optional)" { return false, true; }
    if !interpolate_path(value, out) { return false, false; }
    if starts_with(value, ":(optional)") && !path::metadata(out).exists { out.clear(); return false, true; }
    return true, true;
}

// The user's configuration directory for one of the files Git reads there.
fn xdg_file(name: const u8[:], out: u8[>..]&) -> bool {
    var home: u8[>..] = [];
    if env("XDG_CONFIG_HOME", home) { path::join(home, "git/", out); out.append(name); return true; }
    if !home_directory(home) { return false; }
    path::join(home, ".config/git/", out);
    out.append(name);
    true
}

root struct IncludeContext {
    // How much the included files have contained so far.
    size: i64 = 0,
    git_dir: u8[>..] = [],
    branch: u8[>..] = [],
    file: u8[>..] = [],
    text: u8[>..] = [],
}

fn match_git_dir(c: Config&, s: ConfigSection, condition: const u8[:], x: IncludeContext&, fold: bool) -> bool, bool {
    var name: u8[>..] = [];
    if !interpolate_path(condition, name) { return false, true; }
    var pattern: u8[>..] = [];
    if starts_with(name, "./") {
        let file = section_file(c, s);
        if file.len == 0 { return false, false; }
        pattern.append(path::parent(file));
        pattern.push('/');
        pattern.append(name[2..]);
    } else {
        if name[0] != '/' { pattern.append("**/"); }
        pattern.append(name);
    }
    if ends_with(pattern, "/") { pattern.append("**"); }
    if wildmatch(pattern, x.git_dir, true, fold) { return true, true; }
    var real: u8[>..] = [];
    if !real_path(x.git_dir, real) { return false, false; }
    return wildmatch(pattern, real, true, fold), true;
}

fn match_branch(condition: const u8[:], branch: const u8[:]) -> bool {
    if !starts_with(branch, "refs/heads/") { return false; }
    var pattern: u8[>..] = [];
    pattern.append(condition);
    if ends_with(condition, "/") { pattern.append("**"); }
    return wildmatch(pattern, branch[11..], true);
}

fn match_remote(c: const Config&, condition: const u8[:], from: i64, to: i64) -> bool {
    if !starts_with(condition, "remote.*.url:") { return false; }
    for s in c.sections[from..to] {
        if !same_name(section_name(c, s), "remote") { continue; }
        var id = s.first;
        while id >= 0 {
            let e = c.entries[id];
            if same_name(c.bytes[e.key..e.key_end], "url") &&
               wildmatch(condition[13..], c.bytes[e.value..e.value_end], true) { return true; }
            id = e.next;
        }
    }
    false
}

// Return whether the section applies and whether its condition is usable.
fn include_applies(c: Config&, s: ConfigSection, x: IncludeContext&, from: i64, to: i64) -> bool, bool {
    let name = section_name(c, s);
    if same_name(name, "include") { return !has_subsection(s), true; }
    if !same_name(name, "includeIf") || !has_subsection(s) { return false, true; }
    let condition = subsection_name(c, s);
    let colon = index(condition, ':');
    if colon < 0 { return false, true; }
    let kind = condition[..colon];
    let rest = condition[colon+1..];
    if kind == "gitdir" || kind == "gitdir/i" {
        let hit, ok = match_git_dir(c, s, rest, x, kind.len > 6);
        return hit, ok;
    }
    if kind == "onbranch" { return match_branch(rest, x.branch), true; }
    return kind == "hasconfig" && match_remote(c, rest, from, to), true;
}

fn include_failure(c: Config&, s: ConfigSection, reason: const u8[:]) -> bool {
    c.failure.clear();
    format(c.failure, reason, " in ", section_file(c, s));
    false
}

// Place the sections at the end of the array behind position at.
fn move_sections(c: Config&, at: i64, start: i64) {
    let count = c.sections.len - start;
    if count == 0 || at == start { return; }
    var moved: ConfigSection[>..] = [];
    moved.append(c.sections[start..]);
    var i = start;
    while i > at { i--; c.sections[i+count] = c.sections[i]; }
    for s, n in moved { c.sections[at+n] = s; }
}

// Follow the directives of the sections from..end. Included sections
// come right after the one that names them. gix searches remote URLs in
// the including file, or in the whole configuration at the first level.
recursive fn resolve_includes(c: Config&, from: i64, search: i64, depth: i64, x: IncludeContext&) -> bool {
    if depth == INCLUDE_DEPTH {
        c.failure.clear();
        c.failure.append("Too many nested includes in Git configuration");
        return false;
    }
    var i = from;
    let file .= x.file;
    let text .= x.text;
    while i < c.sections.len {
        let s = c.sections[i];
        let to = if depth == 0 { c.sections.len } else { from };
        i++;
        let applies, ok = include_applies(c, s, x, search, to);
        if !ok { return include_failure(c, s, "Invalid include condition"); }
        if !applies { continue; }
        let next = i;
        var id = s.first;
        while id >= 0 {
            let e = c.entries[id];
            id = e.next;
            if !same_name(c.bytes[e.key..e.key_end], "path") { continue; }
            file.clear();
            text.clear();
            if !interpolate_path(c.bytes[e.value..e.value_end], text) { continue; }
            if text[0] == '/' { file.append(text); }
            else {
                let including = section_file(c, s);
                if including.len == 0 { return include_failure(c, s, "Relative include path without a file"); }
                path::join(path::parent(including), text, file);
            }
            if !path::regular(path::metadata(file)) { continue; }
            text.clear();
            if read_all(file, text) < 0 { return include_failure(c, s, "Could not read included configuration"); }
            x.size += text.len+file.len+INCLUDE_COST;
            if x.size > INCLUDE_LIMIT { return include_failure(c, s, "Too much included configuration"); }
            let start = c.sections.len;
            if !parse_config(c, text, file, s.source, s.trusted) { return false; }
            if !resolve_includes(c, start, from, depth+1, x) { return false; }
            // A later include of the same section precedes the earlier ones.
            let count = c.sections.len-start;
            move_sections(c, next, start);
            i += count;
        }
    }
    true
}

// GIT_CONFIG_COUNT with its numbered keys and values.
fn read_environment(c: Config&, x: IncludeContext&) -> bool {
    var text: u8[>..] = [];
    if !env("GIT_CONFIG_COUNT", text) { return true; }
    let count, ok = parse_i64(text);
    c.failure.clear();
    c.failure.append("Invalid Git configuration in the environment");
    if !ok || count < 0 { return false; }
    let start = c.sections.len;
    var name: u8[>..] = [];
    var value: u8[>..] = [];
    for i in count {
        name.clear();
        format(name, "GIT_CONFIG_KEY_", i);
        if !environment_text(name, text) { return false; }
        name.clear();
        format(name, "GIT_CONFIG_VALUE_", i);
        if !environment_text(name, value) || !config_room(c, text.len+value.len) { return false; }
        let k = split_key(text);
        if k.dot < 0 || k.last+1 == text.len || !ascii_letter(text[k.last+1]) { return false; }
        for b in text[..k.dot] { if !config_name_byte(b) { return false; } }
        for b in text[k.last+1..] { if !config_name_byte(b) { return false; } }
        var section = -1;
        for n in start..c.sections.len { if section_matches(c, c.sections[n], text, k) { section = n; } }
        if section < 0 {
            section = c.sections.len;
            let from = c.bytes.len;
            c.bytes.append(text[..k.dot]);
            let end = c.bytes.len;
            var s = ConfigSection { name: from, name_end: end, source: ConfigSource.Env };
            if k.last > k.dot {
                c.bytes.append(text[k.dot+1..k.last]);
                s.sub = end;
                s.sub_end = c.bytes.len;
            }
            c.sections.push(s);
        }
        push_entry(c, section, text[k.last+1..], value, false, false);
    }
    c.failure.clear();
    return resolve_includes(c, start, start, 0, x);
}

// Dedicated variables that gix translates to settings.
fn read_overrides(c: Config&) {
    var value: u8[>..] = [];
    for pair in ["GIT_NAMESPACE gitoxide.core.refsNamespace", "GIT_REPLACE_REF_BASE gitoxide.objects.replaceRefBase",
                 "GIT_NO_REPLACE_OBJECTS core.useReplaceRefs", "GIT_PARSE_PRECIOUS gitoxide.parsePrecious",
                 "GIT_SHALLOW_FILE gitoxide.core.shallowFile"] {
        let name, key, _ = split_once(pair, ' ');
        if !environment_text(name, value) || !config_room(c, pair.len+value.len) { continue; }
        let k = split_key(key);
        let from = c.bytes.len;
        c.bytes.append(key);
        c.sections.push(ConfigSection {
            name: from, name_end: from+k.dot, sub: from+k.dot+1, sub_end: if k.last > k.dot { from+k.last } else { -1 },
            source: ConfigSource.Override,
        });
        push_entry(c, c.sections.len-1, key[k.last+1..], value, false, false);
    }
}

fn system_config(out: u8[>..]&) -> bool {
    var value: u8[>..] = [];
    if env("GIT_CONFIG_NOSYSTEM", value) {
        let off, ok = parse_boolean(value);
        if ok && off { return false; }
    }
    if !env("GIT_CONFIG_SYSTEM", out) { out.append("/etc/gitconfig"); }
    true
}

fn read_global_config(c: Config&) -> bool {
    var file: u8[>..] = [];
    if system_config(file) && !read_config(c, file, ConfigSource.System, true) { return false; }
    var global: u8[>..] = [];
    // One file replaces both locations of the user.
    if env("GIT_CONFIG_GLOBAL", global) { return global == file || read_config(c, global, ConfigSource.Git, true); }
    if xdg_file("config", global) && !read_config(c, global, ConfigSource.Git, true) { return false; }
    var home: u8[>..] = [];
    if !home_directory(home) { return true; }
    file.clear();
    path::join(home, ".gitconfig", file);
    return file == global || read_config(c, file, ConfigSource.User, true);
}

// What a repository says about its own layout. Bare is Setting.Missing
// without core.bare.
struct RepoFormat { bare: Setting = Setting.Missing, sha256: bool = false }

// Only the files of the repository decide its format, before includes.
fn read_format(c: const Config&, from: i64, format: RepoFormat&) -> const u8[:] {
    var version = c.bytes[0..0];
    var kind = version;
    var has_version = false;
    var has_kind = false;
    for s in c.sections[from..] {
        if has_subsection(s) { continue; }
        if same_name(section_name(c, s), "core") {
            let value, ok = section_value(c, s, "repositoryformatversion");
            if ok { version = value; has_version = true; }
            let id = last_entry(c, s, "bare");
            if id >= 0 {
                let e = c.entries[id];
                let bare, _ = parse_boolean(c.bytes[e.value..e.value_end]);
                format.bare = if e.implicit || bare { Setting.On } else { Setting.Off };
            }
        } else if same_name(section_name(c, s), "extensions") {
            let value, ok = section_value(c, s, "objectformat");
            if ok { kind = value; has_kind = true; }
        }
    }
    let n, ok = parse_integer(version);
    if has_version && !ok { return "Invalid core.repositoryFormatVersion"; }
    if n != 0 && n != 1 { return "Unsupported repository format version"; }
    if !has_kind { return ""; }
    if n == 0 { return "extensions.objectFormat requires repository format version 1"; }
    format.sha256 = same_name(kind, "sha256");
    return if format.sha256 || same_name(kind, "sha1") { "" } else { "Unsupported object format" };
}

fn local_flag(c: const Config&, from: i64, name: const u8[:], key: const u8[:]) -> bool {
    var on = false;
    for s in c.sections[from..] {
        if has_subsection(s) || !same_name(section_name(c, s), name) { continue; }
        let id = last_entry(c, s, key);
        if id < 0 { continue; }
        let e = c.entries[id];
        let value, _ = parse_boolean(c.bytes[e.value..e.value_end]);
        on = e.implicit || value;
    }
    on
}

// Load every layer for an opened repository. branch is the full name HEAD
// points to, or empty. Trust covers only the files inside the repository.
// The absolute paths have no trailing separator.
fn load_config(c: Config&, common_dir: const u8[:], git_dir: const u8[:], branch: const u8[:],
               trusted: bool, layout: RepoFormat&) -> bool {
    clear_config(c);
    layout = RepoFormat {};
    if !read_global_config(c) { return false; }
    let local = c.sections.len;
    var file: u8[>..] = [];
    path::join(common_dir, "config", file);
    if !read_config(c, file, ConfigSource.Local, trusted) { return false; }
    let problem = read_format(c, local, layout);
    if problem.len > 0 { c.failure.append(problem); return false; }
    if local_flag(c, local, "extensions", "worktreeConfig") {
        file.clear();
        path::join(git_dir, "config.worktree", file);
        if !read_config(c, file, ConfigSource.Worktree, trusted) { return false; }
    }
    var x = IncludeContext {};
    x.git_dir.append(git_dir);
    x.branch.append(branch);
    if !resolve_includes(c, 0, 0, 0, x) || !read_environment(c, x) { return false; }
    read_overrides(c);
    true
}

// core.worktree applies only when it comes from a trusted file below the
// git directory. Relative paths start there. The second result reports a
// path that cannot be interpolated.
fn configured_worktree(c: const Config&, git_dir: const u8[:], out: u8[>..]&) -> bool, bool {
    var file: u8[>..] = [];
    for n in c.sections.len {
        let s = c.sections[c.sections.len-1-n];
        if !trusted_section(s) || has_subsection(s) || !same_name(section_name(c, s), "core") { continue; }
        file.clear();
        if s.file == s.file_end || !normalize_path(section_file(c, s), "", file) || !path::in_tree(file, git_dir) { continue; }
        let value, ok = section_value(c, s, "worktree");
        if !ok { continue; }
        var name: u8[>..] = [];
        if !interpolate_path(value, name) { return false, false; }
        return normalize_path(name, git_dir, out), true;
    }
    return false, true;
}

fn safe_directory(c: const Config&, name: const u8[:]) -> bool {
    var real: u8[>..] = [];
    if !real_path(name, real) { real.clear(); real.append(name); }
    var safe = false;
    var text: u8[>..] = [];
    for s in c.sections {
        let user = s.source == ConfigSource.System || s.source == ConfigSource.Git || s.source == ConfigSource.User;
        if !user || has_subsection(s) || !same_name(section_name(c, s), "safe") { continue; }
        var id = s.first;
        while id >= 0 {
            let e = c.entries[id];
            id = e.next;
            if !same_name(c.bytes[e.key..e.key_end], "directory") { continue; }
            let value = c.bytes[e.value..e.value_end];
            if value == "*" { safe = true; continue; }
            // An empty value clears the earlier ones.
            if value.len == 0 { safe = false; continue; }
            text.clear();
            if safe { continue; }
            if !interpolate_path(value, text) { text.append(value); }
            if text[0] != '/' { continue; }
            if ends_with(text, "/*") { safe = path::in_tree(real, path::parent(text)); }
            else { safe = path::same_components(text, real); }
        }
    }
    safe
}

// The user can list repositories whose configuration is safe despite the
// trust they were opened with.
fn trust_safe_directories(c: Config&, dir: const u8[:]) {
    let safe = safe_directory(c, dir);
    // All sections of a file share its name.
    var checked = -1;
    var trusted = false;
    for i in c.sections.len {
        let s = c.sections[i];
        if trusted_section(s) || s.file == s.file_end { continue; }
        if s.file != checked {
            let file = section_file(c, s);
            checked = s.file;
            trusted = (safe && path::in_tree(file, dir)) || safe_directory(c, file);
        }
        if trusted { c.sections[i].trusted = true; }
    }
}
