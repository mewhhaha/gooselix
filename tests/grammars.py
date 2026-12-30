"""Grammar CLI checks. All Git repositories and trust records are temporary."""
import os
from pathlib import Path
import shutil
import subprocess
import unittest

from cli import EXE, Sandbox


class GrammarCLI(Sandbox):
    def setUp(self):
        super().setUp()
        # No detached maintenance process should outlive a disposable
        # repository, including the shallow clones under the test runtime.
        self.env.update(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="maintenance.auto", GIT_CONFIG_VALUE_0="false",
                        GOOSELIX_RUNTIME=str(self.root / "runtime"), GIT_ALLOW_PROTOCOL="file",
                        GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")
        self.sources = self.root / "runtime/grammars/sources"
        # The offline fetch tests need no C runtime or downloads. Build tests
        # below use the verified upstream source from test-grammars.
        self.vendor = self.sources / "tree-house-bindings-0.3.2/vendor"
        (self.vendor / "src").mkdir(parents=True)
        (self.vendor / "src/lib.c").touch()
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
        for size in (65, 252, 253):
            name = "g" * size
            self.env["GOOSELIX_GRAMMARS"] = name
            self.config.write_text(self.grammar(name))
            with self.subTest(length=size):
                if size > 252:
                    self.assertIn("Invalid grammar configuration", self.command("-g", "fetch", rc=1))
                else:
                    self.assertIn("1/1 grammars ready", self.command("-g", "fetch", "--strict"))
                    self.assertEqual((self.sources / name / "version").read_text(), "first\n")

    @unittest.skipUnless(os.environ.get("GOOSELIX_TEST_GRAMMAR_RUNTIME"), "needs the parser runtime")
    def test_long_native_grammar(self):
        grammars = Path(os.environ["GOOSELIX_TEST_GRAMMAR_RUNTIME"]) / "grammars"
        shutil.copytree(grammars / "sources" / self.vendor.parent.name / "vendor",
                        self.vendor, dirs_exist_ok=True)
        parser = self.root / "sample/src"
        shutil.copytree(grammars / "sources/html/src", parser)
        name = "g" * 252
        alias = "🐝" * 40
        source = parser / "parser.c"
        source.write_text(f"#define tree_sitter_html tree_sitter_{name}\n" + source.read_text())
        self.env.update(GOOSELIX_GRAMMARS=name, NO_COLOR="1")
        self.config.write_text(
            f"[[grammar]]\nname='{name}'\nsource={{path='sample'}}\n"
            f"[[language]]\nname='{alias}'\nscope='source.example'\nfile-types=['custom']\n"
            f"grammar='{name}'\n"
        )
        self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
        target = self.sources.parent / f"{name}.so"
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
        # Place the library and query in different runtime directories
        # while using the versioned helper in the original runtime.
        alternate = self.root / "config/helix/runtime/grammars"
        alternate.mkdir(parents=True)
        target.rename(alternate / target.name)
        self.file(f"config/gooselix/runtime/queries/{alias}/injections.scm",
                  f'((script_element (raw_text) @injection.content) (#set! injection.language "{child}"))'.encode())
        self.file("test.custom", b"<script>    </script>\n")
        self.assertEqual(self.snapshot("9li?<esc>", "test.custom")["text"], "<script> ?!   </script>\n")
        self.assertEqual(self.snapshot("i?<esc>", "test.custom")["text"], "?<script>    </script>\n")

    def compilers(self):
        # Record actual compiler invocations without downloading the native
        # runtime. Save the helper's stdin instead of linking a parser host.
        self.env["PATH"] = str(self.root / "compiler") + ":" + self.env["PATH"]
        log = self.file("compiled")
        for compiler in ("cc", "c++"):
            tool = self.file(f"compiler/{compiler}", b"""#!/usr/bin/env python3
from pathlib import Path
import sys
tool = Path(__file__)
args = sys.argv[1:]
driver = "src/lib.c" in args
with (tool.parents[1] / "compiled").open("a") as log:
    print("bridge" if driver else tool.name, file=log)
if driver:
    Path(args[args.index("-o") + 1]).write_bytes(sys.stdin.buffer.read())
else:
    import os
    exe = """ + repr(shutil.which(compiler) or "/missing").encode() + b"""
    os.execv(exe, [exe] + args)
""")
            tool.chmod(0o755)
        return log

    @unittest.skipUnless(shutil.which("cc"), "needs the host C compiler")
    def test_concurrent_builds(self):
        from concurrent.futures import ThreadPoolExecutor
        from threading import Barrier

        log = self.compilers()
        self.env["GOOSELIX_GRAMMARS"] = "sample"
        self.config.write_text('[[grammar]]\nname="sample"\nsource={path="local"}\n')
        parser = self.file("local/src/parser.c", b"int parser(void) { return 7; }\n")
        stamp = self.sources.parent / "sample.stamp"
        target = self.sources.parent / "sample.so"

        def concurrent(*expected):
            log.write_text("")
            start = Barrier(6)

            def build(_):
                start.wait(timeout=20)
                return self.command("-g", "build", "--strict")

            with ThreadPoolExecutor(start.parties) as pool:
                for output in pool.map(build, range(start.parties)):
                    self.assertIn("1/1 grammars ready", output)
            self.assertEqual(log.read_text().split(), list(expected))
            self.assertEqual(list(target.parent.glob("*.tmp")), [])
            return target.read_bytes()

        first = concurrent("bridge", "cc")
        self.assertTrue(target.with_suffix(".build-lock").is_file())
        self.assertTrue(stamp.is_file())
        parser.write_bytes(b"int parser(void) { return 8; }\n")
        second = concurrent("cc")
        self.assertNotEqual(first, second)
        # Another builder using the same runtime has replaced the output.
        target.write_bytes(first)
        stamp.write_bytes(b"another builder's stamp")
        self.assertEqual(concurrent("cc"), second)
        current = stamp.read_bytes()
        parser.write_bytes(b"invalid C\n")
        self.command("-g", "build", "--strict", rc=1)
        self.assertEqual(target.read_bytes(), second)
        self.assertEqual(stamp.read_bytes(), current)

    @unittest.skipUnless(shutil.which("cc"), "needs the host C compiler")
    def test_local_source_resolution(self):
        self.compilers()
        self.env["GOOSELIX_GRAMMARS"] = "sample"
        (self.root / "project/entry").mkdir(parents=True)
        (self.root / "alias").symlink_to("project/entry")
        self.file("project/dialect/src/parser.c", b"int parser(void) { return 7; }\n")
        self.file("~/dialect/src/parser.c", b"int parser(void) { return 8; }\n")
        self.file("dialect/src/parser.c", b"int parser(void) { return 9; }\n")
        target = self.sources.parent / "sample.so"

        def build(path, rc=0):
            self.config.write_text(f'[[grammar]]\nname="sample"\nsource={{path="{path}"}}\n')
            self.command("-g", "build", "--strict", rc=rc)
            return target.read_bytes()

        ordinary = build("dialect")
        linked = build("alias/../dialect")
        self.assertNotEqual(linked, ordinary)
        self.assertEqual(linked, build("project/dialect"))
        literal = build("~/dialect")
        self.assertNotIn(literal, (ordinary, linked))
        self.assertEqual(literal, build("missing/../dialect", rc=1))

    @unittest.skipUnless(shutil.which("cc"), "needs the host C compiler")
    def test_large_header(self):
        log = self.compilers()
        self.env["GOOSELIX_GRAMMARS"] = "sample"
        self.config.write_text('[[grammar]]\nname="sample"\nsource={path="local"}\n')
        self.file("local/src/parser.c", b"int parser(void) { return 7; }\n")
        header = self.file("local/src/include/shared.h")
        with header.open("wb") as file:
            file.seek(17 * 1024 * 1024)
            file.write(b"A")

        def build(*expected):
            log.write_text("")
            self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
            self.assertEqual(log.read_text().split(), list(expected))

        build("bridge", "cc")
        build()
        info = header.stat()
        with header.open("r+b") as file:
            file.seek(-1, os.SEEK_END)
            file.write(b"B")
        os.utime(header, ns=(info.st_atime_ns, info.st_mtime_ns))
        build("cc")
        build()

    @unittest.skipUnless(shutil.which("cc") and shutil.which("c++"), "needs the host compilers")
    def test_build_inputs(self):
        log = self.compilers()
        self.env["GOOSELIX_GRAMMARS"] = "sample"
        self.config.write_text('[[grammar]]\nname="sample"\nsource={path="local"}\n')
        base = self.root / "project/dialect"
        self.file("project/dialect/src/parser.c", b"int parser(void) { return 7; }\n")
        (self.root / "local").symlink_to(base)
        header = self.file("project/common/shared.h", b"#define RESULT 1\n")
        linked = self.file("headers/value.h", b"#define MORE 2\n")
        nested = self.file("project/dialect/common/sub/line\nbreak.h")
        (base / "src/include").symlink_to(linked.parent)
        (base / "src/include/cycle").symlink_to(base / "src")
        scanner = self.file("project/dialect/src/scanner.cc", (
            b'#include "../../common/shared.h"\n#include "include/value.h"\n'
            b'extern "C" int scanner(void) { return RESULT + MORE; }\n'
        ))
        target = self.sources.parent / "sample.so"

        def build(*expected):
            log.write_text("")
            self.assertIn("1/1 grammars ready", self.command("-g", "build", "--strict"))
            self.assertEqual(log.read_text().split(), list(expected))
            return target.read_bytes()

        first = build("bridge", "c++", "cc")
        self.assertTrue(first.startswith(b"\x7fELF"))
        header.touch()
        self.file("project/dialect/src/node-types.json", b"[]")
        self.assertEqual(first, build())
        header.write_bytes(b"#define RESULT 9\n")
        second = build("c++", "cc")
        self.assertNotEqual(first, second)
        linked.write_bytes(b"#define MORE 3\n")
        self.assertNotEqual(second, build("c++", "cc"))
        nested.write_bytes(b"// update\n")
        build("c++", "cc")
        scanner.write_bytes(scanner.read_bytes() + b"\n")
        build("c++", "cc")
        (self.vendor / "src/lib.c").write_text("/* changed */\n")
        build("bridge")
        self.env["CPATH"] = str(base / "src")
        build("bridge", "c++", "cc")
        with (self.root / "compiler/c++").open("ab") as tool:
            tool.write(b"\n")
        build("c++", "cc")
        with (self.root / "compiler/cc").open("ab") as tool:
            tool.write(b"\n")
        previous = build("bridge", "c++", "cc")
        scanner.write_text("#error broken\n")
        self.assertIn("0/1 grammars ready", self.command("-g", "build", "--strict", rc=1))
        self.assertEqual(target.read_bytes(), previous)
        scanner.unlink()
        self.assertNotEqual(previous, build("cc"))
        build()
        self.assertFalse(list(target.parent.glob("*.tmp*")))

    @unittest.skipUnless(os.environ.get("GOOSELIX_TEST_GRAMMAR_RUNTIME"), "needs the parser runtime")
    def test_build_strict_and_retain_previous_library(self):
        actual = Path(os.environ["GOOSELIX_TEST_GRAMMAR_RUNTIME"])
        shutil.copytree(actual / "grammars/sources" / self.vendor.parent.name / "vendor",
                        self.vendor, dirs_exist_ok=True)
        self.config.write_text('use-grammars = { only = ["sample", "missing"] }\n'
                               '[[grammar]]\nname="sample"\nsource={path="my parser"}\n'
                               '[[grammar]]\nname="missing"\nsource={path="missing"}\n')
        source = self.file("my parser/src/parser.c", b"int test_export(void) { return 1; }\n")
        target = self.sources.parent / "sample.so"
        self.assertIn("1/2 grammars ready", self.command("-g", "build"))
        original = target.read_bytes()
        self.assertTrue(original.startswith(b"\x7fELF"))
        self.assertIn("1/2 grammars ready", self.command("-g", "build", "--strict", rc=1))
        source.write_text("invalid C code\n")
        self.assertIn("0/2 grammars ready", self.command("--strict", "-g", "build", rc=1))
        self.assertEqual(target.read_bytes(), original)
        self.assertFalse(list(target.parent.glob("*.tmp*")))


if __name__ == "__main__":
    unittest.main()
