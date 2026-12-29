#!/usr/bin/env python3
"""Stand-in external terminal that records literal, unexpanded argv."""
import json
import sys
from pathlib import Path

Path(".git/terminal.json").write_text(json.dumps(sys.argv[1:]))
