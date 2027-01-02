"""Compare DAP stack frame coordinates with Helix's actual jump and selection code."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import tempfile

from core_reference import compile_adapter

REFERENCE = r"""
use helix_core::{Rope, Selection};
use helix_dap::requests::StackTraceResponse;
use helix_view::handlers::dap::dap_pos_to_pos;
use std::io::{self, BufRead};

fn main() {
    for line in io::stdin().lock().lines() {
        let v: serde_json::Value = serde_json::from_str(&line.unwrap()).unwrap();
        let doc = Rope::from_str(v["text"].as_str().unwrap());
        let reply: StackTraceResponse = serde_json::from_value(v["body"].clone()).unwrap();
        for frame in reply.stack_frames {
            POSITION
            let range = selection.ensure_invariants(doc.slice(..)).primary();
            println!("{} {} {}", frame.id, doc.char_to_byte(range.anchor), doc.char_to_byte(range.head));
        }
    }
}
"""


def adapter(helix, deps, tmp):
    source = (helix / "helix-view/src/handlers/dap.rs").read_text()
    start = source.index("let text_end =", source.index("pub fn jump_to_stack_frame("))
    code = source[start:source.index("doc.set_selection(", start)]
    code = code.replace("doc.text().", "doc.").replace("doc.text()", "&doc")
    return compile_adapter(deps, tmp, "debug_positions", REFERENCE.replace("POSITION", code),
                           ["helix_view", "helix_dap", "helix_core", "serde_json"])


def cases():
    rng = random.Random(35121)
    samples = ["", "a", "ab\n", "\n\r\n", "a\rb\nc", "a\r\nb\r\nc", "λ 💡\n🍏🍎\n",
               "éê\n👩🏿‍💻\n", "𐀀🇬🇧\r\n", "日本\u2028語\r\n", "aa\nb\nc", "0123456\r\n\n\na",
               "foo\u0085ä\nbar\u2029", "x\n" * 100 + "aλ猫"]
    alphabet = ["x", "é", "á", "λ", "👨‍👨‍👧‍👦", "◌", "🇬🇧", "猫", "각", "\r\n", "\n", "\r", "\u2029"]
    samples += ["".join(rng.choices(alphabet, k=rng.randrange(1, 120))) for _ in range(420)]
    for text in samples:
        lines = text.count("\n") + 1
        rows = [1, lines, lines+1, lines+2, 1 << 32, rng.randint(1, lines)]
        columns = [0, 1, 2, 3, 5, 11, 128, 1 << 32]
        frames = []
        for i in range(96):
            item = dict(name="main", id=rng.choice([0, i, 2**63 - 1, 2**63, 2**64 - 1]),
                        line=rng.choice(rows), column=rng.choice(columns))
            if i % 4:
                item["endLine"] = rng.choice(rows)
            if i % 3:
                item["endColumn"] = rng.choice(columns)
            frames.append(item)
        yield dict(text=text, body=dict(stackFrames=frames))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=os.getenv("GOOSE_HELIX_TEST_SERVICES", "build/test_services"))
    parser.add_argument("--reference-dir", type=Path)
    parser.add_argument("--helix", type=Path, default=Path("../helix"))
    args = parser.parse_args()
    batches = list(cases())
    data = b"".join(json.dumps(batch, ensure_ascii=False).encode() + b"\n" for batch in batches)
    frames = [(b["text"], frame) for b in batches for frame in b["body"]["stackFrames"]]
    got = subprocess.check_output([args.binary, "--dap-positions"], input=data)
    rows = got.splitlines()
    assert len(rows) == len(frames)
    if args.reference_dir:
        with tempfile.TemporaryDirectory() as work:
            exe = adapter(args.helix, args.reference_dir.resolve(), Path(work))
            want = subprocess.check_output([exe], input=data).splitlines()
        errors = [i for i, row in enumerate(rows) if row != want[i]]
        if errors:
            i = errors[0]
            raise AssertionError((len(errors), i, frames[i], want[i], rows[i]))
    digest = hashlib.sha256(data + got).hexdigest()
    assert digest == "3d0b2d18bfea443c6393c759cb45c8ce7d0dab349b1b0f5dfac471164f35b09d", f"{digest}. Verify with --reference-dir"
    print(f"{len(frames)} debugger frame IDs and directed source ranges matched")


if __name__ == "__main__":
    main()
