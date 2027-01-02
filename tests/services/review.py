"""Ports of helix-term/src/review/tests.rs, including concurrent CLI writers.

By default, uses build/test_review. Add --editor build/gx to check the editor
entry point, or --reference /path/to/helix/hx to compare both CLI output and
serialized sidecars from the same starting state in every fixture.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def normalized(data):
    # Sessions created by two programs need not share an epoch second.
    return re.sub(rb'("(?:created_at|updated_at)":\s*)\d+', rb'\g<1>0', data)


class Repo:
    def __init__(self, path, editor, reference):
        self.root = Path(path)
        self.cmd = ([str(editor.resolve()), "review"] if editor else
                    [str(ROOT / "build/test_review"), "--allow-files", "/",
                     "--allow-env", "*", "--"])
        self.reference = [str(reference.resolve()), "review"] if reference else []
        self.env = dict(os.environ, HELIX_REVIEW_AUTHOR="test author", GIT_CONFIG_GLOBAL=os.devnull)
        self.checked = 0

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, env=self.env,
                                       stderr=subprocess.PIPE, text=True).strip()

    def init(self, files):
        self.git("init", "--initial-branch=main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "maintenance.auto", "false")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "core.autocrlf", "false")
        self.git("config", "core.hooksPath", "/dev/null")
        for path, body in files.items():
            self.write(path, body)
        self.git("add", ".")
        self.git("commit", "-m", "baseline")

    def write(self, name, data):
        file = self.root / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(data if isinstance(data, bytes) else data.encode())
        return file

    def saved(self):
        return {p: p.read_bytes() for p in self.root.rglob("*.review.json*")
                if p.is_file() and not p.is_symlink()}

    def invoke(self, cmd, args, stdin=b""):
        return subprocess.run([*cmd, *args], input=stdin, cwd=self.root, env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15)

    def review(self, *args, error="", stdin=b""):
        self.checked += 1
        if self.reference:
            before = self.saved()
            expected = self.invoke(self.reference, args, stdin)
            after = self.saved()
            for file in after.keys() - before.keys():
                file.unlink()
            for file, data in before.items():
                file.write_bytes(data)
        result = self.invoke(self.cmd, args, stdin)
        if self.reference:
            assert result.returncode == expected.returncode, (args, expected, result)
            # The help and the errors name the command.
            pairs = [(a, b.replace(b"hx review", b"gx review"))
                     for a, b in ((result.stdout, expected.stdout), (result.stderr, expected.stderr))]
            for a, b in pairs:
                assert normalized(a) == normalized(b), (args, a[:600], b[:600])
            actual = self.saved()
            assert actual.keys() == after.keys(), (args, after.keys(), actual.keys())
            for path, data in actual.items():
                assert normalized(data) == normalized(after[path]), (args, path)
        assert result.returncode == int(bool(error)), (args, result.stderr[:500])
        if error:
            assert not result.stdout
            detail = json.loads(result.stderr)["error"]
            assert error in detail, (args, detail)
            return detail
        assert not result.stderr, (args, result.stderr[:500])
        if result.stdout.startswith(b"Local review"):
            return result.stdout.decode()
        return json.loads(result.stdout)


def sessions(r):
    assert "review start" in r.review("--help")
    assert "review start" in r.review("list", "help", "--help")
    r.review("list", error="Specify the source file")
    r.review("start", "f", error="failed to discover")
    r.init({"source.rs": "common\nlet café = old;\n"})
    f = "source.rs"
    base = r.git("rev-parse", "HEAD")
    r.git("branch", "feature")
    r.write(f, "main-only\nlet café = old;\n")
    r.git("commit", "-am", "target moved")
    target = r.git("rev-parse", "HEAD")
    r.git("switch", "feature")
    source = "common\nlet café = new;\n"
    r.write(f, source)
    r.git("commit", "-am", "feature")
    head = r.git("rev-parse", "HEAD")
    pr = "https://example.invalid/pull/42"
    start = ("start", f, "--target", "main", "--pr", pr)
    begin = r.review(*start)["review"]
    rid = begin["id"]
    expected = hashlib.sha256(source.encode()).hexdigest()
    assert begin["snapshot"]["content_hash"] == expected
    assert begin["snapshot"]["base_commit"] == base
    assert begin["snapshot"]["target_commit"] == target
    assert begin["snapshot"]["head_commit"] == head
    assert begin["pr"] == pr
    r.review("add", f, "--line", "2", "--quote", "wrong", "--body", "bad", error="Quoted code")
    add = ("add", f, "--line", "2", "--start-column", "5", "--end-column", "9", "--quote", "café")
    r.review(*add, "--expected-head", "wrong", "--body", "bad", error="HEAD does not match")
    r.review(*add, "--expected-hash", "wrong", "--body", "bad", error="file hash")
    thread = r.review(*add, "--expected-head", head, "--expected-hash", expected,
                      "--body", "--help", "--author", "codex")["thread"]
    assert thread["anchor"]["quote"] == "café"
    assert thread["messages"][0]["text"] == "--help"
    assert thread["messages"][0]["author"] == "codex"
    r.review("add", f, "--side", "base", "--line", "1", "--body", "x", error="removed or replaced")
    second = r.review("add", f, "--side", "base", "--line", "2",
                      "--body-file", "-", stdin=b"deleted\n")["thread"]
    assert second["anchor"]["quote"] == "let café = old;\n"
    assert second["messages"][0]["author"] == "test author"
    assert second["anchor"]["reference"] == "main"
    assert r.review("start", f)["review"]["id"] != rid
    assert not r.review("list", f)["threads"]
    assert len(r.review("list", f, "--all")["threads"]) == 2
    first = r.review("list", f, "--review", rid)
    assert first["threads"][0]["location"]["start_column"] == 5
    r.review("resolve", f, "--thread", "1")
    reply = r.review("reply", f, "--thread", "1", "--body", "help")
    assert reply["message_id"] == 3 and not reply["thread"]["resolved"]
    r.write("note", "edited\n")
    r.review("edit", f, "--message", "3", "--body-file", "note")
    r.review("resolve", f, "--thread", "1")
    assert r.review("list", f, "--all")["threads"][0]["status"] == "resolved"
    r.review("reopen", f, "--thread", "1")
    r.review("remove", f, "--message", "3")
    r.write(f, "💡 added\n" + source)
    r.review(*add, "--review", rid, "--body", "bad", error="Source changed")
    shifted = r.review("list", f, "--review", rid)["threads"][0]
    assert shifted["status"] == "open" and shifted["relocated"]
    assert shifted["location"]["start_line"] == 3
    assert r.review(*start)["review"]["id"] == rid
    refreshed = r.review("list", f)["threads"][0]
    assert refreshed["thread"]["snapshot"] == begin["snapshot"]
    assert refreshed["thread"]["original_anchor"] == thread["original_anchor"]
    r.write(f, "common\nlet tea = old;\n")
    assert r.review("list", f)["threads"][0]["status"] == "outdated"
    r.write(f, "common\nlet café = old;\n")
    assert r.review("list", f)["threads"][1]["status"] == "outside_diff"
    r.git("branch", "-m", "renamed")
    renamed = r.review(*start)["review"]
    assert renamed["id"] == rid and renamed["branch"] == "renamed"
    r.git("commit", "--allow-empty", "-m", "new head")
    r.review("add", f, "--line", "1", "--body", "stale", error="HEAD changed")
    r.git("switch", "--detach")
    detached = r.review("start", f)["review"]
    assert "branch" not in detached
    assert detached["id"] == hashlib.sha256(
        json.dumps(["HEAD", None, r.git("rev-parse", "HEAD")], separators=(",", ":")).encode()).hexdigest()


def ambiguity(r):
    line = "unique prefix Q unique suffix\n"
    r.init({"source": line})
    r.review("start", "source")
    r.review("add", "source", "--line", "1", "--start-column", "15",
             "--end-column", "16", "--body", "note")
    noise = "Q\n" * 5000
    r.write("source", noise + line)
    item = r.review("list", "source")["threads"][0]
    assert item["status"] == "open" and item["location"]["start_line"] == 5001
    r.write("source", noise + line + line)
    assert r.review("list", "source")["threads"][0]["status"] == "outdated"
    original = "a" * 8192 + "z"
    r.write("long", original)
    r.review("start", "long")
    r.review("add", "long", "--line", "1", "--start-column", "41", "--body", "long")
    r.write("long", "a" * 8192 + original)
    item = r.review("list", "long")["threads"][0]
    assert item["status"] == "search_exhausted" and len(item["thread"]["anchor"]["quote"]) == 1024
    r.write("source", "💡 extra\n" + line + "😅\n")
    r.review("start", "source")
    r.review("add", "source", "--line", "1", "--end-line", "2", "--start-column", "2",
             "--end-column", "10", "--body", "multi")
    r.review("add", "source", "--line", "3", "--start-column", "2", "--end-column", "2", "--body", "empty")
    r.write("source", "moved\n💡 extra\n" + line + "😅\n")
    items = r.review("list", "source")["threads"]
    assert [t["location"]["start_line"] for t in items[:2]] == [3, 2]
    assert items[2]["status"] == "outdated"
    assert items[1]["location"]["end_line"] == 3
    assert items[1]["location"]["start_column"] == 2


def relocation_map(r):
    # Old editor builds persisted mapped current-side positions separately
    # from the immutable selection and original review snapshot.
    source = "alpha 💡\r\n\nleft café right\n"
    r.init({"anchors": source})
    r.review("start", "anchors")
    add = ("add", "anchors", "--line", "3", "--start-column", "6",
           "--end-column", "10", "--quote", "café", "--body", "note")
    original = r.review(*add)["thread"]["original_anchor"]
    assert original["range"]["start"] == source.index("café")
    data = json.loads((r.root / "anchors.review.json").read_bytes())
    thread = data["threads"][0]
    start = original["range"]["start"]
    shifted = "λ" * 512 + "🙂\n" + source + source
    mapped = shifted.index("café")
    r.write("anchors", shifted)
    # Both original contexts are present. Without a persisted mapping this
    # is intentionally ambiguous, even if a candidate has the correct hash.
    assert r.review("list", "anchors")["threads"][0]["status"] == "outdated"
    thread["anchor"]["range"] = {"start": mapped, "end": mapped + 4}
    thread["anchor_content_hash"] = hashlib.sha256(shifted.encode()).hexdigest()
    r.write("anchors.review.json", json.dumps(data))
    anchored = r.review("list", "anchors")["threads"][0]
    assert anchored["thread"]["original_anchor"] == original and anchored["relocated"]
    assert anchored["location"] == dict(range={"start": mapped, "end": mapped + 4},
                                        start_line=4, end_line=4, start_column=6)
    # A bad saved mapping for the exact current content must never fall back
    # to a different match. Returning to the original file restores priority.
    unique = "moved\n" + source
    r.write("anchors", unique)
    thread["anchor_content_hash"] = hashlib.sha256(unique.encode()).hexdigest()
    r.write("anchors.review.json", json.dumps(data))
    assert r.review("list", "anchors")["threads"][0]["location"] is None
    r.write("anchors", source)
    restored = r.review("list", "anchors")["threads"][0]
    assert not restored["relocated"] and restored["location"]["range"]["start"] == start
    # A truncated excerpt can match while a distant character has changed.
    long = "💡" * 1100 + "tail\n"
    r.write("long", long)
    r.review("start", "long")
    r.review("add", "long", "--line", "1", "--body", "complete selection")
    r.write("long", "prefix\n" + long)
    assert r.review("list", "long")["threads"][0]["location"]["start_line"] == 2
    r.write("long", "prefix\n" + long.replace("tail", "tall"))
    assert r.review("list", "long")["threads"][0]["status"] == "outdated"

    # Empty-pattern reports inherited by an overlapping quote can coincide
    # at the same offset. Helix treats these as ambiguous.
    r.write("empty", "abcde\n")
    comments = []
    for n, (a, b) in enumerate([(i, i) for i in range(6)] + [(0, 5)]):
        anchor = dict(side="current", range={"start": a, "end": b},
                      quote="abcde"[a:b], prefix="abcde"[:a], suffix="abcde"[b:])
        comments.append(dict(id=n + 1, anchor=anchor, text="empty"))
    r.write("empty.review.json", json.dumps(dict(version=1, comments=comments)))
    assert [t["status"] for t in r.review("list", "empty")["threads"]] == [
        "open", "open", "outdated", "outdated", "outdated", "outdated", "open"]


def storage(r):
    r.init({"source": "a\n"})
    r.review("start", "source")
    r.review("add", "source", "--line", "1", "--body", "first")
    path = r.root / "source.review.json"
    baseline = json.loads(path.read_bytes())
    rid = baseline["active_review"]
    for change, expected in [
        (lambda s, t, d: d["reviews"].append(s), "duplicate reviews"),
        (lambda s, t, d: s.update(id=""), "duplicate reviews"),
        (lambda s, t, d: s.update(aliases=[rid]), "ambiguous review alias"),
        (lambda s, t, d: s.update(aliases=["old", "old"]), "ambiguous review alias"),
        (lambda s, t, d: s.update(aliases=[""]), "ambiguous review alias"),
        (lambda s, t, d: d.update(active_review="missing"), "Unknown active"),
        (lambda s, t, d: d["threads"].append(t), "duplicate review threads"),
        (lambda s, t, d: t.update(id=0), "duplicate review threads"),
        (lambda s, t, d: t.update(review_id="absent"), "duplicate review threads"),
        (lambda s, t, d: t.update(messages=[]), "thread anchor"),
        (lambda s, t, d: t["original_anchor"]["range"].update(start=99), "thread anchor"),
        (lambda s, t, d: t["anchor"]["range"].update(start=99), "thread anchor"),
        (lambda s, t, d: t["messages"].append(t["messages"][0]), "message IDs"),
        (lambda s, t, d: t["messages"][0].update(id=0), "message IDs"),
        (lambda s, t, d: d.update(next_id=1), "message IDs"),
    ]:
        data = json.loads(json.dumps(baseline))
        change(data["reviews"][0], data["threads"][0], data)
        raw = json.dumps(data).encode()
        path.write_bytes(raw)
        r.review("reply", "source", "--thread", "1", "--body", "no", error=expected)
        assert path.read_bytes() == raw

    # Legacy and branch sessions could coexist in early v2 stores. Reunite
    # their threads and aliases exactly once, preserving creation dates.
    baseline["reviews"][0].update(aliases=["earlier"], created_at=100)
    session = dict(baseline["reviews"][0], id="legacy", aliases=["old"], created_at=50,
                   snapshot=dict(content_hash=""), branch=None, editor_only=True)
    baseline["reviews"].insert(0, session)
    baseline["threads"][0]["review_id"] = "legacy"
    baseline.update(active_review="legacy")
    path.write_text(json.dumps(baseline))
    adopted = r.review("start", "source")["review"]
    assert adopted["id"] == rid and adopted["created_at"] == 50
    assert adopted["aliases"] == ["old", "legacy", "earlier"]
    unchanged = path.read_bytes()
    assert r.review("start", "source")["review"] == adopted
    assert r.review("list", "source", "--review", "old")["threads"][0]["thread"]["review_id"] == rid
    r.review("edit", "source", "--message", "1", "--body", "first")
    assert path.read_bytes() == unchanged


def json_compatibility(r):
    r.write("source", "a\n")
    max_id = (1 << 64) - 1
    # Struct sequences and externally tagged unit variants are also valid
    # Serde representations. A write migrates them to the normal map form.
    n = max_id - 2
    old = dict(version=1, comments=[[n, [{"current": None}, None, [0, 1], "a", "", "\n"], "💡"]])
    path = r.write("source.review.json", json.dumps(old))
    assert r.review("list", "source")["threads"][0]["thread"]["id"] == n
    assert r.review("reply", "source", "--thread", str(n), "--body", "last")["message_id"] == n + 1
    saved = path.read_bytes()
    assert json.loads(saved)["next_id"] == max_id
    r.review("reply", "source", "--thread", str(n), "--body", "extra", error="IDs exhausted")
    assert path.read_bytes() == saved
    r.review("edit", "source", "--message", str(n + 1), "--body", "changed")
    assert r.review("remove", "source", "--message", str(n + 1))["removed_message"] == n + 1
    old["comments"][0][0] = max_id
    path.write_text(json.dumps(old))
    r.review("list", "source", error="IDs exhausted")
    old["comments"][0][0] = 2 ** 63
    old["comments"][0][1][2] = [max_id - 1, max_id]
    path.write_text(json.dumps(old))
    relocated = r.review("list", "source")["threads"][0]
    assert relocated["relocated"] and relocated["location"]["range"] == dict(start=0, end=1)

    # Unknown extension fields are ignored. Invalid text in a known value
    # must fail before any mutation can store replacement characters.
    for raw, reason in [
        (b'{"version":2,"threads":[{"anchor":{"side":{"current":false}}}]}', "expected unit"),
        (b'{"version":2,"threads":[{"anchor":{"range":[1]}}]}', "invalid length"),
        (b'{"version":2,"threads":[{"anchor":{"range":{"other":1}}}]}', "unknown field"),
        (b'{"version":2,"reviews":[{"id":"\xff"}]}', "invalid unicode code point"),
        (b'{"version":2,"reviews":[{"id":"\\udc00"}]}', "lone leading surrogate"),
        (b'{"version":2,"reviews":[{"id":"\\ud800"}]}', "unexpected end"),
        (b'{"version":2,"reviews":[{"id":"\\ud800\\u0001"}]}', "lone leading surrogate"),
        (b'{"version":2,"reviews":[{"id":"\\x"}]}', "invalid escape"),
        (b'{"version":2,"reviews":[{"id":"\\u123G"}]}', "invalid escape"),
        (b'{"version":2,"reviews":[{"id":"\n"}]}', "control character"),
        (b'{"version":2,"reviews":[{"id":"', "EOF while parsing a string"),
        (b'{"version":2,"threads":[{"anchor":{"side":false}}]}', "expected value"),
        (b'{"version":-0}', "floating point"),
        (b'{"version":18446744073709551615}', "integer"),
        (b'{"version":18446744073709551616}', "floating point"),
        (b'{"version":"\\u2600\\ufe0f"}', "invalid type"),
        (b'[2]', "invalid length"),
        (b'[1,2]', "trailing characters"),
    ]:
        path.write_bytes(raw)
        r.review("edit", "source", "--message", "1", "--body", "new", error=reason)
        assert path.read_bytes() == raw
    path.write_bytes(b'{"version":2,"next_id":1,"threads":[],"reviews":[],"ext":"\\udc00"}')
    assert r.review("list", "source")["reviews"] == []


def migration(r):
    r.init({"legacy": "x"})
    old = {"version": 1, "comments": [{"id": 1, "anchor": {
        "side": "current", "range": {"start": 0, "end": 1}, "quote": "x",
        "prefix": "", "suffix": ""}, "text": "legacy"}]}
    path = r.write("legacy.review.json", json.dumps(old))
    old_id = r.review("list", "legacy")["active_review"]
    session = r.review("start", "legacy")["review"]
    assert session["aliases"] == [old_id]
    assert session["id"] == r.review("start", "legacy")["review"]["id"]
    assert len(r.review("list", "legacy", "--review", old_id)["threads"]) == 1
    r.git("switch", "-c", "other")
    other = r.review("start", "legacy")
    assert other["review"]["id"] != session["id"]
    r.review("remove", "legacy", "--message", "1")
    assert len(r.review("list", "legacy")["reviews"]) == 2
    message = r.review("add", "legacy", "--review", old_id, "--line", "1", "--body", "new")
    assert message["thread"]["id"] == 2 and message["review_id"] == session["id"]
    assert json.loads(path.read_bytes())["version"] == 2
    r.write("legacy.review.json", json.dumps(old))
    r.review("remove", "legacy", "--message", "1")
    assert not path.exists()


def deleted(r):
    r.init({"file": "before\n", "other": "old\n"})
    (r.root / "file").unlink()
    rid = r.review("start", "file")["review"]["id"]
    item = r.review("add", "file", "--line", "1", "--side", "base", "--body", "deleted")
    assert item["review_id"] == rid
    assert r.review("list", "file")["threads"][0]["status"] == "open"
    assert not (r.root / "file").exists()
    r.write("other", "new\n")
    r.review("start", "other")
    sidecar = r.root / "other.review.json"
    data = json.loads(sidecar.read_bytes())
    snapshot = data["reviews"][0]["snapshot"]
    snapshot["base_content_hash"] = "wrong"
    sidecar.write_text(json.dumps(data))
    add = ("add", "other", "--side", "base", "--line", "1", "--body", "old")
    r.review(*add, error="re-run gx review start")
    del snapshot["base_content_hash"]
    sidecar.write_text(json.dumps(data))
    r.review(*add)
    blob = r.git("rev-parse", "HEAD:other")
    (r.root / ".git/objects" / blob[:2] / blob[2:]).unlink()
    r.review("add", "other", "--expected-head", r.git("rev-parse", "HEAD"), "--line", "1", "--body", "new")
    item = r.review("list", "other")
    assert item["base_errors"] and [t["status"] for t in item["threads"]] == ["base_unavailable", "open"]
    r.review("resolve", "other", "--thread", "1")
    assert r.review("list", "other")["threads"][0]["status"] == "resolved"


def directory(r):
    r.init({"empty": "empty", "open": "open", "nested/done": "done"})
    for f in ("empty", "open", "nested/done"):
        r.review("start", f)
        if f != "empty":
            r.review("add", f, "--line", "1", "--body", "note")
    r.review("resolve", "nested/done", "--thread", "1")
    orphan = r.write("nested/orphan.review.json.lock", "")
    r.write("target/ignored.review.json", "ignored")
    r.write(".git/ignored.review.json", "ignored")
    (r.root / "symlink").symlink_to("nested")
    status = r.review("status", "--all")
    assert status["totals"] == dict(file_count=3, review_count=3, thread_count=2, open_threads=1, resolved_threads=1)
    assert status["files"][0]["source"] == str(r.root / "empty")
    preview = r.review("clean", "--dry-run")["would_remove"]
    assert orphan.exists()
    assert preview == r.review("clean")["removed"]
    assert not orphan.exists()
    assert (r.root / "nested/done.review.json").exists()
    (r.root / "nested/done.review.json.lock").unlink()
    assert r.review("clean", "--resolved", "--dry-run")["would_remove"] == r.review(
        "clean", "--resolved")["removed"]
    assert not (r.root / "nested/done.review.json.lock").exists()
    assert r.review("status")["totals"]["file_count"] == 1


def directory_names(r):
    r.init({"z": "file\n"})
    r.review("start", "z")
    original = (r.root / "z.review.json").read_bytes()
    names = ("a-b", "a.txt", "a/child", "a/é", "a/one/two", "line\nbreak", "line", "break",
             "sub\ndir/yes", "tab\tfile", "tab file", "z\n")
    for pos, name in enumerate(names):
        r.write(name + ".review.json", original)
        if pos % 2:
            r.write(name + ".review.json.lock", b"")
    orphan = r.write("line\nlock.review.json.lock", b"")
    skipped = r.write("ignored\nfile.review.json.txt", original)
    (r.root / "symlink.review.json").symlink_to("z.review.json")
    status = r.review("status", "--all")
    expected = sorted(r.root / (name + ".review.json") for name in (*names, "z"))
    assert [Path(file["sidecar"]) for file in status["files"]] == expected
    assert status["totals"]["file_count"] == len(expected)
    linked = r.root / "alias"
    linked.symlink_to("a", target_is_directory=True)
    by_alias = r.review("status", "alias")
    assert [Path(f["source"]) for f in by_alias["files"]] == [linked / name for name in ("child", "one/two", "é")]
    r.review("clean", "alias", "--dry-run")
    preview = r.review("clean", "--dry-run")["would_remove"]
    assert str(orphan) in preview and orphan.exists()
    assert preview == r.review("clean")["removed"]
    assert r.review("status")["totals"]["file_count"] == 0
    assert skipped.read_bytes() == original
    assert (r.root / "symlink.review.json").is_symlink()
    assert not list(r.root.rglob("*.review.json.lock"))
    bad = r.write(os.fsdecode(b"bad-\xff.review.json"), original)
    r.review("status", error="Review path cannot be represented in JSON")
    r.review("clean", "--dry-run", error="Review path cannot be represented in JSON")
    assert bad.read_bytes() == original


def errors(r):
    r.init({"f": "x\n", "unicode": b"\xff\xfe" + "é💡\n".encode("utf-16le")})
    r.review("list", ".", error="existing parent")
    r.review("list", "f", "--review", "id", "--all", error="Use --review")
    for target in ("unknown", "HEAD^", "HEAD~2", "HEAD^2", "main..HEAD", "DEADBEEF", "invalid name"):
        r.review("start", "f", "--target", target, error="Cannot resolve Git revision")
    for target in ("HEAD:f", "HEAD^{tree}"):
        r.review("start", "f", "--target", target, error="is not a commit")
    r.review("add", "f", "--line", "1", "--body", "test", error="No matching review")
    r.review("add", "f", "--body", "x", "--body-file", "-", error="exactly one")
    r.review("add", "f", "--body", "x", "--body", "y", error="Duplicate option")
    r.review("start", "f")
    r.review("start", "unicode")
    r.review("add", "unicode", "--line", "1", "--end-column", "3", "--quote", "💡", "--body", "unicode")
    for args, substring in [((), "Missing --line"), (("--line", "0"), "outside the file"),
                            (("--line", "x"), "Invalid --line"), (("--line", "1", "--side", "old"), "--side"),
                            (("--line", "1", "--start-column", "0"), "Start column"),
                            (("--line", "1", "--end-column", "8"), "End column"),
                            (("--line", "1", "--start-column", "2", "--end-column", "1"), "reversed")]:
        r.review("add", "f", "--body", "test", *args, error=substring)
    r.review("add", "f", "--line", "1", "--body-file", "-", stdin=b"x" * (8 * 1024 * 1024 + 1),
             error="too large")
    r.review("remove", "f", "--message", "7", error="no longer exists")
    r.review("reply", "f", "--thread", "7", "--body", "text", error="Unknown review thread")
    r.review("resolve", "f", "--thread", "7", error="Unknown review thread")
    r.write("binary", b"one\0two\n")
    r.review("start", "binary", error="binary")
    r.write("f.review.json", '{"version":3}')
    r.review("list", "f", error="Unsupported review sidecar version")


def malformed(r):
    r.write("source", "sample")
    cases = [
        ("", "EOF while parsing a value"),
        ("{}", "missing field \x60version"),
        ("[]", "invalid length"),
        ("null", "expected struct Version"),
        ("false", "expected struct Version"),
        ("bad", "expected value"),
        ('{"version"', "EOF while parsing an object"),
        ('{"version":2,', "EOF while parsing a value"),
        ('{"version":2,}', "trailing comma"),
        ('{"version":2}x', "trailing characters"),
        ('{"version":2.5}', "floating point"),
        ('{"version":4294967296}', "expected u32"),
        ('{"version":-1}', "expected u32"),
        ('{"version":"2"}', "expected u32"),
        ('{"version":1,"version":2,"comments":[]}', "duplicate field"),
        ('{"version":1}', "missing field"),
        ('{"version":1,"comments":[{}]}', "missing field"),
        ('{"version":1,"comments":null}', "expected a sequence"),
        ('{"version":2}', "missing field"),
        ('{"version":2,"next_id":null}', "expected u64"),
        ('{"version":2,"reviews":[null]}', "expected struct ReviewSession"),
        ('{"version":2,"reviews":[{"aliases":[1]}]}', "expected a string"),
        ('{"version":2,"reviews":[{"editor_only":"yes"}]}', "expected a boolean"),
        ('{"version":2,"threads":[{"anchor":{"side":"xxx"}}]}', "unknown variant"),
        ('{"version":2,"threads":[{"anchor":{"range":{"start":-1}}}]}', "expected usize"),
        ('{\n  "version":2,\n  "next_id":1,"threads":[],"reviews":[],\n  "next_id":4}', "duplicate field"),
        ('{"version":2,"next_id":1,"threads":[],"reviews":[],"next_\\u0069d":2}', "duplicate field"),
    ]
    for raw, reason in cases:
        sidecar = r.write("source.review.json", raw)
        r.review("list", "source", error=reason)
        assert sidecar.read_bytes() == raw.encode()
    # Ambiguous input must be rejected before the write transaction changes
    # either field, even when both duplicate values are individually valid.
    r.review("reply", "source", "--thread", "1", "--body", "test", error="duplicate field")
    assert sidecar.read_bytes() == raw.encode()


def conversion_failures(r):
    # The source document is UTF-8. Only the previously committed blobs go
    # through these worktree conversions, on both start and add --side base.
    cases = [
        (b"bad \xff\xfe\n", "utf-16", "", "invalid utf-8 sequence of 1 bytes from index 4"),
        (b"bad \xe2\x82\n", "utf-16be", "", "invalid utf-8 sequence of 2 bytes from index 4"),
        (b"\xf0\x90\x80 ", "ASCII", "", "invalid utf-8 sequence of 3 bytes from index 0"),
        (b"abc\xe0\xa0", "GBK", "", "incomplete utf-8 byte sequence from index 3"),
        (b"\xf0\x90\x80", "ASCII", "", "incomplete utf-8 byte sequence from index 0"),
        (b"\xed\xa0\x80", "EUC-JP", "", "invalid utf-8 sequence of 1 bytes from index 0"),
        (b"\xe0\x80", "Shift_JIS", "", "invalid utf-8 sequence of 1 bytes from index 0"),
        (b"$Id$\n\xff", "UTF-16LE", "ident text eol=crlf", "invalid utf-8 sequence of 1 bytes from index 48"),
        ("café 日本語\n", "ISO-8859-1", "", "The character '日' could not be mapped to the windows-1252"),
        ("🐈\n", "GBK", "", "The character '🐈' could not be mapped to the GBK"),
        ("日本語 🐈\n", "Shift_JIS", "", "The character '🐈' could not be mapped to the Shift_JIS"),
        (b"x\x1by", "ISO-2022-JP", "", "The character '�' could not be mapped to the ISO-2022-JP"),
        ("valid", "", "", "The encoding named '' isn't available"),
    ]
    r.init({f"file{i}": blob for i, (blob, *_) in enumerate(cases)})
    for i, (_, codec, extra, error) in enumerate(cases):
        name = f"file{i}"
        r.write(name, "new\n")
        r.review("start", name)
        before = r.saved()
        r.write(".gitattributes", f"{name} working-tree-encoding={codec} {extra}\n")
        r.review("start", name, error=error)
        assert before == r.saved()
        r.review("add", name, "--side", "base", "--line", "1", "--body", "old", error=error)
        assert before == r.saved()


def attributes(r):
    r.init({"mixed": "line 1\nline 2\r\nline 3\n", "ident": "id $Id$ marker\n",
            "enc": "café\n", "sub/file": "first\nsecond\n", "dir/in": "text\n"})
    r.git("tag", "main")
    r.git("config", "filter.example.smudge", "touch .git/ran-smudge")
    r.write("enc", "new\n")

    def snapshot(file, expected):
        result = r.review("start", file)
        review = result["review"]
        assert review["branch"] == "main"
        assert review["snapshot"]["base_content_hash"] == hashlib.sha256(expected.encode()).hexdigest(), result

    r.write(".gitattributes", "mixed text eol=crlf filter=example\nident ident\n")
    snapshot("mixed", "line 1\r\nline 2\r\nline 3\r\n")
    assert not (r.root / ".git/ran-smudge").exists()
    oid = r.git("rev-parse", "HEAD:ident")
    snapshot("ident", f"id $Id: {oid}$ marker\n")
    r.write(".gitattributes", "mixed text=auto eol=crlf\nenc working-tree-encoding=ISO-8859-1\n")
    snapshot("mixed", "line 1\nline 2\r\nline 3\n")
    snapshot("enc", "caf�\n")
    r.write(".gitattributes", "enc working-tree-encoding=unknown\n")
    r.review("start", "enc", error="isn't available")
    r.write(".gitattributes", "enc working-tree-encoding\n")
    r.review("start", "enc", error="cannot be booleans")
    (r.root / "link").symlink_to("sub/file")
    snapshot("link", "first\nsecond\n")
    (r.root / "dir/in").unlink()
    (r.root / "dir").rmdir()
    r.write("dir", "new")
    r.review("start", "dir", error="not a file but a Tree")


def revisions(r):
    r.init({"tracked": "first\n"})
    r.write("tracked", "second\n")
    r.git("commit", "-am", "second")
    result = r.review("start", "tracked", "--target", "HEAD^!")
    assert result["review"]["snapshot"]["target_commit"] == r.git("rev-parse", "HEAD")
    r.review("start", "tracked", "--target", "HEAD~3", error="1 ancestors")
    r.git("switch", "--orphan", "unrelated")
    r.write("tracked", "third\n")
    r.git("add", "tracked")
    r.git("commit", "-m", "unrelated")
    r.review("start", "tracked", "--target", "main", error="No common ancestor")


def concurrent(r):
    r.init({"concurrent": "pristine\n"})
    r.review("start", "concurrent")

    def add(i):
        # Rust and Goose writers running in parallel must share a lock.
        cmd = r.reference if r.reference and i % 2 else r.cmd
        result = r.invoke(cmd, ("add", "concurrent", "--line", "1", "--body", str(i)))
        assert result.returncode == 0, result.stderr
        return json.loads(result.stdout)["thread"]["id"]

    with ThreadPoolExecutor(max_workers=8) as pool:
        assert sorted(pool.map(add, range(16))) == list(range(1, 17))
    assert len(r.review("list", "concurrent")["threads"]) == 16
    assert (r.root / "concurrent").read_text() == "pristine\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--editor", type=Path)
    args = parser.parse_args()
    checks = 0
    for test in (sessions, ambiguity, relocation_map, storage, json_compatibility, migration,
                 deleted, directory, directory_names, errors, malformed, attributes, conversion_failures,
                 revisions, concurrent):
        with tempfile.TemporaryDirectory() as root:
            repo = Repo(root, args.editor, args.reference)
            test(repo)
            checks += repo.checked
    print(f"Review tests passed ({checks} commands, 16 competing writers)")


if __name__ == "__main__":
    main()
