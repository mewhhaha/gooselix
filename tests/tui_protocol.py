"""Simulate terminal capability reports without relying on the host TTY."""
import time
import unittest

from cli import Sandbox
import terminal


class Protocol(Sandbox):
    # Share the real terminal harness without rerunning its editing tests.
    resize = terminal.Terminal.resize
    start = terminal.Terminal.start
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
        self.send(b":theme light\r")
        self.expect(b"\x1b]11;#fedcba\x1b\\")
        self.send(b"\x1b[?997;1niX\x1b[27u:wq\r")
        self.finish()
        self.assertNotIn(b"\x1b]11;#123456\x1b\\", self.packet)
        self.assertIn(b"\x1b]11;rgb:0/1/aA23\x1b\\", self.packet)
        self.assertIn(b"\x1b[?2031l", self.packet)
        self.assertIn(b"\x1b[<u", self.packet)
        self.assertEqual(p.read_bytes(), b"Xbefore\n")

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
        self.assertIn(b"48;2;254;220;186", self.packet)
        self.send(b"\x1b[?0u\x1b[?997;1n")
        self.expect(b"48;2;18;52;86")
        self.assertNotIn(b"\x1b[>5u", self.packet)
        self.send(b":q!\r")
        self.finish()
        self.assertNotIn(b"\x1b[<u", self.packet)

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
