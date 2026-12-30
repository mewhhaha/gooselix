// helix-view/src/document.rs::workspace_root. Retain the workspace of
// each path across :cd, including a scratch buffer's original workspace.
// Split views and files under the same root share the stored path.
namespace editor;
import view.editor;
import stdx.path;

struct Workspace {
    first: i64,
    past: i64,
}

fn remember_workspace(e: Editor&, file: const u8[:]) -> i64 {
    var root: u8[>..] = [];
    if file.len > 0 && file[0] == '/' { path::workspace(path::parent(file),root); }
    else { root.append(e.root); }
    for entry,id in e.workspaces {
        if e.workspace_names[entry.first..entry.past] == root { return id; }
    }
    let first = e.workspace_names.len;
    e.workspace_names.append(root);
    e.workspaces.push(Workspace { first: first, past: e.workspace_names.len });
    e.workspaces.len-1
}

fn workspace_of(e: const Editor&, doc: i64) -> const u8[:] {
    if doc < 0 || e.docs[doc].workspace < 0 { return e.root[..]; }
    let entry = e.workspaces[e.docs[doc].workspace];
    e.workspace_names[entry.first..entry.past]
}
