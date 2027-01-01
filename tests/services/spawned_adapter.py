#!/usr/bin/env python3
"""Exercise delayed and failed launches of a TCP adapter subprocess."""
from pathlib import Path
import socket
import os
import sys
import time
import traceback

from child_adapter import connection


def main():
    mode, option, address, *extra = sys.argv[1:]
    host, port = address.split(":")
    assert host == "127.0.0.1" and option == "--listen"
    assert extra == ["", f"--twice={port}:{port}", "", ""], sys.argv
    if mode == "exit":
        sys.exit(9)
    assert mode == "slow"
    # Redirect both ends of the process socket while the listener starts.
    # EOF on process I/O alone does not mean the debugger has exited.
    os.close(0)
    os.close(1)
    time.sleep(0.65)
    with socket.socket() as listener:
        listener.bind((host, int(port)))
        listener.listen()
        listener.settimeout(4)
        with connection(listener) as peer:
            peer.initialize()
            launch = peer.expect("launch")
            peer.event("initialized")
            peer.reply(peer.expect("configurationDone"))
            peer.reply(launch)
            peer.event("stopped", reason="entry", threadId=11)
            peer.reply(peer.expect("stackTrace"), stackFrames=[
                dict(id=45, name="main", source=dict(path="first.rs"), line=1, column=1)])
            peer.reply(peer.expect("disconnect"))
            peer.expect_eof()
            # The editor doesn't kill an adapter that it reached over TCP.
            time.sleep(0.1)
            Path(".git/spawned.log").write_text("disconnected")


if __name__ == "__main__":
    try:
        main()
    except Exception:
        Path(".git/spawned.log").write_text(traceback.format_exc())
        raise
