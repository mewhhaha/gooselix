#!/usr/bin/env python3
"""Exercise structural editing with all grammars built by make test-grammars-all."""

import argparse
import os
from pathlib import Path
import random
import tempfile

from core_editor import EDIT_KEYS, SYNTAX_KEYS, multi_ranges
from grammar_corpus import ROOT, verify_grammars
from windows import check
import differential

EXPECTED = {
    "injections": "fc54b7e1feb22c3d735e87d21d98d6287e89e2a03e8fe9a7e9abb80fcde6a078",
    "delimiters": "586f25e67b81817c2cba8fdab3d37ac68c40f26d61af9f807ea98ef102fa8143",
}

MACROS = ('fn bar(){ let x = vec![f("a", 3), "foo"];\n'
          '    foo!(r#"(a)"#, f((a))); println!("{} - {x:?}", bar(1)); }\n')

INJECTED = [
    ("bash", "f() {\n  foo $(echo 'k' | sed -e 's/o/a/g'); cat <<-SQL\nselect a, $b from t;\nSQL\n}\n"),
    ("markdown", "## Hello, *there*!\n\n```python\ndef f(x):\n    # notes\n    return x + 1\n```\n\n> - a [link](https://a.com)\n> - item\n"),
    ("markdown", '---\nfirst: [a, b]\n---\n\n> ```rust\n> fn f(n: i32) -> i32 {\n>     n\n> }\n> ```\n\n**abc** and _xyz_ `one`\n'),
    ("markdown", '## hi\n\n<div style="color: red;">OK</div>\n\n```js\nlet s = `string ${1+1}`;\n```\n\n```rust\nlet a = "l";\n```\n'),
    ("rust", "/// Add two numbers.\n/// ```rust\n/// let s = foo(`1`);\n/// ```\nfn foo(a: i8) { let x = vec![a, 2, 3]; }\n"),
    ("rust", MACROS),
    ("rust", '#[doc = "one"]\n/// *thing* `B`\nfn f<\'a>(arg:&\'a str) {\n    let x = json!({"a": 1, "b": [2, 3]});\n}\n'),
    ("vue", '<script setup lang="ts">\nconst f = (name:string) => name;\n</script>\n<template>\n  <div>{{ f("🐻") }}</div>\n</template>\n<style scoped>\n.a { color: red }\n</style>\n'),
    ("tsx", 'function View({text}:{text:string}) {\n  return <h1 className={a || "empty"}>Hello, {text}</h1>\n}\n'),
    ("html", '<!doctype html><html>\n<body><h2 class="hi" style="color: red">X</h2>\n<script>\nfunction f(y) { return y && [q, p]; }\n</script></body></html>\n'),
    ("javascript", 'const f = (x, y) => `hello ${x > y ? x : f(x, y)}`;\nconst g = /he(?:ll)?o(.*)/g;\n'),
    ("python", 'def hello(a, b):\n    """first\n    second"""\n    return f"{a} {b+1:.2f}", r"hi"\n'),
    ("c", '#include <stdio.h>\n#define SUM(x,y) ((x) + (y))\n// hey\nint main(){printf("x: %d", SUM(1,2));}\n'),
    ("latex", '\\section{title}\n$\\sqrt{a^2 + b^2} = c$\n\\begin{minted}{python}\ndef foo():\n    pass\n\\end{minted}\n'),
    ("ruby", 'class Thing\n  def ok?(args)\n    puts "hi #{a}" if /abc(d)/ =~ args\n  end\nend\n'),
    ("elixir", 'defmodule Core do\n  def f(a, b) do\n    ~r/foo(.+)bar/i\n    IO.puts("Found #{inspect a}")\n  end\nend\n'),
    ("php", '<html><body>\n<?php echo "hello $there!"; ?>\n<?php function foo($a) { return bar($a, 1); } ?>\n</body></html>\n'),
    ("nix", '{ pkgs, ... }: {\n  script = pkgs.writeShellScript "s" \'\'\n    echo "${pkgs.git}"\n  \'\';\n}\n'),
]

STRUCTURE = SYNTAX_KEYS + [
    "<A-I>", "<A-b>", "<A-e>", "v<A-e>", "v<A-b>", "2<A-o>", "3<A-o>",
    "<A-i><A-I>", "<A-o><A-I>", "mm<A-o>", "<A-o><A-a>", "<A-o><A-n><A-p>",
    "<A-o><A-o><A-I>", "<A-o><A-o><A-i>", "<A-o><A-o><A-i><A-i>", "mim", "mam",
    "mai", "mii", "mae", "mie", "max", "mix", "[e", "]e", "[x", "]x",
    "<A-o>cQ<esc>u<A-o>", "<A-o><A-n>diO<esc>uU", "<A-o>d<A-i>", "mif<A-o>", "mmvmm"
]


def injections():
    rng = random.Random(801226)
    for lang, text in sorted(INJECTED):
        for i in range(512):
            ranges = multi_ranges(rng, text, i, rng.randint(1, 4))
            op = rng.choice(STRUCTURE if i % 3 else EDIT_KEYS)
            if i % 5 == 1:
                op += rng.choice(["<A-e>", "2<A-o>", "<A-a>", "mm", "2]f", "mim"])
            yield dict(input=text, ranges=ranges, primary=rng.randrange(len(ranges)),
                       keys=f":lang {lang}<ret>{op}", commands=True)


def delimiters():
    # The same source bytes can give very different pairs in the host,
    # an injected comment, a token tree or a formatting placeholder.
    first, second = MACROS.splitlines(True)
    for text in [
        MACROS, "// " + MACROS, "// " + MACROS.replace("\n    ", "\n    // "),
        first, second.strip() + "\n", 'fn f() { println!("{} - {x:?}", bar(1)); }\n',
        'fn f(){println!("{}");}\n', 'println!("{}");\n', 'fn f(){ let msg = "{}"; }\n',
        '// fn foo(){ vec![f("a", 3), "foo"] }\n', '// [vec(a), b]\n', '// ((x))\n',
    ]:
        for at in range(len(text)):
            for keys in ["mm", "mim", "mam", "mdm", "<A-o>", "<A-i>", "mi(", "mi{"]:
                yield dict(input=text, ranges=[[at, at + 1]], primary=0,
                           keys=":lang rust<ret>" + keys, commands=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--reference", type=Path, help="Checkout of mewhhaha/helix")
    source.add_argument("--oracle", type=Path, help="Built scripts/differential.py adapter")
    parser.add_argument("--runtime", type=Path, default=ROOT / "build/ts_all/runtime")
    args = parser.parse_args()
    runtime = args.runtime.resolve()
    verify_grammars(runtime)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        oracle = args.oracle.resolve() if args.oracle else None
        if args.reference:
            oracle = differential.build(args.reference.resolve(), work)
        native = work / "runtime"
        native.mkdir()
        (native / "grammars").symlink_to(runtime / "grammars", target_is_directory=True)
        (native / "queries").symlink_to(ROOT / "runtime/queries", target_is_directory=True)
        os.environ.clear()
        os.environ.update(HOME=tmp, PATH="/usr/bin:/bin", LANG="C.UTF-8",
                          HELIX_RUNTIME=str(native), GOOSE_HELIX_RUNTIME=str(native))
        for group in (injections, delimiters):
            name = group.__name__
            check(work, name, list(group()), oracle, EXPECTED[name])


if __name__ == "__main__":
    main()
