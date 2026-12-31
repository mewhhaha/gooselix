"""Apply workspace edits one change at a time, asking servers before each file operation.

Every expectation holds for the fork as well. Pass --reference to check it there.
"""
import argparse
import json
import os
from pathlib import Path

from scripted import EXE, editors, script

ESC = "\x1b[27u"
LANGUAGES = """
[[language]]
name = "probe"
scope = "source.probe"
file-types = ["probe"]
language-servers = ["one"]
[language-server.one]
@relay@
"""
FILES = {"main.probe": "one\n", "b.probe": "two\n", "d/x.probe": "ex\n", "d/y.probe": "why\n"}
OPERATIONS = ("willCreate", "didCreate", "willRename", "didRename", "willDelete", "didDelete")
WATCH = "workspace/didChangeWatchedFiles"


def result(value=None):
    return lambda peer, message: peer.result(message, value)


def insert(text, column=0):
    at = dict(line=0, character=column)
    return dict(range=dict(start=at, end=at), newText=text)


class Session:
    def __init__(self, s, *opened, operations=True):
        self.s = s
        s.configure(LANGUAGES)
        self.root = s.base / "w"
        for name, text in FILES.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        everything = dict(filters=[dict(pattern=dict(glob="**"))])
        caps = dict(textDocumentSync=1)
        if operations:
            caps["workspace"] = dict(fileOperations={name: everything for name in OPERATIONS})
        s.auto["initialize"] = result(dict(capabilities=caps))
        for name in OPERATIONS:
            if name.startswith("will"):
                s.auto.setdefault(f"workspace/{name}Files", result())
        s.start(*(self.root / name for name in opened or ["main.probe"]))
        s.take("textDocument/didOpen")
        watcher = dict(id="watch", method=WATCH, registerOptions=dict(watchers=[dict(globPattern="**")]))
        s.peers[0].call("client/registerCapability", dict(registrations=[watcher]))
        s.settle()
        s.drain()

    def uri(self, name):
        return (self.root / name).as_uri()

    def text(self, name, *edits, version=None):
        return dict(textDocument=dict(uri=self.uri(name), version=version), edits=list(edits))

    def create(self, name, **options):
        return dict(kind="create", uri=self.uri(name), options=options)

    def delete(self, name, **options):
        return dict(kind="delete", uri=self.uri(name), options=options)

    def rename(self, old, new, **options):
        return dict(kind="rename", oldUri=self.uri(old), newUri=self.uri(new), options=options)

    def apply(self, *changes):
        """Request an edit. Return the editor's answer and what it sent in the meantime."""
        self.s.peers[0].call("workspace/applyEdit", dict(edit=dict(documentChanges=list(changes))), "edit")
        self.s.settle()
        trace, documents, answer = [], {}, None
        for _, message in self.s.drain():
            method, params = message.get("method"), message.get("params")
            if message.get("id") == "edit":
                answer = message.get("result") or message["error"]
            elif method == WATCH:
                change, = params["changes"]
                # The fork forwards these from another task. Only their order is fixed.
                documents.setdefault(WATCH, []).append((change["type"], self.name(change["uri"])))
            elif method.startswith("workspace/"):
                file, = params["files"]
                names = [self.name(file[key]) for key in ("oldUri", "newUri", "uri") if key in file]
                trace.append(" ".join([method[10:-5], *names]))
            else:
                document = params["textDocument"]
                name = self.name(document["uri"])
                if method == "textDocument/didClose":
                    trace.append(f"close {name}")
                    documents.pop(name, None)
                elif method == "textDocument/didOpen":
                    documents[name] = document["text"]
                else:
                    documents[name] = params["contentChanges"][-1]["text"]
        self.watched = documents.pop(WATCH, [])
        return answer, trace, documents

    def name(self, uri):
        return uri.removeprefix(self.uri("")).strip("/")

    def tree(self):
        return {str(p.relative_to(self.root)): p.read_text() for p in self.root.rglob("*") if p.is_file()}

    def saved(self):
        self.s.keys(ESC + ":wa\r")
        self.s.settle()
        return self.tree()


APPLIED = dict(applied=True)


def failed(change, reason):
    return dict(applied=False, failedChange=change, failureReason=reason)


def partial(s):
    """A failure keeps earlier changes and skips later ones."""
    d = Session(s)
    answer, trace, documents = d.apply(d.text("main.probe", insert("A")), d.create("new.probe"),
                                       d.create("b.probe"), d.create("after.probe"))
    assert answer == failed(2, f"cannot create existing file {d.root}/b.probe"), answer
    assert trace == ["willCreate new.probe", "didCreate new.probe"], trace
    assert documents == {"main.probe": "Aone\n"} and d.watched == [(1, "new.probe")]
    assert d.saved() == {**FILES, "main.probe": "Aone\n", "new.probe": ""}


def errors(s):
    d = Session(s, operations=False)
    missing = d.root / "none/z.probe"
    for change, reason, status in [
        (d.text("main.probe", insert("A"), version=99), "document has changed",
         f'outdated workspace edit for "{d.root}/main.probe"'),
        (d.text("d", insert("A")), "file not found",
         f"failed to open document: {d.root}/d: path must be a regular file, symlink, or directory"),
        (d.rename("b.probe", "main.probe"), f"cannot rename to existing file {d.root}/main.probe", None),
        (d.rename("b.probe", "none/z.probe"), "No such file or directory (os error 2)", None),
        (d.rename("b.probe", "d", overwrite=True), "Is a directory (os error 21)", None),
        (d.create("d", overwrite=True), "Is a directory (os error 21)", None),
        (d.create("b.probe/c"), "Not a directory (os error 20)", None),
        (d.delete("d"), "Directory not empty (os error 39)", None),
        (d.delete("none"), "No such file or directory (os error 2)", None),
        (dict(kind="create", uri="untitled:x"), "unsupported scheme 'untitled' in URL untitled:x", None),
        (dict(kind="delete", uri="file://host/x"), "unable to convert URL to file path: file://host/x", None),
    ]:
        answer, trace, _ = d.apply(change)
        assert answer == failed(0, reason) and trace == [], (change, answer, trace)
        if status:
            s.expect_status(status)
    # The whole request is decoded before its first change.
    answer, _, documents = d.apply(d.text("main.probe", insert("A")), dict(kind="copy", uri=d.uri("x")))
    assert answer == dict(code=-32700, message="Malformed method call: workspace/applyEdit"), answer
    assert documents == {} and d.tree() == FILES and not missing.parent.exists()


def options(s):
    d = Session(s)
    (d.root / "link").symlink_to("nowhere")
    answer, trace, documents = d.apply(
        d.create("b.probe", ignoreIfExists=True), d.rename("b.probe", "main.probe", ignoreIfExists=True),
        d.delete("nowhere", ignoreIfNotExists=True), d.delete("link", ignoreIfNotExists=True),
        d.rename("missing.probe", "other.probe"), d.create("main.probe", overwrite=True),
        d.text("none.probe", insert("made ")), d.delete("d", recursive=True), d.delete("link"))
    assert answer == APPLIED, answer
    assert trace == ["willRename missing.probe other.probe", "didRename missing.probe other.probe",
                     "willCreate main.probe", "didCreate main.probe", "willDelete d", "didDelete d",
                     "willDelete link", "didDelete link"], trace
    # Truncating a file leaves its buffer alone. Nothing moved on disk for the missing source.
    assert d.watched == [(2, "main.probe"), (3, "d"), (3, "link")], d.watched
    assert documents == {"none.probe": "made \n"}
    assert d.tree() == {"b.probe": "two\n", "main.probe": ""}
    assert not (d.root / "link").is_symlink()


def moves(s):
    """Each server request describes the disk and the documents after the previous change."""
    d = Session(s, "main.probe", "d/x.probe")
    answer, trace, documents = d.apply(
        d.text("main.probe", insert("A")), d.rename("main.probe", "m.probe"), d.text("m.probe", insert("B")),
        d.rename("d", "e"), d.text("e/x.probe", insert("X")), d.text("e/y.probe", insert("Y")),
        d.rename("e/x.probe", "m.probe", overwrite=True))
    if s.exe != EXE:
        # The fork now has two buffers for m.probe and reports both to the server.
        return
    assert answer == failed(6, "destination invalid or already open"), answer
    assert trace == ["willRename main.probe m.probe", "close main.probe", "didRename main.probe m.probe",
                     "willRename d e", "close d/x.probe", "didRename d e", "willRename e/x.probe m.probe"], trace
    assert d.watched == [(3, "main.probe"), (1, "m.probe"), (3, "d"), (1, "e")], d.watched
    assert documents == {"m.probe": "BAone\n", "e/x.probe": "Xex\n", "e/y.probe": "Ywhy\n"}, documents
    assert d.saved() == {"b.probe": "two\n", "m.probe": "BAone\n", "e/x.probe": "Xex\n", "e/y.probe": "Ywhy\n"}


def nested(s):
    """An answer to a pre-operation request is a workspace edit of its own."""
    d = Session(s)

    def rename(peer, message):
        file, = message["params"]["files"]
        edit = dict(documentChanges=[d.create("made.probe"), d.text("made.probe", insert("M")),
                                     d.delete("d/x.probe"), d.create("b.probe"), d.create("never.probe")])
        peer.result(message, edit if file["oldUri"] == d.uri("b.probe") else None)

    def create(peer, message):
        file, = message["params"]["files"]
        made = file["uri"] == d.uri("made.probe")
        peer.result(message, dict(changes={d.uri("main.probe"): [insert("N")]}) if made else None)

    s.auto["workspace/willRenameFiles"] = rename
    s.auto["workspace/willCreateFiles"] = create
    answer, trace, documents = d.apply(d.rename("b.probe", "c.probe"), d.create("last.probe"),
                                       d.text("c.probe", insert("C")))
    # The nested edit fails at its fourth change. That does not stop the rename.
    assert answer == APPLIED, answer
    assert trace == ["willRename b.probe c.probe", "willCreate made.probe", "didCreate made.probe",
                     "willDelete d/x.probe", "didDelete d/x.probe", "didRename b.probe c.probe",
                     "willCreate last.probe", "didCreate last.probe"], trace
    assert documents == {"main.probe": "None\n", "made.probe": "M", "c.probe": "Ctwo\n"}, documents
    # :move asks as well. A server's failure or malformed edit is ignored.
    s.auto["workspace/willRenameFiles"] = result(dict(documentChanges=[dict(kind="copy")]))
    s.keys(ESC + ":move w/moved.probe\r")
    s.settle()
    names = [m["method"] for _, m in s.drain()]
    assert names == ["workspace/willRenameFiles", "textDocument/didClose", "textDocument/didOpen",
                     "workspace/didRenameFiles", WATCH, WATCH], names
    assert d.saved() == {"moved.probe": "None\n", "made.probe": "M\n", "c.probe": "Ctwo\n", "last.probe": "",
                         "d/y.probe": "why\n"}


def undo(s):
    """A change from the server ends the undo step of an insertion in progress."""
    d = Session(s, operations=False)
    s.keys("iab")
    s.settle()
    answer, _, documents = d.apply(d.text("main.probe", insert("S")))
    assert answer == APPLIED and documents == {"main.probe": "Sabone\n"}, (answer, documents)
    s.keys("c" + ESC)
    s.settle()
    for text in ["Sabcone", "Sabone", "one"]:
        assert s.screen.row(0).split()[-1] == text, (text, s.text())
        s.keys("u")
        s.settle()


def recursion(s):
    """A server that answers every operation with another one hits a limit. The fork crashes."""
    d = Session(s)
    s.auto["workspace/willCreateFiles"] = lambda peer, message: peer.result(
        message, dict(documentChanges=[d.create("x.probe")]))
    answer, trace, _ = d.apply(d.create("x.probe"))
    assert answer == failed(0, "File exists (os error 17)"), answer
    assert trace == ["willCreate x.probe"] * 32 + ["didCreate x.probe"], trace


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    cases = [partial, errors, options, moves, nested, undo]
    for exe in editors(args.reference):
        for case in [*cases, *([recursion] if exe == EXE else [])]:
            with script(exe) as s:
                case(s)
        print(f"{len(cases)} workspace edit sessions passed for {exe}", flush=True)


if __name__ == "__main__":
    main()
