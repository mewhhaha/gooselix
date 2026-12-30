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
    master, slave = os.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))
        process = subprocess.Popen(
            [exe, path.name],
            cwd=path.parent,
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            preexec_fn=controlling_tty,
        )

        def drain(timeout, marker=None):
            data = bytearray()
            end = time.monotonic() + timeout
            while process.poll() is None and time.monotonic() < end:
                delay = min(0.02, max(0, end - time.monotonic()))
                if select.select([master], [], [], delay)[0]:
                    data.extend(os.read(master, 65536))
                    if marker and marker in data:
                        return
            if marker:
                raise RuntimeError(f"Waiting for {marker!r}, last output {data[-200:]!r}")

        try:
            drain(5, path.name.encode())
            for payload, timeout, marker in steps:
                os.write(master, payload)
                drain(timeout, marker)
            if process.returncode:
                raise RuntimeError(f"Helix returned {process.returncode}")
            if process.poll() is None:
                raise TimeoutError(f"Helix timed out after {steps!r}")
            return path.read_bytes()
        finally:
            if process.poll() is None:
                process.kill()
            process.wait()
    finally:
        os.close(slave)
        os.close(master)
