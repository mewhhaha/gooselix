#!/usr/bin/env python3
"""Compare cursor geometry and every RGBA byte with the Helix fork."""

import argparse
import hashlib
import io
import itertools
import json
from pathlib import Path
import random
import subprocess
from tempfile import TemporaryDirectory

from core_reference import compile_adapter
from tui_cursor import encode_samples, read_frame
from tui_cursor_clips import check_clips

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
extern crate helix_tui as tui;
#[allow(dead_code)]
#[path = SOURCE]
mod cursor_graphics;
use cursor_graphics::CursorGraphics;
use helix_core::Position;
use helix_view::editor::CursorSmearConfig;
use helix_view::graphics::{CursorKind, Color, Rect};
use tui::backend::CellSize;
use std::io::{self, BufRead, Write};
use std::time::{Duration, Instant};

fn main() -> io::Result<()> {
    let base = Instant::now();
    let mut out = io::BufWriter::new(io::stdout().lock());
    for line in io::stdin().lock().lines() {
        let v: Vec<i64> = line?.split_whitespace().map(|s| s.parse().unwrap()).collect();
        let size = CellSize { width: v[0] as _, height: v[1] as _ };
        let kind = [CursorKind::Block,CursorKind::Bar,CursorKind::Underline][v[2] as usize];
        let config = CursorSmearConfig {
            enabled: true, duration: v[3] as _, frame_rate: v[4] as _, max_distance: v[5] as _,
        };
        let bounds = Rect::new(v[6] as _,v[7] as _,v[8] as _,v[9] as _);
        let mut g = CursorGraphics::<()>::default();
        let color = Color::Rgb(0x33,0x88,0xcc);
        for event in v[10..].chunks_exact(4) {
            let time = base + Duration::from_nanos(event[0] as _);
            if event[1] >= 0 {
                let pos = Position::new(event[2] as _,event[1] as _);
                g.update(Some(pos),bounds,(),&config,size,kind,event[3] as _,time);
            } else if event[1] == -2 {
                let clip = g.animation_clip(color,time).expect("motion in progress");
                let x = clip.position.col * size.width as usize + clip.offset_x as usize;
                let y = clip.position.row * size.height as usize + clip.offset_y as usize;
                writeln!(out,"{x} {y} {} {} {}",clip.width,clip.height,clip.frames.len())?;
                for frame in clip.frames {
                    writeln!(out,"{} {} {} {} {}",frame.x,frame.y,frame.width,frame.height,frame.gap_ms)?;
                    out.write_all(&frame.rgba)?;
                }
                g.start_terminal_playback(base + Duration::from_nanos(event[2] as _));
            } else if let Some(frame) = g.frame(color,time) {
                let x = frame.position.col * size.width as usize + frame.offset_x as usize;
                let y = frame.position.row * size.height as usize + frame.offset_y as usize;
                writeln!(out,"{x} {y} {} {}",frame.width,frame.height)?;
                out.write_all(frame.rgba)?;
            } else {
                writeln!(out,"0 0 0 0")?;
            }
        }
    }
    Ok(())
}
"""

# Each record contains two retargetings before the animation settles.
# Include very small cells where a thin deformed cursor can disappear,
# long moves requiring a shortened source and clamped duration settings.
SUITES = (
    (576, 2178, "39be29cf0f837851b2fed62e184791335bc2c49c2e083f9a6acc82a956c8610e"),
    (2304, 39842, "04de2a5b0e8283e7bdbed71ce21525b78c206492a7813a1e61736643e998246a"),
    (4992, 102341, "e1300dfd794dbae8d9210616c0df5a74a2ed9801da5d2544d4027ff9bc1dee65"),
)


def samples(count, seed):
    rng = random.Random(seed)
    for i in range(count):
        cw, ch = [(1, 1), (3, 7), (8, 16), (10, 22), (11, 19), (14, 30), (19, 35), (36, 63)][i // 3 % 8]
        shape = i % 3
        duration = rng.choice([8, 20, 50, 59, 80, 120, 165, 300, 450, 789, 1000, 1234])
        total = min(1000, max(16, duration)) * 1_000_000
        x, y = rng.randrange(11), rng.randrange(11)
        width, height = rng.randint(8, 180), rng.randint(8, 56)
        config = [
            cw,
            ch,
            shape,
            duration,
            rng.randint(10, 260),
            rng.choice([0, 5, 12, 16, 29, 40, 120, 260]),
            x,
            y,
            width,
            height,
        ]

        def point():
            return (
                x + rng.randrange(width),
                y + rng.randrange(height),
                rng.choice([0, 1, 1, 2, 2, 3, 7, 17]),
            )

        actions = []

        def sample(t):
            actions.append((t, -1, 0, 0))

        def move(t, xy):
            actions.append((t, *xy))

        start = point()
        move(0, start)
        sample(0)
        t = 1_000_000
        move(t, point())
        for part in (0, 1, 2, 4):
            sample(t + part * total // 16)
        t += total // 3
        move(t, point() if i % 2 else start)
        for part in (0, 2, 3):
            sample(t + part * total // 17)
        t += total // 4
        move(t, point())
        for part in (0, 5, 8, 13, 16):
            sample(t + part * total // 16)
        yield config, actions


def report_mismatch(batch, actual, expected):
    got, want = io.BytesIO(actual), io.BytesIO(expected)
    for config, events in batch:
        for i, event in enumerate(events):
            if event[1] >= 0:
                continue
            rect, pixels = read_frame(got)
            target, rgba = read_frame(want)
            if rect != target or pixels != rgba:
                detail = f"{config=}, events={events[: i + 1]}"
                assert rect == target, f"{detail}, got {rect}, wanted {target}"
                at = next(j for j, (a, b) in enumerate(zip(pixels, rgba)) if a != b)
                raise AssertionError(f"{detail}, byte {at} was {pixels[at]}, wanted {rgba[at]}")
    raise AssertionError("Unexpected data following the last cursor frame")


def verify(binary, reference, count, seed, digest):
    h = hashlib.sha256()
    cases = iter(samples(count, seed))
    frames = 0
    while batch := list(itertools.islice(cases, 16)):
        rows = encode_samples(batch)
        result = subprocess.check_output([binary, "--", "samples"], input=rows)
        if reference:
            expected = subprocess.check_output([reference], input=rows)
            if result != expected:
                report_mismatch(batch, result, expected)
        frames += sum(ev[1] < 0 for _, events in batch for ev in events)
        h.update(rows)
        h.update(result)
    assert h.hexdigest() == digest, (
        f"Unexpected frames for seed {seed} ({h.hexdigest()}). Recheck with --helix."
    )
    return frames


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helix", type=Path, help="Helix checkout with a debug build of hx")
    parser.add_argument("--reference-dir", type=Path, help="override the debug/deps directory")
    parser.add_argument("--extended", action="store_true", help="also run both larger seeds")
    args = parser.parse_args()
    binary = ROOT / "build/test_tui_cursor"
    subprocess.run(["make", "-s", "build/test_tui_cursor"], cwd=ROOT, check=True)
    total = 0
    with TemporaryDirectory() as work:
        reference = None
        if args.helix:
            path = (args.helix / "helix-term/src/ui/cursor_graphics.rs").resolve()
            deps = (args.reference_dir or args.helix / "target/debug/deps").resolve()
            source = REFERENCE.replace("SOURCE", json.dumps(str(path), ensure_ascii=False))
            reference = compile_adapter(
                deps, Path(work), "cursor_frames", source, ["helix_view", "helix_tui", "helix_core"]
            )
        suites = SUITES if args.extended else SUITES[:1]
        for suite in suites:
            total += verify(binary, reference, *suite)
        check_clips(binary, reference)
    print(f"{total} cursor frames matched")


if __name__ == "__main__":
    main()
