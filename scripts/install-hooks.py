#!/usr/bin/env python3
"""Enable Flick's repository-managed git hooks (`.githooks/`)."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    proc = subprocess.run(
        ["git", "config", "core.hooksPath", ".githooks"],
        cwd=ROOT,
    )
    if proc.returncode != 0:
        return proc.returncode
    print("Configured git core.hooksPath = .githooks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
