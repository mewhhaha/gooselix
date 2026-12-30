#!/usr/bin/env python3
"""Check all pinned grammars and compare original xtask results, including --dump."""
import argparse
import difflib
import hashlib
import itertools
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
# mewhhaha/helix a4148d28, using all grammars selected by languages.toml.
EXPECTED = "5402b993fe8779113d7c373c36b8fcdb1310379c6394c257efaf63e046e699c2"


def injection_cases():
    """Exercise captures in quoted and indented nodes and the two-line limit."""
    interpreters = [
        "/usr/bin/env python3", "/usr/bin/env  -S python3.10", "/bin/bash",
        "/usr/bin/env -S node", "unknown", "/usr/local/bin/ruby", "env python",
        "/bin/env\u2007python９", "/usr/bin/env /bin/node",
    ]
    prefixes = ["", " ", "\n", "    \n  ", "\r\n", "msg ", "x\n", "\n\n", "no script\nno script\n"]
    for prefix, name in itertools.product(prefixes, interpreters):
        script = prefix + "#!" + name + "\ndef f(x):\n    return 'hello'\n"
        yield "markdown", "~~~\n" + script + "~~~\n"
        yield "markdown", "~~~python\n" + script + "~~~\n"
        yield "nix", "''" + script + "''\n"
        yield "typst", "```\n" + script + "```\n"
        yield "miseconfig", "[tasks.run]\nrun = '''" + script + "'''\n"
        if not prefix:
            yield "just", "hello:\n    " + script.replace("\n", "\n    ") + "\n"
    for label in [
        "source.rust", "text.html.basic", "source.js", "source.json", "source.ts",
        "source.bash", "rust ", " python", "python test", "python.3", "js", "ts",
        "java", "C++", "sh", ".rs", "!json", "source.lua", "source.go", "markdown",
    ]:
        yield "markdown", "~~~" + label + "\nfn main(x) { return 1; }\n~~~\n"


def combined_cases():
    """Check capture order where a code block spans disjoint comment ranges."""
    for prefix, fence in itertools.product(("/// ", "//! "), ("```", "~~~")):
        for body in [
            "let colors = vec![\n    // nested comment\n    2,\n];",
            "let first = [\n    /* first */ 3,\n    /* second */ 6,\n];",
            "fn main() {\n    println!(\"{}\", 4);\n}",
            "let v = vec![\n    a,\n    // TODO finish this\n    b,\n];",
            "let s = format!(\n    \"{} {}\",\n    23,\n    45,\n);",
            "let state = json!({\n    \"id\": 99,\n    \"owner\": \"☃\"\n});",
            "some_method(vec![\n    // read a row\n])",
            "let n = 1;\n// NOTE one\nlet m = n;",
            "let values = vec![vec![\n    // nested\n    1,\n]];",
        ]:
            lines = [fence + "rust", *body.splitlines(), fence]
            yield "rust", "".join(prefix + line + "\n" for line in lines)


def nested_cases():
    """Exercise deep macro expansion and many sibling syntax layers."""
    for depth in (7, 8, 9, 16, 24, 51):
        body = "outer!(" * depth + 'println!("hello {user}")' + ")" * depth
        yield "rust", "fn main() { " + body + "; }\n"
    for blocks in (127, 130, 2047, 2050, 2500):
        yield "html", "<script>var x=2;</script>\n" * blocks


def fixtures():
    for path in sorted((ROOT / "tests/indent").iterdir()):
        if path.is_file():
            yield path.stem, path.relative_to(ROOT)
    for path in sorted((ROOT / "tests/query/highlights").glob("*/*")):
        if path.is_file():
            yield path.parent.name, path.relative_to(ROOT)


def verify_grammars(runtime):
    languages = tomllib.loads((ROOT / "languages.toml").read_text())
    names = {grammar["name"] for grammar in languages["grammar"]}
    selection = languages.get("use-grammars", {})
    names.intersection_update(selection.get("only", names))
    names.difference_update(selection.get("except", []))
    missing = sorted(name for name in names if not (runtime / "grammars" / (name + ".so")).is_file())
    if missing:
        raise SystemExit("Missing grammar libraries for " + ", ".join(missing))
    print(f"Found all {len(names)} default grammars", flush=True)


def run(args, env):
    result = subprocess.run(args, cwd=ROOT, env=env, capture_output=True, timeout=120)
    if result.returncode:
        raise SystemExit(f"{args} failed\n{result.stderr.decode()}\n{result.stdout.decode()}")
    if b"skipped (" in result.stdout or b"skipped (" in result.stderr:
        raise SystemExit(f"{args} skipped a fixture\n{result.stderr.decode()}\n{result.stdout.decode()}")
    return result.stdout


def compare(goose, reference, env):
    def checked(*task):
        output = run([*goose, *task], env)
        if reference:
            rust = run([reference, *task], env)
            if output != rust:
                diff = difflib.unified_diff(rust.decode().splitlines(), output.decode().splitlines(),
                                            "Helix", "Gooselix", lineterm="")
                raise SystemExit(f"{task}\n" + "\n".join(diff)[:3000])
        return output

    digest = hashlib.sha256()
    for task in ("indent-check", "highlight-check"):
        result = checked(task)
        digest.update(result + b"\0")
        print(result.decode().splitlines()[-1], flush=True)

    files = 0
    count = 0
    for language, path in fixtures():
        result = checked("highlight-check", "--dump", language, path)
        digest.update(path.as_posix().encode() + b"\0" + result + b"\0")
        files += 1
        count += result.count(b"\n")
    actual = digest.hexdigest()
    if actual != EXPECTED:
        raise SystemExit(f"Unexpected corpus output in {files} files ({count} spans)\n"
                         f"Got {actual}\nUse --reference to locate differences against Rust.")
    print(f"{count} highlight spans in {files} files matched Helix")

    # The C injection query parses each preprocessor argument as C source.
    # Tree-sitter recovery for this incomplete declaration depends on its
    # original byte position. Verify the short and shifted cases separately.
    path = Path(env["HOME"]) / "offset.c"
    for prefix, scope in [("", "constant"), (" " * 512, "type"), ("// α 🏃\r\n" * 60, "type")]:
        path.write_text(prefix + "#undef LOG\n", encoding="utf-8")
        result = checked("highlight-check", "--dump", "c", path)
        expected = f'keyword.directive\t"#undef"\n{scope}\t"LOG"\n'.encode()
        if not result.endswith(expected):
            raise SystemExit(f"Unexpected preprocessor capture at {len(prefix.encode())} bytes {result[-90:]!r}")
    print("Embedded C source coordinates matched Helix")

    # Nested nodes may have identical byte ranges. Capture order settles
    # their precedence even when a sibling delayed the enclosing match.
    for language, text, member, expected in [
        ("ron", "Config(start_difficulty: Easy,)\n", "Easy", "variable.other.member"),
        ("dart", "void f() { var get = 1; var set = 2; }\n", "get", "variable.builtin"),
        # An unresolved local reference still begins a new output span.
        ("dart", "void f() { print('done ${100 / lines}%'); }\n", "lines", "embedded"),
    ]:
        path = Path(env["HOME"]) / f"capture.{language}"
        path.write_text(text, encoding="utf-8")
        result = checked("highlight-check", "--dump", language, path)
        if f'{expected}\t"{member}"\n'.encode() not in result:
            raise SystemExit(f"Unexpected {language} capture order {result[:300]!r}")
    print("RON and Dart capture precedence matched Helix")

    for name, cases, expected in [
        ("injection", injection_cases, "925e8b71a83b54361f48aa380d86dddb3a1e19dd7cb1c95848716a73aea4c401"),
        ("nested injection", nested_cases, "fd12c7a9e8022276059ab5ddfb1bcab4ade198e8b450c342942bf6d9fb86629a"),
        ("Rust documentation", combined_cases, "c7a97e45d013ff594aa1349c3a25ad1cc7d0fedfb960bd696d021314ad61fdf8"),
    ]:
        digest = hashlib.sha256()
        count = 0
        files = 0
        path = Path(env["HOME"]) / "injection"
        for language, text in cases():
            path.write_bytes(text.encode())
            result = checked("highlight-check", "--dump", language, path)
            digest.update((language + "\0" + text + "\0").encode() + result + b"\0")
            count += result.count(b"\n")
            files += 1
        if digest.hexdigest() != expected:
            raise SystemExit(f"Unexpected {name} output {digest.hexdigest()}. Compare with --reference.")
        print(f"{count} highlight spans in {files} {name} examples matched Helix")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, default=ROOT / "build/ts_all/runtime")
    parser.add_argument("--goose", type=Path, default=ROOT / "build/xtask")
    parser.add_argument("--reference", type=Path, help="Helix xtask binary built from the pinned fork")
    args = parser.parse_args()
    runtime = args.runtime.resolve()
    verify_grammars(runtime)
    goose = [args.goose.resolve(), "--allow-files", "/", "--allow-env", "*", "--"]
    with tempfile.TemporaryDirectory() as tmp:
        # The Rust loader expects grammar libraries and query files under
        # one root. Isolate both tools from any personal configuration.
        directory = Path(tmp)
        (directory / "grammars").symlink_to(runtime / "grammars", target_is_directory=True)
        (directory / "queries").symlink_to(ROOT / "runtime/queries", target_is_directory=True)
        env = dict(PATH=os.environ["PATH"], HOME=tmp, HELIX_RUNTIME=tmp, GOOSELIX_RUNTIME=tmp)
        compare(goose, args.reference and args.reference.resolve(), env)


if __name__ == "__main__":
    main()
