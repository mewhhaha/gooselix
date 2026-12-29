"""Black-box checks against the installed launcher and wtime executable."""
import codecs
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest


EXE = Path(os.environ.get("GOOSELIX_TEST_BIN", "build/hx")).absolute()


class Sandbox(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="gooselix-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = {
            "PATH": os.environ["PATH"],
            "LANG": "C.UTF-8",
            "TERM": "xterm-256color",
            "HOME": str(self.root),
            "XDG_DATA_HOME": str(self.root / "data"),
            "XDG_CONFIG_HOME": str(self.root / "config"),
            "XDG_CACHE_HOME": str(self.root / "cache"),
        }

    def invoke(self, *args, data=b"", rc=0):
        proc = subprocess.run([EXE, *args], env=self.env, cwd=self.root, input=data,
                              capture_output=True, timeout=15)
        self.assertEqual(proc.returncode, rc, (args, proc.stderr, proc.stdout[:400]))
        return proc.stdout if not rc else proc.stderr

    def snapshot(self, keys="", *args, data=b""):
        return json.loads(self.invoke("--json", "--keys", keys, *args, data=data))

    def file(self, name, data=b""):
        p = self.root / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p


class CLI(Sandbox):
    def test_usage(self):
        self.assertIn(b"gooselix", self.invoke("-V"))
        self.assertIn(b"--grammar", self.invoke("--help"))
        self.assertIn(b"rust", self.invoke("--health", "rust"))
        self.assertIn(b"Helix", self.invoke("--tutor", "--headless"))
        for args in [("--unknown",), ("-g", "missing"), ("-c",), ("-w", "missing"),
                     ("--hsplit", "--vsplit"), ("--keys",), ("-z",)]:
            self.assertIn(b"gooselix:", self.invoke(*args, rc=1))

    def test_headless(self):
        original = "hello 👩‍💻\n".encode()
        self.assertEqual(self.invoke("--headless", "-", data=original), original)
        result = self.snapshot("%sfoo<ret>cbar<esc>", data=b"foo foo\n")
        self.assertEqual(result["text"], "bar bar\n")
        self.assertEqual(result["selections"], [[3, 4], [7, 8]])
        self.assertEqual(result["mode"], "normal")
        self.assertTrue(result["modified"])
        self.assertFalse(result["error"])
        self.assertEqual(self.snapshot(":echo %sh{printf hello}<ret>")["status"], "hello")
        self.assertEqual(self.invoke("--keys", "%|tr a-z A-Z<ret>", data=b"abc\n"), b"ABC\n")
        self.assertTrue(self.snapshot(":bogus<ret>")["error"])
        self.assertIn(b"No such command", self.invoke("--strict", "--keys", ":bogus<ret>", rc=1))

    def test_startup(self):
        self.file("src/a.txt", b"one\ntwo\n")
        self.file("src/b.py", b"pass\n")
        self.file("src/file:2", b"literal")
        self.file("-", b"dash")  # Helix resolves file paths before applying -w.
        self.assertEqual(self.snapshot("", "src/a.txt:2:2")["selections"], [[5, 6]])
        self.assertEqual(self.snapshot("", "+2", "src/a.txt")["selections"], [[4, 5]])
        self.assertEqual(self.snapshot("", "src/a.txt:1", "src/a.txt:2")["selections"], [[0, 1], [4, 5]])
        self.assertEqual(self.snapshot("", "src/file:2")["text"], "literal")
        self.assertEqual(self.invoke("--headless", "-w", "src", "--", "-"), b"dash")
        self.assertEqual(self.snapshot(":bn<ret>", "-w", "src", "src/a.txt", "src/b.py")["language"], "python")
        for split in ("--vsplit", "--hsplit"):
            result = self.snapshot("", split, "src/a.txt", "src/b.py")
            self.assertEqual(result["views"], 2)
            self.assertEqual(result["language"], "python")
            self.assertEqual(result["text"], "pass\n")

    def test_review_routing(self):
        self.assertIn(b"review list", self.invoke("review", "--help"))
        self.assertIn("error", json.loads(self.invoke("review", "unknown", rc=1)))
        self.file("review", b"regular file")
        self.assertEqual(self.invoke("review", "--headless"), b"regular file")
        self.assertIn(b"review add", self.invoke("review", "help"))

    def test_create_and_write(self):
        target = self.root / "file with spaces"
        result = self.snapshot("iHéllo<ret>世界<esc>:wq<ret>", target.name)
        self.assertEqual(target.read_text(), "Héllo\n世界\n")
        self.assertEqual(result["file"], str(target))
        self.assertFalse(result["modified"])
        self.assertFalse(result["error"])
        self.assertTrue(self.snapshot(":w sub/new<ret>", target.name)["error"])
        self.assertFalse((self.root / "sub").exists())
        self.assertFalse(self.snapshot(":w! sub/new<ret>", target.name)["error"])
        self.assertEqual((self.root / "sub/new").read_bytes(), target.read_bytes())
        self.file("other", b"existing content")
        self.assertTrue(self.snapshot(":w other<ret>", target.name)["error"])
        self.assertEqual((self.root / "other").read_bytes(), b"existing content")

    def test_links_and_permissions(self):
        path = self.file("original", b"old\n")
        path.chmod(0o751)
        (self.root / "link").symlink_to("original")
        inode = path.stat().st_ino
        self.assertFalse(self.snapshot("iX<esc>:w<ret>", "link")["error"])
        self.assertTrue((self.root / "link").is_symlink())
        self.assertEqual(path.read_bytes(), b"Xold\n")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o751)
        self.assertNotEqual(path.stat().st_ino, inode)
        os.link(path, self.root / "alias")
        inode = path.stat().st_ino
        self.assertFalse(self.snapshot("iY<esc>:w<ret>", "alias")["error"])
        self.assertEqual(path.read_bytes(), b"YXold\n")
        self.assertEqual((self.root / "alias").stat().st_ino, inode)
        path.chmod(0o444)
        self.assertTrue(self.snapshot("iZ<esc>:w<ret>", "original")["error"])
        self.assertEqual(path.read_bytes(), b"YXold\n")
        self.assertFalse(list(self.root.glob(".gooselix-*")))

    def test_encoding(self):
        for codec, bom in [("utf-8", codecs.BOM_UTF8), ("utf-16-le", codecs.BOM_UTF16_LE),
                           ("utf-16-be", codecs.BOM_UTF16_BE), ("cp1252", b"")]:
            if codec != "utf-8" and not shutil.which("iconv"):
                continue
            with self.subTest(codec=codec):
                path = self.file("sample", bom + "café\r\n".encode(codec))
                result = self.snapshot("i1<ret>2<esc>:w<ret>", path.name)
                self.assertFalse(result["error"], result)
                self.assertEqual(path.read_bytes(), bom + "1\r\n2café\r\n".encode(codec))
        if shutil.which("iconv"):
            path = self.file("latin", b"\xa3\n")
            self.assertTrue(self.snapshot("i😀<esc>:w<ret>", path.name)["error"])
            self.assertEqual(path.read_bytes(), b"\xa3\n")

    def test_large_io_and_history(self):
        text = b"\xce\xbbx\n" * 80000
        path = self.file("large.txt", text)
        self.assertEqual(self.invoke("--keys", "iZ<esc>u", path.name), text)
        self.assertEqual(self.invoke("--keys", "iZ<esc>uU:w<ret>", path.name), b"Z" + text)
        self.assertEqual(path.read_bytes(), b"Z" + text)

    def test_config(self):
        self.file("custom.toml", b'[editor]\nline-number = "relative"\n'
                  b'[editor.statusline]\nleft = ["mode", "file-name"]\n'
                  b'[keys.normal]\nF2 = ":echo custom"\n')
        args = ("-c", "custom.toml", "-v", "--log", "logs/editor.log")
        self.assertEqual(self.snapshot(":get line-number<ret>", *args)["status"], "relative")
        self.assertEqual(json.loads(self.snapshot(":get statusline.left<ret>", *args)["status"]),
                         ["mode", "file-name"])
        self.assertEqual(self.snapshot("<F2>", *args)["status"], "custom")
        self.assertIn("Gooselix", (self.root / "logs/editor.log").read_text())

    def test_local_trust(self):
        local = self.file(".helix/config.toml", b'[editor]\nline-number = "relative"\n')
        get = ":get line-number<ret>"
        self.assertEqual(self.snapshot(get)["status"], "absolute")
        self.assertEqual(self.snapshot(":workspace-trust<ret>" + get)["status"], "relative")
        self.assertEqual(self.snapshot(get)["status"], "relative")
        local.write_bytes(local.read_bytes() + b"# changed\n")
        self.assertEqual(self.snapshot(get)["status"], "absolute")
        self.assertEqual(self.snapshot(":workspace-exclude<ret>" + get)["status"], "absolute")
        self.assertEqual(self.snapshot(":workspace-untrust<ret>" + get)["status"], "absolute")


if __name__ == "__main__":
    unittest.main()
