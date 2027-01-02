"""Exercise file, editing and undo limits using a 16 MiB stack reserve."""
import os
from pathlib import Path
import tempfile
import subprocess
import sys

EXE = Path(os.environ["GOOSE_HELIX_TEST_BIN"]).resolve()
MIB = 1024 * 1024


def check(root, keys, *paths, data=None, message=None, expected=None):
    process = subprocess.run([EXE, "--strict", "--keys", keys, *paths], cwd=root,
                             env=dict(HOME=str(root), PATH=os.environ["PATH"], LANG="C.UTF-8"),
                             input=data, capture_output=True, timeout=60)
    if message:
        assert process.returncode == 1, (keys, paths, process.returncode, process.stderr)
        assert message in process.stderr, (keys, paths, process.stderr)
    else:
        assert process.returncode == 0, (keys, paths, process.returncode, process.stderr)
    if expected is not None:
        assert process.stdout == expected, (keys, len(process.stdout), len(expected))


def completion_limits(root):
    # A short word can exceed the document budget when repeated across
    # many cursors. The smaller case fits as text but exceeds undo storage.
    label = ("pr" + "漢" * 47 + "\n").encode()
    keys = "%s^pr$<ret>a<C-x><C-n><ret>"
    doc = root / "completion.txt"
    for count, message in ((120000, b"document size limit"), (115000, b"undo history size limit")):
        data = b"pr\n" * count + label
        doc.write_bytes(data)
        check(root, keys, doc, expected=data, message=message)
    data = b"pr\n" * 8192 + label
    doc.write_bytes(data)
    check(root, keys, doc, expected=label * 8193)
    check(root, keys + "<esc>u", doc, expected=data)
    print("Multicursor completion and undo limits passed")


def macro_limits(root):
    # The virtual dot register reads the selection while the @ register
    # already owns one copy of it. Padding F1 keeps dispatch time constant.
    for size, message in [(4, b"already replaying from same register"),
                          (9*MIB, b"Macro replay exceeds the size limit")]:
        data = b'<F'+b'0'*size+b'1>".q'
        check(root, '%"@yq', data=data, message=message, expected=data)
    print("Nested macro replay limits passed")


def repeat_line_limits(root):
    data = b"a\n"
    for keys, expected in [("i<ret>", b"\na\n"), ("a<ret>", b"a\n\n"),
                           ("oX", b"a\nX\n"), ("OY", b"Y\na\n"), ("i<tab>", b"\ta\n")]:
        check(root, keys+"<esc>1000000000.", data=data,
              message=b"document size limit", expected=expected)
    check(root, "i<ret><esc>100000.", data=b"a\r\n", expected=b"\r\n"*100001+b"a\r\n")
    check(root, "a<tab><esc>1000000000.", data=data, expected=data)
    check(root, "a<S-tab><esc>100000.", data=data, expected=b"a"+b"\t"*100001+b"\n")
    indented = b"    one\n    two\n"
    check(root, "oX<esc>100000.", data=indented, expected=b"    one\n"+b"    X\n"*100001+b"    two\n")
    check(root, "OX<esc>100000.", data=indented, expected=b"    X\n"*100001+indented)
    check(root, "oX<esc>100000.u", data=indented, expected=b"    one\n    X\n    two\n")
    check(root, "%sa<ret>i<ret><esc>5000.", data=data*4096,
          message=b"document size limit", expected=b"\na\n"*4096)
    # Three cursors per line, each changing the columns of later ones.
    spaces = b"   a\n   b\n"
    keys = "%s<space><ret>i<tab><esc>"
    once = b" "*9+b"a\n"+b" "*9+b"b\n"
    check(root, keys+"100000.", data=spaces, expected=b" "*900007+b"a\n"+b" "*900007+b"b\n")
    check(root, keys+"100000.u", data=spaces, expected=once)
    check(root, keys+"1000000000.", data=spaces, message=b"document size limit", expected=once)
    print("Repeated line splits, openings, tab stops and undo limits passed")


def repeat_delete_limits(root):
    count = "1000000000."
    data = b"a\n"
    for event in ["backspace", "C-w", "C-u"]:
        check(root, f"i<{event}><esc>"+count, data=data, expected=data)
        check(root, f"a<{event}><esc>"+count, data=data, expected=b"\n")
    for event in ["del", "A-d", "C-k"]:
        check(root, f"i<{event}><esc>"+count, data=data, expected=b"")
        check(root, f"a<{event}><esc>"+count, data=data, expected=data)
    many = b"a"*1000000+b"\n"
    for keys, expected in [("i<del>", b""), ("a<del>", data), ("gli<backspace>", data)]:
        check(root, keys+"<esc>"+count, data=many, expected=expected)
        check(root, keys+"<esc>"+count+"u", data=many, expected=many[1:])
    check(root, "%sa<ret>i<del><esc>"+count, data=data*4096, expected=b"")
    check(root, "%sa<ret>a<backspace><esc>"+count, data=data*4096, expected=b"\n")
    print("Repeated deletions, final line endings and undo limits passed")


def repeat_pair_limits(root):
    data = b"a\n"
    check(root, "a(<esc>1000000000.", data=data, message=b"document size limit", expected=b"a()\n")
    check(root, "a(<esc>3000000.", data=data, expected=b"a"+b"("*3000001+b")"*3000001+b"\n")
    check(root, "a(<esc>3000000.u", data=data, expected=b"a()\n")
    check(root, "a(<esc>3000000.uU", data=data, expected=b"a"+b"("*3000001+b")"*3000001+b"\n")
    check(root, 'i"<esc>l100000.', data=b"", expected=b'"'*100002)
    check(root, "a<space><esc>100000.", data=b"()\n", expected=b"("+b" "*100002+b")\n")
    check(root, "a)<esc>1000000000.", data=b"a)", expected=b"a)")
    check(root, "%sa<ret>a(<esc>5000.", data=data*4096,
          message=b"document size limit", expected=b"a()\n"*4096)
    print("Repeated auto-pairs, closer skips, spaces and undo limits passed")


def repeat_limits(root):
    data = b"a\n"
    for keys in [
        "1000000000.", "i<esc>1000000000.", "a<esc>1000000000.",
        "QlQ1000000000q", "QhQ1000000000q", "QxQ1000000000q",
        "Q<esc>Q1000000000q", "QjQ1000000000q", "QwQ1000000000q",
    ]:
        check(root, keys, data=data, expected=data)
    check(root, "iX<esc>1000000000.", data=data, message=b"document size limit", expected=b"Xa\n")
    check(root, "aX<esc>1000000000.", data=data, message=b"document size limit", expected=b"aX\n")
    check(root, "iabc<esc>3000000.", data=data, expected=b"abc"*3000001+data)
    check(root, "iabc<esc>3000000.u", data=data, expected=b"abc"+data)
    check(root, "aX<esc>3000000.uU", data=data, expected=b"a"+b"X"*3000001+b"\n")
    check(root, "i🙂<esc>100000.", data=data, expected="🙂".encode()*100001+data)
    many = data*4096
    check(root, "%sa<ret>iX<esc>5000.", data=many, message=b"document size limit", expected=b"Xa\n"*4096)
    check(root, "%sa<ret>iX<esc>4000.u", data=many, expected=b"Xa\n"*4096)
    print("Counted dot, single-key motion macros and undo limits passed")


def interactive_edits(root):
    # The insert and append commands are available via custom bindings.
    config = root / "interactive.toml"
    config.write_text("[keys.normal]\nz='insert_char_interactive'\nZ='append_char_interactive'\n")
    args = ("--config", str(config))
    source = b"a\n"
    for event in ["a", "(", ")", "'", "🙂", "<tab>"]:
        check(root, "1000000000z" + event, *args, data=source,
              message=b"document size limit", expected=source)
    check(root, "3000000za", *args, data=source, expected=b"a"*3000001+b"\n")
    check(root, "3000000zau", *args, data=source, expected=source)
    check(root, "3000000Z(", *args, data=source,
          expected=b"a"+b"("*3000000+b")"*3000000+b"\n")
    check(root, "3000001Z'", *args, data=source, expected=b"a"+b"'"*3000001+b"\n")
    # A forward selection can already cover the last closer. A skip
    # then leaves both endpoints unchanged, however large the count.
    check(root, "1000000000Z)", *args, data=b"a)", expected=b"a)")
    check(root, "100000z)", *args, data=b")"*100000+b"\n", expected=b")"*100000+b"\n")
    check(root, "50000z\u0301", *args, data=source, expected="\u0301".encode()*50000+source)
    many = source*4096
    check(root, "%sa<ret>5000za", *args, data=many, message=b"document size limit", expected=many)
    print("Interactive insertion, pair counts, large tabs and undo limits passed")


def counted_edits(root):
    # The fork stops appending count digits above 100 million. Oversized
    # edits must be rejected before allocating any repeated fragment.
    original = b"a\n"
    for keys in (
        "1000000000o", "1000000000O", "1000000000<gt>", "1000000000]<space>",
        "1000000000[<space>", "y1000000000p", "y1000000000P", "y1000000000R",
    ):
        check(root, keys, data=original, message=b"document size limit", expected=original)
    for key in ["j", "k", "x", "w", "C", "<A-C>", "%", "<lt>"]:
        check(root, "1000000000" + key, data=original, expected=original)

    # Repeating a motion stops at a fixed point or skips full cycles.
    check(root, "fa1000000000<A-.>d", data=b"abacad", expected=b"abd")
    check(root, "miw1000000000<A-.>d", data=b"foo bar", expected=b" bar")
    check(root, "[p1000000000<A-.>d", data=b"abc", expected=b"bc")

    # Count CRLF in the destination and all copies across the cursor set.
    crlf = b"a\r\nb\r\n"
    check(root, "8000000]<space>", data=crlf, expected=b"a\r\n" + b"\r\n"*8000000 + b"b\r\n")
    check(root, "9000000]<space>", data=crlf, message=b"document size limit", expected=crlf)
    bare = b"\r"*MIB
    transfer = '%"ay:line-ending<space>crlf<ret>"a'
    check(root, transfer+"3p", data=bare, expected=bare+b"\r\n"*(3*MIB))
    check(root, transfer+"8p", data=bare, message=b"document size limit", expected=bare)
    many = original * 4096
    check(root, "%sa<ret>y5000p", data=many, message=b"document size limit", expected=many)
    for direction in ["C", "<A-C>"]:
        # These copies reuse the same 4096 target positions.
        check(root, "%sa<ret>1000000000" + direction + "d", data=many, expected=b"\n"*4096)

    # Different starting columns share the same 20,000 short rows.
    wide = b"a" * 2048
    short = b"\n" * 20000
    check(root, "%sa<ret>Cd", data=wide+short, expected=short[1:])
    check(root, "%sa<ret><A-C>d", data=short+wide, expected=short[1:])

    # Reuse the current row on long lines and index large offsets on
    # many short lines. All of these selections merge to one range.
    for lines in [b"a"*65536, b"a\n"*9000]:
        check(root, "%sa<ret>9000000xd", data=lines, expected=b"")

    # Odd and even regional-indicator runs. Moving left leaves
    # the final unpaired indicator, moving right leaves the first pair.
    flags = "🇦".encode() * 32769
    check(root, "%s🇦<ret>ld", data=flags, expected=flags[:8])
    check(root, "%s🇦<ret>hd", data=flags, expected=flags[-4:])
    for direction in ["T🇦", "f🇦", "t<ret>"]:
        check(root, "%s🇦<ret>" + direction + "d", data=flags+b"\r\n", expected=b"\r\n")

    # Each complete pair is one grapheme, selected by either scalar.
    pair = "🇦🇧".encode()
    count = 16384
    line = pair*count + b"\r\n"
    check(root, "%s🇦<ret>i(<esc>", data=line, expected=(b"()"+pair)*count + b"\r\n")
    check(root, "%s🇦<ret>i<backspace><esc>", data=line, expected=pair+b"\r\n")
    check(root, "%s🇦<ret>i<del><esc>", data=line, expected=b"\r\n")
    check(root, "%s🇦<ret>yp", data=line, expected=pair*(2*count) + b"\r\n")

    # Entry counts, undo snapshots and text bytes have separate limits.
    check(root, "600000o", data=original, message=b"Too many selections", expected=original)
    check(root, "300000o<esc>u", data=original, expected=original)
    dense = original * 530000
    for keys in ["%<A-s>", "%s.<ret>", "1000000000C", "/a<ret>v1000000000n", "?a<ret>v1000000000N"]:
        check(root, keys, data=dense, message=b"Too many selections", expected=dense)
    check(root, "%<gt>", data=dense, message=b"Too many changes", expected=dense)
    sparse = original * 290000
    check(root, "%sa<ret>d", data=sparse, message=b"undo history size limit", expected=sparse)
    # Adjacent deletions compose to a single patch and one final selection.
    adjacent = b"a" * 290000
    check(root, "%sa<ret>du", data=adjacent, expected=adjacent)
    print("Counted edits, large motions, copied ranges and undo metadata limits passed")


def comment_limits(root):
    # Runs of empty rows need no comment edits and can be joined
    # with a single contiguous deletion, including undo and redo.
    blanks = b"\n" * 2200000
    check(root, "%<C-c>", data=blanks, expected=blanks)
    check(root, "%Ju", data=blanks, expected=blanks)
    check(root, "%<A-J>u<U>", data=blanks, expected=b"\n")

    dense = b"a\n" * 530000
    for keys in ["%J", "%<C-c>"]:
        check(root, keys, data=dense, message=b"Too many changes", expected=dense)
    check(root, "%<A-J>", data=dense, message=b"Too many selections", expected=dense)
    # Both block delimiters have to fit for every uncommented range.
    half = b"a\n" * 300000
    check(root, "%sa<ret><space>C", data=half, message=b"Too many changes", expected=half)
    print("Line and block comments, joins and blank-line edits passed")


def register_limits(root):
    large = b"a" * (9 * MIB)
    for keys in ['%y"ay', "%**"]:
        check(root, keys, data=large, message=b"Register exceeds the size limit", expected=large)
    escaped = b"." * (9 * MIB)
    check(root, "%*", data=escaped, message=b"Search pattern exceeds the size limit", expected=escaped)

    # A geometric growth step would exceed 16 MiB. All five patterns
    # actually fit in 15 MiB plus the added word boundaries.
    field = b"a" * (3 * MIB)
    check(root, "%*****", data=field, expected=field)
    # A fragmented register pool can be repacked without moving or
    # discarding live items in registers that weren't cleared.
    keys = '%"ay"by"cy"dy:clear-register b<ret>:clear-register d<ret>"a*"a*"cR'
    check(root, keys, data=field, expected=field)

    # Reuse selected ranges as keys. The string dictionary backing
    # these alternatives used to exceed the reserve at 349,526 entries.
    terms = b"".join(b"%d\n" % i for i in range(400000))
    check(root, "%s[0-9]+<ret>*", data=terms, expected=terms)
    print("Escaped selections, register capacities, history and fragmentation passed")


def transform_limits(root):
    # Adjacent replacements form one patch. The editor must map
    # all cursor endpoints through the replacement and its inverse.
    run = b"a" * 65536
    check(root, "%sa<ret>rζuU", data=run, expected="ζ".encode()*len(run))
    check(root, "%sá<ret>rXu", data="á".encode()*len(run), expected="á".encode()*len(run))

    # Replacing a grapheme (including a regional indicator pair) emits
    # one replacement. Check growth before allocating the new bytes.
    caption = "🇨🇦".encode() * 10000
    check(root, "%ra", data=caption, expected=b"a"*10000)
    for data, keys in [
        (b"a" * (5 * MIB), "%r🙂"),
        ("ΐ".encode() * (3 * MIB), "%~"),
        (b"9" + b"_" * (2 * MIB) + b"9", "%1000000000<C-a>"),
        (b"a\n"*5000 + b" "*4000 + b"a\n", "%sa<ret>&"),
        (b"a\n" + b"\t"*4300000 + b"a\n", "%sa<ret>&"),
    ]:
        check(root, keys, data=data, message=b"document size limit", expected=data)
    rows = b"a\n" * 530000
    check(root, ":line-ending<space>crlf<ret>", data=rows, message=b"Too many changes", expected=rows)
    blanks = b"\n" * 2100000
    check(root, ":line-ending<space>crlf<ret>", data=blanks, expected=b"\r\n"*len(blanks))
    print("Grapheme replacements, alignment, case, increments and line endings passed")


def reflow_limits(root):
    # A one-column paragraph needs one trace entry per source byte.
    # Open a file because stdin itself counts as an undoable insertion.
    doc = root / "dense.txt"
    original = b"a" * (5 * MIB)
    doc.write_bytes(original)
    expected = b"a\n" * (len(original)-1) + b"a"
    check(root, "%:reflow<space>1<ret>", doc, expected=expected)
    # The repeated continuation prefix can dominate the result even
    # when the original document is only a few kilobytes.
    expanded = b"t\n" + b" "*1024 + b"z"*18000 + b"\n"
    check(root, "%:reflow<space>3<ret>", data=expanded,
          message=b"result exceeds the size limit", expected=expanded)
    print("Dense hard wrapping and repeated continuation prefixes passed")


def process_limits(root):
    original = b"a b c d\n"
    doc = root / "filter.txt"
    doc.write_bytes(original)
    (root / "giant").write_bytes(b"x" * (17 * MIB))
    (root / "large").write_bytes(b"x" * (5 * MIB))
    # Each invalid byte expands to three bytes during lossy UTF-8 conversion.
    (root / "invalid").write_bytes(b"\xff" * (6 * MIB))
    for keys in (
        "%|cat giant<ret>", "%|cat giant 1<gt>&2<ret>", "%|cat invalid<ret>",
        ":echo %sh{cat invalid}<ret>", ":echo %sh{cat giant}<ret>",
        "%s[a-d]<ret>!cat large<ret>", "%s[a-d]<ret>|cat large<ret>",
    ):
        check(root, keys, doc, expected=original, message=b"Shell output exceeds size limit")
    assert doc.read_bytes() == original

    # Background jobs share a reusable, growable output pool. Filling it
    # must leave the document untouched and the next job able to use it.
    from terminal import Terminal
    editor = Terminal()
    try:
        editor.setUp()
        file = editor.file("filter.txt", original)
        for name in ("giant", "invalid", "large"):
            (editor.root / name).symlink_to(root / name)
        editor.file("result", b"Output restored")
        editor.start(file.name)
        for name in (b"giant", b"invalid"):
            editor.send(b":sh cat " + name + b"\r")
            editor.expect(b"Shell output exceeds size limit", timeout=15)
        # Growing past 8 MiB doubles the preferred allocation to 16 MiB.
        # The 10 MiB payload still fits when the allocation is exact.
        editor.send(b":sh cat large large; cat result >&2\r")
        editor.expect(b"Output restored", timeout=15)
        editor.send(b":q\r")
        editor.finish()
        assert file.read_bytes() == original
    finally:
        editor.doCleanups()
    print("Subprocess, repeated shell selection and async output limits passed")


def workspace_limits():
    from terminal import Terminal
    peer = Path(__file__).parent.resolve() / "services" / "large_edits.py"
    for case in ("revisions", "file", "growth", "history"):
        editor = Terminal()
        try:
            editor.setUp()
            editor.file("config/helix/languages.toml", f"""[[language]]
name='rust'
language-servers=['edits']
[language-server.edits]
command='{sys.executable}'
args=['-B','{peer}','{case}']
""".encode())
            main = editor.file("main.rs", b"pr\n")
            other = editor.file("more.txt", b"old\n")
            if case == "file":
                editor.file("too-large.txt", b"a" * (17 * MIB))
            original = b"old\n" + b"x" * (9 * MIB) + b"\n"
            if case == "history":
                original = b"y" * (9 * MIB) + b"\n"
            helper = editor.file("helper.txt", original)
            # Its reserve counts even though this open file is never edited.
            spare = editor.file("spare.txt", b"s" * (4 * MIB))
            editor.start(main.name, spare.name)
            try:
                editor.expect(("ACK-" + case).encode(), timeout=30)
            except AssertionError:
                log = editor.root / "large-error"
                if log.exists():
                    raise AssertionError(log.read_text())
                raise
            editor.send(b":wqa\r")
            editor.finish()
            success = case == "revisions"
            # A failure keeps the changes before it.
            assert (editor.root / "created").exists(), case
            assert main.read_bytes() == (b"ok\n" if success else b"edited\n"), case
            assert other.read_bytes() == (b"MORE\n" if success else b"old\n"), case
            assert helper.read_bytes() == (b"final" + original[3:] if success else original), case
        finally:
            editor.doCleanups()
    print("Workspace edit revision, input, growth and undo limits passed")


def git_limits(root):
    root.mkdir()

    def git(*args):
        subprocess.run(["git", "-c", "user.email=hx@example.invalid", "-c", "user.name=Tests",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                       env=dict(HOME=str(root), PATH=os.environ["PATH"], LANG="C.UTF-8"),
                       cwd=root, check=True, stdout=subprocess.PIPE)

    git("init", "--initial-branch=main")
    old = {
        "giant": b"g" * (17 * MIB),
        "ident": b"$Id$" * 400000,
        "crlf": b"a\n" * (6 * MIB),
        "dense": b"\n" * (3 * MIB),
        "unique": b"".join(b"%08d\n" % i for i in range(310000)),
        "a": b"a" * (9 * MIB), "b": b"b" * (9 * MIB), "small": b"original\n",
    }
    for name, data in old.items():
        (root / name).write_bytes(data)
    git("add", *old)
    git("commit", "-m", "Original")
    (root / ".gitattributes").write_bytes(b"ident ident\ncrlf text eol=crlf\n")
    current = b"now\n"
    for name in old:
        (root / name).write_bytes(current)
    # Large baseline, expanded keyword and line ending, and oversized
    # line index. Each lookup must leave the working document intact.
    unavailable = b"Diff is not available"
    for name in ("giant", "ident", "crlf", "dense"):
        check(root, ":diffget<ret>", name, expected=current, message=unavailable)
    (root / "small").write_bytes(old["dense"])
    check(root, ":diffget<ret>", "small", expected=old["dense"], message=unavailable)
    (root / "small").write_bytes(current)
    # Two 9 MiB baselines cannot coexist, but a smaller lookup still fits.
    check(root, "]g:bn<ret>:diffget<ret>", "a", "b", expected=current, message=unavailable)
    check(root, "]g:bn<ret>]g:bn<ret>:diffget<ret>", "a", "b", "small", expected=old["small"])
    # Both sides fit in the compact line table despite all lines being distinct.
    (root / "unique").write_bytes(b"".join(b"X%07d\n" % i for i in range(310000)))
    check(root, ":diffget<ret>", "unique", expected=old["unique"])
    # An oversized untracked file must not exhaust the candidate arena
    # or hide a later exact match for a worktree rename.
    (root / "small").rename(root / "z-moved")
    (root / "z-moved").write_bytes(old["small"])
    (root / "candidate").write_bytes(old["giant"])
    check(root, "<space>g%unstaged renamed<ret>", "a", expected=old["small"])
    print("Git conversion, baseline cache, dense line index and rename limits passed")


def run(root):
    limit = 16 * MIB - 2 * 65536
    text = root / "text.txt"
    original = b"a" * limit
    text.write_bytes(original)
    check(root, "", text, expected=original)
    check(root, "ix", text, expected=original, message=b"Edit exceeds the document size limit")
    check(root, ":set insert-final-newline false<ret>:encoding utf-16le<ret>:w<ret>", text,
          message=b"Encoded file exceeds the document size limit")
    assert text.read_bytes() == original
    # Numeric character references can exceed the limit even when the
    # original text and every individual code point fit comfortably.
    large = "β".encode() * (3 * MIB) + b"\n"
    text.write_bytes(large)
    check(root, ":encoding windows-1252<ret>:w<ret>", text,
          message=b"Encoded file exceeds the document size limit")
    assert text.read_bytes() == large
    check(root, "", data=original + b"x", message=b"Could not read stdin")
    text.write_bytes(b"\xff\xfe" + "中".encode("utf-16le") * (6 * MIB))
    check(root, "", text, message=b"Decoded text exceeds the document size limit")
    # Stdin is an undoable insertion. Deleting it would double the history.
    data = b"abc\n" * (3 * MIB)
    check(root, "%d", data=data, message=b"undo history size limit", expected=data)
    a, b, c = (root / f"{name}.txt" for name in "abc")
    one = b"first file\n" * 500000
    two = b"second file\n" * 420000
    three = b"third\n" * 900000
    a.write_bytes(one)
    b.write_bytes(two)
    c.write_bytes(three)
    # A sequence of differently sized documents fragments the inactive pool.
    # Check every byte after moving back and forth and after closing a buffer.
    check(root, ":bn<ret>:bn<ret>:bn<ret>" * 3, a, b, c, expected=one)
    check(root, ":bp<ret>:bp<ret>", a, b, c, expected=two)
    # Start services too. Hidden snapshots then fragment independently
    # of the editor text pool while we rotate the same near-limit files.
    check(root, "]d" + ":bn<ret>" * 5, a, b, c, expected=three)
    # Reaching the final word should not depend on fitting a dictionary
    # of 900,000 copied strings into one Wasm array.
    text.write_bytes(b"shar\n")
    words = root / "words.txt"
    words.write_bytes(b"".join(b"%07d\n" % i for i in range(900000)) + b"sharedword\n")
    check(root, "A<C-x><C-n><ret><esc>", text, words, expected=b"sharedword\n")
    text.write_bytes(b"another\n" * 500000)
    check(root, ":open text.txt<ret>", a, b, c, message=b"Open buffers exceed", expected=one)
    check(root, ":bc<ret>:open text.txt<ret>", a, b, c, expected=text.read_bytes())
    print("Document, encoding, stdin, history and fragmented buffer limits passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="goose-helix-limits-") as work:
        run(Path(work))
        counted_edits(Path(work))
        interactive_edits(Path(work))
        repeat_limits(Path(work))
        repeat_pair_limits(Path(work))
        repeat_delete_limits(Path(work))
        repeat_line_limits(Path(work))
        macro_limits(Path(work))
        completion_limits(Path(work))
        comment_limits(Path(work))
        register_limits(Path(work))
        transform_limits(Path(work))
        reflow_limits(Path(work))
        process_limits(Path(work))
        workspace_limits()
        git_limits(Path(work) / "repo")
