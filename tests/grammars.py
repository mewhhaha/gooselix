"""Grammar CLI checks. All Git repositories and trust records are temporary."""
import os
from pathlib import Path
import shutil
import subprocess
import unittest

from cli import EXE, Sandbox

FIXTURES = Path(__file__).resolve().parent / "tree_sitter_core"


class GrammarCLI(Sandbox):
    def setUp(self):
        super().setUp()
        # No detached maintenance process should outlive a disposable
        # repository, including the shallow clones under the test runtime.
        self.env.update(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="maintenance.auto", GIT_CONFIG_VALUE_0="false",
                        GOOSELIX_RUNTIME=str(self.root / "runtime"), GIT_ALLOW_PROTOCOL="file",
                        GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")
        self.sources = self.root / "runtime/grammars/sources"
        self.outputs = self.sources.parent
        self.config = self.file("config/helix/languages.toml")
        self.remote = self.root / "local git source"
        self.remote.mkdir()
        self.git("init", "-q")
        self.revision = self.commit("first\n")

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Grammar test", "-c", "user.email=grammar@example.test",
             *args], env=self.env, cwd=self.remote, timeout=10).decode().strip()

    def commit(self, contents):
        (self.remote / "version").write_text(contents)
        self.git("add", "version")
        self.git("commit", "-q", "-m", "fixture")
        return self.git("rev-parse", "HEAD")

    def grammar(self, name="sample", rev=None):
        return (f'[[grammar]]\nname = "{name}"\n'
                f'source = {{ git = "{self.remote}", rev = "{rev or self.revision}" }}\n')

    def command(self, *args, rc=0, cwd=None):
        result = subprocess.run([EXE, *args], cwd=cwd or self.root, env=self.env,
                                input=b"", stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                timeout=40)
        text = result.stdout.decode()
        self.assertEqual(result.returncode, rc, (args, text[:800]))
        return text

    def test_explicit_trust_is_required(self):
        self.env["GOOSELIX_GRAMMARS"] = "sample"
        self.file("config/helix/config.toml", b'[editor.workspace-trust]\nlevel="insecure"\n')
        local = self.file(".helix/languages.toml", self.grammar().encode())
        sub = self.root / "project"
        sub.mkdir()

        def denied():
            notice = self.command("-g", "fetch", rc=1, cwd=sub)
            self.assertIn("workspace-trust", notice)
            self.assertIn("Unknown grammar sample", notice)

        denied()
        self.assertFalse((self.sources / "sample").exists())
        self.snapshot(":workspace-trust<ret>")
        self.assertIn("1/1 grammars ready", self.command("-g", "fetch", cwd=sub))
        version = self.sources / "sample/version"
        self.assertEqual(version.read_text(), "first\n")
        local.write_text(self.grammar(rev=self.commit("updated\n")))
        denied()
        self.assertEqual(version.read_text(), "first\n")
        self.snapshot(":workspace-trust<ret>")
        self.command("-g", "fetch")
        self.assertEqual(version.read_text(), "updated\n")
        self.file(".helix/other", b"changed")
        denied()
        self.snapshot(":workspace-exclude<ret>")
        denied()
        self.snapshot(":workspace-untrust<ret>")
        denied()

    def test_workspace_override_and_pinned_revisions(self):
        self.config.write_text('use-grammars = { only = ["sample"] }\n' + self.grammar())
        latest = self.commit("second\n")
        self.file(".helix/languages.toml", self.grammar(rev=f"sha1:{latest}").encode())
        version = self.sources / "sample/version"
        self.assertIn("1/1 grammars ready", self.command("--strict", "-g", "fetch"))
        self.assertEqual(version.read_text(), "first\n")
        self.snapshot(":workspace-trust<ret>")
        self.assertIn("1/1 grammars ready", self.command("--grammar", "fetch"))
        self.assertEqual(version.read_text(), "second\n")
        self.remote.rename(self.root / "unavailable")
        self.command("-g", "fetch", "--strict")
        self.assertEqual(version.read_text(), "second\n")

    def test_strict_fetch_continues_after_one_failure(self):
        self.config.write_text('use-grammars = { only = ["missing", "sample"] }\n'
                               + self.grammar("missing", "missing-ref") + self.grammar())
        version = self.sources / "sample/version"
        for args, rc in [(("--strict",), 1), ((), 0)]:
            output = self.command("-g", "fetch", *args, rc=rc)
            self.assertIn("fetch failed for missing", output)
            self.assertIn("1/2 grammars ready", output)
            self.assertEqual(version.read_text(), "first\n")

    def test_worker_limit_and_completion(self):
        # Record concurrent Git initializations in one append-only ledger.
        # The first pair waits for one another, without a timing threshold.
        wrapper = self.file("bin/git", b"""#!/usr/bin/env python3
import os, sys, time
from pathlib import Path
if sys.argv[1] == "init":
    ledger = Path(os.environ["LEDGER"])
    def record(event):
        with ledger.open("a") as out:
            print(event, Path.cwd().name, os.getppid(), file=out)
    record("start")
    end = time.monotonic() + 5
    while ledger.read_text().count("start") < 2 and time.monotonic() < end:
        time.sleep(0.01)
    record("end")
os.execv(os.environ["REAL_GIT"], sys.argv)
""")
        wrapper.chmod(0o755)
        ledger = self.file("ledger")
        self.env.update(REAL_GIT=shutil.which("git"), PATH=str(wrapper.parent) + ":" + self.env["PATH"],
                        LEDGER=str(ledger), GOOSELIX_GRAMMAR_JOBS="2")
        names = [f"sample{i}" for i in range(7)]
        self.config.write_text("".join(self.grammar(name) for name in names))
        self.env["GOOSELIX_GRAMMARS"] = ",".join(names)
        self.assertIn("7/7 grammars ready", self.command("--strict", "-g", "fetch"))
        active = set()
        seen = set()
        peak = 0
        for line in ledger.read_text().splitlines():
            event, name, pid = line.split()
            if event == "start":
                seen.add(name)
                active.add(pid)
                peak = max(peak, len(active))
            else:
                active.remove(pid)
        self.assertEqual(peak, 2)
        self.assertEqual(seen, set(names))
        self.assertFalse(active)
        for name in names:
            self.assertEqual((self.sources / name / "version").read_text(), "first\n")
        self.env["GOOSELIX_GRAMMAR_JOBS"] = "1"
        self.assertIn("7/7 grammars ready", self.command("--strict", "-g", "fetch"))
        for setting in ["0", "-1", "bad", "33"]:
            self.env["GOOSELIX_GRAMMAR_JOBS"] = setting
            self.assertIn("GOOSELIX_GRAMMAR_JOBS", self.command("-g", "fetch", rc=1))

    def test_fetch_skips_local_sources(self):
        self.config.write_text('use-grammars = { only = ["local"] }\n'
                               '[[grammar]]\nname="local"\nsource={path="future"}\n')
        self.assertIn("0/0 grammars ready", self.command("-g", "fetch", "--strict"))
        self.assertFalse((self.sources / "local").exists())

    def test_merging_selection_forms(self):
        for prefix in ("[use-grammars]\nonly", "use-grammars.only"):
            self.config.write_text(prefix + " = [\n 'sample', # pinned\n]\n" + self.grammar())
            self.file(".helix/languages.toml",
                      ('use-grammars = { only = ["second"] }\n'
                       + self.grammar("second")).encode())
            self.snapshot(":workspace-trust<ret>")
            self.assertIn("2/2 grammars ready", self.command("-g", "fetch", "--strict"))
            self.file(".helix/languages.toml", b"[use-grammars]\nexcept = ['sample']\n")
            self.snapshot(":workspace-trust<ret>")
            self.assertIn("1/1 grammars ready", self.command("-g", "fetch", "--strict"))

    def test_inline_grammar_layers(self):
        # A name-only overlay inherits the lower layer's entire source.
        self.config.write_text(
            'use-grammars = {only = ["sample", "extra"]}\n'
            'grammar = [{name="sample", source={git="' + str(self.remote)
            + '", rev="' + self.revision + '"}}]\n'
        )
        self.file("config/gooselix/languages.toml", b'grammar = [{name="sample"}]\n')
        self.file(".helix/languages.toml", self.grammar("extra").encode())
        self.snapshot(":workspace-trust<ret>")
        self.assertIn("2/2 grammars ready", self.command("--strict", "-g", "fetch"))
        for name in ("sample", "extra"):
            self.assertEqual((self.sources / name / "version").read_text(), "first\n")

    def test_replacing_a_grammar_source(self):
        self.config.write_text('use-grammars.only = ["sample"]\n' + self.grammar())
        self.file("config/gooselix/languages.toml",
                  b'grammar = [{name="sample",source={path="local directory"}}]\n')
        self.assertIn("0/0 grammars ready", self.command("--strict", "-g", "fetch"))
        self.assertFalse((self.sources / "sample").exists())

    def test_untagged_sources(self):
        self.env["GOOSELIX_GRAMMARS"] = "sample"
        for path in ["", "local"]:
            self.config.write_text('[[grammar]]\nname="sample"\n'
                                   f'source={{path="{path}", git="{self.remote}", rev="{self.revision}"}}\n')
            self.assertIn("0/0 grammars ready", self.command("--strict", "-g", "fetch"))
            self.assertFalse((self.sources / "sample").exists())
        self.config.write_text('[[grammar]]\nname="sample"\n'
                               f'source={{path=1, git="{self.remote}", rev="{self.revision}"}}\n')
        self.assertIn("1/1 grammars ready", self.command("--strict", "-g", "fetch"))
        self.assertEqual((self.sources / "sample/version").read_text(), "first\n")

    def test_dotted_git_source_and_long_branch(self):
        branch = "nonhex-" + "x" * 57
        self.git("branch", branch)
        self.config.write_text('use-grammars.only = ["sample"]\n[[grammar]]\nname="sample"\n'
                               f'source.git = "{self.remote}"\nsource.rev = "{branch}"\n')
        self.assertIn("1/1 grammars ready", self.command("-g", "fetch", "--strict"))
        self.assertEqual((self.sources / "sample/version").read_text(), "first\n")
        self.assertEqual(subprocess.check_output(
            ["git", "rev-parse", "--show-object-format"], env=self.env,
            cwd=self.sources / "sample", timeout=10).strip(), b"sha1")

    def test_malformed_grammar_source(self):
        self.env["GOOSELIX_GRAMMARS"] = "sample"
        # Invalid "only" alone leaves the bundled "except" list intact.
        for text in ['use-grammars = {only = [1]}', 'use-grammars.only = false']:
            self.config.write_text(text + "\n" + self.grammar())
            self.assertIn("1/1 grammars ready", self.command("--strict", "-g", "fetch"))
        for text in ['use-grammars = {only = [1], except = false}', 'use-grammars = false',
                     '[use-grammars]\nonly = ["a",, "b"]',
                     '[[grammar]]\nname="sample"\nsource={path=1234}',
                     '[[grammar]]\nname=7\nsource={path="."}',
                     '[[grammar]]\nname="sample"\nbad={path="."}',
                     'grammar = [{name="sample",source={path=1234}}]',
                     'grammar = [{name="sample",source={git="file",rev=123}}]',
                     'grammar = [{name="sample",source={path="."}, name="other"}]',
                     'grammar = [{name="sample",source={path="foo\\u0000bar"}}]']:
            self.config.write_text(text + "\n")
            with self.subTest(text=text):
                self.assertIn("Invalid grammar configuration", self.command("-g", "fetch", rc=1))

    def test_fatal_errors_even_without_strict(self):
        self.env["GOOSELIX_GRAMMARS"] = "unknown"
        self.assertIn("Unknown grammar", self.command("-g", "fetch", rc=1))
        self.config.write_text('[[grammar]]\nname="bad"\nsource={git="file"}\n')
        self.assertIn("Invalid grammar configuration", self.command("-g", "fetch", rc=1))
        bin_dir = self.root / "no-git"
        bin_dir.mkdir()
        for tool in ("dirname", "readlink"):
            (bin_dir / tool).symlink_to(shutil.which(tool))
        self.env["PATH"] = str(bin_dir)
        self.assertIn("Git is required", self.command("-g", "build", rc=1))

    def test_long_grammar_checkout(self):
        for size in (65, 251, 252):
            name = "g" * size
            self.env["GOOSELIX_GRAMMARS"] = name
            self.config.write_text(self.grammar(name))
            with self.subTest(length=size):
                if size > 251:
                    self.assertIn("Invalid grammar configuration", self.command("-g", "fetch", rc=1))
                else:
                    self.assertIn("1/1 grammars ready", self.command("-g", "fetch", "--strict"))
                    self.assertEqual((self.sources / name / "version").read_text(), "first\n")

    def sources_of(self, grammar, path):
        """Copy the generated sources of a grammar to PATH/src."""
        target = self.root / path / "src"
        shutil.copytree(FIXTURES / grammar / "src", target)
        return target

    def local(self, path="local", name="sample"):
        self.env["GOOSELIX_GRAMMARS"] = name
        self.config.write_text(f'[[grammar]]\nname="{name}"\nsource={{path="{path}"}}\n')
        return self.outputs / f"{name}.tsg"

    def rename_symbol(self, parser, name):
        """Change what the output has to contain."""
        text = (FIXTURES / "json/src/parser.c").read_text()
        parser.write_text(text.replace('[sym_string] = "string"', f'[sym_string] = "{name}"'))

    def test_long_grammar_and_language_names(self):
        name = "g" * 251
        alias = "🐝" * 40
        parser = self.sources_of("html", "sample") / "parser.c"
        parser.write_text(parser.read_text().replace("tree_sitter_html", f"tree_sitter_{name}"))
        scanner = parser.with_name("scanner.c")
        scanner.write_text(scanner.read_text().replace("tree_sitter_html", f"tree_sitter_{name}"))
        target = self.local("sample", name)
        self.env["NO_COLOR"] = "1"
        with self.config.open("a") as out:
            out.write(f"[[language]]\nname='{alias}'\nscope='source.example'\nfile-types=['custom']\n"
                      f"grammar='{name}'\n")
        self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
        previous = target.stat().st_ino
        self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
        self.assertEqual(target.stat().st_ino, previous)
        self.assertIn("Tree-sitter parser: ✓", self.command("--health", alias))
        self.file("test.custom", b"<section>text</section>\n")
        result = self.snapshot("ll<A-o>cX<esc>", "test.custom")
        self.assertEqual(result["language"], alias)
        self.assertEqual(result["text"], "<X>text</section>\n")

        # A fixed injection marker can be longer than a capture name.
        # Both profiles use this same grammar but have independent pairs.
        child = "embedded_" + "β" * 70
        with self.config.open("a") as out:
            out.write(f"[[language]]\nname='{child}'\nscope='source.embedded'\nfile-types=[]\n"
                      f"grammar='{name}'\nauto-pairs={{'?'='!'}}\n")
        # Place the grammar and the query in different runtime directories.
        alternate = self.root / "config/helix/runtime/grammars"
        alternate.mkdir(parents=True)
        target.rename(alternate / target.name)
        self.file(f"config/gooselix/runtime/queries/{alias}/injections.scm",
                  f'((script_element (raw_text) @injection.content) (#set! injection.language "{child}"))'.encode())
        self.file("test.custom", b"<script>    </script>\n")
        self.assertEqual(self.snapshot("9li?<esc>", "test.custom")["text"], "<script> ?!   </script>\n")
        self.assertEqual(self.snapshot("i?<esc>", "test.custom")["text"], "?<script>    </script>\n")

    def test_concurrent_builds(self):
        from concurrent.futures import ThreadPoolExecutor
        from threading import Barrier

        target = self.local()
        parser = self.sources_of("json", "local") / "parser.c"
        stamp = target.with_name("sample.tsg.stamp")

        def concurrent():
            start = Barrier(6)

            def build(_):
                start.wait(timeout=20)
                output = self.command("-g", "build", "--strict")
                return output, target.stat().st_ino

            with ThreadPoolExecutor(start.parties) as pool:
                results = list(pool.map(build, range(start.parties)))
            for output, _ in results:
                self.assertIn("1/1 grammars ready", output)
            # The first one to get the lock has built it for all.
            self.assertEqual({inode for _, inode in results}, {target.stat().st_ino})
            self.assertEqual(list(target.parent.glob("*.tmp")), [])
            return target.read_bytes()

        first = concurrent()
        self.assertIn(b"string_content", first)
        self.assertTrue(target.with_name("sample.tsg.build-lock").is_file())
        self.assertTrue(stamp.is_file())
        self.rename_symbol(parser, "renamed")
        second = concurrent()
        self.assertIn(b"renamed", second)
        # Another builder using the same runtime has replaced the output.
        target.write_bytes(first)
        stamp.write_bytes(b"another builder's stamp")
        self.assertEqual(concurrent(), second)
        current = stamp.read_bytes()
        parser.write_bytes(b"invalid C\n")
        self.command("-g", "build", "--strict", rc=1)
        self.assertEqual(target.read_bytes(), second)
        self.assertEqual(stamp.read_bytes(), current)

    def test_local_source_resolution(self):
        (self.root / "project/entry").mkdir(parents=True)
        (self.root / "alias").symlink_to("project/entry")
        for path, name in [("project/dialect", "linked"), ("~/dialect", "literal"), ("dialect", "ordinary")]:
            self.rename_symbol(self.sources_of("json", path) / "parser.c", name)

        def build(path, rc=0):
            target = self.local(path)
            self.command("-g", "build", "--strict", rc=rc)
            return target.read_bytes()

        self.assertIn(b"ordinary", build("dialect"))
        self.assertIn(b"linked", build("alias/../dialect"))
        self.assertIn(b"linked", build("project/dialect"))
        self.assertIn(b"literal", build("~/dialect"))
        self.assertIn(b"literal", build("missing/../dialect", rc=1))

    def test_large_header(self):
        target = self.local()
        header = self.sources_of("json", "local") / "include/shared.h"
        header.parent.mkdir()
        with header.open("wb") as file:
            file.seek(17 * 1024 * 1024)
            file.write(b"A")

        def build():
            self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
            return target.stat().st_ino

        first = build()
        self.assertEqual(build(), first)
        info = header.stat()
        with header.open("r+b") as file:
            file.seek(-1, os.SEEK_END)
            file.write(b"B")
        os.utime(header, ns=(info.st_atime_ns, info.st_mtime_ns))
        second = build()
        self.assertNotEqual(second, first)
        self.assertEqual(build(), second)

    def test_build_inputs(self):
        target = self.local()
        base = self.sources_of("html", "project/dialect").parent
        (self.root / "local").symlink_to(base)
        header = self.file("project/common/shared.h", b"#define RESULT 1\n")
        linked = self.file("headers/value.h", b"#define MORE 2\n")
        nested = self.file("project/dialect/common/sub/line\nbreak.h")
        (base / "src/include").symlink_to(linked.parent)
        (base / "src/include/cycle").symlink_to(base / "src")
        scanner = base / "src/scanner.c"
        original = scanner.read_text()
        scanner.write_text('#include "../../common/shared.h"\n#include "include/value.h"\n' + original
                           + "\nint tree_sitter_html_number(void) { static int number = RESULT + MORE; return number; }\n")

        def build(changed):
            before = target.stat().st_ino if target.exists() else None
            self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
            self.assertEqual(target.stat().st_ino != before, changed)
            return target.read_bytes()

        first = build(True)
        self.assertTrue(first.startswith(b"gooseTSG"), first[:8])
        header.touch()
        self.file("project/dialect/src/node-types.json", b"[]")
        build(False)
        header.write_bytes(b"#define RESULT 9\n")
        second = build(True)
        self.assertNotEqual(first, second)
        linked.write_bytes(b"#define MORE 3\n")
        self.assertNotEqual(second, build(True))
        nested.write_bytes(b"// update\n")
        build(True)
        scanner.write_bytes(scanner.read_bytes() + b"\n")
        previous = build(True)
        scanner.write_text("#error broken\n")
        self.assertIn("0/1 grammars ready", self.command("-g", "build", "--strict", rc=1))
        self.assertEqual(target.read_bytes(), previous)
        # The grammar has external tokens, so it needs its scanner.
        scanner.unlink()
        self.assertIn("no external scanner", self.command("-g", "build", "--strict", rc=1))
        scanner.write_text(original)
        self.assertNotEqual(previous, build(True))
        build(False)
        self.assertFalse(list(target.parent.glob("*.tmp*")))

    def test_linked_directories(self):
        """Dotfile managers put absolute symlinks in the config directory."""
        self.sources_of("json", "real/json")
        (self.root / "link").symlink_to(self.root / "real")
        target = self.local("link/json", "json")
        for directory, moved in ((self.config.parent, "moved-config"), (self.outputs, "moved-outputs")):
            directory.mkdir(parents=True, exist_ok=True)
            directory.rename(self.root / moved)
            directory.symlink_to(self.root / moved)
        self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
        self.assertEqual({file.name for file in target.parent.iterdir()} - {"sources"},
                         {"json.tsg", "json.tsg.stamp", "json.tsg.build-lock"})
        built = target.stat()
        self.command("-g", "build", "--strict")
        self.assertEqual(target.stat().st_ino, built.st_ino)

    def test_exhausted_compiler(self):
        """Sources that end one build do not end the others."""
        nested = self.sources_of("html", "nested")
        scanner = nested / "scanner.c"
        scanner.write_text(scanner.read_text() + "static int deep(int a) { " + "if (a) ; else " * 200000 + "; return 0; }\n")
        self.sources_of("json", "good")
        self.config.write_text("".join(f'[[grammar]]\nname="{name}"\nsource={{path="{name}"}}\n' for name in ("nested", "good")))
        self.env["GOOSELIX_GRAMMARS"] = "nested,good"
        for jobs in ("1", "4"):
            self.env["GOOSELIX_GRAMMAR_JOBS"] = jobs
            output = self.command("-g", "build", "--strict", rc=1)
            # The AArch64 runtime reports the same limit itself.
            self.assertRegex(output, "nested: stopped by signal 11|call depth exhausted\nbuild failed for nested")
            self.assertIn("1/2 grammars ready", output)
        # A name is all that a source file can hide behind.
        scanner.unlink()
        os.mkfifo(scanner)
        self.assertIn(f"Cannot read grammar input {scanner}", self.command("-g", "build", "--strict", rc=1))

    def test_build_strict_and_retain_previous_grammar(self):
        self.config.write_text('use-grammars = { only = ["sample", "missing"] }\n'
                               '[[grammar]]\nname="sample"\nsource={path="my parser"}\n'
                               '[[grammar]]\nname="missing"\nsource={path="missing"}\n')
        source = self.sources_of("json", "my parser") / "parser.c"
        target = self.outputs / "sample.tsg"
        self.assertIn("1/2 grammars ready", self.command("-g", "build"))
        original = target.read_bytes()
        self.assertIn("1/2 grammars ready", self.command("-g", "build", "--strict", rc=1))
        source.write_text("invalid C code\n")
        self.assertIn("0/2 grammars ready", self.command("--strict", "-g", "build", rc=1))
        self.assertEqual(target.read_bytes(), original)
        self.assertFalse(list(target.parent.glob("*.tmp*")))


if __name__ == "__main__":
    unittest.main()
