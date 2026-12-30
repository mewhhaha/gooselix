"""Exercise checkout-based maintenance tasks without touching the working tree."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

BINARY = Path(os.environ.get("GOOSELIX_XTASK", "build/xtask")).absolute()
RUNTIME = os.environ.get("GOOSELIX_TEST_GRAMMAR_RUNTIME")


class Maintenance(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.themes = self.root / "runtime/themes"
        self.themes.mkdir(parents=True)
        self.queries = self.root / "runtime/queries/rust"
        self.queries.mkdir(parents=True)

    def invoke(self, *args, rc=0, native=False):
        env = dict(PATH=os.environ["PATH"], HOME=str(self.root))
        if native:
            env["GOOSELIX_RUNTIME"] = RUNTIME
        p = subprocess.run([BINARY, "--allow-files", "/", "--allow-env", "*", "--", *args],
                           env=env, cwd=self.root, timeout=20, text=True, capture_output=True)
        self.assertEqual(p.returncode, rc, (args, p.stderr, p.stdout[:300]))
        return p.stdout

    def test_docgen_checks_stale_data(self):
        self.invoke("docgen")
        book = self.root / "book/src/generated"
        lang = book / "lang-support.md"
        self.assertIn("| rust |  |", lang.read_text())
        self.invoke("docgen", "--check")
        (self.queries / "highlights.scm").write_text("; checkout-only query\n")
        self.assertIn("lang-support.md", self.invoke("docgen", "--check", rc=1))
        self.assertIn("| rust |  |", lang.read_text())
        self.invoke("docgen")
        self.assertIn("| rust | ✓ |", lang.read_text())
        self.assertIn("Default keybinds", (book / "static-cmd.md").read_text())
        self.assertIn("`:quit`", (book / "typable-cmd.md").read_text())

    def test_theme_failures_and_filters(self):
        (self.themes / "source.toml").write_text('''"comment" = {fg="ink",modifiers=["italic"]}
[palette]
ink="#001122"
''')
        child = self.themes / "child.toml"
        child.write_text('inherits="source"\n"test"={underline={color="ink",style="curl"}}\n')
        self.invoke("theme-check")
        for value in ['inherits="child"', 'inherits="absent"', 'x={bg="missing"}', 'x=123',
                      'x={bad="red"}', 'x={modifiers=["not-valid"]}', 'x={underline=7}',
                      'x={underline={style="straight"}}', 'x={underline={unexpected="line"}}',
                      '[palette]\nc="#GGGGGG"', 'x="green"\nx="red"']:
            with self.subTest(value=value):
                child.write_text(value + "\n")
                self.assertIn("child", self.invoke("theme-check", rc=1))
                self.invoke("theme-check", "source", "default")

    def test_query_skip(self):
        self.assertIn("Skipped 1", self.invoke("query-check", "rust"))

    @unittest.skipUnless(RUNTIME, "needs the Rust grammar")
    def test_query_compilation_uses_checkout(self):
        query = self.queries / "highlights.scm"
        query.write_text("(identifier) @variable\n")
        self.assertIn("1 queries compiled", self.invoke("query-check", "rust", native=True))
        query.write_text("; inherits: other\n")
        other = self.queries.parent / "other"
        other.mkdir()
        (other / "highlights.scm").write_text("(not_a_real_node) @foo\n")
        self.assertIn("rust/highlights.scm", self.invoke("query-check", "rust", rc=1, native=True))


if __name__ == "__main__":
    unittest.main()
