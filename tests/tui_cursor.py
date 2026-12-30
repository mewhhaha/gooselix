#!/usr/bin/env python3
"""Check the real Kitty stream with an independent base64 and zlib decoder."""

import base64
import itertools
import re
import subprocess
import zlib
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def encode_samples(batch):
    return b"".join(
        (" ".join(map(str, config + list(itertools.chain(*events)))) + "\n").encode()
        for config, events in batch
    )


def read_frame(reader):
    rect = tuple(map(int, reader.readline().split()))
    x, y, width, height = rect
    size = 4 * width * height
    pixels = reader.read(size)
    assert len(pixels) == size
    return rect, pixels


def images(data):
    chunks = []
    header = {}
    for match in re.finditer(rb"\x1b_G([^;]+);([A-Za-z0-9+/=]*)\x1b\\", data):
        params, payload = match.groups()
        if not payload:
            continue
        assert len(payload) <= 4096
        options = dict(field.split("=", 1) for field in params.decode().split(","))
        if not chunks:
            header = options
        chunks.append(base64.b64decode(payload, validate=True))
        if options["m"] == "0":
            rgba = b"".join(chunks)
            if header.get("o") == "z":
                rgba = zlib.decompress(rgba)
            assert len(rgba) == 4 * int(header["s"]) * int(header["v"])
            assert any(rgba[3::4])
            yield header, rgba
            chunks.clear()
    assert not chunks


def main():
    subprocess.run(["make", "build/test_tui_cursor"], check=True, cwd=ROOT)
    binary = ROOT / "build/test_tui_cursor"
    subprocess.run([binary], check=True)
    data = subprocess.check_output([binary, "--", "dump"])
    packets = list(images(data))
    static, root, *clip, raw = packets
    assert static[0]["a"] == "T" and static[0]["i"] == "104"
    assert static[1] == bytes.fromhex("3388ccff") * (12 * 24)
    assert root[0]["a"] == "t" and root[0]["i"] == "105"
    assert len(clip) == 8
    for header, rgba in clip:
        assert header["a"] == "f" and header["i"] == "105"
        assert int(header["x"]) + int(header["s"]) <= int(root[0]["s"])
        assert int(header["y"]) + int(header["v"]) <= int(root[0]["v"])
        assert int(header["z"]) > 0
    assert clip[-1][1] == static[1]
    assert raw[0]["a"] == "T" and "o" not in raw[0]
    assert max(raw[1][3::4]) == 230
    assert len(raw[1]) > 3072 and len(set(raw[1][3::4])) > 2
    print("Validated compressed and raw RGBA frames, playback geometry and chunk sizes")


if __name__ == "__main__":
    main()
