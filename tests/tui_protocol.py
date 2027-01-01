"""Exercise terminal negotiation and interactive layers in a real PTY."""
import fcntl
import os
from pathlib import Path
import re
import struct
import termios
import time
import unittest

from cli import Sandbox
import terminal


class Protocol(Sandbox):
    synchronized = True
    # Share the real terminal harness without rerunning its editing tests.
    resize = terminal.Terminal.resize
    start = terminal.Terminal.start
    wait_for_first_frame = terminal.Terminal.wait_for_first_frame
    cleanup_process = terminal.Terminal.cleanup_process
    send = terminal.Terminal.send
    read = terminal.Terminal.read
    finish = terminal.Terminal.finish

    def expect(self, token, timeout=5):
        until = time.monotonic() + timeout
        while token not in self.data and token not in terminal.CSI.sub(b"", self.data):
            self.read(until - time.monotonic())
        self.packet = self.data
        self.data = b""

    def prompt_frame(self, line):
        until = time.monotonic() + 5
        while not self.data or not any(row.rstrip() == line for row in self.frames.rendered):
            self.read(until - time.monotonic())
        self.packet = self.data
        self.data = b""
        return "\n".join("".join(row) for row in self.frames.rows.values())

    def setUp(self):
        super().setUp()
        # Stable baseline independent of /usr/share/terminfo on this host.
        self.env["TERM"] = "gooselix-test-term"
        self.file("config/helix/themes/dark.toml", b"""
inherits = "default"
"ui.background" = { bg = "base" }
[palette]
base = "#123456"
""")
        self.file("config/helix/themes/light.toml", b"""
inherits = "dark"
[palette]
base = "#fedcba"
""")

    def preview(self):
        path = self.file("preview.txt", b"\nalphabetical\n")
        self.start(path.name)
        self.send(b"ialph\x18")
        self.expect(b"word")
        self.send(b"\x0e")
        self.expect(b"1:13")
        self.assertIn(b"abetical", terminal.CSI.sub(b"", self.packet))
        return path

    def test_merged_prefix_help(self):
        self.file("config/helix/config.toml", b"""
[keys.normal.m]
s = "no_op"
f = "move_char_left"
left = "move_char_left"
h = "move_char_left"
g = ":q"
j = ["move_line_down", "move_char_left"]
q = ":e test.md"
""")
        path = self.file("keys.txt", b"sample\n")
        self.start(path.name)
        self.send(b"m")
        terminal.Terminal.expect(self, b'test.md')
        panel = "\n".join("".join(row) for row in self.frames.rows.values())
        self.assertIn("left, f, h", panel)
        self.assertIn("Close the current view.", panel)
        self.assertIn('[Multiple commands]', panel)
        self.assertIn(':open "test.md"', panel)
        self.assertNotIn("Surround add", panel)
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_jump_labels_across_two_keys(self):
        self.file("config/helix/config.toml",
                  b'[editor]\njump-label-alphabet = "ab"\ngutters = []\n')
        path = self.file("jumps.txt", "start 文本 hi to go\n".encode())
        self.start(path.name)
        self.send(b"gw")
        terminal.Terminal.expect(self, b"gw")
        self.assertIn("start aa ab ba bb", "".join(self.frames.rows[0]))
        self.send(b"a")
        terminal.Terminal.expect(self, b"gwa")
        self.assertIn("start aa ab ba bb", "".join(self.frames.rows[0]))
        self.send(b"b")
        terminal.Terminal.expect(self, "start 文本 hi to go".encode())
        self.send(b"d:wq\r")
        self.finish()
        self.assertEqual(path.read_text(), "start 文本  to go\n")

    def test_counted_callbacks_and_sticky_info(self):
        self.file("config/helix/config.toml",
                  b'[keys.normal.Z]\ns = "search"\nr = "select_register"\nf = "find_next_char"\n')
        path = self.file("sticky.txt", b"alpha bravo charlie\n")
        self.start(path.name)
        self.send(b"123f")
        self.expect(b"\x1b[?2026l")
        self.assertEqual("".join(self.frames.rows[23]).strip(), "f")
        self.send(b"\x1b[27uZ")
        terminal.Terminal.expect(self, "┌View".encode())
        self.send(b"s")
        terminal.Terminal.expect(self, b"search:")
        panel = lambda: "\n".join("".join(row) for row in self.frames.rows.values())
        self.assertIn("┌View", panel())
        self.send(b"\x1b[27ur")
        terminal.Terminal.expect(self, b"Select register")
        self.send(b"g")
        self.expect(b"\x1b[?2026l")
        self.assertNotIn("┌View", panel())
        self.assertNotIn("Select register", panel())
        self.send(b"f")
        terminal.Terminal.expect(self, "┌View".encode())
        self.send(b"a\x1b[27u:q!\r")
        self.finish()

    def test_console_and_kitty_keybindings(self):
        self.file("config/helix/config.toml", b"""
[keys.normal]
C-4 = ":echo control"
F1 = ":echo console"
F14 = ":echo extended"
C-a = ":echo primary"
C-A = ":echo alternate"
""")
        self.start("keys.txt")
        for key, message in [(b"\x1c", b"control"), (b"\x1b[[A", b"console"),
                             (b"\x1b[31~", b"extended"), (b"\x1b[97;6u", b"primary"),
                             (b"\x1b[97:65;6u", b"alternate")]:
            self.send(key)
            terminal.Terminal.expect(self, message)
        self.send(b":q!\r")
        self.finish()

    def test_batched_keys_and_paste_boundaries(self):
        self.file("config/helix/config.toml", b"[editor]\nauto-completion = false\n")
        path = self.file("input.txt", b"tail\n" * 250)
        self.start(path.name)
        # A burst of movement keys yields before every 65th event.
        self.send(b"j" * 191)
        terminal.Terminal.expect(self, b"1 sel  192:1")
        positions = [1] + [int(m[1]) for row in self.frames.rendered
                           if (m := re.search(rb"1 sel +(\d+):1 *$", row))]
        self.assertEqual(positions[-1], 192)
        self.assertTrue(all(b-a <= 64 for a, b in zip(positions, positions[1:])), positions)
        # Even when one read contains all three edits, a paste gets its
        # own presentation between the preceding and following keys.
        self.send(b"iabc\x1b[200~zz\x1b[201~d")
        terminal.Terminal.expect(self, b"abczzdtail")
        for expected in [b"abctail", b"abczztail"]:
            self.assertTrue(any(expected in row for row in self.frames.rendered))
        self.send(b"\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"tail\n" * 191 + b"abczzd" + b"tail\n" * 59)

    def test_paging_on_picker_open(self):
        self.resize = lambda rows, cols: terminal.Terminal.resize(self, 13, 54)
        path = self.file("palette.txt", b"first\nsecond\n")
        self.start(path.name)
        # The command palette needs its first render to measure a page.
        self.send(b" ?\x04")
        terminal.Terminal.expect(self, b"> move_visual_line_down")
        self.send(b"\rrX:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"first\nXecond\n")

    def test_tail_preview_after_picker_refilter(self):
        # A common path prefix ties scores. Increasing name lengths give
        # a stable order even if the directory walker returns files out
        # of order. Make each preview independent of the displayed path.
        files = [self.file("project/run" + "x" * i + ".txt",
                           f"preview body {i:03d}\n".encode()) for i in range(120)]
        self.start("scratch.txt")
        self.send(b" f^project/run")
        terminal.Terminal.expect(self, b"120/")
        self.send(b"\x1b[F")
        terminal.Terminal.expect(self, b"preview body 119")
        self.send(b"\x10")
        terminal.Terminal.expect(self, b"preview body 118")
        # Limit the results to the longest five. Reusing the previous
        # byte offset here would select the wrong file or an empty row.
        self.send(b"x" * 115)
        terminal.Terminal.expect(self, b"preview body 115")
        self.send(b"\x0e")
        terminal.Terminal.expect(self, b"preview body 116")
        self.send(b"\rrX:wq\r")
        self.finish()
        self.assertEqual(files[116].read_bytes(), b"Xreview body 116\n")

    def test_fragmented_keys_and_paste(self):
        path = self.file("fragmented.txt", b"tail\n")
        self.start(path.name)
        # A transport pause longer than the Escape key timeout can occur
        # at any byte inside a character or terminal control sequence.
        for chunk in (b"i\xc3", b"\xa9\xe6\x9c", b"\x88\xf0\x9f", b"\x90\xb1\x1b[97:",
                      b"65;2u\x1bO", b"D\x1b[", b"200~:q!\n\x1b[20", b"1~\x1b[20"):
            self.send(chunk)
            time.sleep(0.06)
        self.send(b"0~ok\x1b[201~\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), "é月🐱:q!\nokAtail\n".encode())

    def test_fragmented_terminal_reports(self):
        self.file("config/helix/config.toml", b'theme = "dark"\n')
        self.start("report.txt")
        for chunk in (b"\x1bP", b"1$r0;48:2::59:", b"34:76m\x1b\\\x1b]", b"11;rgb:0/1/aA23\x1b"):
            self.send(chunk)
            time.sleep(0.06)
        self.send(b"\\")
        self.expect(b"\x1b]11;#123456\x1b\\")
        self.send(b":q!\r")
        self.finish()
        self.assertIn(b"\x1b]11;rgb:0/1/aA23\x1b\\", self.packet)

    def test_unrelated_terminal_reports(self):
        path = self.file("responses.txt", b"tail\n")
        self.start(path.name)
        self.send(b"iA\x1b]10;rgb:0/1/aA23\x07\x1b]4;1;rgb:0/1/2\x1b\\"
                  b"\x1bP>|WezTerm 20240402\x1b\\\x1bP1+r544e=787465726d\x1b\\B")
        # A large response may cross the buffer limit many times. Its
        # terminator can be split too. Only A, B and C are editor input.
        self.send(b"\x1b]52;c;" + b"eHl6" * 25000 + b"\x1b")
        time.sleep(0.06)
        self.send(b"\\C\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"ABCtail\n")

    def test_palette_binding_column_and_activation(self):
        self.file("config/helix/config.toml", b'[keys.normal]\nF8 = "move_line_down"\n')
        path = self.file("commands.txt", b"first\nsecond\n")
        self.start(path.name)
        self.send(b" ?%b <F8>")
        terminal.Terminal.expect(self, b"Move down")
        panel = "\n".join("".join(row) for row in self.frames.rows.values())
        self.assertIn("bindings", panel)
        self.assertIn("move_line_down", panel)
        self.assertIn("gj <F8>", panel)
        # Activate the filtered row. Its source index differs from its
        # current row, and accepting it must execute a plain command.
        self.send(b"\rrX:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"first\nXecond\n")

    def test_explorer_parent_preview_and_percent_escape(self):
        self.file("project/other/example.txt")
        self.file("project/src/main.txt", b"original\n")
        selected = self.file("project/src/100%done.txt", b"target preview\n")
        self.start("project/src/main.txt")
        self.send(b" .")
        terminal.Terminal.expect(self, b"other/")
        self.send(b"%path " + rb"\%done")
        terminal.Terminal.expect(self, b"target preview")
        self.send(b"\rrX:wq\r")
        self.finish()
        self.assertEqual(selected.read_bytes(), b"Xarget preview\n")

    def test_preview_cancels_waiting_parser(self):
        self.file("start.txt", b"open document\n")
        self.file("obsolete.rs", b"fn delayed() {}\n")
        self.file("current.txt", b"latest selection\n")
        self.env["GOOSELIX_RUNTIME"] = str(self.root / ".runtime")
        # The parser waits forever for someone to write its grammar.
        (self.root / ".runtime/grammars").mkdir(parents=True)
        os.mkfifo(self.root / ".runtime/grammars/rust.tsg")
        self.start("start.txt")
        proc = Path("/proc", str(self.app.pid), "exe")
        if not proc.exists() or proc.resolve().name.startswith("qemu-"):
            self.skipTest("preview subprocesses need native /proc/self/exe")
        self.send(b" fobsolete")
        terminal.Terminal.expect(self, b"obsolete.rs")
        parser = Path("/proc", str(terminal.grandchild(self.app.pid, 3)[0]))
        self.send(b"\x7f" * len("obsolete") + b"current")
        # A stale parser should not consume its two-second query timeout.
        terminal.Terminal.expect(self, b"latest selection", timeout=1.5)
        # The preview that owned it is told to stop and ends on its own.
        deadline = time.monotonic()+0.5
        while parser.exists() and time.monotonic() < deadline:
            time.sleep(0.005)
        self.assertFalse(parser.exists(), "stale parser was not reaped")
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def graphics_terminal(self):
        def resize(rows, columns):
            size = struct.pack("HHHH", 10, 120, 1200, 200)
            fcntl.ioctl(self.slave, termios.TIOCSWINSZ, size)

        self.resize = resize
        self.file("config/helix/config.toml", b"""
[editor.cursor-smear]
enabled = true
duration = 120
""")
        self.file("words.txt", b"word\n" * 24)
        self.start("words.txt")

    def test_graphics_jump_and_prefix_pause(self):
        self.env.update(TERM="xterm-ghostty", TERM_PROGRAM="ghostty", TERM_PROGRAM_VERSION="1.4.0")
        self.graphics_terminal()
        self.assertIn(b"\x1b_Ga=T,", self.packet)
        self.send(b"3l")
        self.expect(b"\x1b[?2026l")
        self.assertIn(b"\x1b_Ga=f,", self.packet)
        self.send(b"g")
        self.expect(b"\x1b[?2026l")
        self.assertIn(b"\x1b_Ga=d,d=I,", self.packet)
        self.assertNotIn(b"\x1b_Ga=f,", self.packet)
        self.send(b"h")
        self.expect(b"\x1b[?2026l")
        self.assertIn(b"\x1b_Ga=f,", self.packet)
        self.send(b"gwag")
        self.expect(b"\x1b[?2026l")
        self.assertIn(b"\x1b_Ga=f,", self.packet)
        self.send(b":q!\r")
        self.finish()

    def test_graphics_requires_recognized_terminal(self):
        self.env.update(TERM="custom-kitty-ghostty", TERM_PROGRAM="kitty-compatible",
                        KITTY_WINDOW_ID="7", GHOSTTY_RESOURCES_DIR="inherited")
        self.graphics_terminal()
        self.assertNotIn(b"\x1b_G", self.packet)
        self.send(b"7j")
        self.expect(b"\x1b[?2026l")
        self.assertNotIn(b"\x1b_G", self.packet)
        self.send(b":q!\r")
        self.finish()

    def test_shell_output_popup(self):
        path = self.file("example.txt", b"0123456789abcdef\n")
        self.file("result", b"  first\tvalue\n**literal**\n\x1b[31mred\x1b[0m\n\n")
        self.start(path.name)
        self.send(b"12l:sh cat result\r")
        terminal.Terminal.expect(self, b"Command run")
        # A shell popup is anchored to column two, with one cell of
        # Markdown padding. Output cannot inject terminal commands.
        self.assertIn("  first    value", "".join(self.frames.rows[2])[3:])
        self.assertTrue("".join(self.frames.rows[3])[3:].startswith("**literal**"))
        self.assertIn(" [31mred[0m ", "".join(self.frames.rows[4]))
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_wrapped_display_and_align(self):
        self.file("config/helix/config.toml", b"""
[editor]
scrolloff = 0
text-width = 13
[editor.soft-wrap]
enable = true
wrap-at-text-width = true
[editor.indent-guides]
render = true
""")
        path = self.file("wrap.txt", "123456789 测试 oui\n    abcde abcdefgh ijklmno\n\nx\n".encode())
        self.start(path.name)
        rows = self.frames.rows
        self.assertTrue("".join(rows[0]).rstrip().endswith("测"))
        self.assertIn("↪ 试 oui", "".join(rows[1]))
        self.assertIn("│   ↪ ", "".join(rows[3]))
        # The cursor location changes on j. Its status update need not
        # share a terminal frame with the following viewport adjustment.
        self.send(b"j")
        terminal.Terminal.expect(self, b"1:12")
        self.send(b"zt")
        terminal.Terminal.expect(self, "↪ 试 oui".encode())
        self.assertIn("↪ 试 oui", "".join(rows[0]))
        self.send(b":q!\r")
        self.finish()

    def test_completion_preview_abort(self):
        path = self.preview()
        # Control-C discards the preview. Only the typed prefix is written.
        self.send(b"\x03\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"alph\nalphabetical\n")

    def test_completion_preview_commit(self):
        path = self.preview()
        self.send(b"!\x1b[27u:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"alphabetical!\nalphabetical\n")

    def test_command_documentation_and_bufferline(self):
        path = self.file("buffers.txt", b"first\n")
        self.start(path.name)
        self.send(b":set-option bufferline always\r")
        self.expect(b"buffers.txt")
        self.send(b":w")
        terminal.Terminal.expect(self, b"Write changes to disk.")
        visible = "\n".join("".join(row) for row in self.frames.rows.values())
        self.assertIn("write-quit-all", visible)
        self.assertIn("Aliases: w", visible)
        self.assertIn("--no-format", visible)
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_wide_cells_and_status_spans(self):
        symbol = "👩🏼‍❤️‍💋‍👨🏽".encode()
        original = "界end\n".encode() + symbol + b" next\n"
        path = self.file("unicode.txt", original)
        self.start(path.name)
        self.assertIn("界\x1b[1;10H".encode(), self.packet)
        self.assertNotIn(symbol, self.packet)
        self.assertIn("�".encode(), self.packet)
        self.send(b':echo "one%u{9}two%u{a}three"\r')
        terminal.Terminal.expect(self, b"onetwothree")
        self.send(b":wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), original)

    def test_command_name_sources(self):
        # Discovery follows search directory symlinks. Duplicate entries
        # and a newline within a name must not create extra completions.
        self.file("bin/a/gxomega")
        self.file("bin/a/gxone")
        self.file("bin/b/gxone")
        self.file("bin/b/gxfile\nsplit")
        self.file("bin/b/gxfoo" + os.fsdecode(b"\xff"))
        (self.root / "bin/b/gxlink").symlink_to("missing")
        (self.root / "bin/b/gxfolder").mkdir()
        (self.root / "bin/other").symlink_to("b")
        self.env["PATH"] = os.pathsep.join([str(self.root / "bin/a"), str(self.root / "bin/other"),
                                            self.env["PATH"]])
        self.file("config/helix/themes/000first.toml", b'inherits = "default"\n')
        linked = self.root / "config/helix/runtime/themes"
        linked.parent.mkdir(parents=True)
        (self.root / "shared-themes").mkdir()
        linked.symlink_to(self.root / "shared-themes")
        self.file("config/helix/runtime/themes/000first.toml", b'inherits = "default"\n')
        self.file("config/helix/runtime/themes/000then.toml", b'inherits = "default"\n')
        self.file("config/helix/runtime/themes/junk\n000wrong.toml")
        self.file("input.txt", b"sample\n")
        self.start("input.txt")
        self.send(b":sh gx")
        visible = self.prompt_frame(b":sh gx")
        self.assertIn("gxlink", visible)
        self.assertIn("gxomega", visible)
        self.assertNotIn("gxfoo", visible)
        self.assertNotIn("gxfolder", visible)
        self.assertEqual(visible.count("gxone"), 1)
        self.send(b"filespl\t")
        self.prompt_frame(":sh gxfile↵split".encode())
        self.send(b"\x1b[27u:theme \t")
        self.prompt_frame(b":theme 000first")
        self.send(b"\t")
        self.prompt_frame(b":theme 000then")
        self.send(b"\t")
        self.prompt_frame(b":theme acid")
        self.send(b"\x1b[27u:theme junkwrong\t")
        self.prompt_frame(":theme junk↵000wrong".encode())
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_command_file_styles(self):
        self.file("config/helix/config.toml", b'theme = "paths"\n[editor]\ntrue-color = true\n')
        self.file("config/helix/themes/paths.toml", b"""
inherits = "default"
"ui.text.directory" = "#123456"
"ui.text.symlink" = "#456789"
""")
        self.file("sample.txt", b"sample\n")
        self.file("path folder/file.txt", b"")
        (self.root / "pathlink").symlink_to("path folder")
        self.start("sample.txt")
        self.send(b":open path")
        visible = self.prompt_frame(b":open path")
        self.assertIn(b"38;2;18;52;86", self.packet)
        self.assertIn(b"38;2;69;103;137", self.packet)
        self.assertIn("'path folder/'", visible)
        # Equally scored prefixes follow read_dir. The link still points
        # at a directory and can be completed further in :open.
        first = next(p for p in os.listdir(self.root) if p.startswith("path"))
        first = "'path folder/'" if first == "path folder" else "pathlink/"
        self.send(b"\t")
        terminal.Terminal.expect(self, b":open " + first.encode())
        self.send(b"\x1b[27u:cd path")
        terminal.Terminal.expect(self, b":cd path")
        visible = "\n".join("".join(row) for row in self.frames.rows.values())
        self.assertIn("'path folder'", visible)
        self.assertIn("pathlink", visible)
        self.assertNotIn("pathlink/", visible)
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_command_path_quotes(self):
        self.file("sample.txt", b"sample\n")
        self.file("unique/.hidden", b"hidden file\n")
        self.file("unique/entry one.txt", b"regular file\n")
        self.start("sample.txt")
        self.send(b":open unique/")
        visible = self.prompt_frame(b":open unique/")
        self.assertIn("'unique/entry one.txt'", visible)
        # A quoted match replaces the whole argument, whereas the next
        # match replaces just the basename of the original line.
        self.send(b"\t")
        self.prompt_frame(b":open unique/.hidden")
        self.send(b"\t")
        self.prompt_frame(b":open 'unique/entry one.txt'")
        self.send(b"\x1b[Z")
        self.prompt_frame(b":open unique/.hidden")
        self.send(b"\r")
        terminal.Terminal.expect(self, b"hidden file")
        self.send(b":qa!\r")
        self.finish()

    def test_command_path_refresh(self):
        self.file("sample.txt", b"sample\n")
        self.file("files/.helix/ignore", b"local.txt\n")
        self.file("config/helix/ignore", b"local.txt\n")
        self.file("files/.ignore", b"library.txt\n")
        self.file("files/library.txt", b"ignored\n")
        target = self.file("files/local.txt", b"visible\n")
        link = target.with_name("link")
        link.symlink_to(".")
        self.start("sample.txt")
        self.send(b":open files/l")
        visible = self.prompt_frame(b":open files/l")
        self.assertIn("local.txt", visible)
        self.assertIn("link/", visible)
        self.assertNotIn("library.txt", visible)
        link.unlink()
        link.symlink_to("local.txt")
        added = self.file("files/live.txt", b"new file\n")
        self.send(b"i")
        visible = self.prompt_frame(b":open files/li")
        self.assertIn("link", visible)
        self.assertNotIn("link/", visible)
        self.assertIn("live.txt", visible)
        self.assertNotIn("library.txt", visible)
        added.unlink()
        link.unlink()
        self.send(b"\x7f")
        visible = self.prompt_frame(b":open files/l")
        self.assertNotIn("live.txt", visible)
        self.assertNotIn("link/", visible)
        self.assertIn("local.txt", visible)
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_command_home_paths(self):
        self.file("sample.txt", b"sample\n")
        self.file("actual/nested.txt", b"nested\n")
        self.file("demo.old", b"old\n")
        home = self.root / "demo"
        home.symlink_to("actual")
        sibling = self.root / "demo-copy"
        sibling.mkdir()
        self.env["HOME"] = str(home)
        self.start("sample.txt")
        self.send(b":open ~")
        visible = self.prompt_frame(b":open ~")
        self.assertIn(str(home) + "/", visible)
        self.assertIn(str(sibling) + "/", visible)
        self.assertIn(str(home) + ".old", visible)
        self.send(b"/")
        visible = self.prompt_frame(b":open ~/")
        self.assertIn("nested.txt", visible)
        self.assertNotIn(str(home) + ".old", visible)
        self.send(b"\x1b[27u:cd ~")
        visible = self.prompt_frame(b":cd ~")
        self.assertIn(str(sibling), visible)
        self.assertNotIn(str(sibling) + "/", visible)
        self.assertNotIn(str(home) + ".old", visible)
        self.send(b"\x1b[27u:q!\r")
        self.finish()

    def test_adaptive_theme_and_keyboard_flags(self):
        self.file("config/helix/config.toml", b'theme = {dark="dark", light="light"}\n')
        p = self.file("edited.txt", b"before\n")
        self.start(p.name)
        self.assertIn(b"\x1b[?996n", self.packet)
        self.assertIn(b"\x1b[?u", self.packet)
        self.assertNotIn(b"\x1b[>5u", self.packet)
        self.assertNotIn(b"48;2;18;52;86", self.packet)
        self.send(b"\x1bP1$r0;48:2::59:34:76;58:2::59:34:76m\x1b\\"
                  b"\x1b]11;rgb:0/1/aA23\x07\x1b[?997;2n\x1b[?0u\x1b[?2026;2$y")
        self.expect(b"\x1b[?2026l")
        self.assertIn(b"\x1b[>5u\x1b[?u", self.packet)
        self.assertIn(b"\x1b[?2031h", self.packet)
        self.assertIn(b"\x1b]11;#fedcba\x1b\\", self.packet)
        self.assertIn(b"48;2;254;220;186", self.packet)
        self.send(b"\x1b[?5u:theme\r")
        self.expect(b"light")
        self.send(b"\x1b[?997;1n")
        self.expect(b"\x1b]11;#123456\x1b\\")
        # Like Helix, the command trusts only the environment and the settings.
        self.send(b":theme light\r")
        self.expect(b"theme requires true color support")
        self.send(b":set true-color true\r:theme light\r")
        self.expect(b"\x1b]11;#fedcba\x1b\\")
        self.send(b"\x1b[?997;1niX\x1b[27u:wq\r")
        self.finish()
        self.assertNotIn(b"\x1b]11;#123456\x1b\\", self.packet)
        self.assertIn(b"\x1b]11;rgb:0/1/aA23\x1b\\", self.packet)
        self.assertIn(b"\x1b[?2031l", self.packet)
        self.assertIn(b"\x1b[<u", self.packet)
        self.assertEqual(p.read_bytes(), b"Xbefore\n")

    def test_chosen_theme_gives_way_to_preference(self):
        self.env["COLORTERM"] = "truecolor"
        self.file("config/helix/config.toml", b'theme = {dark="dark", light="light"}\n')
        for name, color in (("red", b"#aa0000"), ("blue", b"#0000bb")):
            self.file(f"config/helix/themes/{name}.toml", b'inherits = "dark"\n"ui.background" = { bg = "%s" }\n' % color)
        self.start()
        background = lambda color: b"\x1b]11;#" + color + b"\x1b\\"
        self.send(b"\x1bP1$r0;48:2::59:34:76;58:2::59:34:76m\x1b\\\x1b]11;rgb:0/1/aA23\x07\x1b[?997;2n\x1b[?2026;2$y")
        self.expect(background(b"fedcba"))
        for keys, color in (
                (b":theme red", b"aa0000"), (b"\x1b[27u", b"fedcba"), (b":theme red\r", b"aa0000"),
                # A preference that stays the same changes nothing.
                (b"\x1b[?997;2n:theme blue\r", b"0000bb"), (b"\x1b[?997;1n", b"123456"),
                (b":theme red", b"aa0000"), (b"\x1b[?997;2n", b"fedcba"), (b"\x1b[27u:theme blue\r", b"0000bb")):
            self.send(keys)
            self.expect(background(color))
        self.send(b":q!\r")
        self.finish()

    def test_forced_colors_and_disabled_keyboard(self):
        self.env["TMUX"] = "test"
        self.file("config/helix/config.toml", b"""
[theme]
dark = "dark"
light = "light"
fallback = "light"

[editor]
true-color = true
undercurl = true
kitty-keyboard-protocol = "disabled"
""")
        self.start()
        self.assertNotIn(b"\x1b]11;", self.packet)
        self.assertNotIn(b"\x1b[?u", self.packet)
        self.assertIn(b"48;2;254;220;186", self.packet)
        self.send(b"\x1b[?0u\x1b[?997;1n")
        self.expect(b"48;2;18;52;86")
        self.assertNotIn(b"\x1b[>5u", self.packet)
        self.send(b":q!\r")
        self.finish()
        self.assertNotIn(b"\x1b[<u", self.packet)

    def test_explicit_keyboard_then_auto(self):
        self.file("config/helix/config.toml", b"""
[editor]
mouse = false
kitty-keyboard-protocol = "enabled"
""")
        self.start()
        self.assertNotIn(b"\x1b[?1000h", self.packet)
        self.assertNotIn(b"\x1b[?u", self.packet)
        self.assertIn(b"\x1b[>5u", self.packet)
        # Switching back to auto first pops the forced flags, then probes
        # the raw keyboard and verifies the requested flags once more.
        self.send(b":set kitty-keyboard-protocol auto\r")
        self.expect(b"\x1b[<u\x1b[?u")
        self.send(b"\x1b[?0u")
        self.expect(b"\x1b[>5u\x1b[?u")
        self.send(b"\x1b[?5u:q!\r")
        self.finish()
        self.assertIn(b"\x1b[<u", self.packet)
        self.assertNotIn(b"\x1b[?1000l", self.packet)

    def test_device_attributes_complete_probes(self):
        self.synchronized = False
        self.env["COLORTERM"] = "truecolor"
        self.file("config/helix/config.toml", b'theme = "dark"\n')
        path = self.file("sample.txt", b"\n")
        self.start(path.name)
        # All of this can arrive in a single read.
        self.expect(b"NOR")
        self.assertIn(b"\x1b[?1003h\x1b[?1015h", self.packet)
        started = self.packet
        # Primary device attributes without synchronization or OSC 11.
        self.send(b"\x1b[?1;2ci")
        self.expect(b"INS")
        self.assertNotIn(b"\x1b[?2026h", self.packet)
        self.assertIn(b"\x1b]11;#123456\x1b\\", started + self.packet)
        # Motion without a button leaves the pending 'g' binding intact.
        self.send(b"text\x1b[27ug\x1b[<35;11;2MhrX:wq\r")
        self.finish()
        self.assertEqual(path.read_bytes(), b"Xext\n")
        self.assertIn(b"\x1b]111\x1b\\", self.packet)
        self.assertIn(b"\x1b[?1003l\x1b[?1015l", self.packet)

    def test_silent_terminal(self):
        self.synchronized = False
        self.env["COLORTERM"] = "truecolor"
        self.file("config/helix/config.toml", b'theme = "dark"\n')
        self.start()
        self.expect(b"\x1b]11;#123456\x1b\\")
        self.send(b"i")
        self.expect(b"INS")
        self.assertNotIn(b"\x1b[?2026h", self.packet)
        self.send(b"\x1b[27u:q!\r")
        self.finish()
        self.assertIn(b"\x1b]111\x1b\\", self.packet)

    def test_environment_and_partial_kitty_support(self):
        self.env["COLORTERM"] = "truecolor"
        self.file("config/helix/config.toml", b'theme = "dark"\n')
        self.start()
        self.assertIn(b"48;2;18;52;86", self.packet)
        self.send(b"\x1b[?0u")
        self.expect(b"\x1b[>5u\x1b[?u")
        self.send(b"\x1b[?1u")
        self.expect(b"\x1b[<u")
        self.send(b":q!\r")
        self.finish()
        self.assertNotIn(b"\x1b[<u", self.packet)


if __name__ == "__main__":
    unittest.main()
