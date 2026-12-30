"""Generate a host entry point using goosew's sparse Wasm64 stack size."""
from pathlib import Path
import re
import sys


def usable(reserve):
    # goose-to-wasm docs/TARGET.md, Sparse Wasm64 data stacks.
    size = re.fullmatch(r"([0-9]+)([KMGT]?)", reserve.upper())
    if not size:
        raise SystemExit(f"Invalid STACK_RESERVE {reserve!r}")
    shift = {"": 0, "K": 10, "M": 20, "G": 30, "T": 40}
    stride = int(size[1]) << shift[size[2]]
    page = 65536
    stride = (stride + page - 1) // page * page
    return stride - page if stride >= page * 2 else stride


def generate(source, reserve, target):
    code = source.read_text()
    code += f"\nexport fn hx_stack_limit() -> i64 {{ return {usable(reserve)}; }}\n"
    if not target.exists() or target.read_text() != code:
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(code)


if __name__ == "__main__":
    generate(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
