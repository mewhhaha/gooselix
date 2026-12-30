"""Read the actual Kitty playback packets as RGBA frames on a common canvas."""

import hashlib
import io
import itertools
import random
import re
import subprocess

from tui_cursor import encode_samples, images, read_frame

CLIP_DIGEST = "9a1edc678589a205a81db1e7982da1870979739b11f3c9069f308cc0d79f8cb3"


def clips():
    rng = random.Random(39611)
    for i in range(72):
        cw, ch = [(1, 1), (3, 7), (8, 16), (12, 24), (20, 41), (36, 58)][i // 3 % 6]
        duration = rng.choice([25, 48, 120, 280, 800, 1024])
        config = [
            cw,
            ch,
            i % 3,
            duration,
            rng.choice([22, 60, 120, 240]),
            rng.choice([4, 40, 120, 256]),
            3,
            5,
            85,
            41,
        ]
        # Include the time required to generate, send and place the
        # animation. The next movement samples the live playback clock.
        t = 1_000_000
        encode = t + rng.randrange(0, 3_000_000)
        placed = encode + rng.randrange(500_000, 20_000_000)
        turn = placed + 7_000_000
        placed2 = turn + 16_000_000
        start = (rng.randrange(3, 30), rng.randrange(5, 22), rng.choice([1, 2]))
        end = (rng.randrange(38, 88), rng.randrange(23, 46), rng.choice([1, 2, 4, 10]))
        yield (
            config,
            [
                (0, *start),
                (t, *end),
                (encode, -2, placed, 0),
                (placed, -1, 0, 0),
                (placed + 3_000_000, -1, 0, 0),
                (turn, *start),
                (turn + 500_000, -2, placed2, 0),
                (placed2 + 4_000_000, -1, 0, 0),
                (placed2 + 1_100_000_000, -1, 0, 0),
            ],
        )


def packet(reader, cell):
    size = int(reader.readline())
    data = reader.read(size)
    (header, root), *others = images(data)
    assert header["a"] == "t" and header["f"] == "32"
    image = header["i"].encode()
    width, height = int(header["s"]), int(header["v"])
    first_gap = re.search(rb"a=a,i=" + image + rb",r=1,z=(\d+)", data)
    anchor = re.search(rb"\x1b7\x1b\[(\d+);(\d+)H\x1b_Ga=p,i=" + image + rb",p=1,X=(\d+),Y=(\d+),", data)
    row, col, dx, dy = map(int, anchor.groups())
    assert b"a=a,i=" + image + b",c=1,s=2," in data
    canvas = ((col - 1) * cell[0] + dx, (row - 1) * cell[1] + dy, width, height, len(others) + 1)
    frames = [((0, 0, width, height, int(first_gap[1])), root)]
    for h, rgba in others:
        assert h["a"] == "f" and h["i"] == header["i"] and h["X"] == "1"
        extent = tuple(int(h[k]) for k in ("x", "y", "s", "v", "z"))
        frames.append((extent, rgba))
    return canvas, frames


def reference_clip(reader):
    canvas = tuple(map(int, reader.readline().split()))
    _, _, cw, ch, count = canvas
    frames = []
    for i in range(count):
        extent = tuple(map(int, reader.readline().split()))
        x, y, w, h, gap = extent
        data = reader.read(w * h * 4)
        if i == 0:
            # The terminal receives a full transparent canvas as its
            # first frame. Rust supplies only the rectangle inside it.
            root = bytearray(cw * ch * 4)
            for row in range(h):
                a = ((y + row) * cw + x) * 4
                root[a : a + w * 4] = data[row * w * 4 : (row + 1) * w * 4]
            extent = (0, 0, cw, ch, gap)
            data = bytes(root)
        frames.append((extent, data))
    return canvas, frames


def check_clips(binary, reference):
    digest = hashlib.sha256()
    cases = iter(clips())
    count = frames = 0
    while batch := list(itertools.islice(cases, 4)):
        rows = encode_samples(batch)
        digest.update(rows)
        got = io.BytesIO(subprocess.check_output([binary, "--", "samples"], input=rows))
        want = io.BytesIO(subprocess.check_output([reference], input=rows)) if reference else None
        for config, events in batch:
            for event in events:
                if event[1] >= 0:
                    continue
                if event[1] == -2:
                    count += 1
                    canvas, images = packet(got, config)
                    frames += len(images)
                    if want:
                        expected, rasters = reference_clip(want)
                        assert canvas == expected, (config, event, canvas, expected)
                    digest.update(str(canvas).encode())
                else:
                    images = [read_frame(got)]
                    if want:
                        rasters = [read_frame(want)]
                for i, (rect, rgba) in enumerate(images):
                    if want:
                        assert (rect, rgba) == rasters[i], (config, event, i, rect, rasters[i][0])
                    digest.update(str(rect).encode())
                    digest.update(rgba)
        assert not got.read()
        if want:
            assert not want.read()
    assert digest.hexdigest() == CLIP_DIGEST, digest.hexdigest()
    print(f"{count} terminal playback clips with {frames} frames matched")
