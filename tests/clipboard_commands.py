"""Clipboard providers for windows.py, backed by shell scripts that store text in the working directory."""
from pathlib import Path
import random

PROGRAMS = {
    "store": """
        # store NAME ACTION
        case $2 in
          in) cat > "clip-$1" ;;
          out) cat "clip-$1" ;;
          # A program that adds a newline, one that fails and one that prints malformed UTF-8.
          line) cat "clip-$1"; echo ;;
          fail) cat > /dev/null; : > "clip-$1"; exit 3 ;;
          bad) printf 'a\\377b' ;;
        esac""",
    "xclip": """
        case $* in
          "-i -selection clipboard") exec store board in ;;
          "-o -selection clipboard") exec store board out ;;
          -i) exec store primary in ;;
          -o) exec store primary out ;;
        esac""",
    "xsel": """
        case $* in
          "-i -b") exec store board fail ;;
          "-o -b") exec store board out ;;
          -i) exec store primary in ;;
          -o) exec store primary out ;;
        esac""",
    "wl-copy": """
        case $* in
          "--type text/plain") exec store board in ;;
          "-p --type text/plain") exec store primary in ;;
        esac""",
    "wl-paste": """
        case $* in
          "--no-newline") exec store board line ;;
          "-p --no-newline") exec store primary out ;;
        esac""",
    "tmux": """
        case $* in
          "load-buffer -w -") exec store board in ;;
          "save-buffer -") exec store board out ;;
        esac""",
    "termux-clipboard-set": "exec store board in",
    "termux-clipboard-get": "exec store board fail",
    "pbcopy": "exec store board in",
    "pbpaste": "exec store board bad",
}
# win32yank.exe is missing, so starting it reports an operating system error.
PROVIDERS = ["x-clip", "x-sel", "wayland", "tmux", "termux", "win32-yank", "pasteboard", "none", "termcode"]
KEYS = """
    "+y "*y "+p "*p "+P "*P "+R "*R "+d "*d "+c <esc> w v x ; , <A-s> s\\w<ret> u jj J C
    <space>y <space>Y <space>p <space>P <space>R "+/w<ret> "*/o<ret> ,"+* ,"** "+n "+Q<esc>Q "+Qx<esc>"+Q "+q
    i<C-r>+<esc> i<C-r>*<esc> "+s<ret> "+K<ret> "+/<ret>
""".split()
COMMANDS = """
    clipboard-yank|clipboard-yank-join -|primary-clipboard-yank|primary-clipboard-yank-join|clipboard-paste-after
    clipboard-paste-before|clipboard-paste-replace|primary-clipboard-paste-after|primary-clipboard-paste-before
    primary-clipboard-paste-replace|clear-register +|clear-register *|clear-register|set-register + zz
    set-register * zz|echo %reg{+}|echo %reg{*}|show-clipboard-provider|yank-join
""".strip().replace("\n    ", "|").split("|")


def install(folder):
    """Write the programs and return the directory for PATH."""
    folder = Path(folder) / "clipboard"
    folder.mkdir()
    for name, body in PROGRAMS.items():
        (folder / name).write_text("#!/bin/sh\n" + body.strip() + "\n")
        (folder / name).chmod(0o755)
    return str(folder)


def clipboard_commands(count=500, seed=52117):
    rng = random.Random(seed)
    steps = KEYS + [":" + name.replace(" ", "<space>") + "<ret>" for name in COMMANDS]
    text = "hé llo\nwörld x\n\nab ab"
    starts = [[[0, 1]], [[3, 5]], [[4, 9]], [[12, 3]], [[0, 1], [3, 5], [11, 12]]]

    def case(provider, keys, ranges):
        # Every session starts with both clipboards empty.
        setup = f":set clipboard-provider {provider}<ret>:clear-register<ret>".replace(" ", "<space>")
        return dict(input=text, ranges=ranges, primary=0, keys=setup + keys)

    for provider in PROVIDERS:
        for step in steps:
            yield case(provider, '"+y' + step, [[3, 5]])
    for _ in range(count):
        yield case(rng.choice(PROVIDERS), "".join(rng.choices(steps, k=rng.randint(2, 7))), rng.choice(starts))
