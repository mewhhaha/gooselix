#!/usr/bin/env python3
"""Compare the replies of parser workers with those of the C helper.

The helper around the C library that src/tree_sitter/worker.goose replaces
had almost the same protocol, which the worker describes. Its replies to the
requests below are recorded in tests/tree_sitter_core. To ask it again, or
to record, take it from the history (HELPER_CHANGES lists the differences):

    git show a919b59:src/core/syntax/bridge.c > /tmp/bridge.c
    tests/tree_sitter_worker.py --helper /tmp/bridge.c --sources DIR --record
"""
import argparse
from hashlib import sha256
from pathlib import Path
import socket
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

from tree_sitter_core import FIXTURES, FRAGMENTS, ROOT, Random, Reference, first_difference

PREVIOUS = 0xffffffff
FLAG = 0x80000000
# Slots by the kind of query. Slot 0 asks for nodes.
SLOTS = {"highlights": 1, "textobjects": 2, "indents": 3, "injections": 4, "rainbows": 7}


# The helper gave the positions of ranges in the document, where Helix gives
# zeros, and sent the rows of captures. It read rainbows match by match, and
# sent the size of a subtree only with these and highlights. Steps back over
# an extra node cost its cursor track of the aliases.
STEPS_BACK = """                for (uint32_t i = pivot; i > first; --i) {
                    if (!ts_tree_cursor_goto_previous_sibling(&cursor)) { full = true; break; }
                }
"""
HELPER_CHANGES = [
    (STEPS_BACK, "                if (pivot > first) move_to_child(&cursor, first);\n"),
    ("static void branch(", """static void move_to_child(TSTreeCursor *cursor, int64_t index) {
    ts_tree_cursor_goto_parent(cursor);
    ts_tree_cursor_goto_first_child(cursor);
    while (index-- > 0) ts_tree_cursor_goto_next_sibling(cursor);
}

static void branch("""),
    ("    if (ts_tree_cursor_goto_first_child_for_byte(cursor, first - 1) < 0) {",
     "    int64_t found = ts_tree_cursor_goto_first_child_for_byte(cursor, first - 1);\n    if (found < 0) {"),
    ("    ts_tree_cursor_goto_previous_sibling(cursor);\n", "    if (found > 0) move_to_child(cursor, found - 1);\n"),
    ("uint32_t start[3];", "uint32_t start[1];"),
    (" ||\n            start[1] > start[0] || start[2] > start[0]) exit(4);", ") exit(4);"),
    ("        p = (TSPoint){start[1], start[2]};\n", ""),
    ("        ranges[i].start_point = p;\n", ""),
    ("        ranges[i].end_point = p;\n", ""),
    ("            number(ts_node_start_point(node).row);\n", ""),
    ("            number(ts_node_end_point(node).row);\n", ""),
    ("    number(flags);\n", "    number(flags);\n    number(ts_node_descendant_count(node));\n"),
    ("            if (slot == 1 || slot == 7) number(", "            number("),
    ("(slot == 1 ? ts_query", "(slot == 1 || slot == 7 ? ts_query"),
    ("if (slot == 1 && literal", "if ((slot == 1 || slot == 7) && literal"),
    ("if (slot == 1 && count", "if ((slot == 1 || slot == 7) && count"),
]


def words(*numbers):
    return struct.pack(f"<{len(numbers)}I", *numbers)


class Worker:
    def __init__(self, command, kind):
        self.socket, other = socket.socketpair(socket.AF_UNIX, kind)
        self.socket.settimeout(20)
        self.process = subprocess.Popen(command, stdin=other, stdout=other)
        other.close()

    def receive(self, size):
        data = b""
        while len(data) < size:
            part = self.socket.recv(size - len(data) if self.socket.type == socket.SOCK_STREAM else 1 << 16)
            if not part:
                raise RuntimeError("the worker has ended")
            data += part
        return data

    def ask(self, request):
        for at in range(0, len(request), 32768):
            self.socket.sendall(request[at:at + 32768])
        # A packet that has the header can go on with the reply.
        header = self.receive(8)
        status, size = struct.unpack("<2I", header[:8])
        reply = header[8:]
        reply += self.receive(size - len(reply))
        return f"{status} {size} {sha256(reply).hexdigest()[:16]}"

    def close(self):
        self.socket.close()
        self.process.kill()
        self.process.wait()


def replacement(random, text):
    """A request that changes a part of the text, and the new text."""
    start = random.below(len(text) + 1)
    end = min(len(text), start + random.pick([0, 0, 1, 4, 40]))
    new = random.pick([*FRAGMENTS[:28], b"", b"word", text[:random.below(60)]])
    row, column = text.count(b"\n", 0, start), start - (text.rfind(b"\n", 0, start) + 1)
    request = words(0, 0, 0, FLAG | len(new), 0, 0, len(text), start, len(text) - end, row, column) + new
    return request, text[:start] + new + text[end:]


def views(random, size, slots):
    """Requests about the current tree."""
    yield words(0, 0, size, PREVIOUS, 0, 0)
    for slot in [0, 0, *slots]:
        start = random.below(size + 1)
        yield words(slot, start, random.pick([size, min(size, start + 30)]), PREVIOUS, 0, 0)
    yield words(0, random.below(size + 1), FLAG | random.pick([0, 1, 5, 64]), PREVIOUS, 0, 0)


def requests(folder, sample):
    random = Random(len(folder.name))
    text = sample.read_bytes()
    # Nothing has been parsed yet.
    yield words(0, 0, 0, PREVIOUS, 0, 0)
    yield words(0, 0, 0, len(text), 0, 0) + text
    slots = []
    for path in sorted((ROOT / "runtime/queries" / folder.name).glob("*.scm")):
        query = path.read_bytes()
        slots.append(SLOTS[path.stem])
        yield words(slots[-1], 0, 0, PREVIOUS, len(query), 0) + query
    for query in [b"(", b"(nothing)", b"(ERROR) @x (#eq? @y 1)"]:
        yield words(5, 0, 0, PREVIOUS, len(query), 0) + query
    for _ in range(3):
        yield words(0, 0, 0, len(text), 0, 0) + text
        yield from views(random, len(text), slots)
        for _ in range(6):
            request, text = replacement(random, text)
            yield request
            yield from views(random, len(text), slots)
        points = sorted(random.below(len(text) + 1) for _ in range(4))
        yield words(0, 0, 0, len(text), 0, 2) + text + words(*points)
        yield from views(random, len(text), slots)
        # A part of a document that starts at byte 50.
        yield words(0, 0, 0, len(text), 0, FLAG | 2) + text + words(50, *points)
        yield from views(random, len(text), slots)


def replies(worker, folder):
    sample, = folder.glob("sample.*")
    try:
        return [worker.ask(request) for request in requests(folder, sample)]
    finally:
        worker.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_worker")
    parser.add_argument("--helper", type=Path, help="source of the C helper")
    parser.add_argument("--sources", type=Path, help="directory with tree-house-bindings")
    parser.add_argument("--record", action="store_true")
    args = parser.parse_args()
    failures, count = [], 0
    with TemporaryDirectory(prefix="tree-sitter-worker-") as directory:
        scratch = Path(directory)
        reference = None
        if args.helper:
            program = scratch / "helper.c"
            source = args.helper.read_text()
            for old, new in HELPER_CHANGES:
                assert old in source
                source = source.replace(old, new)
            program.write_text('#include "lib.c"\n' + source)
            reference = Reference(args.sources, scratch, program)
        for folder in sorted(path for path in FIXTURES.iterdir() if path.is_dir()):
            recorded = folder / "worker_expected.txt"
            if reference:
                command = reference.grammar(folder.name, folder / "src")
                expected = replies(Worker(command, socket.SOCK_STREAM), folder)
                if args.record:
                    recorded.write_text("\n".join(expected) + "\n")
            else:
                expected = recorded.read_text().splitlines()
            command = [args.binary, "--allow-files", "/", "--", folder / "src"]
            actual = replies(Worker(command, socket.SOCK_SEQPACKET), folder)
            count += len(expected)
            if difference := first_difference(expected, actual):
                failures.append(f"{folder.name}: {difference}")
    for failure in failures:
        print(failure, file=sys.stderr)
    print(f"tree-sitter workers: {count} replies, {len(failures)} differences")
    return bool(failures) or not count


if __name__ == "__main__":
    sys.exit(main())
