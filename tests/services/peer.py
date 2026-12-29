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
    return json.loads(stream.read(int(headers[b"content-length"])))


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
