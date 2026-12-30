"""Ports of helix-term/src/review/tests.rs, including concurrent CLI writers.

By default, uses build/test_review. Add --editor build/hx to check the editor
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
            for a, b in ((result.stdout, expected.stdout), (result.stderr, expected.stderr)):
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
    r.review(*add, error="re-run hx review start")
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
    for test in (sessions, ambiguity, migration, deleted, directory, errors, malformed, revisions, concurrent):
        with tempfile.TemporaryDirectory() as root:
            repo = Repo(root, args.editor, args.reference)
            test(repo)
            checks += repo.checked
    print(f"Review tests passed ({checks} commands, 16 competing writers)")


if __name__ == "__main__":
    main()
