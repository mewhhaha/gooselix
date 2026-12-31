"""Key trie integration, cancelled insert chords and repeat commands."""
import json


def keymaps():
    def case(mapping, keys, text="abcdef ghi\nfoo bar\n"):
        return dict(input=text, primary=0, ranges=[[0, 1]], keys=keys, keymap=mapping)

    # The repeat command remembers just the action entering Insert mode.
    for sequence in [
        ["move_char_right", "insert_mode"], ["move_char_right", "append_mode"],
        ["move_char_right", "insert_mode", "move_char_right"],
        ["insert_mode", "normal_mode", "append_mode"], ["insert_mode", "insert_newline"],
        ["select_all", "change_selection"], ["move_next_word_start", "change_selection"],
        ["insert_mode", "normal_mode"], ["open_below", "move_char_left"],
        "insert_mode", "append_mode", "change_selection", "insert_at_line_start",
        "insert_at_line_end", "open_above", "open_below",
    ]:
        for first in ["Q", "gQ", "<space>Q"]:
            table = {"Q": "normal", "gQ": "normal.g", "<space>Q": "normal.space"}[first]
            mapping = f"[keys.{table}]\nQ = {json.dumps(sequence)}\n"
            for body in ["X<esc>", "aé<backspace>Z<esc>", "<esc>"]:
                for tail in ["j.", "j2.", "j.u", "j2.uU", "jv.", "hv.", "j3.u", "j.j."]:
                    yield case(mapping, first + body + tail)

    for mapping, start, end in [
        ('j = { k = "normal_mode" }', "j", "k"),
        ('j = { k = { l = "normal_mode" } }', "jk", "l"),
        ('"é" = { "ß" = "normal_mode" }', "é", "ß"),
        ('"C-g" = { g = "normal_mode" }', "<C-g>", "g"),
        ('space = { x = "normal_mode" }', "<space>", "x"),
    ]:
        for key in ["<esc>", "<esc><esc>", end, "<backspace>", "<ret>", "<left>", "<right>",
                    "<home>", "<end>", "<del>", "x", "<tab>", "ab", "<C-h>", "<C-w>", "<C-n>", "<up>"]:
            for before in ["i", "iX", "A", "oY"]:
                for tail in ["", "<esc>", "<esc>j.", "<esc>j2.u", "<esc>j.uU"]:
                    yield case("[keys.insert]\n" + mapping + "\n", before + start + key + tail)

    for key in ["v.", "v2.", "v.h", "v.2j", "v.j.", "iX<esc>v.", "i<esc>v."]:
        yield case("", key)

    # A user table merges with a default node and keeps its stickiness.
    # A pending subkey and the sticky parent are cancelled independently.
    for mode in ["normal", "select"]:
        for mapping in [
            'Z = { a = "move_char_right", b = "move_char_left" }',
            'Z = { a = { b = "move_char_right" }, b = "move_char_left" }',
            'Z = { a = "extend_char_right", b = "move_char_left" }',
            'Z = { a = "select_mode", b = "move_char_right" }',
            'Z = { a = "normal_mode", b = "move_char_right" }',
        ]:
            for keys in ["Zaaa", "Zaa<esc>l", "Zbb", "Zab", "Zab.a", "Zaa2b", "Za<esc>b",
                         "Za<esc><esc>b", "Z<esc>b", "2Za", "Z2a", "Z2ab", "Zi", "Zvj", "Zb<esc>h",
                         "iX<esc>Z.", "iX<esc>Z.a", "Zzab<esc>", "Zz<esc>l", "Z<esc>j"]:
                yield case(f"[keys.{mode}]\n{mapping}\n", ("v" if mode == "select" else "") + keys)

    for mapping in [
        'j = []', 'j = ["no_op"]', 'j = ["move_char_right", "insert_mode"]',
        'j = ["normal_mode", "append_mode"]', 'j = ["normal_mode", "insert_mode"]',
        'j = ["insert_newline", "normal_mode"]', 'j = ["insert_newline"]',
        'j = "normal_mode"', 'j = { k = [] }', 'j = { k = ["insert_newline"] }',
        'j = { k = ["normal_mode", "insert_mode"] }',
    ]:
        for keys in ["ij", "ijx", "ij<esc>.", "ijk<esc>.", "iXjY<esc>", "iXjY<esc>j.",
                     "iXjY<esc>j2.", "iXjkY<esc>.", "iXjkY<esc>j.u"]:
            yield case(f"[keys.insert]\n{mapping}\n", keys)


def selection_modes(seed=258087, count=12000):
    """Exercise directed selections, including a point directly after the last grapheme."""
    from random import Random
    from unicode_editing import state

    rng = Random(seed)
    mappings = """[keys.normal]
Q = "rotate_selections_first"
Z = "rotate_selections_last"
[keys.insert]
Q = "exit_select_mode"
Z = "select_mode"
[keys.select]
Q = "exit_select_mode"
Z = "select_mode"
"""
    commands = ["v", "v<esc>", "vQ", "vZZQ)", "vZ<esc>", "v<esc>v<esc>", "<A-;>v",
                "<A-:>v<esc>", "(", ")", "9999(", "9999)", "Q", "Z", "Q)", "Z(",
                "<A-,>", "<A-,>v", "<A-;><A-;>", "<A-;><A-:>", ")v<esc>(", "v)<esc>"]
    for i in range(count):
        spec = state(rng)
        end = len(spec["input"].encode())
        if i % 2:
            spec["ranges"].append([end, end])
            if i % 4 == 1:
                spec["primary"] = len(spec["ranges"]) - 1
        keys = rng.choice(commands) + rng.choice(["", "", "h", "l", "j", "k", ";", ",", "v<esc>"])
        yield dict(spec, keymap=mappings, keys=keys)

    for text in ["", "a", "ab\n", "a\r\n", "ä", "🏳️‍🌈\n", "a👩🏿‍💻"]:
        end = len(text.encode())
        for ranges in ([[0, 0]], [[end, end]], [[end, 0], [end, end]]):
            for primary in range(len(ranges)):
                for keys in ["v", "v<esc>", "vQ", "vZ<esc>", "iQ", "aQ", "iZ", "aZ",
                             "iQx<esc>", "iZ<esc>", "aQx<esc>", "aZ<esc>"]:
                    yield dict(input=text, ranges=ranges, primary=primary, keys=keys, keymap=mappings)


def switch_modes():
    commands = ["goto_next_buffer", "goto_previous_buffer", "goto_last_accessed_file",
                "goto_last_modified_file", "hsplit", "vsplit", "hsplit_new", "vsplit_new",
                "rotate_view", "rotate_view_reverse", "jump_view_down", "jump_view_up",
                "jump_view_left", "jump_view_right", "jump_backward", "jump_forward"]
    for cmd in commands:
        keymap = "".join(f'[keys.{mode}]\nQ = "{cmd}"\n' for mode in ("normal", "select", "insert"))
        for text, ranges, primary in [
            ("x", [[0, 1]], 0),
            ("αβç e\u0301\n日!🐣\n", [[0, 0], [10, 10]], 1),
            ("(abc def)\nfoo bar 12\n", [[4, 2], [16, 12], [21, 21]], 1),
            ("   first\r\n second\r\ns3\r\n", [[3, 8], [17, 11]], 0),
        ]:
            for prefix in ["", "<C-w>v", "<C-w>s", ":new<ret>iabc<esc>", "ge<C-o>"]:
                for before in ["v", "i", "a", "aZ", "iX", "o", "i<ret>", "a<ret>"]:
                    for after in ["", "<esc>gn", "<esc><C-w>w", "<esc>u", "<esc><C-o>"]:
                        keys = prefix + before + "Q" + after
                        yield dict(input=text, ranges=ranges, primary=primary, keys=keys, keymap=keymap)


def last_edits():
    keymap = '[keys.insert]\nQ = "goto_last_modification"\n'
    texts = [
        ("", [[0, 0]], 0),
        ("x", [[0, 1]], 0),
        ("αβç e\u0301\n日!🐣\n", [[0, 0], [10, 10]], 1),
        ("(abc def)\nfoo bar 12\n", [[2, 4], [12, 16]], 0),
        ("(abc def)\nfoo bar 12\n", [[4, 2], [16, 12], [21, 21]], 1),
        ("   first\r\n second\r\ns3\r\n", [[3, 8], [17, 11]], 0),
        ("a\nb\nc", [[0, 1], [1, 2], [2, 3], [3, 4], [4, 5]], 2),
        ("foo_bar + 9999\n\t <abc>!\n", [[0, 7], [14, 10], [17, 22]], 1),
    ]
    inserts = ["X", "é日🙂", "X<left>Y", "X<right>Y", "x<up>y", "x<down>y", "x<home>y",
               "日<end>é", "x<left><left>Z", "x<ret>y", "x<backspace>Y", "x<del>", "(x)",
               "a<C-s>z", "x<tab>y", "x<ret>z<up>y", "<del><right>x", "<backspace>x",
               "x<left><ret>", "λ<left>字<end>X"]
    simple = ["", "d", "cX<esc>", "yp", "rX", "<gt>", "J", "<C-a>", "R", "yR", "~",
              "iX<esc>u", "iX<esc>uU", "a<esc>", "iX<esc>.u", "iZ<esc>uix<esc><A-u>"]
    for text, ranges, primary in texts:
        spec = dict(input=text, ranges=ranges, primary=primary, keymap=keymap)
        edits = simple + [cmd + body + "<esc>" for cmd in ("i", "a", "A", "I", "o", "O", "c") for body in inserts]
        for edit in edits:
            for tail in ["g.", "vg.", "ggg.", "geg.", "g.<C-o>", "g.uU"]:
                yield dict(spec, keys=edit+tail)
        for previous in ["", "iλ<esc>", "a😃<esc>gg", "geiAZ<esc>gg", "cw<esc>", "iél<esc>u"]:
            for body in ["", "X", "X<left>", "私", "λ<right>🙂", "<ret>"]:
                for cmd in ["i", "a", "o", "c"]:
                    for tail in ["Q", "Q<esc>g.", "Qx<esc>u"]:
                        yield dict(spec, keys=previous+cmd+body+tail)
