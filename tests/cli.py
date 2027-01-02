"""Black-box checks against the installed executable."""
import codecs
import itertools
import json
import os
from pathlib import Path
import resource
import shutil
import signal
import stat
import subprocess
import tempfile
import unittest


EXE = Path(os.environ.get("GOOSE_HELIX_TEST_BIN", "build/gx")).absolute()


class Sandbox(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="goose-helix-test-")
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
    def test_logical_working_directory(self):
        real = self.root / "physical"
        real.mkdir()
        (self.root / "link").symlink_to(real, target_is_directory=True)
        self.file("physical/data.txt", b"from link\n")
        self.file("outside.txt", b"outer\n")
        self.env["PWD"] = str(self.root / "link")
        def in_link(keys):
            return json.loads(subprocess.check_output(
                [EXE, "--json", "--keys", keys, "data.txt"], cwd=real, env=self.env, timeout=10))
        result = in_link(":echo %{current_working_directory} %{file_path_absolute}<ret>")
        self.assertEqual(result["status"], f"{self.root}/link {self.root}/link/data.txt")
        self.assertEqual(result["file"], str(self.root / "link/data.txt"))
        self.env["PWD"] = str(self.root)
        self.assertEqual(in_link(":pwd<ret>")["status"], f"Current working directory is {real}")
        for initial in [("-w", "link"), ("link",)]:
            result = self.snapshot("<esc>:pwd<ret>", *initial)
            self.assertEqual(result["status"], f"Current working directory is {self.root}/link")
        result = self.snapshot(":cd link<ret>:echo %{buffer_name} %reg{%}<ret>", "outside.txt")
        self.assertEqual(result["status"], "~/outside.txt ~/outside.txt")
        result = self.snapshot(":cd link<ret>:w<ret>", "outside.txt")
        self.assertEqual(result["status"], "'~/outside.txt' written, 2L 6B")
        self.assertEqual(self.snapshot(":echo %{buffer_name}<ret>", "link/data.txt")["status"],
                         "link/data.txt")

    def test_malformed_names_become_text(self):
        folder = os.fsencode(self.root) + b"/d\xff"
        os.mkdir(folder)
        with open(folder + b"/a\xfe.txt", "wb") as stream:
            stream.write(b"\n")
        name = f"{self.root}/d\ufffd/a\ufffd.txt"
        for keys, expected in [
            ('"%P', "d\ufffd/a\ufffd.txt"), ("i<C-r>%<esc>", "d\ufffd/a\ufffd.txt"),
            (":insert-output printf %%s '%{buffer_name}'<ret>", "d\ufffd/a\ufffd.txt"),
            (":insert-output printf %%s '%{file_path_absolute}'<ret>", name),
        ]:
            state = self.snapshot(keys, b"d\xff/a\xfe.txt")
            self.assertEqual(state["text"], expected + "\n", keys)
        state = self.snapshot(":insert-output printf %%s '%{current_working_directory}'<ret>", "-w", b"d\xff")
        self.assertEqual(state["text"].strip(), f"{self.root}/d\ufffd")

    def test_directory_commands(self):
        self.file("a/file.txt", b"hello\n")
        (self.root / "b").mkdir()
        for keys, expected in [
            ("pwd", f"Current working directory is {self.root}"),
            ("cd a", f"Current working directory is now {self.root}/a"),
            ("cd a<ret>:cd -- -", f"Current working directory is now {self.root}"),
            ("cd -- -", "'change-current-directory': No previous working directory"),
            ("popd", "Stack is empty"),
            ("show-directory-stack", "Stack is empty"),
            ("pushd missing<ret>:show-directory-stack", str(self.root)),
            ("pushd a<ret>:pushd ../b<ret>:show-directory-stack", f"{self.root}/a {self.root}"),
            ("pushd a<ret>:pushd ../b<ret>:popd", f"Current working directory is now {self.root}/a"),
            ("cd bad", "'change-current-directory': Could not change working directory to 'bad': "
                       "No such file or directory (os error 2)"),
            ("cd a/file.txt", "'change-current-directory': Could not change working directory to "
                              "'a/file.txt': Not a directory (os error 20)"),
            ("pushd a<ret>:" + "pushd .<ret>:"*10 + "show-directory-stack",
             " ".join([str(self.root / "a")] * 10)),
        ]:
            with self.subTest(keys=keys):
                result = self.snapshot(":" + keys + "<ret>", "a/file.txt")
                self.assertEqual(result["status"], expected)

    def test_bounded_reads(self):
        too_large = self.file("large.txt")
        with too_large.open("wb") as stream:
            stream.truncate(1 << 32)
        self.assertIn(b"document size limit", self.invoke("--headless", "large.txt", rc=1))
        self.file("small.txt", b"existing buffer\n")
        state = self.snapshot(":open large.txt<ret>", "small.txt")
        self.assertTrue(state["error"])
        self.assertIn("document size limit", state["status"])
        self.assertEqual(state["text"], "existing buffer\n")
        self.assertEqual(state["buffers"], 1)
        if Path("/proc/self/status").is_file():
            self.assertIn("Name:", self.snapshot("", "/proc/self/status")["text"])

    def test_json_chunk_boundaries(self):
        text = ("é" * 16383 + "中👩‍💻\n" + "\x02" * 35000 + "\\\t\"\n")
        self.assertEqual(self.snapshot("", data=text.encode())["text"], text)

    def test_document_initialization(self):
        self.file("empty.txt")
        self.assertEqual(self.snapshot("", "empty.txt")["text"], "")
        self.assertEqual(self.snapshot(data=b"")["text"], "")
        for command in ("new", "vsplit-new", "hsplit-new"):
            result = self.snapshot(f":{command}<ret>", data=b"abc")
            self.assertEqual(result["text"], "\n")
            self.assertFalse(result["modified"])
        self.assertEqual(self.snapshot("", "fresh.txt")["text"], "\n")
        self.assertFalse((self.root / "fresh.txt").exists())
        self.file(".editorconfig", b"root=true\n[*.txt]\nend_of_line=crlf\n")
        self.assertEqual(self.snapshot("", "fresh.txt")["text"], "\r\n")
        self.assertEqual(self.snapshot("", "empty.txt")["text"], "")
        self.assertEqual(self.snapshot(":set default-line-ending crlf<ret>:new<ret>")["text"], "\r\n")
        self.assertEqual(self.snapshot("l:vs<ret>l:hs<ret>", data=b"abcd\n")["selections"], [[2, 3]])
        self.assertEqual(self.snapshot("l:vs<ret>l:hs<ret>l:q<ret>", data=b"abcd\n")["selections"], [[2, 3]])

    def test_goto_file(self):
        target = self.file("src/docs/日本語.txt", b"right directory\n")
        self.file("docs/日本語.txt", b"wrong directory\n")
        for spelling, move in [
            ('"docs/日本語.txt"', ""),
            ("src=docs/日本語.txt:5", "8l"),
            ("(" + "a" * 1400 + " docs/日本語.txt)", "1407l"),
            ("${UNSET:-docs}/日本語.txt", "4l"),
            ("$FOLDER/日本語.txt", ""),
            ("　 docs/日本語.txt　", "%"),
        ]:
            with self.subTest(spelling=spelling):
                self.env["FOLDER"] = "docs"
                p = self.file("src/index", spelling.encode())
                result = self.snapshot(move + "gf", p)
                self.assertEqual(result["file"], str(target), result)
                self.assertEqual(result["text"], "right directory\n")
        self.assertEqual(self.snapshot("gf日本<ret>", self.file("src/index", b"docs"))["file"],
                         str(target))
        self.assertEqual(self.snapshot("gf", data=b"~/src/index")["text"], "docs")

    def test_goto_file_multiple(self):
        self.file("source/sub/one", b"one\n")
        target = self.file("source/two", b"two\n")
        source = self.file("source/index", b"sub/one\ntwo\n")
        for keys, views in [("gf", 1), ("<C-w>f", 3), ("<C-w>F", 3)]:
            with self.subTest(keys=keys):
                result = self.snapshot("%s[^\\n]+<ret>" + keys, source)
                self.assertEqual(result["file"], str(target), result)
                self.assertEqual((result["views"], result["buffers"]), (views, 3))

    def test_goto_url(self):
        target = self.file("café [1] #?.txt", b"hello\n")
        for host in ["", "localhost", "LOCALhost"]:
            url = target.as_uri().replace("file://", "file://" + host)
            result = self.snapshot("%gf", data=(url + "?a=2#link").encode())
            self.assertEqual(result["file"], str(target))
            self.assertEqual(result["text"], "hello\n")
        # No desktop software should be run by headless editing.
        binary = self.file("image.bin", b"\x89PNG\x00")
        for url in ["https://example.invalid/a?b=c", binary.as_uri()]:
            result = self.snapshot("%gf", data=url.encode())
            self.assertEqual(result["file"], "")
            self.assertEqual(result["status"], url)

    def test_open_picker_directories_and_positions(self):
        self.file("start.txt", b"one\ntwo\nthree\n")
        target = self.file("nested dir/chosen.txt", b"selected\n")
        self.file("chosen.txt", b"wrong\n")
        self.file("more/marker.txt", b"other\n")
        for command, views in (("open", 1), ("vsplit", 2), ("hsplit", 2)):
            out = self.snapshot(f":{command} '~/nested dir'<ret>chosen<ret>", "start.txt")
            self.assertEqual((out["text"], out["file"], out["views"]), ("selected\n", str(target), views))
            out = self.snapshot(f":{command} 'nested dir'<ret><esc>", "start.txt")
            self.assertEqual((out["views"], out["buffers"]), (1, 1))
        out = self.snapshot(":o 'nested dir'<ret>chosen<C-v>", "start.txt")
        self.assertEqual((out["text"], out["views"]), ("selected\n", 2))
        out = self.snapshot(":o 'nested dir' more<ret><esc>chosen<ret>", "start.txt")
        self.assertEqual(out["file"], str(target))
        out = self.snapshot(":o start.txt:3:2<ret>", "start.txt")
        self.assertEqual(out["selections"], [[9, 10]])
        out = self.snapshot("jl:o start.txt<ret>", "start.txt")
        self.assertEqual(out["selections"], [[0, 1]])

    def test_usage(self):
        self.assertIn(b"goose-helix", self.invoke("-V"))
        self.assertIn(b"--grammar", self.invoke("--help"))
        self.assertIn(b"rust", self.invoke("--health", "rust"))
        self.assertIn(b"Helix", self.invoke("--tutor", "--headless"))
        for args in [("--unknown",), ("-g", "missing"), ("-c",), ("-w", "missing"),
                     ("--hsplit", "--vsplit"), ("--keys",), ("-z",)]:
            self.assertIn(b"gx:", self.invoke(*args, rc=1))

    def test_health_of_broken_files(self):
        file = self.file("config/helix/config.toml", b"editor.x = 1\n")
        out = self.invoke("--health", "clipboard").decode()
        self.assertTrue(out.startswith("\x1b[0;31mConfiguration file malformed\x1b[m\nunknown field `x`,"), out)
        self.assertTrue(out.endswith("\n\n"), out)
        file.unlink()
        # A trusted workspace is part of the configuration. The fork prints the same lines.
        file.write_text('[editor.workspace-trust]\nlevel = "insecure"\n')
        local = self.file(".helix/config.toml", b"editor.x = 1\n")
        out = self.invoke("--health", "clipboard").decode()
        self.assertTrue(out.startswith("\x1b[0;31mConfiguration file malformed\x1b[m\nunknown field `x`,"), out)
        file.write_text("")
        self.assertIn("System clipboard provider: ", self.invoke("--health", "clipboard").decode())
        file.unlink()
        file.mkdir()
        self.assertEqual(self.invoke("--health", "clipboard").decode(),
                         "\x1b[0;31mConfiguration file malformed\x1b[m\nIs a directory (os error 21)\n")
        file.rmdir()
        local.unlink()
        # The report reads the same TOML values as the editor, but its
        # message has the path within the file and not the language.
        self.file("config/helix/languages.toml", b'[[language]]\nname = "x"\n')
        command = [EXE, "--health", "toml"]
        run = subprocess.run(command, env=self.env, cwd=self.root, capture_output=True, text=True, timeout=30)
        self.assertEqual(run.stderr, "\x1b[0;31mError parsing user language config\x1b[m: missing field `scope`\n"
                                     "in `language`\n\n\x1b[0;33mUsing default language config\x1b[m\n")
        self.assertIn("Configured language servers", run.stdout)

    def test_health(self):
        self.assertIn(b"\x1b[0;31mLanguage 'unknown' not found\x1b[m", self.invoke("--health", "unknown"))
        self.env["NO_COLOR"] = "1"
        missing = self.invoke("--health", "foo")
        self.assertIn(b"Language 'foo' not found", missing)
        self.assertIn(b"Did you mean one of these: fennel, fish", missing)
        self.assertNotIn(b"Did you mean", self.invoke("--health", "9xyz"))
        self.file("config/helix/languages.toml", b'''
use-grammars = { only = ["rust", "python"] }
[language-server.rust-analyzer]
command = "cat"
[[language]]
name = "rust"
formatter = { command = "tr", args = ["a", "b"] }
debugger = { name = "test-dap", command = "tee", transport = "stdio", templates = [] }
''')
        info = self.invoke("--health", "rust")
        self.assertIn(b"rust-analyzer: " + os.fsencode(shutil.which("cat")), info)
        for label, command in [("debug adapter", "tee"), ("formatter", "tr")]:
            self.assertIn(f"Configured {label}:\n  ✓ {shutil.which(command)}\n".encode(), info)
        for kind in (b"Highlight", b"Textobject", b"Indent", b"Tags", b"Rainbow"):
            self.assertIn(kind + " queries: ✓".encode(), info)
        selected = self.invoke("--health", "languages")
        self.assertIn(b"use-grammars", selected)
        self.assertIn(b"rust    ", selected)
        self.assertIn(b"pytho", selected)
        self.assertNotIn(b"ada     ", selected)
        listing = self.invoke("--health", "all-languages")
        self.assertNotIn(b"use-grammars", listing)
        self.assertNotIn(b"\x1b[", listing)
        self.assertIn(b"ada     ", listing)
        self.assertGreater(len(listing.splitlines()), 341)
        self.assertIn(b"System clipboard provider:", self.invoke("--health", "clipboard"))
        self.assertIn(b"Log file: ", self.invoke("--health", "all"))

    def test_directory_from_before_the_rename(self):
        """config/gooselix and GOOSELIX_RUNTIME still work until the new names exist."""
        self.env["NO_COLOR"] = "1"
        old = self.root / "config/gooselix"
        (old / "runtime").mkdir(parents=True)
        self.file("config/helix/config.toml", b"editor.true-color = true\n")
        self.file("config/gooselix/themes/mine.toml", b'inherits = "default"\n')
        self.file("config/gooselix/languages.toml", b'[[language]]\nname="custom"\nscope="source.custom"\nfile-types=["gx"]\ncomment-tokens="!"\n')
        self.file("file.gx", b"x\n")
        self.assertIn(f"Runtime directory is empty: {old}/runtime".encode(), self.invoke("--health"))
        self.assertEqual(self.snapshot(":theme mine<ret>:theme<ret>")["status"], "mine")
        self.assertEqual(self.snapshot("<C-c>", "file.gx")["text"], "! x\n")
        explicit = self.root / "override"
        self.env["GOOSELIX_RUNTIME"] = str(explicit)
        self.assertIn(f"Runtime directory does not exist: {explicit}".encode(), self.invoke("--health"))
        (self.root / "config/goose-helix").mkdir()
        self.assertNotIn(f"{old}/runtime".encode(), self.invoke("--health"))
        self.assertNotEqual(self.snapshot("<C-c>", "file.gx")["text"], "! x\n")

    def test_runtime_search_order_and_diagnostics(self):
        self.env["NO_COLOR"] = "1"
        explicit = self.root / "override"
        self.env["GOOSE_HELIX_RUNTIME"] = str(explicit)
        empty = self.root / "config/goose-helix/runtime"
        empty.mkdir(parents=True)
        user = self.root / "config/helix/runtime"
        shared = self.root / "shared"
        user.parent.mkdir()
        user.symlink_to(shared)
        packaged = self.root / "package"
        self.env["HELIX_RUNTIME"] = str(packaged)
        packaged.mkdir()
        (packaged / "\n").touch()
        self.file("shared/themes/priority.toml", b'inherits = "default"\n')
        self.file("package/themes/priority.toml", b'inherits = "no-such-theme"\n')
        self.file("config/helix/config.toml", b"editor.true-color = true\n")
        report = self.invoke("--health")
        for message in (f"Runtime directory does not exist: {explicit}", f"Runtime directory is empty: {empty}",
                        f"Runtime directory {user} is symlinked to: {shared}"):
            self.assertEqual(report.count(message.encode()), 1)
        self.assertNotIn(f"Runtime directory is empty: {user}".encode(), report)
        self.assertNotIn(f"Runtime directory is empty: {packaged}".encode(), report)
        self.assertEqual(self.snapshot(":theme priority<ret>:theme<ret>")["status"], "priority")
        # A same-named theme in a higher layer can inherit the lower one.
        self.file("override/themes/priority.toml", b'inherits = "priority"\n')
        self.assertEqual(self.snapshot(":theme priority<ret>:theme<ret>")["status"], "priority")
        self.file("override/themes/priority.toml", b'inherits = "does-not-exist"\n')
        self.assertTrue(self.snapshot(":theme priority<ret>")["error"])
        empty.rmdir()
        empty.symlink_to("missing")
        report = self.invoke("--health")
        self.assertIn(f"Runtime directory {empty} is symlinked to: missing".encode(), report)
        self.assertIn(f"Runtime directory does not exist: {empty}".encode(), report)

    def test_health_filter_uses_whole_language_names(self):
        self.file("config/helix/languages.toml", """
use-grammars.only = ["rust,go", "βeta", " ruby ", "text"]
[[language]]
name = "βeta"
scope = "source.β"
file-types = []
""".encode())
        table = self.invoke("--health", "languages").decode()
        self.assertIn("βeta", table)
        self.assertIn("use-grammars", table)
        for excluded in ("rust", "go", "ruby", "ada"):
            self.assertNotIn("\n" + excluded + " ", table)

    def test_command_flags(self):
        for command, expected in {
            ":sort -r --reverse": "'sort': flag '--reverse' specified more than once",
            ":sort -ir": "'sort': unknown flag '-ir'",
            ":echo -name": "'echo': unknown flag '-name'",
            ":echo -- -name": "-name",
            ":echo": "'echo': expected at least 1 argument, got 0",
            ":set-register a": "'set-register': expected exactly 2 arguments, got 1",
            ":update --no-code-actions": "'update': unknown flag '--no-code-actions'",
            ":q foo": "'quit': expected no arguments, got 1",
            ":set-register a --raw value<ret>:echo -- %reg{a}": "--raw value",
        }.items():
            self.assertEqual(self.snapshot(command + "<ret>")["status"], expected)
        result = self.snapshot(":sort -z %sh{touch unexpected}<ret>")
        self.assertIn("unknown flag", result["status"])
        self.assertFalse((self.root / "unexpected").exists())

    def test_prompt_completion(self):
        for command, expected in {
            ":ec<tab> hello": "hello",
            ":echo %{cursor_l<tab>}": "1",
            ":echo %u<tab>{0041}": "A",
            ":get scrollo<tab>": "5",
            ":get srlof<tab>": "5",
            ":echo <C-s>": "hello",
            ":echo abc<ret>:": "abc",
            ":echo one<ret>:echo two<ret>:<up><up>": "one",
            ":echo one<ret>:echo one<ret>:echo %reg{:}": "echo %reg{:}echo one",
        }.items():
            with self.subTest(command=command):
                self.assertEqual(self.snapshot(command+"<ret>", data=b"hello world\n")["status"], expected)
        self.assertEqual(self.snapshot(":2<esc>", data=b"one\ntwo\n")["selections"], [[0, 1]])
        for part, name in [("some", "some name%"), ("quo", "quoted'name space%"),
                           ("lead", "'leading"), ("nest/l", "nest/long.txt")]:
            path = self.file(name, b"opened\n")
            result = self.snapshot(f":open {part}<tab><ret>")
            self.assertEqual(result["file"], str(path))
            self.assertEqual(result["text"], "opened\n")

    def test_runtime_options(self):
        for command, expected in {
            "get SCROLLOFF": "5",
            "get file-picker.max-depth": "null",
            "get unknown": "'get-option': Unknown key `unknown`",
            "get shell.0": '"sh"',
            "get terminal": "null",
            "toggle mouse": "'mouse' is now set to false",
            "toggle scrolloff 8 9": "'scrolloff' is now set to 8",
            "toggle rulers [72, 81] [100]": "'rulers' is now set to [72,81]",
            "toggle rulers [72, 81] [100]<ret>:toggle rulers [72,81] [100]": "'rulers' is now set to [100]",
            'toggle search {"wrap-around":true,"smart-case":true} {"wrap-around":false}':
                "'search' is now set to {\"wrap-around\":false}",
            'toggle search {"wrap-around":false,"smart-case":true}':
                "'search' is now set to {\"smart-case\":true,\"wrap-around\":false}",
            r'set auto-pairs {"\u0078":"()","x":"X"}<ret>:get auto-pairs': '{"x":"X"}',
            "set shell.0 bash<ret>:get shell": '["bash","-c"]',
            "set auto-pairs {\"q\":\"Q\"}<ret>:get auto-pairs": '{"q":"Q"}',
            "set line-number relative<ret>:toggle line-number absolute relative":
                "'line-number' is now set to \"absolute\"",
        }.items():
            with self.subTest(command=command):
                result = self.snapshot(":"+command+"<ret>")
                self.assertEqual(result["status"], expected)
        for command in ["set scrolloff -1", "set mouse 1", "set shell ['sh', '-c']",
                        "set cursor-shape.normal sideways", "toggle line-number", "toggle mouse true"]:
            with self.subTest(command=command):
                self.assertTrue(self.snapshot(":"+command+"<ret>")["error"])
        for command, key, expected in [
            ('set cursor-shape {"normal":"bar"}', "cursor-shape",
             {"normal": "bar", "insert": "block", "select": "block"}),
            ('set cursor-shape {"normal":"bar","insert":"bad"}', "cursor-shape.normal", "block"),
            ('set terminal {"command":"term","args":["--open","two words"]}', "terminal",
             {"command": "term", "args": ["--open", "two words"]}),
            ('set soft-wrap.wrap-indicator "=<gt> "', "soft-wrap.wrap-indicator", "=> "),
            ('set workspace-lsp-roots ["src","test files"]', "workspace-lsp-roots", ["src", "test files"]),
            ("set soft-wrap.max-wrap 48<ret>:set soft-wrap.max-wrap null", "soft-wrap.max-wrap", None),
        ]:
            with self.subTest(command=command):
                raw = self.snapshot(f":{command}<ret>:get {key}<ret>")["status"]
                self.assertEqual(json.loads(raw), expected)

    def test_surround_preview(self):
        data = b"(foo) (bar)\n"
        self.assertEqual(self.snapshot("lmr(", data=data)["selections"], [[0, 1], [4, 5]])
        self.assertEqual(self.snapshot("lmr(<esc>", data=data)["selections"], [[1, 2]])
        self.assertEqual(self.snapshot("lmr([", data=data)["text"], "[foo] (bar)\n")
        # A missing source delimiter must not consume the next command.
        self.assertEqual(self.snapshot("lmr{d", data=data)["text"], "(oo) (bar)\n")
        self.assertEqual(self.snapshot("lmd{", data=data)["status"], "Surround pair not found around all cursors")

    def test_logging(self):
        path = self.root / "logs/sample.log"
        keys = "iINSERTED-TEXT<esc>:echo my-argument<ret>:bogus<ret>"
        # Helix logs refused commands for debugging, not as warnings.
        self.snapshot(keys, "--log", str(path))
        self.assertEqual(path.read_text(), "")
        for verbosity, last in enumerate(["INFO", "DEBUG", "TRACE"], 1):
            self.snapshot(keys, "--log", str(path), "-" + "v" * verbosity)
            log = path.read_text()
            self.assertRegex(log, r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3} helix_")
            self.assertIn(f"[{last}]", log)
            self.assertNotIn("[WARN]", log)
            self.assertEqual(log.count("bogus"), verbosity - 1)
            self.assertNotIn("my-argument", log)
            self.assertNotIn("INSERTED-TEXT", log)
            if verbosity < 3:
                self.assertNotIn("[TRACE]", log)
        self.assertIn("Starting goose-helix", self.snapshot(":log-open<ret>", "--log", str(path))["text"])
        self.assertIn(b"initialize logging", self.invoke("--log", ".", "--headless", rc=1))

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
        self.assertIn(b"no such command", self.invoke("--strict", "--keys", ":bogus<ret>", rc=1))

    def test_global_search(self):
        chosen = self.file("src/main.rs", b"first\r\nhello WORLD\r\nnext line\r\nend\r\n")
        self.file("other.rs", b"hello world\n")
        self.file("bad.txt", b"hello world\0binary")
        self.file(".ignore", b"ignored.rs\n")
        self.file("ignored.rs", b"hello world\n")
        keys = r"<space>/hello world %path main<ret>"
        result = self.snapshot(keys)
        self.assertEqual(result["file"], str(chosen))
        self.assertEqual(result["selections"], [[7, 20]])
        result = self.snapshot(r"<space>/hello world\r?\nnext %p main<C-v>")
        self.assertEqual(result["views"], 2)
        self.assertEqual(result["selections"], [[7, 31]])
        result = self.snapshot(r"<space>/WORLD<ret>")
        self.assertEqual(result["file"], str(chosen))
        self.assertEqual(self.snapshot(r"<space>/hello world %p ignored<ret>")["file"], "")
        self.assertEqual(self.snapshot(r"<space>/hello world %p bad<ret>")["file"], "")
        # Only the log explains a pattern that finds nothing.
        self.assertEqual(self.snapshot("<space>/[<ret>", "-v", "--log", "hx.log")["status"], "")
        self.assertIn("Dynamic request failed: Failed to compile regex", (self.root / "hx.log").read_text())

    def test_search_uses_buffers_and_cwd(self):
        self.file(".git/HEAD", b"ref: refs/heads/main\n")
        self.file("project.txt", b"outside\n")
        first = self.file("inner/one.txt", b"abc\n")
        self.file("inner/two.txt", b"second\n")
        keys = "iunsaved <esc>:bn<ret><space>/unsaved<ret>"
        result = self.snapshot(keys, "-w", "inner", "inner/one.txt", "inner/two.txt")
        self.assertEqual(result["file"], str(first))
        self.assertEqual(result["selections"], [[0, 12]])
        self.assertEqual(result["text"], "unsaved abc\n")
        self.assertTrue(result["modified"])
        self.assertEqual(first.read_bytes(), b"abc\n")
        result = self.snapshot("<space>/outside<ret>", "-w", "inner", "inner/one.txt")
        self.assertEqual(result["file"], str(first))

    def test_picker_register_and_history(self):
        target = self.file("target.txt", b"100% charged\n\nagain: 100% charged\n")
        self.file("start.txt", b"empty\n")
        keys = r"<space>/100\% charged<ret>:bn<ret><space>/<ret><end><ret>"
        result = self.snapshot(keys, "start.txt", "target.txt")
        self.assertEqual(result["file"], str(target))
        self.assertEqual(result["selections"], [[14, 34]])
        result = self.snapshot(":set-register a charged<ret><space>/<C-r>a<ret>", "start.txt")
        self.assertEqual(result["file"], str(target))
        result = self.snapshot("<space>/charged<ret><space>'<down><ret>", "start.txt")
        self.assertEqual(result["selections"], [[14, 34]])
        result = self.snapshot("<space>ftarget<C-s>", "start.txt")
        self.assertEqual((result["views"], result["file"]), (2, str(target)))

    def test_search_chunk_boundaries(self):
        # Split a four-byte scalar across consecutive 64 KiB reads.
        path = self.file("large.txt", b"x" * 65535 + "🙂\nhit\n".encode())
        result = self.snapshot("<space>/hit<ret>")
        self.assertEqual(result["file"], str(path))
        self.assertEqual(result["selections"], [[65540, 65544]])
        self.file("large.txt", b"abc\nabc\n\nabc")
        self.assertEqual(self.snapshot("<space>/abc<down><ret>")["selections"], [[4, 8]])
        self.assertEqual(self.snapshot(r"<space>/abc\n?<ret>")["selections"], [[0, 8]])
        self.assertEqual(self.snapshot("<space>/abc<end><ret>")["selections"], [[9, 12]])

    def test_file_picker_path_columns(self):
        target = self.file("src/chosen.txt", b"right\n")
        self.file("other.txt", b"wrong\n")
        percent = self.file("100%.rs", b"percent\n")
        for query in ["%path chosen", "%p src", "chosen "]:
            self.assertEqual(self.snapshot(f"<space>f{query}<ret>")["file"], str(target))
        self.assertEqual(self.snapshot(r"<space>f100\%<ret>")["file"], str(percent))

    def test_command_palette(self):
        text = b"hello world\nfoo bar\n"

        def run(query, count=""):
            return self.snapshot(count + "<space>?" + query + "<ret>", data=text)

        self.assertEqual(run("move_char_right", "3")["selections"], [[3, 4]])
        self.assertEqual(run("%doc Delete selection")["text"], "ello world\nfoo bar\n")
        self.assertEqual(run("%name ^:encoding$")["status"], "UTF-8")
        self.assertEqual(run("move_char_right %bindings ^l")["selections"], [[1, 2]])
        self.file("config/helix/config.toml", b'[keys.normal]\nF6 = "goto_last_line"\n')
        self.assertEqual(run("%bindings F6 %name ^goto_last_line$")["selections"], [[12, 13]])

    def test_buffer_picker(self):
        p = self.file("first.txt", b"one\n")
        q = self.file("second.txt", b"two\n")
        r = self.file("last.txt", b"three\n")
        args = ["first.txt", "second.txt", "last.txt"]
        self.assertEqual(self.snapshot(":bn<ret><space>b<ret>", *args)["file"], str(q))
        # Helix lists the latest focused buffer first. Opening a file counts.
        self.assertEqual(self.snapshot(":bn<ret><space>b<down><ret>", *args)["file"], str(r))
        self.assertEqual(self.snapshot(":bn<ret><space>b<down><backspace><ret>", *args)["file"], str(r))
        self.assertEqual(self.snapshot(":bn<ret><space>btxt<down><left><ret>", *args)["file"], str(p))
        self.file("config/helix/config.toml", b'[editor.buffer-picker]\nstart-position="previous"\n')
        self.assertEqual(self.snapshot(":bn<ret><space>b<ret>", *args)["file"], str(r))
        self.assertEqual(self.snapshot("<space>bsecond<ret>", *args)["file"], str(q))
        self.assertEqual(self.snapshot("<space>b%id 2<ret>", *args)["file"], str(q))
        self.assertEqual(self.snapshot("iX<esc>:bn<ret><space>b%flags +<ret>", *args)["file"], str(p))

    def test_reload_documents(self):
        self.file("a.txt", b"alpha\n")
        self.file("b.txt", b"line one\r\nline two\r\n")
        self.file("nest/d.txt", b"four\n")
        self.assertEqual(self.snapshot(":rl<ret>", data=b"scratch")["status"], "")
        self.assertEqual(self.snapshot(":rl<ret>", "absent.txt")["status"],
                         "'reload': can't find file to reload from \"absent.txt\"")
        self.assertEqual(self.snapshot(":r nest<ret>", "a.txt")["status"],
                         "'read': path is not a file: \"nest\"")
        # A missing file must not prevent later documents from reloading.
        result = self.snapshot("gniX<esc>:rla<ret>", "absent.txt", "a.txt")
        self.assertEqual((result["text"], result["modified"], result["status"]),
                         ("alpha\n", False, "can't find file to reload from \"absent.txt\""))
        result = self.snapshot(":set-language rust<ret>iX<esc>:rl<ret>", "a.txt")
        self.assertEqual((result["language"], result["text"]), ("rust", "alpha\n"))
        # Restoring a deleted character in an existing view must not
        # create a shifted cursor for a pane that never viewed this file.
        result = self.snapshot(":bc<ret>d:hnew<ret>:rla<ret>xgngp2gn",
                               "--vsplit", "nest/d.txt", "b.txt", "a.txt")
        self.assertEqual(result["file"], str(self.root / "b.txt"))
        self.assertEqual(result["selections"], [[0, 1]])

    def test_scratch_writes_and_close_targets(self):
        self.file("a.txt", b"alpha\n")
        self.file("b.txt", b"beta\n")
        scratch = "iunsaved<esc>"
        self.assertEqual(self.snapshot(scratch + ":w<ret>")["status"],
                         "Error saving: Can't save with no path set!")
        self.assertEqual(self.snapshot(scratch + ":w --no-format<ret>")["status"],
                         "'write': Can't save with no path set!")
        self.assertEqual(self.snapshot(scratch + ":wa<ret>")["status"],
                         """'write-all': ["cannot write a buffer without a filename"]""")
        result = self.snapshot(scratch + ":wa!<ret>")
        self.assertFalse(result["error"])
        self.assertTrue(result["modified"])
        result = self.snapshot(scratch + ":wbc<ret>")
        self.assertEqual(result["status"], """'write-buffer-close': 1 unsaved buffer remaining: ["[scratch]"]""")
        result = self.snapshot("iX<esc>:wbc<ret>", "a.txt", "b.txt")
        self.assertEqual((result["text"], result["buffers"], result["status"]), ("beta\n", 1, ""))
        self.assertEqual((self.root / "a.txt").read_bytes(), b"Xalpha\n")
        result = self.snapshot(":wbc renamed<ret>", "a.txt", "b.txt")
        self.assertEqual((result["file"], result["buffers"]), (str(self.root / "renamed"), 2))
        self.assertEqual(result["status"], "cannot close non-existent buffers: 'renamed'")
        self.assertEqual((self.root / "renamed").read_bytes(), b"Xalpha\n")
        result = self.snapshot(":w! b.txt<ret>", "a.txt", "b.txt")
        self.assertTrue(result["error"])
        self.assertEqual((self.root / "b.txt").read_bytes(), b"beta\n")

    def test_move_buffer(self):
        self.file("a.txt", b"one\n")
        self.file("other.txt", b"two\n")
        result = self.snapshot(":mv missing/a.txt<ret>", "a.txt")
        self.assertIn("parent directory", result["status"])
        self.assertEqual((self.root / "a.txt").read_bytes(), b"one\n")
        result = self.snapshot("Ihello <esc>:mv! sub/a.py<ret>", "a.txt")
        self.assertEqual(result["language"], "python")
        self.assertTrue(result["modified"])
        self.assertEqual(result["text"], "hello one\n")
        self.assertFalse((self.root / "a.txt").exists())
        self.assertEqual((self.root / "sub/a.py").read_bytes(), b"one\n")
        result = self.snapshot(":mv other.txt<ret>", "sub/a.py")
        self.assertIn("parent directory", result["status"])
        result = self.snapshot(":mv ./other.txt<ret>", "sub/a.py", "other.txt")
        self.assertTrue(result["error"])
        self.assertEqual((self.root / "other.txt").read_bytes(), b"two\n")
        result = self.snapshot(":mv ./other.txt<ret>", "sub/a.py")
        self.assertEqual(result["file"], str(self.root / "other.txt"))
        self.assertEqual((self.root / "other.txt").read_bytes(), b"one\n")
        result = self.snapshot("inew<esc>:mv unsaved.py<ret>:w<ret>", "new.txt")
        self.assertFalse(result["error"])
        self.assertEqual((self.root / "unsaved.py").read_bytes(), b"new\n")
        self.assertFalse((self.root / "new.txt").exists())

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
            left = "<C-w>h" if split == "--vsplit" else "<C-w>k"
            args = (split, "src/a.txt:2:2", "src/b.py", "src/./a.txt:1:2")
            first = self.snapshot(left, *args)
            self.assertEqual((first["views"], first["buffers"]), (2, 2))
            self.assertEqual(first["selections"], [[1, 2], [5, 6]])
            self.assertEqual(first["index"], 1)
            self.assertEqual(self.snapshot(":bp<ret>", *args)["selections"], [[0, 1]])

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

    def test_saving_over_an_open_buffer(self):
        # Helix lets a forced save replace the file of another buffer, whose
        # unsaved edits then belong to a stale file and a second document.
        first, second = self.file("a.txt", b"a\n"), self.file("d/b.txt", b"b\n")
        os.utime(second, (1600000000, 1600000000))
        edited = ":o d/b.txt<ret>iY<esc>gaiX<esc>"
        for cmd, name in itertools.product(("w", "w!", "wq!", "wbc!", "mv!"),
                                           ("d/b.txt", "./d/b.txt", "d/../d/b.txt", second)):
            keys = f"{edited}:{cmd} {name}<ret>"
            with self.subTest(keys=keys):
                state = self.snapshot(keys, "a.txt")
                self.assertTrue(state["error"])
                self.assertIn("A buffer for this file is already open", state["status"])
                self.assertEqual((state["file"], state["text"], state["buffers"]), (str(first), "Xa\n", 2))
                self.assertEqual((first.read_bytes(), second.read_bytes()), (b"a\n", b"b\n"))
        # Both buffers keep their unsaved text and their own undo history.
        refused = edited + ":w! d/b.txt<ret>"
        self.assertEqual(self.snapshot(refused + "u", "a.txt")["text"], "a\n")
        state = self.snapshot(refused + "ga", "a.txt")
        self.assertEqual((state["file"], state["text"], state["modified"]), (str(second), "Yb\n", True))
        self.assertEqual(self.snapshot(refused + "gau", "a.txt")["text"], "b\n")
        # A change on disk still needs a forced save of the buffer that owns it.
        outside = refused + "ga:sh printf outside <gt> d/b.txt<ret>:w<ret>"
        self.assertIn("external process", self.snapshot(outside, "a.txt")["status"])
        self.assertEqual(second.read_bytes(), b"outside")
        self.assertFalse(self.snapshot(refused + "ga:w<ret>", "a.txt")["error"])
        self.assertEqual((first.read_bytes(), second.read_bytes()), (b"a\n", b"Youtside\n"))

    def test_saving_over_an_older_file(self):
        # As in Helix only a file newer than the last save needs a forced one.
        self.file("a.txt", b"a\n")
        for name in ("old.txt", "link.txt"):
            old = self.file("old.txt", b"old\n")
            if name == "link.txt":
                (self.root / name).symlink_to("old.txt")
            os.utime(old, (4000000000, 4000000000))
            state = self.snapshot(f"iX<esc>:w {name}<ret>", "a.txt")
            self.assertEqual(state["status"], "file modified by an external process, use :w! to overwrite")
            self.assertEqual((state["file"], state["text"], state["modified"]), (str(self.root / "a.txt"), "Xa\n", True))
            self.assertEqual(self.snapshot(f"iX<esc>:w {name}<ret>u", "a.txt")["text"], "a\n")
            self.assertEqual(old.read_bytes(), b"old\n")
            for age, command in ((1600000000, "w"), (4000000000, "w!")):
                old.write_bytes(b"old\n")
                os.utime(old, (age, age))
                state = self.snapshot(f"iX<esc>:{command} {name}<ret>", "a.txt")
                self.assertEqual((state["file"], state["modified"]), (str(self.root / name), False))
                self.assertEqual(old.read_bytes(), b"Xa\n")
            self.assertTrue((self.root / "link.txt").is_symlink() or name != "link.txt")

    def test_explicit_empty_destination_does_not_save_or_close(self):
        path = self.file("original", b"before\n")
        os.utime(path, (1600000000, 1600000000))
        for cmd in ("w", "w!", "wq", "wq!", "x", "x!", "wbc", "wbc!"):
            for arg in ("''", '""', "%reg{x}"):
                with self.subTest(cmd=cmd, arg=arg):
                    result = self.snapshot(f"iX<esc>:{cmd} {arg}<ret>", path.name)
                    self.assertTrue(result["error"], result)
                    self.assertIn("Is a directory" if cmd.endswith("!") else "external process",
                                  result["status"])
                    self.assertEqual(result["file"], str(path))
                    self.assertEqual(result["text"], "Xbefore\n")
                    self.assertTrue(result["modified"])
                    self.assertEqual(path.read_bytes(), b"before\n")
        # Omitting the argument still writes the active file.
        self.assertFalse(self.snapshot("iX<esc>:w<ret>", path.name)["error"])
        self.assertEqual(path.read_bytes(), b"Xbefore\n")

    def test_exit_skips_clean_buffers_even_with_a_path(self):
        path = self.file("unchanged", b"before\n")
        for cmd in ("exit", "exit!"):
            result = self.snapshot(f":vs<ret>:{cmd} other<ret>", path.name)
            self.assertFalse(result["error"], result)
            self.assertEqual(result["views"], 1)
            self.assertEqual(result["status"], "")
            self.assertFalse((self.root / "other").exists())
            self.assertEqual(path.read_bytes(), b"before\n")

    def test_debug_quoted_paths(self):
        name = "e\u0301👩‍💻.txt"
        escaped = r'"e\u{301}👩\u{200d}💻.txt"'
        self.assertEqual(self.snapshot(f":r '{name}'<ret>")["status"],
                         "'read': path is not a file: " + escaped)
        self.assertEqual(self.snapshot(":rl<ret>", name)["status"],
                         "'reload': can't find file to reload from " + escaped)
        self.assertEqual(self.snapshot("ix<esc>:q<ret>", name)["status"],
                         "'quit': 1 unsaved buffer remaining: [" + escaped + "]")
        # A normal buffer-name expansion still returns the exact name.
        self.assertEqual(self.snapshot(":echo %{buffer_name}<ret>", name)["status"], name)

    def test_path_component_length_in_bytes(self):
        source = self.file("start", b"original\n")
        long = "🐶" * 64
        reason = "File name too long (os error 36)"
        self.assertEqual(self.snapshot(f":w {long}<ret>", source.name)["status"], "Path is read only")
        self.assertEqual(self.snapshot(f":w! {long}/x<ret>", source.name)["status"], reason)
        self.assertEqual(self.snapshot(f":mv! {long}<ret>", source.name)["status"],
                         "'move!': Could not move file: " + reason)
        self.assertEqual(source.read_bytes(), b"original\n")
        limit = long[:-1] + "abc"
        saved = self.snapshot(f":w {limit}<ret>", source.name)
        self.assertFalse(saved["error"], saved["status"])
        self.assertEqual((self.root / limit).read_bytes(), b"original\n")

    def test_expanded_nul_in_paths(self):
        target = self.file("target", b"existing\n")
        source = self.file("file", b"original\n")
        arg = '"target%u{0}more"'
        for cmd in ("open", "vsplit", "hsplit"):
            state = self.snapshot(f":{cmd} {arg}<ret>", source.name)
            self.assertEqual(state["status"], f"'{cmd}': file name contained an unexpected NUL byte")
            self.assertEqual((state["buffers"], state["views"], state["text"]), (1, 1, "original\n"))
        for cmd in ("w!", "mv!", "wq!", "wbc!"):
            state = self.snapshot(f"iX<esc>:{cmd} {arg}<ret>", source.name)
            self.assertTrue(state["error"], cmd)
            self.assertEqual(target.read_bytes(), b"existing\n")
            self.assertEqual(source.read_bytes(), b"original\n")
        for cmd in ("w!", "mv!"):
            state = self.snapshot(f':{cmd} "prefix%u{{0}}/file"<ret>', source.name)
            self.assertIn("file name contained an unexpected NUL byte", state["status"])
            self.assertFalse((self.root / "prefix").exists())

    def test_empty_command_arguments(self):
        for cmd in ("open", "vsplit", "hsplit"):
            result = self.snapshot(f":{cmd} ''<ret>")
            self.assertEqual(result["status"], f"'{cmd}': path must be a regular file, symlink, or directory")
            self.assertEqual((result["buffers"], result["views"]), (1, 1))
        self.assertEqual(self.snapshot(":r ''<ret>")["status"], "'read': path is not a file: \"\"")
        result = self.snapshot(":lang python<ret>:lang ''<ret>")
        self.assertEqual(result["status"], "'set-language': invalid language id: ")
        self.assertEqual(result["language"], "python")

    def test_repeated_save_and_split_save_as(self):
        # helix-term/tests/test/commands/queued_save_paths.rs
        original = self.file("old.rs", b"// original\n")
        state = self.snapshot(":sp<ret>A first<esc>:wq 'new.rs'<ret>A second<esc>:w<ret>", original.name)
        self.assertFalse(state["error"], state)
        self.assertFalse(state["modified"])
        self.assertEqual(state["views"], 1)
        self.assertEqual(state["file"], str(self.root / "new.rs"))
        self.assertEqual(original.read_bytes(), b"// original\n")
        self.assertEqual((self.root / "new.rs").read_bytes(), b"// original first second\n")
        for source in [(), (original.name,)]:
            out = "from-file" if source else "from-stdin"
            state = self.snapshot(f"%cfirst<esc>:w {out}<ret>%csecond<esc>:w {out}<ret>%cthird<esc>:w<ret>",
                                  *source, data=b"" if source else b"start\n")
            self.assertFalse(state["error"], state)
            self.assertFalse(state["modified"])
            self.assertEqual((self.root / out).read_bytes(), b"third\n")
            self.assertEqual(original.read_bytes(), b"// original\n")

    def test_write_status(self):
        for size, displayed in [(0, "0B"), (3, "3B"), (1023, "1023B"), (1024, "1.0KiB"),
                                (1280, "1.2KiB"), (1792, "1.8KiB"), (1 << 20, "1.0MiB")]:
            data = b"x" * (size - 1) + b"\n" if size else b""
            self.file("text.txt", data)
            result = self.snapshot(":w<ret>", "text.txt")
            lines = 2 if size else 1
            self.assertEqual(result["status"], f"'text.txt' written, {lines}L {displayed}")
        self.file("wide.txt", codecs.BOM_UTF16_LE + "文ab\n".encode("utf-16le"))
        result = self.snapshot(":w<ret>", "wide.txt")
        self.assertEqual(result["status"], "'wide.txt' written, 2L 6B")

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
        # The mode does not bind root.
        writable = os.access(path, os.W_OK)
        result = self.snapshot("iZ<esc>:w<ret>", "original")
        self.assertEqual(result["error"], not writable, result)
        self.assertEqual(path.read_bytes(), b"ZYXold\n" if writable else b"YXold\n")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o444)
        self.assertFalse(list(self.root.glob(".goose-helix-*")))

    def test_save_link_chains_and_in_place(self):
        target = self.file("src/original", b"alpha\n")
        direct = self.root / "link"
        direct.symlink_to("src/original")
        second = self.root / "src/nested"
        second.symlink_to("../link")
        original = target.stat()
        state = self.snapshot("ibeta <esc>:w<ret>", "src/nested")
        self.assertFalse(state["error"], state)
        self.assertEqual(target.read_bytes(), b"beta alpha\n")
        self.assertTrue(direct.is_symlink() and second.is_symlink())
        self.assertEqual(target.stat().st_ino, original.st_ino)
        state = self.snapshot(":set atomic-save false<ret>iX<esc>:w<ret>", "link")
        self.assertFalse(state["error"], state)
        self.assertEqual(target.stat().st_ino, original.st_ino)
        self.assertEqual(target.read_bytes(), b"Xbeta alpha\n")
        target.chmod(0o6751)
        state = self.snapshot("iY<esc>:w<ret>", "link")
        self.assertFalse(state["error"], state)
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o751)
        self.assertEqual(target.stat().st_gid, original.st_gid)
        self.assertNotEqual(target.stat().st_ino, original.st_ino)
        relative = self.root / "src/direct"
        relative.symlink_to("../src/original")
        inode = target.stat().st_ino
        state = self.snapshot("iZ<esc>:w<ret>", "src/direct")
        self.assertFalse(state["error"], state)
        self.assertTrue(relative.is_symlink())
        self.assertNotEqual(target.stat().st_ino, inode)
        self.assertEqual(target.read_bytes(), b"ZYXbeta alpha\n")
        dangling = self.root / "new-link"
        dangling.symlink_to("src/new.txt")
        self.assertFalse(self.snapshot("iz<esc>:w<ret>", "new-link")["error"])
        self.assertTrue(dangling.is_symlink())
        self.assertEqual((self.root / "src/new.txt").read_bytes(), b"z\n")
        self.assertFalse(list(self.root.rglob(".goose-helix-*")))

    def test_failed_write_restores_original(self):
        # Write past a small per-process file limit. Pipes are unaffected.
        # Hard links need an in-place rollback after a short write.
        def limit_output():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (4096, 4096))

        self.file("payload", b"new data\n" * 8192)
        for name, linked, size in [("single", False, 1200), ("linked", True, 1200),
                                   ("backup-failure", True, 6000)]:
            with self.subTest(name=name):
                original = b"was here\n" * (size // 9)
                target = self.file(name, original)
                if linked:
                    os.link(target, self.root / (name + "-other"))
                before = target.stat()
                proc = subprocess.run([EXE, "--json", "--keys", ":read payload<ret>:w<ret>", name],
                                      env=self.env, cwd=self.root, stdin=subprocess.DEVNULL,
                                      capture_output=True, timeout=30, preexec_fn=limit_output)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                result = json.loads(proc.stdout)
                self.assertTrue(result["error"], result["status"])
                self.assertEqual(result["status"], "File too large (os error 27)")
                self.assertTrue(result["modified"])
                self.assertGreater(len(result["text"]), 4096)
                self.assertEqual(target.stat().st_ino, before.st_ino)
                self.assertEqual(target.read_bytes(), original)
                if linked:
                    self.assertEqual((self.root / (name + "-other")).read_bytes(), original)
                self.assertFalse(list(self.root.glob(".goose-helix-*")))

    def test_failed_temporary_file(self):
        # procfs lists writable files but cannot hold a temporary one.
        result = self.snapshot(":w! /proc/self/comm<ret>".replace(" ", "<space>"))
        self.assertTrue(result["error"])
        self.assertRegex(result["status"], r'^No such file or directory \(os error 2\) at path "/proc/self/\.')

    def test_encoding(self):
        for codec, bom in [("utf-8", codecs.BOM_UTF8), ("utf-16-le", codecs.BOM_UTF16_LE),
                           ("utf-16-be", codecs.BOM_UTF16_BE), ("cp1252", b"")]:
            with self.subTest(codec=codec):
                path = self.file("sample", bom + "café\r\n".encode(codec))
                result = self.snapshot("i1<ret>2<esc>:w<ret>", path.name)
                self.assertFalse(result["error"], result)
                self.assertEqual(path.read_bytes(), bom + "1\r\n2café\r\n".encode(codec))
        path = self.file("latin", "£\n".encode())
        result = self.snapshot("i😀<esc>:encoding windows-1252<ret>:w<ret>", path.name)
        self.assertFalse(result["error"], result)
        self.assertFalse(result["modified"])
        self.assertEqual(result["text"], "😀£\n")
        self.assertEqual(path.read_bytes(), b"&#128512;\xa3\n")

    def test_reload_preserves_output_encoding(self):
        for reload in ("rl", "rla"):
            for name, bom, target in [
                ("utf-16le", codecs.BOM_UTF16_LE, "β\n".encode("utf-16le")),
                ("windows-1252", b"", b"&#946;\n"),
            ]:
                with self.subTest(reload=reload, name=name):
                    path = self.file("bom.txt", codecs.BOM_UTF8 + "β\n".encode())
                    keys = f":encoding {name}<ret>:{reload}<ret>:w<ret>:encoding<ret>"
                    result = self.snapshot(keys, path.name)
                    self.assertFalse(result["error"], result)
                    self.assertEqual(result["status"], "UTF-16LE" if bom else name)
                    self.assertEqual(result["text"], "β\n")
                    self.assertEqual(path.read_bytes(), bom + target)

    def test_write_references_and_escape_state(self):
        for text, expected in [
            ("日", b"\x1b$BF|"),
            ("日\x0f", b"\x1b$BF|\x1b(B&#65533;"),
            ("¥😀", b"\x1b(J\\&#128512;"),
            ("¥😄日😄¥", b"\x1b(J\\&#128516;\x1b$BF|\x1b(B&#128516;\x1b(J\\"),
        ]:
            with self.subTest(text=text):
                path = self.file("jis.txt", text.encode())
                result = self.snapshot(
                    ":set insert-final-newline false<ret>:encoding ISO-2022-JP<ret>:w<ret>", path.name)
                self.assertFalse(result["error"], result)
                self.assertEqual(result["text"], text)
                self.assertEqual(path.read_bytes(), expected)

    def test_language_ids_and_interpreters(self):
        for line, expected in [
            ("#!/usr/bin/env -S python3.11", "python"),
            ("#!/bin/env\u2007bash９", "bash"),
            ("#!env python", "text"),
            ("#!/usr/bin/env /usr/bin/python", "text"),
        ]:
            with self.subTest(line=line):
                path = self.file("app", (line + "\n").encode())
                self.assertEqual(self.snapshot("", path.name)["language"], expected)
        result = self.snapshot(":lang rust<ret>:lang source.rust<ret>")
        self.assertTrue(result["error"])
        self.assertEqual(result["status"], "'set-language': invalid language id: source.rust")
        self.assertEqual(result["language"], "rust")

    def test_detect_encoding(self):
        for codec, canonical, line in [
            ("cp1251", "windows-1251", "Привет мир! Как хорошо, что я знаю русский язык."),
            ("cp1253", "windows-1253", "Καλημέρα κόσμε αγαπώ την Ελλάδα."),
            ("cp1256", "windows-1256", "مرحبا بالعالم هذه جملة باللغة العربية."),
            ("shift_jis", "Shift_JIS", "これはとても難しいです。日本語の文章です。"),
            ("euc_jp", "EUC-JP", "日曜日に駅で友達に会いました。"),
            ("iso2022_jp", "ISO-2022-JP", "日本語の文字です。"),
            ("big5", "Big5", "今天天氣很好，我們去公園玩。這是真的嗎？"),
            ("gbk", "GBK", "今天天气不错，我喜欢在公园散步。"),
            ("euc_kr", "EUC-KR", "안녕하세요 세계 반갑습니다. 코드를 입력합니다."),
        ]:
            with self.subTest(codec=codec):
                data = (line + "\n").encode(codec)
                path = self.file("legacy.txt", data)
                result = self.snapshot("I*<esc>:w<ret>:encoding<ret>", path.name)
                self.assertEqual(result["status"], canonical)
                self.assertEqual(result["text"], "*" + line + "\n")
                self.assertEqual(path.read_bytes(), b"*" + data)
                self.assertEqual(self.snapshot(":encoding<ret>", data=data)["status"], canonical)

    def test_decoder_replacement(self):
        # Detection uses only the first buffer. Ill-formed bytes beyond
        # it must not change the selected encoding or eat ASCII delimiters.
        prefix = b"x" * 8192
        data = prefix + b"\xe2\x82:hi\xff\n"
        path = self.file("truncated.txt", data)
        result = self.snapshot(":encoding<ret>", path.name)
        self.assertEqual(result["status"], "UTF-8")
        self.assertEqual(result["text"], prefix.decode() + "�:hi�\n")
        self.assertEqual(path.read_bytes(), data)
        self.assertEqual(self.snapshot(data=b"\xff\xfe\x00\xd8x\0\x93")["text"], "�x�")
        self.file(".editorconfig", b"root=true\n[*.txt]\ncharset=utf-8\n")
        path.write_bytes(b"caf\xe9\n")
        self.assertEqual(self.snapshot("", path.name)["text"], "caf�\n")

    def test_encoding_labels(self):
        for label, canonical, value, expected in [
            ("LATIN1", "windows-1252", "€", b"\x80\n"),
            ("' CPoem '", None, "", b""),
            ("' cp1251 '", "windows-1251", "Я", b"\xdf\n"),
            ("iso-8859-8-i", "ISO-8859-8-I", "ש", b"\xf9\n"),
            ("x-user-defined", "x-user-defined", "\uf7ff", b"\xff\n"),
            ("utf-16", "UTF-16LE", "😺", "😺\n".encode("utf-16-le")),
            ("utf-32", None, "", b""),
            ("''", None, "", b""),
        ]:
            with self.subTest(label=label):
                keys = f":encoding {label}<ret>"
                if canonical is None:
                    self.assertEqual(self.snapshot(keys)["status"], "'encoding': unknown encoding")
                    continue
                self.assertEqual(self.snapshot(keys + ":encoding<ret>")["status"], canonical)
                path = self.file("out", (value + "\n").encode())
                self.assertFalse(self.snapshot(keys + ":w<ret>", path.name)["error"])
                self.assertEqual(path.read_bytes(), expected)
        self.assertEqual(self.snapshot(":encoding latin1<ret>:character-info<ret>", data="😀\n".encode())["status"],
                         "'character-info': '😀' cannot be mapped to windows-1252")

    def test_unmappable_character_info(self):
        for value, name, shown in [
            ("\u09be", "windows-1252", r"\u{9be}"),
            ("\U0001d16e", "KOI8-U", r"\u{1d16e}"),
            ("\U0001f3fc", "windows-1252", "\U0001f3fc"),
            ("\x0e", "ISO-2022-JP", "�"),
            ("\x0f", "ISO-2022-JP", "�"),
            ("\x1b", "ISO-2022-JP", "�"),
        ]:
            with self.subTest(value=value, encoding=name):
                result = self.snapshot(f":encoding {name}<ret>:char<ret>", data=(value + "\n").encode())
                self.assertTrue(result["error"])
                self.assertEqual(result["status"], f"'character-info': '{shown}' cannot be mapped to {name}")

    def test_multibyte_read_write(self):
        for codec, text in [
            ("big5", "你好世界"), ("euc-kr", "한국어"), ("euc-jp", "日本語"),
            ("Shift_JIS", "東京ｶﾅ"), ("ISO-2022-JP", "東京¥abc~"),
            ("gb18030", "你好😃"), ("GBK", "文件"),
        ]:
            with self.subTest(codec=codec):
                expected = (text + "\n").encode(codec)
                if codec == "ISO-2022-JP":
                    # encoding_rs remains in Roman mode until the ASCII tilde.
                    expected = b"\x1b$BEl5~\x1b(J\\abc\x1b(B~\n"
                self.assertEqual(expected.decode(codec), text + "\n")
                path = self.file("encoded.txt", (text + "\n").encode())
                command = f":encoding {codec}<ret>"
                result = self.snapshot(command + ":w<ret>", path.name)
                self.assertFalse(result["error"], result)
                self.assertEqual(path.read_bytes(), expected)
                result = self.snapshot(command + ":read encoded.txt<ret>")
                self.assertEqual(result["text"], text + "\n", result)

    def test_large_io_and_history(self):
        text = b"\xce\xbbx\n" * 80000
        path = self.file("large.txt", text)
        self.assertEqual(self.invoke("--keys", "iZ<esc>u", path.name), text)
        self.assertEqual(self.invoke("--keys", "iZ<esc>uU:w<ret>", path.name), b"Z" + text)
        self.assertEqual(path.read_bytes(), b"Z" + text)

    def test_large_first_file_decoding_and_save(self):
        text = ("β🐈x" * 11 + "\r\n") * 15400
        for codec, bom in [("utf-8", codecs.BOM_UTF8), ("utf-16-le", codecs.BOM_UTF16_LE)]:
            with self.subTest(codec=codec):
                path = self.file("large.txt", bom + text.encode(codec))
                keys = "iXY<esc>uU:w<ret>:reload<ret>"
                expected = "XY" + text
                self.assertEqual(self.invoke("--strict", "--keys", keys, path.name), expected.encode())
                self.assertEqual(path.read_bytes(), bom + expected.encode(codec))

    def test_large_edits_survive_view_and_document_changes(self):
        text = b"abc" * 22 + b"\r\n"
        data = text * 16500
        path = self.file("large.txt", data)
        keys = "iβ🐈é<esc>uU:vs<ret>:new<ret>:bp<ret>geglAmore<esc>uU:w<ret>"
        expected = "β🐈é".encode() + data[:-2] + b"more\r\n"
        self.assertEqual(self.invoke("--strict", "--keys", keys, path.name), expected)
        self.assertEqual(path.read_bytes(), expected)

    def test_config(self):
        self.file("custom.toml", b'[editor]\nline-number = "relative"\n'
                  b'[editor.statusline]\nleft = ["mode", "file-name"]\n'
                  b'[keys.normal]\nF2 = ":echo custom"\n')
        args = ("-c", "custom.toml", "-v", "--log", "logs/editor.log")
        self.assertEqual(json.loads(self.snapshot(":get line-number<ret>", *args)["status"]), "relative")
        self.assertEqual(json.loads(self.snapshot(":get statusline.left<ret>", *args)["status"]),
                         ["mode", "file-name"])
        self.assertEqual(self.snapshot("<F2>", *args)["status"], "custom")
        self.assertIn("goose-helix", (self.root / "logs/editor.log").read_text())

    def test_empty_arguments_and_embedded_nuls(self):
        path = self.file("config/helix/config.toml", b'editor.shell = ["printf", "<%s>", "", "end", ""]\n')
        self.assertEqual(self.snapshot("|x<ret>")["text"], "<><end><><x>")
        for name in ("shell", "workspace-lsp-roots", "workspace-trust.trusted", "terminal.args"):
            for items in ([], [""], ["a", ""], ["", ""], ["arg\0part"]):
                with self.subTest(name=name, items=items):
                    path.write_text(f"editor.{name} = {json.dumps(items)}\n")
                    value = json.loads(self.snapshot(f":get {name.split('.')[0]}<ret>")["status"])
                    if "." in name:
                        value = value.get(name.split(".")[1], [])
                    self.assertEqual(value, items)
        path.write_text('editor.shell = ["printf", "foo\\u0000bar"]\n')
        rejected = self.snapshot("|x<ret>", data=b"original")
        self.assertEqual(rejected["text"], "original")
        self.assertIn("nul byte", rejected["status"])

    def test_shell_output_and_filters(self):
        self.assertEqual(self.snapshot(":sh printf ok<ret>")["status"], "Command run")
        self.assertEqual(self.snapshot(":sh exit 16<ret>")["status"], "Shell command failed: status 16")
        self.assertEqual(self.snapshot(":sh printf err 1<gt>&2; exit 1<ret>")["status"], "Command run")
        self.assertEqual(self.snapshot("!printf $0<ret>")["text"], "sh")
        self.assertEqual(self.snapshot("|tr a-z A-Z<ret>", data=b"one\n")["text"], "One\n")
        self.assertEqual(self.snapshot("|printf '\\377'<ret>", data=b"abc")["text"], "\ufffdbc")
        self.assertEqual(self.snapshot("!printf '\\342\\202x'<ret>")["text"], "\ufffdx")
        self.assertEqual(self.snapshot("!printf '\\355\\240\\200'<ret>")["text"], "\ufffd" * 3)
        self.assertEqual(self.snapshot("!printf warn 1<gt>&2; exit 7<ret>")["text"], "warn")
        self.assertEqual(self.snapshot("|exit 7<ret>")["status"], "Shell command failed: status 7")
        self.assertEqual(self.snapshot(":set shell []<ret>|cat<ret>")["status"], "No shell set")
        data = b"abc def ghi jkl\n"
        self.assertEqual(self.snapshot("%s\\w+<ret>$false<ret>", data=data)["status"], "No selections remaining")
        self.assertEqual(self.snapshot("%s\\w+<ret>$printf e 1<gt>&2; exit 5<ret>", data=data)["selections"],
                         [[0, 3], [4, 7], [8, 11], [12, 15]])
        # Selecting a subset preserves the active selection where possible.
        out = self.snapshot("%s\\w+<ret>)$grep -q '[gj]'<ret>", data=data)
        self.assertEqual((out["index"], out["selections"]), (0, [[8, 11], [12, 15]]))

    def test_key_notation(self):
        self.file("config/helix/config.toml", b'[keys.normal]\n'
                  b'C-S-j = ":echo uppercase"\n'
                  b'Win-C-f = ":echo super"\n'
                  b'A-minus = ":echo hyphen"\n'
                  b'F02 = { C-A-f = ":echo nested" }\n'
                  b'F3 = "@iA<space><minus><space>B<esc>"\n')
        for keys, label in (("<C-J>", "uppercase"), ("<S-C-j>", "uppercase"),
                            ("<Cmd-C-f>", "super"), ("<C-Meta-f>", "super"),
                            ("<A-minus>", "hyphen"), ("<F2><A-C-f>", "nested")):
            self.assertEqual(self.snapshot(keys)["status"], label)
        self.assertEqual(self.snapshot("<F3>")["text"], "A - B")
        result = self.snapshot('Qix <lt><gt>-<esc>Q:echo %reg{@}<ret>')
        self.assertEqual(result["status"], "ix<space><lt><gt><minus><esc>")
        result = self.snapshot(':set-register a <lt>invalid<gt><ret>"aq')
        self.assertEqual(result["status"], "Invalid macro: Invalid key code 'invalid'")

    def test_invalid_editor_configuration(self):
        for body in [
            'unknown = 3',
            'editor."statusline.mode.normal" = "N"',
            'editor.mouse = false\neditor.mouse = true',
            '[editor]\n[editor]',
            'editor = {mouse = true}\neditor.cursorline = true',
            '[keys.normal]\nx = "no_op"\nx = "yank"',
            'theme = "default"\n[theme]\ndark = "default"',
            'editor.rulers = [1,,2]',
            'editor.statusline = {mode.normal = "N", mode.normal = "n"}',
            '[editor]\nunknown = 3',
            '[editor]\nmous = false',
            '[editor]\nscrolloff = "2"',
            '[editor]\nscrolloff = -1',
            '[editor]\nmouse = "true"',
            '[editor]\nline-number = "fixed"',
            '[editor]\njump-label-alphabet = "abcc"',
            '[editor]\nrulers = ["90"]',
            '[editor]\nshell = ["sh", 1]',
            '[editor]\nsmart-tab = true',
            '[editor.gutter]\nlayout = []',
            '[editor.cursor-shape]\ninsert = "unknown"',
            '[keys.normal]\nx = "invalid_command"',
            '[keys.normal]\nx = ": q"',
            '[keys.normal]\nx = ":quit\\nignored"',
            '[keys.normal]\nF25 = "yank"',
            '[keys.normal]\nC-C-j = "yank"',
            '[keys.normal]\nC-unknown = "yank"',
            '[keys.normal]\nx = "@<invalid>"',
            '[keys.normal]\nspace = { reversewrong = "yank" }',
            '[keys.select]\nx = ["yank", ":invalid-command"]',
            '[keys.normal]\nx = ["yank", "@hl"]',
            '[keys.insert]\nx = [""]',
            '[keys.insert]\nx = "@<unclosed"',
            '[keys.incorrect]\nx = "yank"',
        ]:
            with self.subTest(body=body):
                self.file("example.toml", body.encode())
                message = self.invoke("--strict", "--headless", "-c", "example.toml", rc=1)
                self.assertIn(b"Bad config: ", message)
        self.file("example.toml", b'[editor]\njump-label-alphabet = "abc"\n[editor.cursor-smear]\nframe-rate = 0')
        self.assertEqual(self.snapshot(":get cursor-smear.frame-rate<ret>", "-c", "example.toml")["status"], "0")

    def test_large_coordinate_settings(self):
        # The reference debug build panics during layout here. Keep the
        # exact values available to :get and exercise both update paths.
        from settings import OVERFLOWS
        for key, values in OVERFLOWS.items():
            for value in sorted(values):
                for command in ["set", "toggle"]:
                    with self.subTest(key=key, value=value, command=command):
                        result = self.snapshot(f":{command} {key} {value}<ret>:get {key}<ret>")
                        self.assertEqual(result["status"], value)

    def test_toml_integer_settings(self):
        file = self.file("config/helix/config.toml", b"""[editor]
rulers = [0x10, 0b110, 0o144, 1_024, +4, -0]
scrolloff = 0xff
scroll-lines = -9_223_372_036_854_775_808
""")
        for key, expected in [("rulers", [16, 6, 100, 1024, 4, 0]), ("scrolloff", 255),
                              ("scroll-lines", -(2**63))]:
            result = self.snapshot(f":get {key}<ret>", "--strict")
            self.assertEqual(json.loads(result["status"]), expected)
        for value in ["00", "0_0", "0o9", "2__3", "0x-1", "9223372036854775808"]:
            with self.subTest(value=value):
                file.write_text("editor.scrolloff=" + value)
                self.assertIn(b"Bad config: ", self.invoke("--strict", "--headless", rc=1))

    def test_integer_settings(self):
        largest = 2**64 - 1
        for key in ["idle-timeout", "completion-timeout", "auto-save.after-delay.timeout",
                    "file-picker.max-depth", "gutters.line-numbers.min-width", "scrolloff",
                    "cursor-smear.duration", "text-width", "inline-diagnostics.max-diagnostics"]:
            with self.subTest(key=key):
                commands = f":set {key} {largest}<ret>:set mouse false<ret>:get {key}<ret>"
                self.assertEqual(self.snapshot(commands)["status"], str(largest))
                commands = f":set {key} {largest}<ret>:set {key} 3<ret>:get {key}<ret>"
                self.assertEqual(self.snapshot(commands)["status"], "3")
        commands = f":set file-picker.max-depth {largest}<ret>:set file-picker.max-depth null<ret>"
        self.assertEqual(self.snapshot(commands + ":get file-picker.max-depth<ret>")["status"], "null")
        for value in [-(2**63), 2**63 - 1]:
            commands = f":set scroll-lines {value}<ret>:get scroll-lines<ret>"
            self.assertEqual(self.snapshot(commands)["status"], str(value))
        for key, invalid in [("indent-guides.skip-levels", 256), ("scroll-lines", 2**63),
                             ("scrolloff", -1), ("auto-save.after-delay.timeout", 2**64)]:
            self.assertTrue(self.snapshot(f":set {key} {invalid}<ret>")["error"])

    def test_display_characters(self):
        for key in ["indent-guides.character", "whitespace.characters.tabpad",
                    "whitespace.characters.space"]:
            for marker in ["界", "🪿", "\u0301", "�"]:
                with self.subTest(key=key, marker=marker):
                    result = self.snapshot(f":set {key} {marker}<ret>:get {key}<ret>")
                    self.assertEqual(json.loads(result["status"]), marker)
            self.assertTrue(self.snapshot(f":set {key} e\u0301<ret>")["error"])

    def test_toggle_json_stream(self):
        for arg, reason, column in [
            ('1a', 'trailing characters', 2),
            ('01', 'invalid number', 2),
            ('true xyz', 'expected value', 6),
            ('[1] [2,]', 'trailing comma', 8),
            ('1 {  ', 'EOF while parsing an object', 5),
            ('{"x":01}', 'invalid number', 7),
            ('"abc', 'EOF while parsing a string', 4),
            ('1e1000', 'number out of range', 6),
            (r'"\ud801"', 'unexpected end of hex escape', 8),
            ('[' * 128 + '0' + ']' * 128, 'recursion limit exceeded', 128),
        ]:
            with self.subTest(arg=arg):
                result = self.snapshot(f":toggle scrolloff {arg}<ret>")
                self.assertEqual(result["status"], "'toggle-option': failed to parse value: "
                                 f"{reason} at line 1 column {column}")
        for arg in ("1[]", "1 {}", '1"2"'):
            result = self.snapshot(f":toggle scrolloff {arg}<ret>")
            self.assertIn("has a different type than '5'", result["status"])
        for value in (r'"\ud801"', r'"\udc00"', '1e1000'):
            self.assertTrue(self.snapshot(':set indent-guides {"extra":' + value + '}<ret>')["error"])

    def test_toggle_errors(self):
        for command, reason in [
            ("scrolloff -1", "invalid value: integer `-1`, expected usize"),
            ("word-completion.trigger-length 0", "invalid value: integer `0`, expected a nonzero u8"),
            ("scrolloff 1.2e100", "invalid type: floating point `1.1999999999999999e+100`, expected usize"),
            ("scroll-lines -1e-500", "invalid type: floating point `-0.0`, expected isize"),
            ("completion-trigger-len 1e2", "invalid type: floating point `100.0`, expected u8"),
            ('search {"wrap-around":true,"other":0}',
             "unknown field `other`, expected `smart-case` or `wrap-around`"),
            ('search {"smart-case":null}', "invalid type: null, expected a boolean"),
            ('cursor-shape {"insert":{"bar":true}}', "invalid type: boolean `true`, expected unit"),
            ("cursor-shape.insert invalid", "unknown variant `invalid`, expected one of "
             "`block`, `bar`, `underline`, `hidden`"),
            ("auto-save.after-delay.timeout -1",
             "data did not match any variant of untagged enum AutoSaveToml"),
            ('statusline.diagnostics.0 invalid',
             "unknown variant `invalid`, expected one of `hint`, `info`, `warning`, `error`"),
            ('gutters.layout [{"line-numbers":2}]', "invalid type: integer `2`, expected unit"),
            ('rulers [50,66000]', "invalid value: integer `66000`, expected u16"),
            ('workspace-lsp-roots [null]', "invalid type: null, expected path string"),
            ("buffer-picker {}", "missing field `start-position`"),
        ]:
            with self.subTest(command=command):
                result = self.snapshot(f":toggle {command}<ret>")
                self.assertTrue(result["error"])
                self.assertEqual(result["status"], "'toggle-option': Failed to parse config: " + reason)

    def test_large_display_settings(self):
        for key, items in [
            ("rulers", list(range(257))),
            ("statusline.left", ["register"] * 256 + ["mode"]),
            ("statusline.diagnostics", ["warning"] * 128 + ["info"]),
            ("statusline.separator", "abc" * 75),
            ("statusline.mode.normal", "界" * 72),
            ("soft-wrap.wrap-indicator", "↪" * 79),
            ("gutters.layout", ["spacer"] * 70 + ["line-numbers"]),
        ]:
            with self.subTest(key=key):
                if isinstance(items, str) and key != "soft-wrap.wrap-indicator":
                    raw = items
                else:
                    raw = json.dumps(items, ensure_ascii=False)
                cmd = f":set {key} {raw}<ret>:set scrolloff 2<ret>:get {key}<ret>"
                self.assertEqual(json.loads(self.snapshot(cmd)["status"]), items)
                toml = f"[editor]\n{key} = {json.dumps(items, ensure_ascii=False)}\n"
                self.file("long.toml", toml.encode())
                result = self.snapshot(f":get {key}<ret>", "-c", "long.toml")
                self.assertEqual(json.loads(result["status"]), items)
        cmd = (":set soft-wrap.wrap-indicator " + json.dumps("x" * 80) + "<ret>"
               ":set soft-wrap {}<ret>:get soft-wrap.wrap-indicator<ret>")
        self.assertEqual(self.snapshot(cmd)["status"], "null")
        cmd = (":set rulers " + json.dumps(list(range(129))) + "<ret>"
               ":set rulers.128 400<ret>:get rulers.128<ret>")
        self.assertEqual(self.snapshot(cmd)["status"], "400")

    def test_group_settings(self):
        for command, expected in [
            ('set buffer-picker {}', False),
            ('set buffer-picker []', False),
            ('set buffer-picker {"start-position":"previous","extra":false}', True),
            ('set search {"extra":false}', False),
            ('set search [false,true,true]', False),
            ('set auto-save {"unknown.key":true}', True),
            ('set auto-save {"after-delay":{"unknown":true}}', False),
            ('set whitespace {"render":[]}', False),
            ('set indent-guides {"render":true,"other":0}', True),
        ]:
            with self.subTest(command=command):
                self.assertEqual(self.snapshot(f":{command}<ret>")["error"], not expected)

    def test_nested_options(self):
        for before, field, expected in [
            ('set soft-wrap {"max-wrap":40}', "soft-wrap.enable", None),
            ('set search [false]', "search", {"smart-case": False, "wrap-around": True}),
            ('set search [false,3]', "search.smart-case", True),
            ('set buffer-picker ["previous"]', "buffer-picker.start-position", "previous"),
            ('set cursor-shape {"insert":{"bar":null}}', "cursor-shape.insert", "bar"),
            ('set statusline.mode ["N","I","S"]', "statusline.mode",
             {"normal": "N", "insert": "I", "select": "S"}),
            ('set auto-save [[true,50],false]', "auto-save.after-delay",
             {"enable": True, "timeout": 50}),
            ('set whitespace {"render":{"space":"none","extra":true}}', "whitespace.render.space", "none"),
            ('set whitespace.characters {"unrelated":true,"tab":"T"}', "whitespace.characters.tab", "T"),
            ('set smart-tab null', "smart-tab", None),
            ('set terminal {"command":"test"}', "terminal", {"command": "test"}),
            ('set search.smart-case false<ret>:set search {"wrap-around":false}', "search",
             {"smart-case": True, "wrap-around": False}),
            ('set search {"smart-case":false,"invalid":true}', "search.smart-case", True),
            ('set auto-pairs {"1":"a","b":"é"}<ret>:set auto-pairs.1 X', "auto-pairs", {"1": "X", "b": "é"}),
            ('set whitespace {"render":{"space":"all"}}<ret>:set whitespace.render.tab "none"',
             "whitespace.render", {"space": "all", "tab": "none", "default": None,
                                   "nbsp": None, "nnbsp": None, "newline": None}),
            ('set gutters ["DIFF","Spacer"]', "gutters.layout", ["diff", "spacer"]),
            ('set statusline.left [{"mode":null},"spinner"]', "statusline.left", ["mode", "spinner"]),
            ('set gutters.layout [{"diff":null}]', "gutters.layout", ["diff"]),
            ('set statusline.diagnostics [{"info":null}]', "statusline.diagnostics", ["info"]),
            ('set shell [1,2]', "shell", ["sh", "-c"]),
            ('set rulers ["80"]', "rulers", []),
            ('set cursor-smear.frame-rate 600', "cursor-smear.frame-rate", 600),
        ]:
            with self.subTest(before=before):
                result = self.snapshot(f":{before}<ret>:get {field}<ret>")
                self.assertEqual(json.loads(result["status"]), expected)

    def test_editor_options(self):
        self.file("config/helix/config.toml", b'''
[editor]
rulers = [72, 80, 120]
gutters = ["diagnostics", "line-numbers", "spacer"]
soft-wrap = {enable = true, wrap-at-text-width = true, wrap-indicator = "->"}
auto-save = {focus-lost = true, after-delay = {enable = true, timeout = 2500}}
terminal = {command = "term", args = ["split", "two words"]}
[editor.indent-guides]
character = "|"
skip-levels = 2
[editor.whitespace]
render = {default = "none", tab = "all"}
[editor.lsp]
auto-signature-help = false
''')
        for option, expected in {
            "rulers": [72, 80, 120],
            "gutters.layout": ["diagnostics", "line-numbers", "spacer"],
            "auto-save.after-delay.enable": True,
            "auto-save.after-delay.timeout": 2500,
            "soft-wrap.wrap-indicator": "->",
            "soft-wrap.wrap-at-text-width": True,
            "whitespace.render.tab": "all",
            "whitespace.render.space": None,
            "indent-guides.character": "|",
            "indent-guides.skip-levels": 2,
            "terminal.command": "term",
            "terminal.args": ["split", "two words"],
            "lsp.auto-signature-help": False,
        }.items():
            with self.subTest(option=option):
                self.assertEqual(json.loads(self.snapshot(f":get {option}<ret>")["status"]), expected)

    def test_language_overrides(self):
        self.file("config/helix/config.toml")
        self.file("config/helix/languages.toml", b'''
[[language]]
file-types = ["gx", {glob = "custom.{lx,go}"}, {glob = "templates/*.py"}]
name = "custom"
scope = "source.custom"
shebangs = ["custom"]
comment-tokens = ["##", "##!"]
block-comment-tokens = [{start = "(*",end = "*)"}, {start = "{-",end = "-}"}]
auto-format = true
auto-pairs = { "(" = ")", "*" = "*" }
indent = {tab-width = 3, unit = "   "}
[language.formatter]
command = "tr"
args = ["a-z", "A-Z"]
[[language]]
name = "rust"
comment-tokens = "--"
''')
        self.assertIn(os.fsencode(shutil.which("tr")), self.invoke("--health", "custom"))
        for name in ("foo.gx", "empty.gx", "empty.rs", "src/templates/test.py"):
            self.file(name)
        for path in ["foo.gx", "custom.go", "custom.lx", "src/templates/test.py"]:
            with self.subTest(path=path):
                self.assertEqual(self.snapshot("", path)["language"], "custom")
        self.assertEqual(self.snapshot("", "file.go")["language"], "go")
        self.assertEqual(self.snapshot(data=b"#!/usr/bin/env\t-S custom3.10\n")["language"], "custom")
        self.assertEqual(self.snapshot("ix<esc><C-c>", "foo.gx")["text"], "## x")
        self.assertEqual(self.snapshot("ix<esc>%<space>C", "foo.gx")["text"], "(* x *)")
        self.assertEqual(self.snapshot("i{- x -}<esc>%<space>C", "foo.gx")["text"], "x")
        self.assertEqual(self.snapshot("i(<esc>", "foo.gx")["text"], "()")
        # No syntax layer exists for this custom language. Helix falls
        # back to the editor's auto-pairs even with an explicit table.
        self.assertEqual(self.snapshot("i[<esc>", "foo.gx")["text"], "[]")
        self.assertEqual(self.snapshot("i<tab><esc>", "foo.gx")["text"], "   ")
        self.assertEqual(self.snapshot("iword<esc>:fmt<ret>", "foo.gx")["text"], "WORD")
        self.assertEqual(self.snapshot("ix<esc>:w<ret>", "foo.gx")["text"], "X\n")
        self.assertEqual((self.root / "foo.gx").read_bytes(), b"X\n")
        keys = "ix<esc>:set-language rust<ret>:config-reload<ret><C-c>"
        self.assertEqual(self.snapshot(keys, "empty.gx")["text"], "## x")
        self.assertEqual(self.snapshot("i<tab><esc>", "empty.rs")["text"], "    ")
        self.file("config/goose-helix/languages.toml", b'[[language]]\nname="custom"\ncomment-tokens="!"\n')
        self.assertEqual(self.snapshot("iy<esc><C-c>", "empty.gx")["text"], "! y")
        self.assertEqual(self.snapshot("iy<esc>:fmt<ret>", "empty.gx")["text"], "Y")

    def test_formatter_empty_arguments(self):
        self.file("check-args", b"""#!/usr/bin/env python3
import json, sys
print(json.dumps(sys.argv[1:]))
""").chmod(0o755)
        self.file("file.rs", b"saved\n")
        for args in ([], [""], ["", ""], ["one", "", "two", ""], ["a\x00b"]):
            with self.subTest(args=args):
                formatter = f"formatter = {{command='./check-args', args={json.dumps(args)}}}\n"
                self.file("config/helix/languages.toml", b"[[language]]\nname='rust'\n" + formatter.encode())
                result = self.snapshot(":fmt<ret>", "file.rs")
                if args == ["a\x00b"]:
                    self.assertEqual(result["status"], "Invalid formatter argument")
                    self.assertEqual(result["text"], "saved\n")
                else:
                    self.assertEqual(result["text"], json.dumps(args) + "\n", result)

    def test_external_formatter(self):
        path = self.file("src/a file.gx", b"text\n")
        self.file("src/format.py", b"""import os, sys
assert os.getcwd() == os.path.dirname(sys.argv[1])
assert sys.argv[2:] == ['src/a file.gx','custom','1','%','a b','']
content = sys.stdin.buffer.read()
sys.stdout.buffer.write(content.upper())
""")
        self.file("config/helix/languages.toml", b'''
[[language]]
name = "custom"
scope = "source.custom"
file-types = ["gx"]
auto-format = true
[language.formatter]
command = "python3"
args = ["format.py", "%{file_path_absolute}", "%{buffer_name}", "%{language}", "%{cursor_line}", "%%", "a b", ""]
''')
        relative = str(path.relative_to(self.root))
        result = self.snapshot(":format<ret>", relative)
        self.assertEqual(result["text"], "TEXT\n", result)
        self.assertEqual(path.read_bytes(), b"text\n")
        self.assertEqual(self.snapshot(":fmt<ret>u", relative)["text"], "text\n")
        self.assertEqual(self.snapshot(":w --no-format<ret>", relative)["text"], "text\n")
        self.assertEqual(self.snapshot(":w<ret>", relative)["text"], "TEXT\n")
        self.assertEqual(path.read_bytes(), b"TEXT\n")
        for code, error in [
            (b"import sys; sys.exit(1)", "Formatter exited with non zero exit status"),
            (b"import os; os.write(2,b'broken'); os._exit(7)", "Formatter error: broken"),
            (b"import os; os.write(1,bytes([255]))", "Invalid UTF-8 formatter output"),
        ]:
            with self.subTest(error=error):
                self.file("src/format.py", code)
                result = self.snapshot(":fmt<ret>", relative)
                self.assertEqual(result["status"], error)
                self.assertTrue(result["error"])
                self.assertEqual(result["text"], "TEXT\n")
        self.snapshot("ix<esc>:wq<ret>", relative)
        self.assertEqual(path.read_bytes(), b"xTEXT\n")
        # A filter may fill both output pipes before reading any input.
        self.file("src/format.py", b"""import sys
sys.stderr.buffer.write(b'!'*350000)
sys.stdout.buffer.write(b'X'*350000)
sys.stdout.buffer.write(sys.stdin.buffer.read())
""")
        path.write_bytes(b"abc\n" * 100000)
        result = self.snapshot(":fmt<ret>", relative)
        self.assertEqual(result["text"], "X" * 350000 + "abc\n" * 100000)

    def test_language_trust_and_reload(self):
        self.file("config/helix/config.toml")
        local = self.file(".helix/languages.toml", b'''
[[language]]
name = "local"
scope = "source.local"
file-types = ["local"]
comment-token = "!!"
auto-format = true
formatter = {command="tr", args=["a-z", "A-Z"]}
''')
        self.file("a.local", b"one\n")
        self.file("b.local", b"two\n")
        self.assertEqual(self.snapshot("", "a.local")["language"], "text")
        result = self.snapshot(":workspace-trust<ret>:bn<ret>iabc<esc>:w<ret>", "a.local", "b.local")
        self.assertEqual(result["language"], "local")
        self.assertEqual((self.root / "b.local").read_text(), "ABCTWO\n")
        self.assertEqual(self.snapshot(":config-reload<ret><C-c>", "a.local")["text"], "!! one\n")
        self.file("other/.helix/config.toml", b"[editor]\n")
        result = self.snapshot(":cd other<ret>iabc<esc>:w<ret>", "a.local")
        self.assertEqual(result["language"], "text")
        self.assertEqual((self.root / "a.local").read_text(), "abcone\n")
        result = self.snapshot(":workspace-untrust<ret>ix<esc>:w<ret>", "a.local")
        self.assertEqual(result["language"], "text")
        self.assertEqual((self.root / "a.local").read_text(), "xabcone\n")
        self.snapshot(":workspace-trust<ret>", "a.local")
        local.write_bytes(local.read_bytes() + b"# changed\n")
        self.assertEqual(self.snapshot("", "a.local")["language"], "text")

    def test_trust_in_linked_directory(self):
        self.file("config/helix/config.toml")
        self.file(".helix/languages.toml", b'[[language]]\nname="local"\nscope="source.local"\nfile-types=["local"]\n')
        self.file("a.local", b"one\n")
        (self.root / "moved").mkdir()
        (self.root / "link").symlink_to(self.root / "moved")
        self.env["XDG_DATA_HOME"] = str(self.root / "link/share")
        self.snapshot(":workspace-trust<ret>", "a.local")
        self.assertEqual(self.snapshot("", "a.local")["language"], "local")
        self.snapshot(":workspace-untrust<ret>", "a.local")
        self.assertEqual(self.snapshot("", "a.local")["language"], "text")
        self.assertEqual(list((self.root / "moved/share/helix/workspace_trust").iterdir()), [])

    def test_missing_config_on_reload(self):
        state = self.snapshot(":lang python<ret>:config-reload<ret>", "file.rs")
        self.assertTrue(state["error"])
        self.assertEqual(state["status"], "Failed to load config: No such file or directory (os error 2)")
        self.assertEqual(state["language"], "python")
        (self.root / "config/helix/config.toml").mkdir(parents=True)
        state = self.snapshot(":config-reload<ret>", "test.txt")
        self.assertEqual(state["status"], "Failed to load config: Is a directory (os error 21)")

    def test_reload_open_languages(self):
        self.file("config/helix/config.toml")
        self.file("a.rs", b"alpha\n")
        self.file("b.py", b"beta\n")
        before = ":lang go<ret>:bn<ret>:lang rust<ret>:config-reload<ret>"
        self.assertEqual(self.snapshot(before, "a.rs", "b.py")["language"], "python")
        self.assertEqual(self.snapshot(before + ":bp<ret>", "a.rs", "b.py")["language"], "rust")
        self.assertEqual(self.snapshot(":lang go<ret>:config-reload<ret>")["language"], "text")
        self.file("config/helix/languages.toml", b"""
[[language]]
name = "text"
scope = "source.custom"
file-types = []
comment-tokens = ["##"]
""")
        self.assertEqual(self.snapshot(":lang text<ret><C-c>", "a.rs")["text"], "# alpha\n")

    def test_language_config_errors(self):
        self.file("config/helix/languages.toml", b'[[language]]\nname="rust"\nindent.tab-width=0\n')
        self.assertIn(b"tab width must be a value from 1 to 16 inclusive\nin `indent.tab-width`", self.invoke("--strict", "--headless", "empty.rs", rc=1))
        self.assertIn(b"tab width must be a value from 1 to 16 inclusive\nin `language.indent.tab-width`", self.invoke("--strict", "--health", "rust", rc=1))

        for override in (
            b'name="rust"\ncomment-token="!"',
            b'name="rust"\nindent={tab-width=2}',
            b'name="rust"\nformatter={args=["x"]}',
            b'name="rust"\nscope=false',
            b'name="rust"\nsoft-wrap={enabled=true}',
            b'name="rust"\nfile-types=[{glob="["}]',
            b'name="rust"\ninjection-regex="(invalid"',
            b'name="rust"\nunknown=true',
            b'name="custom"\nfile-types=["gx"]',
            b'name="custom"\nscope="source.gx"',
        ):
            with self.subTest(override=override):
                self.file("config/helix/languages.toml", b"[[language]]\n" + override)
                self.invoke("--strict", "--headless", "empty.rs", rc=1)
                self.invoke("--strict", "--health", "rust", rc=1)

    def test_language_width_and_indent(self):
        self.file("a.rs", b"alpha bravo charlie delta\n")
        for width in (0, 7, 18, 100000):
            with self.subTest(width=width):
                cfg = f"[[language]]\nname='rust'\ntext-width={width}\nindent=[8, 'abc']\n"
                self.file("config/helix/languages.toml", cfg.encode())
                expected = self.snapshot(f"%:reflow {width}<ret>", "a.rs")["text"]
                self.assertEqual(self.snapshot("%:reflow<ret>", "a.rs")["text"], expected)
                self.assertTrue(self.snapshot("i<tab><esc>", "a.rs")["text"].startswith("\t"))
        self.file(".editorconfig", b"root=true\n[*]\nmax_line_length=7\n")
        expected = self.snapshot("%:reflow 7<ret>", "a.rs")["text"]
        self.assertIn("\n", expected.rstrip())
        self.assertEqual(self.snapshot("%:reflow<ret>", "a.rs")["text"], expected)
        self.assertEqual(self.snapshot(":set-language go<ret>%:reflow<ret>", "a.rs")["text"], expected)

    def test_language_layer_replacements(self):
        self.file("x.gx", b"text\n")
        self.file("config/helix/languages.toml", b"""
[[language]]
name = 'custom'
scope = 'source.gx'
file-types = ['gx']
formatter = {command='tr', args=['a-z','A-Z']}
indent = [2, '  ']
""")
        self.file("config/goose-helix/languages.toml", b"""
language = [{name='custom', formatter=['cat'], block-comment-tokens=[['(*','*)']]}]
""")
        self.assertEqual(self.snapshot(":fmt<ret>", "x.gx")["text"], "text\n")
        self.assertEqual(self.snapshot("i<tab><esc>", "x.gx")["text"], "  text\n")
        self.assertEqual(self.snapshot("%<space>C", "x.gx")["text"], "(* text *)\n")
        # A partial later indent replaces the entire previous group.
        self.file("config/goose-helix/languages.toml", b"[[language]]\nname='custom'\nindent.unit=' '\n")
        self.assertIn(b"missing field `tab-width`\nin `indent`", self.invoke("--strict", "--headless", "x.gx", rc=1))

    def test_search_messages(self):
        self.assertEqual(self.snapshot("/a<ret>n", data=b"a b a\n")["status"], "Wrapped around document")
        result = self.snapshot(":set search.wrap-around false<ret>/a<ret>n", data=b"a b a\n")
        self.assertEqual(result["status"], "No more matches")
        self.assertTrue(result["error"])

    def test_insert_history(self):
        # A counted dot is a single undoable event.
        self.assertEqual(self.snapshot("iX<esc>3.u")["text"], "X")
        self.assertEqual(self.snapshot("iX<esc>3.uU")["text"], "XXXX")
        # Undo starts at the last fully cancelled change, even inside Insert.
        self.assertEqual(self.snapshot("A)<C-w><down><ret>}<esc>u", data=b"one\ntwo\n")["selections"], [[7, 8]])
        self.assertEqual(self.snapshot("o<space><esc>", data=b"text\n")["text"], "text\n\n")
        self.assertEqual(self.snapshot("o<tab><esc>2.", data=b"text\n")["text"], "text\n\n\n\t\n")
        result = self.snapshot("glo<C-u><C-k><backspace><esc>u", data=b"text\n")
        for a, b in result["selections"]:
            self.assertLessEqual(max(a, b), len(result["text"].encode()))

    def test_register_messages_and_copy(self):
        self.file("config/helix/config.toml", b'[keys.normal]\nF3 = "copy_between_registers"\n')
        def run(keys):
            return self.snapshot(keys, data=b"one two\n")
        self.assertEqual(run('y')["status"], 'yanked 1 selection to register "')
        self.assertEqual(run('%s\\w+<ret>"ay')["status"], 'yanked 2 selections to register a')
        self.assertEqual(run('%s\\w+<ret>:yank-join ,<ret>')["status"], 'joined and yanked 2 selections to register "')
        self.assertEqual(run('"<C-a>y')["status"], 'yanked 1 selection to register a')
        self.assertEqual(run('".y')["status"], 'Register . does not support writing')
        self.assertEqual(run('<F3>a')["status"], 'register a is empty')
        self.assertEqual(run('"ay<F3>ab')["status"], 'yanked 1 value from register a to b')
        self.assertEqual(run('%s\\w+<ret>"ay<F3>ab"bp')["text"], "oneone twotwo\n")
        self.assertEqual(run(':set-register a hello<ret>:clear-register a<ret>')["status"], 'Register a cleared')
        self.assertEqual(run(':clear-register<ret>')["status"], 'All registers cleared')
        self.assertEqual(run(':clear-register a<ret>')["status"], 'Register a not found')
        self.assertEqual(run(':set-register . foo<ret>')["status"], "'set-register': Register . does not support writing")
        self.assertEqual(run('"aq')["status"], 'Register [a] empty')
        self.assertEqual(run('"aQix<esc>Q2"aq')["text"], "xxone two\n")
        self.assertEqual(run('"aQix<esc>Q"a2q')["text"], "xxxone two\n")

    def test_yank_diagnostic_errors(self):
        none = "No diagnostics under primary selection"
        for args, reason in (("", none), (" a", none), (" λ", none), (" .", none),
                             (" ''", "Invalid register "), (" ab", "Invalid register ab"),
                             (" 'é'", "Invalid register é")):
            state = self.snapshot(f":yank-diagnostic{args}<ret>", data=b"no diagnostics")
            self.assertTrue(state["error"], args)
            self.assertEqual(state["status"], "'yank-diagnostic': " + reason, args)

    def test_custom_clipboard_settings(self):
        path = self.file("config/helix/config.toml", b'''
[editor.clipboard-provider.custom]
yank = ["cat", ["one", ""]]
paste = {command="tee", args=["two"], unknown=true}
primary-yank = { command = "ignored" }
primary-paste = { command = "ignored" }
''')
        read = ":get clipboard-provider<ret>"
        expected = {
            "yank": {"command": "cat", "args": ["one", ""]},
            "paste": {"command": "tee", "args": ["two"]},
            "yank-primary": None,
            "paste-primary": None,
        }
        self.assertEqual(json.loads(self.snapshot(read)["status"]), {"custom": expected})
        update = ':set clipboard-provider.custom.yank ["abc",["x"]]<ret>'
        expected["yank"] = {"command": "abc", "args": ["x"]}
        self.assertEqual(json.loads(self.snapshot(update + read)["status"]), {"custom": expected})
        path.write_text('editor.clipboard-provider={termcode={}}\neditor.line-number={relative=[]}\n')
        self.assertEqual(self.snapshot(read)["status"], '"termcode"')
        self.assertEqual(self.snapshot(":get line-number<ret>")["status"], '"relative"')

    def test_clipboard_provider(self):
        self.file("config/helix/config.toml", b'''
[editor.clipboard-provider.custom]
yank = { command = "cat", args = ["clip file"] }
paste = { command = "tee", args = ["clip file"] }
yank-primary = { command = "cat", args = ["primary"] }
paste-primary = { command = "tee", args = ["primary"] }
''')
        self.assertIn(b"custom (cat+tee)", self.invoke("--health", "clipboard"))
        self.assertEqual(self.snapshot(":show-clipboard-provider<ret>")["status"], "custom (cat+tee)")
        clip, primary = self.root / "clip file", self.root / "primary"
        value = "héllo 👩‍💻\n".encode()
        self.assertFalse(self.snapshot("%:clipboard-yank<ret>", data=value)["error"])
        self.assertEqual(clip.read_bytes(), value)
        self.assertEqual(self.snapshot(":clipboard-paste-before<ret>")["text"], value.decode())
        self.snapshot("%:primary-clipboard-yank<ret>", data=b"primary text")
        self.assertEqual(primary.read_bytes(), b"primary text")
        # Helix writes to the primary selection but reads the clipboard.
        self.assertEqual(self.snapshot("%:primary-clipboard-paste-replace<ret>", data=b"x")["text"],
                         value.decode())
        self.assertEqual(clip.read_bytes(), value)
        # When the clipboard holds our own multi-cursor yank preserve the
        # individual ranges. A changed external value replaces the register.
        self.assertEqual(self.snapshot('%s\\w+<ret>"+y"+p', data=b"one two")["text"], "oneone twotwo")
        self.assertEqual(clip.read_text(), "one\ntwo")
        self.snapshot(":clear-register +<ret>")
        self.assertEqual(clip.read_bytes(), b"")
        self.assertEqual(primary.read_bytes(), b"primary text")
        self.assertEqual(self.invoke("--keys", ':set clipboard-provider "termcode"<ret>%"+y"+p',
                                     data=b"cat"), b"catcat")
        self.assertEqual(clip.read_bytes(), b"")

    def test_clipboard_provider_defaults(self):
        # Without a primary command writes are dropped and reads use the
        # ordinary clipboard. A command that cannot start reports why.
        self.file("config/helix/config.toml", b'''
[editor.clipboard-provider.custom]
yank = { command = "cat", args = ["clip"] }
paste = { command = "tee", args = ["clip"] }
''')
        self.file("clip", b"shared")
        self.assertEqual(self.snapshot('%"*y"*R', data=b"x")["text"], "shared")
        self.assertEqual((self.root / "clip").read_bytes(), b"shared")
        self.file("config/helix/config.toml", b'''
[editor.clipboard-provider.custom]
yank = { command = "missing" }
paste = { command = "missing" }
''')
        for keys in ('"+y', '"+/x<ret>'):
            state = self.snapshot(keys, data=b"x")
            self.assertEqual((state["status"], state["error"]), ("No such file or directory (os error 2)", True))
        (self.root / "config/helix/config.toml").unlink()

        def detect(programs, **env):
            folder = self.root / "programs"
            folder.mkdir()
            # The launch script needs these two.
            for name in ["readlink", "dirname"]:
                (folder / name).symlink_to(shutil.which(name))
            for name, status in programs.items():
                (folder / name).write_text(f"#!/bin/sh\nexit {status}\n")
                (folder / name).chmod(0o755)
            self.env |= {"PATH": str(folder), **env}
            state = self.snapshot(":show-clipboard-provider<ret>")
            shutil.rmtree(folder)
            for name in env:
                del self.env[name]
            return state["status"]

        # An empty variable counts as set. xsel has to reach a display.
        both = {"tmux": 0, "xsel": 0}
        self.assertEqual(detect(both), "termcode")
        self.assertEqual(detect(both, TMUX=""), "tmux (tmux)")
        self.assertEqual(detect(both, DISPLAY=""), "x-sel (xsel)")
        self.assertEqual(detect({"xsel": 1}, DISPLAY=":0"), "termcode")
        self.assertEqual(detect({"xsel": 1, "xclip": 1}, DISPLAY=":0"), "x-clip (xclip)")
        self.assertEqual(detect({"wl-copy": 0, "tmux": 0}, WAYLAND_DISPLAY="w"), "termcode")

    def test_theme_inheritance_and_reload(self):
        self.file("config/helix/themes/dusk.toml", b'inherits = "default"\n[palette]\nblue = "#abcd00"\n')
        self.file("config/helix/themes/child.toml", b'inherits = "dusk"\n')
        self.file("config/helix/config.toml", b'''
theme = { dark = "default", light = "base16_default", fallback = "child" }
[editor]
true-color = true
undercurl = true
''')
        self.assertEqual(self.snapshot(":theme<ret>")["status"], "child")
        self.assertEqual(self.snapshot(":theme dusk<ret>:theme<ret>")["status"], "dusk")
        self.assertEqual(self.snapshot(":theme dusk<ret>:config-reload<ret>:theme<ret>")["status"], "child")
        self.assertEqual(self.snapshot(":get true-color<ret>")["status"], "true")
        self.assertTrue(self.snapshot(":theme ../missing<ret>")["error"])
        self.file("config/helix/config.toml", b'theme = "missing"\n')
        self.assertEqual(self.snapshot(":theme<ret>", "--strict")["status"], "default")
        self.assertTrue(self.snapshot(":theme missing<ret>")["error"])

    def test_debug_trust(self):
        message = "'debug-start': Workspace is not trusted. Run \x60:workspace-trust\x60 to enable the debug adapter."
        cmd = ":debug-start<ret>"
        config = self.file("config/helix/config.toml", b'[editor.workspace-trust]\nlevel="none"\n')
        local = self.file(".helix/config.toml", b"[editor]\n")
        self.file("readme.txt")
        self.assertEqual(self.snapshot(cmd, "readme.txt")["status"], message)
        allowed = self.snapshot(":workspace-trust<ret>" + cmd, "readme.txt")["status"]
        self.assertIn("No debug adapter", allowed)
        local.write_bytes(b"[editor]\n# changed\n")
        self.assertEqual(self.snapshot(cmd, "readme.txt")["status"], message)
        config.write_bytes(b'[editor.workspace-trust]\nlevel="servers"\n')
        self.assertEqual(self.snapshot(cmd, "readme.txt")["status"], allowed)
        self.assertEqual(self.snapshot(":workspace-exclude<ret>" + cmd, "readme.txt")["status"], message)
        config.write_bytes(b'[editor.workspace-trust]\nlevel="insecure"\n')
        self.assertEqual(self.snapshot(cmd, "readme.txt")["status"], message)
        self.file("nested/.helix/config.toml", b"")
        self.assertEqual(self.snapshot(cmd, "nested/readme.txt")["status"], allowed)

    def test_leaving_workspace_overlays(self):
        self.file("config/helix/config.toml", b'editor.workspace-trust.level = "insecure"\n'
                  b'keys.normal.F7 = ":echo user"\n')
        self.file(".helix/config.toml", b'keys.normal.F7 = ":echo first"\n')
        self.file("other/.helix/config.toml", b'keys.normal.F7 = ":echo second"\n')
        self.file("sample.txt", b"sample\n")
        for keys, expected in (("", "first"), (":cd other<ret>", "user"),
                               (":cd other<ret>:config-reload<ret>", "second"),
                               (":pushd other<ret>:config-reload<ret>:popd<ret>", "user")):
            state = self.snapshot(keys + "<F7>", "sample.txt")
            self.assertEqual(state["status"], expected)
            self.assertFalse(state["error"])

    def test_clipboard_command_failures(self):
        # The messages are those of helix_view::clipboard::ClipboardError.
        def provider(yank, paste, extra=""):
            self.file("config/helix/config.toml", f"""[editor.clipboard-provider.custom]
yank = {{ command = "sh", args = ["-c", {json.dumps(yank)}] }}
paste = {{ command = {json.dumps(paste)}, args = ["clip"] }}
{extra}""".encode())

        for paste, message in (("missing-program", "No such file or directory (os error 2)"),
                               ("false", "clipboard provider command failed")):
            provider("exit 3", paste)
            for keys in ("<space>y", '"+y', '"*y', ":clipboard-yank-join ,<ret>"):
                state = self.snapshot(keys, data=b"text\n")
                # Without a command for the primary selection a write to it succeeds.
                expected = ("yanked 1 selection to register *", False) if "*" in keys else (message, True)
                self.assertEqual((state["status"], state["error"]), expected)
            self.assertEqual(self.snapshot("<space>p", data=b"text\n")["text"], "text\n")
        provider("printf '\\377'", "tee")
        self.assertEqual(self.snapshot('/t<ret>"+*', data=b"text\n")["status"],
                         "could not convert terminal output to UTF-8: invalid utf-8 sequence of 1 bytes from index 0")
        # Pasting from the primary selection reads the clipboard in any case.
        self.file("prim", b"P")
        for extra in ("", 'yank-primary = { command = "cat", args = ["prim"] }'):
            provider("printf C", "tee", extra)
            self.assertEqual(self.snapshot('"*p', data=b"text\n")["text"], "tCext\n")

    def test_directory_changes_and_trust(self):
        user = b'keys.normal.F7 = ":echo user"\n[editor]\nscrolloff = 3\n'
        self.file("config/helix/config.toml", user)
        self.file(".helix/config.toml", b'[editor]\ntext-width = 33\n[keys.normal]\nF7 = ":echo trusted"\n')
        self.file(".helix/languages.toml", b'[[language]]\nname = "local"\nscope = "source.local"\n'
                  b'file-types = ["local"]\n')
        self.file("untrusted/.helix/config.toml", b'[keys.normal]\nF7 = ":echo untrusted"\n')
        self.file("a.local", b"text\n")
        self.snapshot(":workspace-trust<ret>", "a.local")
        dropped = ", settings of the previous project no longer apply"
        for move, back in ((":cd untrusted<ret>", ":cd -- -<ret>"), (":pushd untrusted<ret>", ":popd<ret>")):
            here = f"Current working directory is now {self.root}/untrusted"
            state = self.snapshot(move, "a.local")
            self.assertEqual((state["status"], state["language"]), (here + dropped, "text"))
            for keys, action, width, language in (
                    ("", "trusted", "33", "local"), (move, "user", "80", "text"),
                    (move + ":config-reload<ret>", "user", "80", "text"),
                    (move + back, "user", "80", "text"),
                    (move + back + ":config-reload<ret>", "trusted", "33", "local")):
                with self.subTest(keys=keys):
                    state = self.snapshot(keys + "<F7>", "a.local")
                    self.assertEqual((state["status"], state["language"]), (action, language))
                    self.assertEqual(self.snapshot(keys + ":get text-width<ret>", "a.local")["status"], width)
                    self.assertEqual(self.snapshot(keys + ":get scrolloff<ret>", "a.local")["status"], "3")
            # A second change has no project settings left to drop.
            state = self.snapshot(move + back, "a.local")
            self.assertEqual(state["status"], f"Current working directory is now {self.root}")

    def test_workspace_config_merge(self):
        self.file("config/helix/config.toml", b"""[editor]
workspace-trust.level = "insecure"
rulers = [80]
soft-wrap.max-wrap = 12
statusline.left = ["mode"]
statusline.mode.normal = "N"
[keys.normal]
space.F7 = ":echo from-user"
""")
        self.file(".helix/config.toml", b"""editor.rulers = [0x64]
editor.soft-wrap.max-indent-retain = 4
editor.statusline.left = ["file-name"]
editor.statusline.mode.insert = "I"
keys.normal.space.F8 = ":echo from-local"
""")
        for action in ["", ":config-reload<ret>"]:
            for name, value in {
                "rulers": [80, 100],
                "soft-wrap.enable": None,
                "soft-wrap.max-wrap": 12,
                "soft-wrap.max-indent-retain": 4,
                "statusline.left": ["mode", "file-name"],
                "statusline.mode.normal": "N",
                "statusline.mode.insert": "I",
            }.items():
                with self.subTest(action=action, name=name):
                    got = self.snapshot(f"{action}:get {name}<ret>")["status"]
                    self.assertEqual(json.loads(got), value)
            self.assertEqual(self.snapshot(action + "<space><F7>")["status"], "from-user")
            self.assertEqual(self.snapshot(action + "<space><F8>")["status"], "from-local")

    def test_workspace_trust_is_global(self):
        self.file("config/helix/config.toml", b"""[editor.workspace-trust]
level = "none"
prompt = false
trusted = ["~/other"]
""")
        self.file(".helix/config.toml", b"""[editor]
line-number = "relative"
[editor.workspace-trust]
level = "insecure"
prompt = true
trusted = ["~/extra"]
""")
        get = ":get workspace-trust<ret>"
        expected = {"level": "none", "prompt": False, "trusted": ["~/other"]}
        for action in ["", ":workspace-trust<ret>", "", ":config-reload<ret>"]:
            with self.subTest(action=action):
                self.assertEqual(json.loads(self.snapshot(action + get)["status"]), expected)
        self.assertEqual(self.snapshot(":get line-number<ret>")["status"], '"relative"')

    def test_workspace_without_global_settings(self):
        self.file(".helix/config.toml", b'editor.line-number = "relative"\n')
        self.file(".helix/languages.toml", b'[[language]]\nname="local"\nscope="source.local"\nfile-types=["local"]\n')
        state = self.snapshot(":workspace-trust<ret>", "start.local")
        self.assertTrue(state["error"])
        self.assertEqual(state["status"], "Failed to load config: No such file or directory (os error 2)")
        self.assertEqual(state["language"], "text")
        get = ":get line-number<ret>"
        state = self.snapshot(get, "start.local")
        self.assertEqual(state["language"], "local")
        self.assertEqual(state["status"], '"absolute"')
        self.file("config/helix/config.toml")
        self.assertEqual(self.snapshot(get, "start.local")["status"], '"relative"')
        self.assertEqual(self.snapshot(":workspace-exclude<ret>", "start.local")["status"], "Config refreshed")

    def test_local_trust(self):
        self.file("config/helix/config.toml")
        local = self.file(".helix/config.toml", b'[editor]\nline-number = "relative"\n')
        get = ":get line-number<ret>"
        self.assertEqual(self.snapshot(get)["status"], '"absolute"')
        self.assertEqual(self.snapshot(":workspace-trust<ret>" + get)["status"], '"relative"')
        self.assertEqual(self.snapshot(get)["status"], '"relative"')
        local.write_bytes(local.read_bytes() + b"# changed\n")
        self.assertEqual(self.snapshot(get)["status"], '"absolute"')
        self.assertEqual(self.snapshot(":workspace-exclude<ret>" + get)["status"], '"absolute"')
        self.assertEqual(self.snapshot(":workspace-untrust<ret>" + get)["status"], '"absolute"')


if __name__ == "__main__":
    unittest.main()
