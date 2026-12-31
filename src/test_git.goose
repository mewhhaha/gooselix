// Library checks for tests/services/git_library.py. Each request is a
// line with a command and tab-separated arguments.
import std;
import os;
import git.config;
import git.glob;
import git.ignore;
import git.attributes;
import git.filter;
import git.hash;
import git.index;
import git.repository;
import git.changes;
import git.status;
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

// A worktree with config, but without objects.
fn open_worktree(repo: git::Repo&, c: git::Config&, root: const u8[:]) -> bool {
    repo.work_dir.append(root);
    repo.has_work_dir = true;
    path::join(root,".git",repo.git_dir);
    repo.common_dir.append(repo.git_dir);
    var layout = git::RepoFormat {};
    return git::load_config(c,repo.common_dir,repo.git_dir,"",true,layout);
}

// Each path starts with d for a directory or f for a file.
fn check_ignores(root: const u8[:], out: u8[>..]&) {
    var repo = git::Repo {};
    var c = git::Config {};
    var stack = git::IgnoreStack {};
    var map = git::BlobMap {};
    var input: u8[>..] = [];
    read_stdin(input);
    if !open_worktree(repo,c,root) || !git::open_ignores(stack,c,repo.common_dir) { out.append("error\n"); return; }
    for line in split(input,0) {
        if line.len == 0 { continue; }
        let file = line[1..];
        let slash = max(0,path::last_separator(file,'/'));
        if !git::enter_ignores(stack,repo,map,file[..slash]) { out.append("error\n"); return; }
        out.append(if git::ignored(stack,file,line[0] == 'd') { "1" } else { "0" });
    }
}

fn check_attributes(root: const u8[:], out: u8[>..]&) {
    var repo = git::Repo {};
    var c = git::Config {};
    var stack = git::AttributeStack {};
    var map = git::BlobMap {};
    var input: u8[>..] = [];
    read_stdin(input);
    if !open_worktree(repo,c,root) || !git::open_attributes(stack,c,repo.common_dir) { out.append("error\n"); return; }
    for file in split(input,0) {
        if file.len == 0 { continue; }
        if !git::find_attributes(stack,repo,map,file) { out.append("error\n"); return; }
        for name in git::SELECTED {
            let state = git::attribute_state(stack,name);
            if state == git::State.Set { out.push('+'); }
            if state == git::State.Unset { out.push('-'); }
            if state == git::State.Unspecified { out.push('!'); }
            if state == git::State.Value { out.push('='); out.append(git::attribute_value(stack,name)); }
        }
        out.push(0);
    }
}

fn index_id(index: const git::Index&, file: const u8[:]) -> git::Id {
    for e in index.entries { if git::entry_path(index,e) == file { return e.id; } }
    git::Id {}
}

// Lines of c for a file to clean or s for a blob to smudge, its path and
// its bytes in hexadecimal, separated by tabs.
fn check_filters(root: const u8[:], out: u8[>..]&) {
    var repo = git::Repo {};
    var c = git::Config {};
    var f = git::Filters {};
    var stack = git::AttributeStack {};
    var map = git::BlobMap {};
    var index = git::Index {};
    var input: u8[>..] = [];
    var error: u8[>..] = [];
    var data: u8[>..] = [];
    var made: u8[>..] = [];
    read_stdin(input);
    if !git::discover(repo,c,root,true) || git::read_index(repo,c,index) < 0 { out.append("cannot open\n"); return; }
    if !git::open_filters(f,stack,repo,c,true,error) { format(out,"error ",error,"\n"); return; }
    for line in split(input,'\n') {
        if line.len == 0 { continue; }
        let tab = find(line[2..],"\t")+2;
        let file = line[2..tab];
        error.clear();
        data.clear();
        made.clear();
        var i = tab+1;
        while i < line.len { data.push((git::hex_value(line[i])*16+git::hex_value(line[i+1])) as! u8); i += 2; }
        let v,ok = git::conversion_at(f,stack,repo,map,file,error);
        let id = index_id(index,file);
        if ok && line[0] == 'c' && git::to_git(f,repo,v,file,id,data,error) { made.append(data); }
        if ok && line[0] == 's' {
            let _ = git::to_worktree(f,v,file,data,made,error);
        }
        if error.len > 0 { format(out,"error ",error); } else { wrt::digest_hex(made,out); }
        out.push('\n');
    }
    git::close_drivers(f);
}

fn print_changes(name: const u8[:], c: const git::Changes&, out: u8[>..]&) {
    for change,i in c.list {
        if change.kind == git::Found.Consumed { continue; }
        let kind = match change.kind {
            Added => "added", Deleted => "deleted", Modified => "modified", Conflict => "conflict",
            Untracked => "untracked", Renamed => "renamed", Consumed => "",
        };
        format(out,name," ",kind," ",git::change_path(c,i));
        if change.from >= 0 { format(out,"\t",git::change_path(c,change.from)); }
        out.push('\n');
    }
}

fn print_status(root: const u8[:], trusted: bool, out: u8[>..]&) {
    var staged = git::Changes {};
    var working = git::Changes {};
    var error: u8[>..] = [];
    if !git::scan_status(root,trusted,staged,working,error) { out.append("fatal\n"); return; }
    print_changes("staged",staged,out);
    print_changes("working",working,out);
    if error.len > 0 { format(out,"error ",error,"\n"); }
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
    if command == "ignore" || command == "attributes" || command == "filters" {
        var root: u8[>..] = [];
        arg(2,root);
        if command == "ignore" { check_ignores(root,out); }
        else if command == "filters" { check_filters(root,out); }
        else { check_attributes(root,out); }
    }
    if command == "status" {
        var root: u8[>..] = [];
        arg(2,root);
        print_status(root,arg_count() > 3,out);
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
