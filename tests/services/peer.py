"""Shared Content-Length framing for the LSP and DAP fixtures."""
import json
import sys
import time


def read(stream=None):
    if stream is None:
        stream = sys.stdin.buffer
    headers = {}
    while True:
        line = stream.readline()
        if not line:
            return None
        if line == b"\r\n":
            break
        name, value = line.split(b":", 1)
        headers[name.lower()] = value.strip()
    left = int(headers[b"content-length"])
    parts = []
    while left > 0:
        # An unbuffered stream can return less than it was asked for.
        part = stream.read(left)
        if not part:
            return None
        parts.append(part)
        left -= len(part)
    return json.loads(b"".join(parts))


def write(value, fragment=False, stream=None):
    data = json.dumps(value, ensure_ascii=False).encode()
    message = b"Content-Length: %d\r\n\r\n" % len(data) + data
    if stream is None:
        stream = sys.stdout.buffer
    if fragment:
        stream.write(message[:11])
        stream.flush()
        time.sleep(0.001)
        message = message[11:]
    stream.write(message)
    stream.flush()
