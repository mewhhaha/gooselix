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


MAPPED_TEXTS = [
    ("", [[0, 0]], 0),
    ("x", [[0, 1]], 0),
    ("αβç e\u0301\n日!🐣\n", [[0, 0], [10, 10]], 1),
    ("(abc def)\nfoo bar 12\n", [[2, 4], [12, 16]], 0),
    ("(abc def)\nfoo bar 12\n", [[4, 2], [16, 12], [21, 21]], 1),
    ("   first\r\n second\r\ns3\r\n", [[3, 8], [17, 11]], 0),
    ("a\nb\nc", [[0, 1], [1, 2], [2, 3], [3, 4], [4, 5]], 2),
    ("foo_bar + 9999\n\t <abc>!\n", [[0, 7], [14, 10], [17, 22]], 1),
]


def mapped_modes():
    # Keep manual signature help in the terminal suite. Its handler
    # publishes the result asynchronously after the original key event.
    commands = """
    no_op move_char_left move_char_right move_line_up move_line_down move_visual_line_up
    move_visual_line_down extend_char_left extend_char_right extend_line_up extend_line_down
    extend_visual_line_up extend_visual_line_down copy_selection_on_next_line
    copy_selection_on_prev_line move_next_word_start move_prev_word_start move_next_word_end
    move_prev_word_end move_next_long_word_start move_prev_long_word_start
    move_next_long_word_end move_prev_long_word_end move_next_sub_word_start
    move_prev_sub_word_start move_next_sub_word_end move_prev_sub_word_end
    extend_next_word_start extend_prev_word_start extend_next_word_end extend_prev_word_end
    extend_next_long_word_start extend_prev_long_word_start extend_next_long_word_end
    extend_prev_long_word_end extend_next_sub_word_start extend_prev_sub_word_start
    extend_next_sub_word_end extend_prev_sub_word_end find_till_char find_next_char
    extend_till_char extend_next_char till_prev_char find_prev_char extend_till_prev_char
    extend_prev_char repeat_last_motion replace switch_case switch_to_uppercase
    switch_to_lowercase page_up page_down half_page_up half_page_down page_cursor_up
    page_cursor_down page_cursor_half_up page_cursor_half_down select_all select_regex
    split_selection split_selection_on_newline merge_selections merge_consecutive_selections
    search rsearch search_next search_prev extend_search_next extend_search_prev
    search_selection search_selection_detect_word_boundaries make_search_word_bounded
    extend_line extend_line_below extend_line_above select_line_above select_line_below
    extend_to_line_bounds shrink_to_line_bounds delete_selection delete_selection_noyank
    change_selection change_selection_noyank collapse_selection flip_selections
    ensure_selections_forward insert_mode append_mode insert_at_line_start insert_at_line_end
    open_below open_above normal_mode select_mode exit_select_mode add_newline_above
    add_newline_below goto_file_start goto_file_end extend_to_file_start extend_to_file_end
    goto_window_top goto_window_center goto_window_bottom goto_last_accessed_file
    goto_last_modified_file goto_last_modification goto_line goto_last_line
    extend_to_last_line goto_line_start goto_line_end goto_column extend_to_column
    goto_next_buffer goto_previous_buffer goto_line_end_newline goto_first_nonwhitespace
    trim_selections extend_to_line_start extend_to_first_nonwhitespace
    extend_to_line_end_newline smart_tab insert_tab insert_newline insert_char_interactive
    append_char_interactive delete_char_backward delete_char_forward delete_word_backward
    delete_word_forward kill_to_line_start kill_to_line_end undo redo earlier later
    commit_undo_checkpoint yank yank_joined replace_with_yanked paste_after paste_before
    indent unindent format_selections join_selections join_selections_space keep_selections
    remove_selections align_selections keep_primary_selection remove_primary_selection
    toggle_comments toggle_line_comments toggle_block_comments rotate_selections_forward
    rotate_selections_backward rotate_selection_contents_forward
    rotate_selection_contents_backward reverse_selection_contents jump_forward jump_backward
    save_selection align_view_middle align_view_top align_view_center align_view_bottom
    scroll_up scroll_down match_brackets surround_add surround_replace surround_delete
    select_textobject_around select_textobject_inner goto_next_paragraph goto_prev_paragraph
    increment decrement goto_next_tabstop goto_prev_tabstop rotate_selections_first
    rotate_selections_last
    """.split()
    for cmd in commands:
        keymap = "".join(f'[keys.{mode}]\nQ = "{cmd}"\n' for mode in ("normal", "select", "insert"))
        suffix = ""
        if cmd.startswith(("find_", "extend_till_", "extend_next_char", "extend_prev_char",
                           "till_prev_", "replace", "insert_char_", "append_char_", "surround_")):
            suffix = "X"
        if cmd.startswith("select_textobject"):
            suffix = "w"
        if cmd in ("search", "rsearch", "select_regex", "split_selection", "keep_selections", "remove_selections"):
            suffix = "a<ret>"
        for text, ranges, primary in MAPPED_TEXTS:
            # The Rust status message for a multi-range search prints
            # alternatives in random order. The differential suite retries
            # those cases with fresh hash sets.
            if cmd.startswith("search_selection") and len(ranges) > 1:
                continue
            for start in ["", "3", "v", "v2", "i", "a", "iZ", "iZ<esc>"]:
                yield dict(input=text, ranges=ranges, primary=primary, keys=start + "Q" + suffix, keymap=keymap)


def last_edits():
    keymap = '[keys.insert]\nQ = "goto_last_modification"\n'
    inserts = ["X", "é日🙂", "X<left>Y", "X<right>Y", "x<up>y", "x<down>y", "x<home>y",
               "日<end>é", "x<left><left>Z", "x<ret>y", "x<backspace>Y", "x<del>", "(x)",
               "a<C-s>z", "x<tab>y", "x<ret>z<up>y", "<del><right>x", "<backspace>x",
               "x<left><ret>", "λ<left>字<end>X"]
    simple = ["", "d", "cX<esc>", "yp", "rX", "<gt>", "J", "<C-a>", "R", "yR", "~",
              "iX<esc>u", "iX<esc>uU", "a<esc>", "iX<esc>.u", "iZ<esc>uix<esc><A-u>"]
    for text, ranges, primary in MAPPED_TEXTS:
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


def chords(seed=5021, count=6000):
    """Random tries in every mode, with chords that fail, nest and contain digits."""
    from random import Random

    rng = Random(seed)
    names = {"a": "a", "b": "b", "c": "c", "j": "j", "i": "i", "<esc>": "esc", "é": "é", "<C-a>": "C-a",
             "<A-b>": "A-b", "<S-tab>": "S-tab", "<ret>": "ret", "2": "2", "Z": "Z", "z": "z"}
    keys = list(names) + ["l", "h", "v", "u", ".", "x"]
    commands = """move_char_right insert_mode normal_mode select_mode append_mode select_all delete_selection
        change_selection undo no_op open_below collapse_selection insert_newline move_next_word_start paste_after
        yank extend_char_right commit_undo_checkpoint find_next_char replace repeat_last_motion select_register
        goto_line keep_primary_selection rotate_selections_first exit_select_mode""".split()
    commands += [":goto 2", ":echo 'a  b' \"c\"", ":insert-output echo hi"]
    macros = ["@il<esc>", "@ab", "@2l", "@v"]

    def action():
        if rng.random() < .25:
            return json.dumps(rng.choices(commands, k=rng.randint(0, 4)))
        return json.dumps(rng.choice(commands + macros))

    def table(depth):
        rows = (f"{json.dumps(names[key], ensure_ascii=False)} = "
                f"{table(depth - 1) if depth and rng.random() < .35 else action()}"
                for key in rng.sample(list(names), rng.randint(1, 5)))
        return "{ " + ", ".join(rows) + " }"

    for i in range(count):
        if i % 20 == 0:
            keymap = "[keys]\n" + "".join(
                f"{mode} = {table(2)}\n" for mode in ("normal", "select", "insert") if rng.random() < .8)
        yield dict(input="one two three\nfour é\n\nabc def\n", primary=0, keymap=keymap,
                   ranges=rng.choice([[[0, 1]], [[4, 7], [14, 18]], [[9, 2]]]),
                   keys="".join(rng.choices(keys, k=rng.randint(1, 9))))


def insert_commands(seed=7213, count=3000):
    """Normal-mode commands bound in Insert mode, with dot and undo after them."""
    from random import Random

    rng = Random(seed)
    commands = """jump_backward jump_forward save_selection goto_word extend_to_word insert_register find_next_char
        replace surround_add select_textobject_inner replace_with_yanked paste_after paste_before delete_selection
        page_cursor_half_down page_cursor_half_up page_down scroll_down goto_window_top goto_window_center align_view_top
        goto_last_line goto_file_start extend_line_below extend_line switch_case increment open_below join_selections
        commit_undo_checkpoint undo move_next_word_end collapse_selection normal_mode""".split()
    letters = dict(zip(commands, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP"))
    labels = [name for name in commands if not any(part in name for part in ("window", "page", "scroll", "align"))]
    windows = [name for name in commands if "word" not in name]
    keymap = "[keys.insert.F5]\n" + "".join(f'{key} = "{name}"\n' for name, key in letters.items())
    typed = """a b x ( " é 1 w <space> <ret> <tab> <backspace> <C-w> <del> <left> <right> <up> <home> <end>""".split()
    outside = """d j w y x gg ge 2l <C-o> <C-i> <C-s> u U v;<esc> ab . 3. j. ge. gg2. uU""".split()
    documents = ["abc def\nghi jk\n\nlm no\npq\n", "a, b,  c\n1, 22, 333\nxx", "".join(f"line {n}\n" for n in range(90))]
    # jump_backward stores a position of the uncommitted text. Leaving Insert
    # mode maps it a second time, and Helix panics if that is past the end.
    beyond = {21, 356, 597, 990, 1398, 1652, 1942, 2264, 2298, 2580, 2658, 2835, 2843, 2950}
    for index in range(count):
        keys = ""
        # The labels of a word jump stay behind in Helix while dot edits the
        # text below them, and can cover a line break in the visible rows.
        chosen = rng.choice([labels, windows])
        for _ in range(rng.randint(1, 3)):
            keys += "".join(rng.choices(outside, k=rng.randint(0, 2))) + rng.choice("iaAoOc")
            for _ in range(rng.randint(1, 6)):
                keys += f"<F5>{letters[rng.choice(chosen)]}" if rng.random() < .4 else rng.choice(typed)
            keys += "<esc>" + "".join(rng.choices(outside, k=rng.randint(0, 2)))
        spec = dict(input=rng.choice(documents), primary=0, keymap=keymap, keys=keys, scroll=True,
                    ranges=rng.choice([[[0, 1]], [[4, 7], [9, 12]], [[6, 2]]]))
        if index not in beyond:
            yield spec
