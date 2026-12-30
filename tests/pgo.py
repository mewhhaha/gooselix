"""Check the profile merger without requesting CPU-specific code or a PTY."""
from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "contrib"))
import pgo


class Profiles(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "raw").mkdir()
        (self.root / "instrumented").mkdir()
        self.binary = self.root / "instrumented/gooselix.elf"
        self.binary.touch()
        self.raw = self.root / "raw"

    def profile(self, name, calls, edge, targets=(), module=12, destination=3):
        data = bytearray(struct.pack("<8sIIQIIQ", b"WTPGO2", 2, bool(targets), module, 1, 0, 0))
        data.extend(struct.pack("<QQ", calls, 0))
        if targets:
            winning, hits = targets[0]
            ids = [t[0] for t in targets] + [0] * (3 - len(targets))
            weights = [t[1] for t in targets] + [0] * (3 - len(targets))
            data.extend(struct.pack("<QQII3II3Q", calls, hits, winning, len(targets), *ids, 0, *weights))
        data.extend(struct.pack("<IIIQ", 0, 2, destination, edge))
        path = self.raw / (name + ".wtpgo")
        path.write_bytes(data)
        return path

    def test_function_and_edge_counts(self):
        a = self.profile("A", 10, 4)
        b = self.profile("B", 3, 2)
        expected = self.profile("C", 13, 6)
        self.assertEqual(pgo.aggregate([a, b]), expected.read_bytes())

    def test_saturated_counts_and_ranked_calls(self):
        a = self.profile("A", pgo.MAX_COUNT, pgo.MAX_COUNT, [(2, 20), (1, 12)])
        b = self.profile("B", 50, 25, [(1, 20), (3, 18), (4, 12)])
        expected = self.profile("C", pgo.MAX_COUNT, pgo.MAX_COUNT, [(1, 32), (2, 20), (3, 18)])
        self.assertEqual(pgo.aggregate([a, b]), expected.read_bytes())

    def test_invalid_profiles(self):
        a = self.profile("A", 10, 8)
        bad = self.profile("bad", 10, 2)
        for data in (b"", a.read_bytes()[:-1], b"INVALID!" + a.read_bytes()[8:]):
            bad.write_bytes(data)
            with self.assertRaises(ValueError):
                pgo.aggregate([a, bad])
        for options in (dict(module=13), dict(destination=8)):
            bad = self.profile("bad", 10, 2, **options)
            with self.assertRaises(ValueError):
                pgo.aggregate([a, bad])

    def test_ignore_stale_profiles(self):
        stale = self.profile("old", 2, 1, module=99)
        os.utime(stale, (1, 1))
        with self.assertRaises(ValueError):
            pgo.merge(self.root)
        current = self.profile("new", 10, 8)
        with redirect_stdout(io.StringIO()):
            pgo.merge(self.root)
        self.assertEqual((self.root / "merged.wtpgo").read_bytes(), current.read_bytes())


if __name__ == "__main__":
    unittest.main()
