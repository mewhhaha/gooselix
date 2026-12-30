"""Register, yank and macro scenarios for the Helix comparison in windows.py."""
import random


def register_cases():
    commands = []
    for reg in '"az%@_#.:/1💻+*':
        name = "%%" if reg == "%" else (f"'{reg}'" if reg in '"#' else reg)
        sel = '"' + reg
        for seq in [
            "y", "vy", "d", "c<esc>", "p", "P", "2p", "R", "2R", "vp", "vP", "vR", "vd",
            "QllQ", "q", f"yi<C-r>{reg}<esc>", f"yl{sel}p", f"y{sel}P", f"y{sel}R",
        ]:
            # Only replay empty registers or macros defined by the test.
            if seq == "q" and reg in "%.:+*/#":
                continue
            commands.append(sel + seq)
        set_value = f":set-register {name} X<ret>"
        clear = f":clear-register {name}<ret>"
        commands.extend([
            set_value, clear, set_value + clear, set_value + sel + "p",
            set_value + f":echo %reg{{{reg}}}<ret>", set_value + f"i<C-r>{reg}<esc>",
        ])

    commands.extend([
        "<space>Y", "<space>y", ":yank-join<ret>", ":yank-join ,<ret>", ":yank-join ,<ret>P",
        ":clipboard-yank<ret>", ":clipboard-yank-join<ret>", ":clear-register<ret>",
        ":set-register aa foo<ret>", ":clear-register ab<ret>", ':clear-register ""<ret>',
        "yy", "<space>yp", "QllQ", "QllQq", "QllQ2q", "QllQ:echo %reg{@}<ret>",
        '"aQiwé <lt><gt>-<esc>Q:echo %reg{a}<ret>', '"aQiwé <lt><gt>-<esc>Q2"aq',
        '"aQi-<esc>Q"aq', '"aQ<C-s>Q:echo %reg{a}<ret>', '"aQiq<esc>Q"bQ"aqQ:echo %reg{b}<ret>',
        '"aQdQ"aq', '"aQqQ', '"aQ"aqQ"aq', ':set-register a q<ret>"aq', ":set-register @ q<ret>q",
    ])
    for value in [
        "iZ<lt>esc<gt>", "<lt>invalid<gt>", "<lt>abc", "<gt>", "<lt>F99<gt>",
        "<lt>C-C-s<gt>", "<lt>B-s<gt>", "<lt>A--<gt>",
    ]:
        commands.append(f':set-register a {value}<ret>"aq')

    starts = [
        ("hello world\nfoo bar\n", [[0, 1]], 0),
        ("hello world\nfoo bar\n", [[0, 1], [6, 9]], 0),
        ("hello world\nfoo bar\n", [[0, 1], [6, 9], [17, 13]], 1),
        ("abc\r\n中文\r\nzzz", [[0, 5], [5, 13]], 1),
        ("hi\n", [[3, 3]], 0),
    ]
    for text, ranges, primary in starts:
        for keys in commands:
            yield dict(input=text, primary=primary, ranges=ranges, keys=keys)

    rng = random.Random(8788)
    actions = """
        y p P R 2p 2R d iX<esc> w b e j k l h gg ge x v % ; u U <esc>
        "ay "by "ap "aP "bp "bP "aR "bR "_d "_y "_P "_p "_R ".y ".p "#p "%p
        "+y "+p "*y "*R <space>y <space>Y :yank-join<ret>
    """.split() + [":set-register a ZZ<ret>", ":clear-register a<ret>"]
    for _ in range(2500):
        text, ranges, primary = rng.choice(starts)
        seq = rng.choices(actions, k=rng.randint(2, 10))
        yield dict(input=text, primary=primary, ranges=ranges, keys="".join(seq))
