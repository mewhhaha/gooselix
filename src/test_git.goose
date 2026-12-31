// Library checks for tests/services/git_library.py. Each request is a
// line with a command and tab-separated arguments.
import std;
import os;
import git.config;
import git.glob;
import stdx.path;

fn dump_config(common: const u8[:], git_dir: const u8[:], branch: const u8[:], trusted: bool, out: u8[>..]&) {
    var c = git::Config {};
    var layout = git::RepoFormat {};
    if !git::load_config(c,common,git_dir,branch,trusted,layout) { out.append("error\n"); return; }
    if !trusted { git::trust_safe_directories(c,path::parent(git_dir)); }
    for s in c.sections {
        format(out,"[",git::section_name(c,s),"]",if git::has_subsection(s) { "+" } else { "-" },git::subsection_name(c,s),
              if git::trusted_section(s) { " trusted\n" } else { "\n" });
        var id = s.first;
        while id >= 0 {
            let next = c.entries[id].next;
            let e = c.entries[git::last_entry(c,s,c.bytes[c.entries[id].key..c.entries[id].key_end])];
            format(out,c.bytes[e.key..e.key_end],if e.implicit { "\n" } else { "=" });
            if !e.implicit { format(out,c.bytes[e.value..e.value_end],"\0\n"); }
            id = next;
        }
    }
}

fn main() {
    var out: u8[>..] = [];
    defer { write_stdout(out); }
    var command: u8[>..] = [];
    arg(1,command);
    if command == "config" {
        var a: u8[>..] = [];
        var b: u8[>..] = [];
        var d: u8[>..] = [];
        arg(2,a);
        arg(3,b);
        arg(4,d);
        dump_config(a,b,d,arg_count() > 5,out);
    }
    if command == "wild" {
        var text: u8[>..] = [];
        read_stdin(text);
        var pattern: u8[>..] = [];
        var i = 0;
        // Triples of flags, pattern and value, each ended by NUL.
        var flags = 0;
        for part in split(text,0) {
            if i%3 == 0 && part.len > 0 { flags = (part[0] as i64)-'0'; }
            if i%3 == 1 { pattern.clear(); pattern.append(part); }
            if i%3 == 2 { format(out,if git::wildmatch(pattern,part,(flags&1) != 0,(flags&2) != 0) { "1" } else { "0" }); }
            i++;
        }
    }
}
