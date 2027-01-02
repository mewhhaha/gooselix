"""A runtime with the grammars of tests/tree_sitter_core, for tests without a network."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "tests/tree_sitter_core"
NAMES = ["html", "json"]
# Helix has no symbols for these languages. Nested braces are structs.
QUERIES = {"json/tags.scm": """(pair key: (string (string_content) @name) value: (object)) @definition.struct
(pair key: (string (string_content) @name) value: (number)) @definition.field
""",
    # A script of data, as an injected language with a grammar of its own.
    "html/injections.scm": """((script_element (raw_text) @injection.content)
  (#set! injection.language "json"))
""",
}


def build(editor, runtime, shared=False):
    """Compile the grammars with the editor, or as the libraries that Helix loads."""
    grammars = runtime / "grammars"
    grammars.mkdir(parents=True)
    for name, query in QUERIES.items():
        path = runtime / "queries" / name
        path.parent.mkdir(parents=True)
        path.write_text(query)
    if shared:
        for name in NAMES:
            sources = (FIXTURES / name / "src").glob("*.c")
            subprocess.run([os.environ.get("CC", "cc"), "-w", "-O1", "-shared", "-fPIC", "-I", FIXTURES / "html/src",
                            *sources, "-o", grammars / f"{name}.so"], stdin=subprocess.DEVNULL, check=True)
        return
    with tempfile.TemporaryDirectory() as home:
        config = Path(home) / ".config/helix/languages.toml"
        config.parent.mkdir(parents=True)
        config.write_text(f"use-grammars = {{ only = {NAMES} }}\n" + "".join(
            f'[[grammar]]\nname = "{name}"\nsource = {{ path = "{FIXTURES / name}" }}\n' for name in NAMES))
        env = {"PATH": os.environ["PATH"], "HOME": home, "GOOSE_HELIX_RUNTIME": str(runtime)}
        subprocess.run([editor, "-g", "build", "--strict"], env=env, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, check=True, timeout=30)


if __name__ == "__main__":
    build(ROOT / "build/gx", Path(sys.argv[1]), "--shared" in sys.argv)
