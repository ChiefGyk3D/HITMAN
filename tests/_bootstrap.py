# SPDX-License-Identifier: Apache-2.0
"""Test-only path setup: `python -I` puts neither the cwd nor PYTHONPATH on
sys.path, so tests add ../agent-47/src themselves. Not reachable from the CLI."""

import os
import sys

SRC = os.path.normpath(
    os.path.join(
        os.path.dirname(os.path.abspath(__file__)), os.pardir, "agent-47", "src"
    )
)
if SRC not in sys.path:
    sys.path.insert(0, SRC)
