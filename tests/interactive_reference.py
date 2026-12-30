"""Pseudo-terminal support for optional interactive Helix comparisons."""

import fcntl
import os
import select
import struct
import subprocess
import termios
import time


def controlling_tty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def saved_text(exe, path, env, steps):
    """Run a real terminal and read the file after the final save and quit.

    Each step sends one burst of keys. Wait for a marker, a timeout, or
    the editor's exit before continuing to the next step.
    """
    code = terminal_exit(exe, path, env, steps)
    if code:
        raise RuntimeError(f"Helix returned {code}")
    return path.read_bytes()


def terminal_exit(exe, path, env, steps, *, ready=None, arguments=(), status_row=False):
    """Run the interactive editor until exit and return the process status."""
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
        process = subprocess.Popen(
            [exe, *arguments, path.name],
            cwd=path.parent,
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            preexec_fn=controlling_tty,
        )

        if status_row:
            from terminal import Frames

            frames = Frames()

        def drain(timeout, marker=None, reading_status=False):
            data = bytearray()
            end = time.monotonic() + timeout
            while process.poll() is None and time.monotonic() < end:
                delay = min(0.02, max(0, end - time.monotonic()))
                if select.select([master], [], [], delay)[0]:
                    chunk = os.read(master, 65536)
                    data.extend(chunk)
                    if status_row:
                        frames.feed(chunk)
                    if marker and reading_status:
                        if "".join(frames.rows.get(23, [])).rstrip().encode() == marker:
                            return
                    elif marker and marker in data:
                        return
            if marker:
                raise RuntimeError(f"Waiting for {marker!r}, last output {data[-200:]!r}")

        try:
            drain(5, ready or path.name.encode())
            for payload, timeout, marker in steps:
                if process.poll() is not None:
                    break
                os.write(master, payload)
                drain(timeout, marker, status_row)
            if process.poll() is None:
                raise TimeoutError(f"Helix timed out after {steps!r}")
            return process.returncode
        finally:
            if process.poll() is None:
                process.kill()
            process.wait()
    finally:
        os.close(slave)
        os.close(master)
