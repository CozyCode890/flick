#!/usr/bin/env python3
"""Unified repository check command for Flick.

Runs formatting, architecture checks, anti-bypass checks, Windows script checks
(on Windows), Clippy across all targets, and tests.

Usage:
  python scripts/check.py          # fast check (used by pre-commit hook)
  python scripts/check.py --full   # also runs slow loopback integration tests
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def run_step(label: str, cmd: list[str]) -> bool:
    print(f"==> {label}", flush=True)
    proc = subprocess.run(cmd, cwd=ROOT)
    if proc.returncode != 0:
        print(f"FAILED: {label} (exit {proc.returncode})", file=sys.stderr)
        return False
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--full",
        action="store_true",
        help="Run the full workspace test suite including loopback integration tests.",
    )
    args = parser.parse_args()

    steps: list[tuple[str, list[str]]] = [
        ("Formatting (cargo fmt)", ["cargo", "fmt", "--all", "--", "--check"]),
        ("Architecture & isolation", [sys.executable, "scripts/check-architecture.py"]),
        ("Anti-bypass & debt guard", [sys.executable, "scripts/check-guard.py"]),
    ]

    if os.name == "nt":
        steps.append(
            (
                "Windows scripts & Inno Setup",
                [
                    "powershell",
                    "-NoProfile",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    "scripts/check-windows-scripts.ps1",
                ],
            )
        )

    steps.append(
        (
            "Type-check & lint (cargo clippy)",
            ["cargo", "clippy", "--locked", "--all-targets", "--", "-D", "warnings"],
        )
    )

    if args.full:
        steps.append(
            ("Full test suite (cargo test)", ["cargo", "test", "--locked", "--all-targets"])
        )
    else:
        steps.append(
            (
                "Fast library unit tests",
                [
                    "cargo",
                    "test",
                    "--locked",
                    "-p",
                    "flick-core",
                    "-p",
                    "flick-tags",
                    "-p",
                    "flick-control",
                    "-p",
                    "flick-cast",
                    "-p",
                    "flick-network",
                    "--lib",
                ],
            )
        )

    for label, cmd in steps:
        if not run_step(label, cmd):
            return 1

    print("All checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
