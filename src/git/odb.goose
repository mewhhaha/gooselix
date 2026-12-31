// The object database: packs and loose objects of a repository and of
// its alternates, searched in the order of gix-odb.
namespace git;

import std;
import platform.linux;
import stdx.path;
import stdx.remove;
import git.files;
import git.hash;
import git.inflate;
import git.loose;
import git.pack;
import git.refs;
import git.store;

// gix-quote's undo of C-style quotes, with exactly three octal digits.
// Bytes after the closing quote are ignored.
fn unquote(text: const u8[:], out: u8[>..]&) -> bool {
    var at = 1;
    while at < text.len && text[at] != '"' {
        if text[at] != '\\' { out.push(text[at]); at++; continue; }
        if at+1 == text.len { return false; }
        let c = text[at+1];
        at += 2;
        if c >= '0' && c <= '3' {
            if at+2 > text.len { return false; }
            let high = text[at]-'0';
            let low = text[at+1]-'0';
            if high > 7 || low > 7 { return false; }
            out.push((c-'0')*64+high*8+low);
            at += 2;
            continue;
        }
        let i = find("nrtabvf\"\\",[c]);
        if i < 0 { return false; }
        out.push("\n\r\t\x07\x08\x0b\x0c\"\\"[i]);
    }
    true
}

fn list_alternates(repo: Repo&, dir: Span, seen: u8[>..]&, pending: Span[>..]&) -> bool {
    var name: u8[>..] = [];
    path::join(in_text(repo,dir),"info/alternates",name);
    var text: u8[>..] = [];
    let status = read_all(name,text);
    if status < 0 { return status == ENOENT; }
    for line in split(text,'\n') {
        if line.len == 0 || line[0] == '#' { continue; }
        var other: u8[>..] = [];
        if line[0] == '"' {
            if !unquote(line,other) { return false; }
        } else { other.append(line); }
        // Relative names always start at the objects of this repository.
        var full: u8[>..] = [];
        path::join(in_text(repo,repo.object_dirs[0]),other,full);
        var real: u8[>..] = [];
        if !real_path(full,real) { return false; }
        for old in split(seen,'\x00') { if old == real[..] { return false; } }
        seen.append(real);
        seen.push(0);
        pending.push(add_text(repo,full,""));
    }
    true
}

fn open_objects(repo: Repo&) -> bool {
    repo.kept_text = 0;
    close_packs(repo);
    repo.object_dirs.clear();
    repo.object_dirs.push(add_text(repo,repo.common_dir,"/objects"));
    var seen: u8[>..] = [];
    if !real_path(in_text(repo,repo.object_dirs[0]),seen) { return false; }
    seen.push(0);
    var pending: Span[>..] = [];
    if !list_alternates(repo,repo.object_dirs[0],seen,pending) { return false; }
    while pending.len > 0 {
        let dir = pending.pop();
        if !list_alternates(repo,dir,seen,pending) { return false; }
        repo.object_dirs.push(dir);
    }
    repo.kept_text = repo.text.len;
    list_packs(repo);
    true
}

fn regular_size(name: const u8[:], follow: bool) -> i64 {
    let meta = path::metadata(name,follow);
    if meta.exists && meta.mode & 0xf000 == 0x8000 { meta.size } else { -1 }
}

fn add_pack(repo: Repo&, dir: const u8[:], stem: const u8[:]) {
    let file = add_text(repo,dir,stem);
    repo.text.append(".pack");
    repo.packs.push(StoreFile { path:Span { start:file.start, end:repo.text.len } });
}

fn list_packs(repo: Repo&) {
    for span in repo.object_dirs {
        var dir: u8[>..] = [];
        dir.append(in_text(repo,span));
        dir.append("/pack/");
        var multi: u8[>..] = [];
        let path = add_text(repo,dir,"multi-pack-index");
        let size = regular_size(in_text(repo,path),false);
        if size >= 0 && repo.multi_pack {
            var index = PackIndex { file:StoreFile { path:path, size:size }, pack:repo.packs.len };
            if open_multi(repo,index,multi) {
                repo.indexes.push(index);
                for name in split(multi[..max(0,multi.len-1)],'\x00') {
                    let dot = path::last_separator(name,'.');
                    add_pack(repo,dir,if dot > 0 { name[..dot] } else { name });
                }
            } else { close_file(repo,index.file); }
        }
        let _ = disk::every_entry(dir,path::metadata(dir)) { name =>
            if ends_with(name,".idx") && name.len > 4 && !listed(multi,name) {
                let mark = repo.text.len;
                let file = add_text(repo,dir,name);
                let bytes = regular_size(in_text(repo,file),false);
                let pack = repo.packs.len;
                add_pack(repo,dir,name[..name.len-4]);
                if bytes >= 0 && regular_size(in_text(repo,repo.packs[pack].path),true) >= 0 {
                    repo.indexes.push(PackIndex { file:StoreFile { path:file, size:bytes }, pack:pack });
                } else {
                    let _ = repo.packs.pop();
                    repo.text.pop_n(repo.text.len-mark);
                }
            }
            true
        };
    }
    // The largest pack is the most likely one to have an object.
    sort(repo.indexes) { a,b => a.file.size > b.file.size };
}

fn listed(names: const u8[:], name: const u8[:]) -> bool {
    for part in split(names,'\x00') { if part == name { return true; } }
    false
}

// Find a packed object. Return pack -1 if there is none, and otherwise
// try the same index first the next time.
fn find_packed(repo: Repo&, id: Id) -> i64, i64 {
    for i in repo.indexes.len {
        let index .= repo.indexes[i];
        if !open_index(repo,index) { continue; }
        let position = find_name(repo,index,id);
        if position < 0 { continue; }
        let pack, offset = entry_offset(repo,index,position);
        if i > 0 {
            let hit = repo.indexes[i];
            repo.indexes[i] = repo.indexes[0];
            repo.indexes[0] = hit;
        }
        return pack,if pack < 0 { -1 } else { offset };
    }
    return -1,0;
}

fn any_loose(repo: Repo&, id: Id, out: u8[>..]&) -> Kind {
    for dir in repo.object_dirs {
        let kind = read_loose(repo,in_text(repo,dir),id,out);
        if kind != Kind.Missing { return kind; }
    }
    Kind.Missing
}

fn tree_slot(pack: i64, offset: i64) -> i64 {
    ((hash(offset)+(pack as u64))%CACHED_TREES) as i64
}

// Neighbouring trees share the bases of their deltas. Dropping all of
// them at once keeps the limit without tracking their age.
fn make_room(repo: Repo&, size: i64) -> bool {
    if size > TREE_CACHE_LIMIT/16 { return false; }
    if repo.trees.len+size > TREE_CACHE_LIMIT {
        for &slot in repo.slots { slot = Cached {}; }
        repo.trees.clear();
    }
    true
}

fn remember_tree(repo: Repo&, link: Link, data: const u8[:]) {
    let start = repo.trees.len;
    repo.trees.append(data);
    repo.slots[tree_slot(link.pack,link.offset)] =
        Cached { pack:link.pack, offset:link.offset, data:Span { start:start, end:repo.trees.len } };
}

// Follow the chain of deltas from an entry to an object that is stored
// whole, and collect the deltas. Put that object into out.
fn read_base(repo: Repo&, first: i64, start: i64, out: u8[>..]&) -> Kind {
    var pack = first;
    var offset = start;
    let limit = size_limit(repo);
    repo.links.clear();
    repo.deltas.clear();
    // Bases named by object can form a cycle. Compare with an entry that
    // is moved ahead whenever the chain has doubled.
    var seen = Link { pack:-1, offset:0, delta:Span {} };
    var renewal = 1;
    loop {
        let cached = repo.slots[tree_slot(pack,offset)];
        if cached.pack == pack && cached.offset == offset {
            out.clear();
            out.append(repo.trees[cached.data.start..cached.data.end]);
            return Kind.Tree;
        }
        let file .= repo.packs[pack];
        if !open_pack(repo,file) || offset < 12 || offset >= file.size { return Kind.Broken; }
        open_stream(repo.stream,file.fd,offset,file.size);
        let head = entry_head(repo,offset);
        if head.entry == Entry.Bad || head.size > limit ||
           !possible_size(head.size,file.size-offset) { return Kind.Broken; }
        if head.entry == Entry.Object {
            out.clear();
            out.resize(head.size,0);
            let n, status = inflate(repo.stream,out[..]);
            return if n == head.size && status == Inflated.End { head.kind } else { Kind.Broken };
        }
        let at = repo.deltas.len;
        if at+head.size > limit { return Kind.Broken; }
        repo.deltas.resize(at+head.size,0);
        let n, status = inflate(repo.stream,repo.deltas[at..]);
        if n != head.size || status != Inflated.End { return Kind.Broken; }
        repo.links.push(Link { pack:pack, offset:offset, delta:Span { start:at, end:repo.deltas.len } });
        if head.entry == Entry.Offset { offset = head.base; continue; }

        if pack == seen.pack && offset == seen.offset { return Kind.Broken; }
        if repo.links.len >= renewal { seen = repo.links[repo.links.len-1]; renewal = repo.links.len*2; }
        pack, offset = find_packed(repo,head.name);
        if offset < 0 { return Kind.Broken; }
        if pack < 0 {
            let kind = any_loose(repo,head.name,out);
            return if kind == Kind.Missing { Kind.Broken } else { kind };
        }
    }
}

// The most that the deltas of one object may write. A few bytes per delta
// can copy the whole base, without end in practice.
let REBUILD_LIMIT = 1 << 35;

fn read_packed(repo: Repo&, pack: i64, offset: i64, out: u8[>..]&) -> Kind {
    let kind = read_base(repo,pack,offset,out);
    if !is_object(kind) { return kind; }
    let limit = size_limit(repo);
    // Rebuild from out into work and back again.
    var swapped = false;
    var written = 0;
    for n in repo.links.len {
        let link = repo.links[repo.links.len-1-n];
        let delta = repo.deltas[link.delta.start..link.delta.end];
        let ok = if swapped { apply_delta(repo.work,delta,out,limit) } else { apply_delta(out,delta,repo.work,limit) };
        swapped = !swapped;
        written += if swapped { repo.work.len } else { out.len };
        if !ok || written > REBUILD_LIMIT { return Kind.Broken; }
        if kind == Kind.Tree && make_room(repo,if swapped { repo.work.len } else { out.len }) {
            remember_tree(repo,link,if swapped { repo.work[..] } else { out[..] });
        }
    }
    if swapped { out.clear(); out.append(repo.work); }
    kind
}

fn read_stored(repo: Repo&, id: Id, out: u8[>..]&) -> Kind {
    let pack, offset = find_packed(repo,id);
    if offset < 0 { return Kind.Broken; }
    if pack < 0 { any_loose(repo,id,out) } else { read_packed(repo,pack,offset,out) }
}

// Read an object by its name. A repack may have moved it since the
// packs were listed.
fn read_object(repo: Repo&, name: Id, out: u8[>..]&) -> Kind {
    let id = replaced(repo,name);
    repo.lost = false;
    let kind = read_stored(repo,id,out);
    if is_object(kind) || (kind == Kind.Broken && !repo.lost) { return kind; }
    close_packs(repo);
    list_packs(repo);
    read_stored(repo,id,out)
}
