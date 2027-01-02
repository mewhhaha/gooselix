"""Exercise checkout-based maintenance tasks without touching the working tree."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

BINARY = Path(os.environ.get("GOOSE_HELIX_XTASK", "build/xtask")).absolute()
RUNTIME = os.environ.get("GOOSE_HELIX_TEST_GRAMMAR_RUNTIME")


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
            env["GOOSE_HELIX_RUNTIME"] = RUNTIME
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

    def test_newlines_in_checkout_entries(self):
        # A corpus file with an embedded line break is still one file.
        original = self.themes
        folder = self.root / "themes"
        original.rename(folder)
        original.symlink_to(folder)
        (original / "accent\nlayer.toml").write_text('inherits="default"\n')
        (original / ".toml").write_text("ignored")
        self.invoke("theme-check")
        (original / "accent\nlayer.toml").write_text('x="missing"\n')
        self.assertIn("accent\nlayer", self.invoke("theme-check", rc=1))
        self.invoke("theme-check", "layer")
        corpus = self.root / "tests/indent"
        corpus.mkdir(parents=True)
        (corpus / "no\nmatch.txt").write_text("a\n")
        self.assertIn("no\nmatch.txt: no configured language", self.invoke("indent-check", rc=1))
        highlights = self.root / "tests/query/highlights/rust"
        highlights.mkdir(parents=True)
        (highlights / "split\ncase.rs").write_text("fn one() {}\n")
        self.assertIn("split\ncase.rs: skipped", self.invoke("highlight-check", "rust"))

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

    def test_indent_filter_and_grammar_failure(self):
        corpus = self.root / "tests/indent"
        corpus.mkdir(parents=True)
        (corpus / "no-such-language.txt").write_text("a\n")
        self.assertIn("no configured language", self.invoke("indent-check", rc=1))
        self.invoke("indent-check", "rust")
        (corpus / "rust.rs").write_text("fn main() {}\n")
        self.assertIn("missing grammar", self.invoke("indent-check", "rust", rc=1))

    @unittest.skipUnless(RUNTIME, "needs the Rust grammar")
    def test_indent_reindent_and_typing(self):
        corpus = self.root / "tests/indent"
        corpus.mkdir(parents=True)
        src = corpus / "rust.rs"
        src.write_text("fn main() {\n// skip this line\n    call();\n}\n")
        self.assertIn("no indent query", self.invoke("indent-check", native=True, rc=1))
        (self.queries / "indents.scm").write_text('(block) @indent\n"}" @outdent\n')
        self.assertEqual(self.invoke("indent-check", native=True), "Indent check succeeded\n")
        src.write_text("fn main() {\n        call();\n}\n")
        output = self.invoke("indent-check", rc=1, native=True)
        self.assertIn("rust.rs:2: typing under-indents: computed 4 columns, expected 8", output)
        self.assertIn("rust.rs:2: reindent expected 8 columns, computed 4", output)
        self.assertIn("Indent check failed: 2", output)

    def test_highlight_filter_and_missing_grammar(self):
        corpus = self.root / "tests/query/highlights"
        for name in ("rust", "not-a-language"):
            (corpus / name).mkdir(parents=True)
            (corpus / name / "example.rs").write_text("fn example() {}\n")
        self.assertIn("no configured language", self.invoke("highlight-check", rc=1))
        self.assertIn("skipped", self.invoke("highlight-check", "rust"))
        self.assertIn("usage", self.invoke("highlight-check", "--dump", rc=1))
        self.assertIn("not built", self.invoke("highlight-check", "--dump", "rust",
                                               corpus / "rust/example.rs", rc=1))

    def test_source_paths_and_invalid_utf8(self):
        actual = self.root / "folder"
        (actual / "nested").mkdir(parents=True)
        (self.root / "link").symlink_to(actual / "nested", target_is_directory=True)
        # Lexical removal of link/.. would incorrectly read the decoy.
        (self.root / "sample.rs").write_text("fn decoy() {}\n")
        target = actual / "sample.rs"
        target.write_text("fn found() {}\n")
        spelling = "link/../sample.rs"
        if RUNTIME:
            (self.queries / "highlights.scm").write_text("(identifier) @variable\n")
            dump = self.invoke("highlight-check", "--dump", "rust", spelling, native=True)
            self.assertIn('variable\t"found"', dump)
        else:
            self.assertIn("not built", self.invoke("highlight-check", "--dump", "rust", spelling, rc=1))
        target.write_bytes(b"fn invalid\xff() {}\n")
        self.assertIn("valid UTF-8", self.invoke("highlight-check", "--dump", "rust", spelling, rc=1))
        corpus = self.root / "tests/indent"
        corpus.mkdir(parents=True)
        (corpus / "rust.rs").write_bytes(target.read_bytes())
        self.assertIn("valid UTF-8", self.invoke("indent-check", "rust", rc=1))

    @unittest.skipUnless(RUNTIME, "needs the Rust grammar")
    def test_quantified_highlight_predicate(self):
        # The captures share a predicate on the last sibling. Expanding
        # its full operand list once per capture exceeds the reply limit.
        (self.queries / "highlights.scm").write_text(
            '((line_comment)+ @comment (function_item name: (identifier) @function)\n'
            ' (#eq? @function "target"))\n')
        src = self.root / "example.rs"
        comments = "// abc\n" * 650
        src.write_text(comments + "fn target(){}\n")
        dump = self.invoke("highlight-check", "--dump", "rust", src, native=True)
        self.assertEqual(dump, 'comment\t"// abc"\n' * 650 + 'function\t"target"\n')
        src.write_text(comments + "fn other(){}\n")
        self.assertEqual(self.invoke("highlight-check", "--dump", "rust", src, native=True), "")

    @unittest.skipUnless(RUNTIME, "needs the Rust grammar")
    def test_highlight_dump_and_assertions(self):
        corpus = self.root / "tests/query/highlights/rust"
        corpus.mkdir(parents=True)
        src = corpus / "example.rs"
        (self.queries / "highlights.scm").write_text(
            '(identifier) @variable\n(function_item name: (identifier) @function)\n'
            '(string_literal) @string\n')
        src.write_text('fn café() { let x = "hello"; }\n'
                       '// ^^^^^ @function\n// ^ !@variable */\n'
                       '   a ^ b;\n// ^ @variable\n')
        dump = self.invoke("highlight-check", "--dump", "rust", src, native=True)
        self.assertIn('function\t"café"\n', dump)
        self.assertIn('string\t"\\"hello\\""\n', dump)
        self.assertIn("(7 assertions)", self.invoke("highlight-check", "rust", native=True))
        src.write_text('fn f() { let x = "🏃🏼\u200d♂️e\u0301"; }\n')
        dump = self.invoke("highlight-check", "--dump", "rust", src, native=True)
        self.assertIn('string\t"\\"🏃🏼\\u{200d}♂\\u{fe0f}e\\u{301}\\""\n', dump)
        src.write_text("fn test() {}\n// ^^ ! @function\n//   ^ @variable\n")
        output = self.invoke("highlight-check", native=True, rc=1)
        self.assertIn("rust/example.rs:1:4: expected not function but got function", output)
        self.assertIn("3 of 3 assertion(s) wrong", output)

    @unittest.skipUnless(RUNTIME and (Path(RUNTIME) / "grammars/markdown_inline.tsg").exists(),
                         "needs Markdown grammars")
    def test_dump_complete_document(self):
        (self.queries.parent / "markdown").mkdir()
        (self.queries.parent / "markdown.inline").mkdir()
        (self.queries.parent / "markdown/injections.scm").write_text(
            '((inline) @injection.content (#set! injection.language "markdown.inline") (#set! injection.include-unnamed-children))\n')
        (self.queries.parent / "markdown.inline/highlights.scm").write_text(
            '(code_span) @markup.raw.inline\n')
        src = self.root / "example.md"
        src.write_text("".join(f"- text `tag{i}`.\n" for i in range(164)))
        dump = self.invoke("highlight-check", "--dump", "markdown", src, native=True)
        self.assertEqual(dump.count("markup.raw.inline\t"), 164)
        self.assertIn('markup.raw.inline\t"`tag163`"', dump)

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
