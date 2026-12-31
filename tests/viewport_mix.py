"""Random motions, edits and splits for windows.py that compare the scroll
position as well as the text and selections.

The state has the first visible line, the visual rows hidden above it in a
wrapped line and the first visible column. A soft-wrap.max-wrap below two
is left out. With it the fork's formatter stops at the first wide character
that crosses the right edge.
"""
import random

WORDS = ["foo", "bar", "word", "x", "é", "私は", "long_identifier_name", "a,b", "(b)", "👩‍💻", "\t", "  ", "-",
         "0123456789" * 3]
KEYS = """
    <C-d> <C-u> <C-f> <C-b> <C-e> <C-y> zt zb zz zc zm zk zj 5zj 7zk 20zj <pageup> <pagedown> Z<C-f><esc>
    gt gc gb 5gt 7gb j k 10j 10k 50j 60k 130j w b 5w gl gh gs gg ge 90gg 200gg 40gg 3G l h 120l 100h
    gj gk 30gj 30gk oX<esc> OX<esc> iab<ret><esc> A<space>tail<esc> dd xd x % ; , C 5C <A-C> yp P u U 3u J
    <gt> <lt> i<ret><ret><ret><esc> i<C-w><esc> n N *n /foo<ret> ?bar<ret> /xxx<ret> %sword<ret> ( ) 5)
    <C-o> <C-i> <C-s> mm miw map ]p [p 5]p ]<space> [<space> <C-w>v <C-w>s <C-w>w <C-w>o <C-w>H <C-w>K
    <C-w>t <C-w>h <C-w>j v v10j v<C-d> v<C-f> <esc> i<down><down><esc> i<pagedown><esc> i<pageup><esc>
    i<end><esc> A<up><esc> a<home><esc>
""".split()
OPTIONS = """
    scrolloff 0|scrolloff 1|scrolloff 12|scrolloff 100|soft-wrap.enable true|soft-wrap.enable true
    soft-wrap.enable false|soft-wrap.wrap-at-text-width true|soft-wrap.max-wrap 2|soft-wrap.max-indent-retain 4
    soft-wrap.wrap-indicator ""|soft-wrap.wrap-indicator >>>>|text-width 30|text-width 70|gutters []
    gutters ["spacer"]|gutters ["line-numbers"]|line-number relative|bufferline always
""".strip().replace("\n    ", "|").split("|")
COMMANDS = """
    goto 100|goto 1|150|reflow 40|sort|vsplit|hsplit|new|buffer-previous|indent-style 8|earlier 3|later 2
    yank-join|pipe cat|line-ending crlf
""".strip().replace("\n    ", "|").split("|")
# Pinned here because random sequences reach them only in some documents.
SEQUENCES = [
    # The top row of a wrapped line follows its text through edits.
    ":set soft-wrap.enable true<ret>v<C-f>:line-ending crlf<ret>5]p",
    ":set soft-wrap.enable true<ret>:set gutters []<ret>v<C-d>5gt",
    # A jump out of view centers its line, a digit of :goto only scrolls.
    "ge<C-s>gg<C-o>", "120l<C-s>gg<C-o><C-i>", "gc:200<ret>", "ge:15<esc>", ":goto 90<ret>k",
    # Every pane follows its cursor after a new option or layout.
    "50j:hsplit<ret>:set scrolloff 12<ret><C-w>q", "50j<C-w>s<C-w>v<C-w>s<C-w>q<C-w>w", "gc<C-w>s<C-w>s<C-w>q<C-w>q",
    # The view follows each preview of a regex.
    "gl%sword<ret>", "120l/long<ret>", "ge?foo<ret><C-o>", "%sxxx<esc>",
]


def line(rng):
    kind = rng.random()
    if kind < 0.12:
        return ""
    if kind < 0.7:
        return rng.choice(["", "    ", "\t"]) + " ".join(rng.choices(WORDS, k=rng.randint(1, 8)))
    if kind < 0.9:
        return " ".join(rng.choices(WORDS, k=rng.randint(20, 60)))
    return "x" * rng.randint(100, 700)


def document(rng):
    lines = [line(rng) for _ in range(rng.choice([5, 60, 160, 160, 320]))]
    return rng.choice(["\n", "\n", "\r\n"]).join(lines) + "\n"


def case(text, keys):
    return dict(input=text, ranges=[[0, 0]], primary=0, keys=keys.replace(" ", "<space>"), scroll=True, commands=True)


def option(rng):
    return ":set " + rng.choice(OPTIONS).replace(">", "<gt>") + "<ret>"


def viewport_mix(count=1500, seed=70419):
    rng = random.Random(seed)
    for keys in SEQUENCES:
        for _ in range(4):
            yield case(document(rng), keys)
    for _ in range(count):
        keys = "".join(option(rng) for _ in range(rng.randint(0, 3)))
        for _ in range(rng.randint(1, 8)):
            kind = rng.random()
            if kind < 0.04:
                keys += option(rng)
            elif kind < 0.12:
                keys += ":" + rng.choice(COMMANDS) + "<ret>"
            else:
                keys += rng.choice(KEYS)
        yield case(document(rng), keys)
