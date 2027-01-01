#!/usr/bin/env python3
"""Anti-bypass guard for Flick's code-guard checks.

Enforces three invariants across workspace Rust sources (`apps/`, `crates/`):
  1. No file-wide lint suppressions (`#![allow(...)]` / `#![expect(...)]`).
  2. Every `#[allow(...)]` / `#[expect(...)]` attribute must specify at least
     one lint name and a non-empty `reason = "..."`.
  3. Debt recorded in `.code-guard-debt.json` must never increase compared to
     `HEAD` for any rule that already existed at `HEAD`.

Usage:
  python scripts/check-guard.py
"""

from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEBT_FILE = ROOT / ".code-guard-debt.json"
SCAN_ROOTS = (
    ROOT / "apps" / "desktop",
    ROOT / "apps" / "serve",
    ROOT / "crates",
)

ATTR_START_RE = re.compile(r"#(!?)\[\s*(allow|expect)\s*\(")
REASON_RE = re.compile(r'\breason\s*=\s*"((?:[^"\\]|\\.)*)"')


def report_error(path: Path | None, line: int | None, message: str) -> None:
    if path is not None:
        rel = path.relative_to(ROOT).as_posix()
        loc = f"file={rel},line={line}" if line is not None else f"file={rel}"
        print(f"::error {loc}::{message}", file=sys.stderr)
    else:
        print(f"::error::{message}", file=sys.stderr)


def strip_comments_keep_strings(source: str) -> str:
    """Replace Rust comments with spaces while preserving line numbers and strings."""
    out: list[str] = []
    i = 0
    n = len(source)
    in_string = False
    raw_hashes: int | None = None
    block_depth = 0

    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue

        if raw_hashes is not None:
            out.append(ch)
            if ch == '"':
                end_hashes = 0
                while i + 1 + end_hashes < n and source[i + 1 + end_hashes] == "#":
                    end_hashes += 1
                if end_hashes >= raw_hashes:
                    out.append("#" * raw_hashes)
                    i += 1 + raw_hashes
                    raw_hashes = None
                    continue
            i += 1
            continue

        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue

        if ch == "/" and nxt == "/":
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue

        if ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue

        if ch == "r" and nxt in ('"', "#"):
            j = i + 1
            while j < n and source[j] == "#":
                j += 1
            if j < n and source[j] == '"':
                raw_hashes = j - (i + 1)
                out.append(source[i : j + 1])
                i = j + 1
                continue

        if ch == "'":
            if i + 2 < n and nxt == "\\" and i + 3 < n and source[i + 3] == "'":
                out.append(source[i : i + 4])
                i += 4
                continue
            if i + 2 < n and nxt != "'" and nxt != "\n" and source[i + 2] == "'":
                out.append(source[i : i + 3])
                i += 3
                continue

        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def mask_strings(source: str) -> str:
    """Replace contents of Rust string literals with spaces (preserving quotes and newlines)."""
    out: list[str] = []
    i = 0
    n = len(source)
    in_string = False
    raw_hashes: int | None = None

    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        if raw_hashes is not None:
            if ch == '"':
                end_hashes = 0
                while i + 1 + end_hashes < n and source[i + 1 + end_hashes] == "#":
                    end_hashes += 1
                if end_hashes >= raw_hashes:
                    out.append('"' + "#" * raw_hashes)
                    i += 1 + raw_hashes
                    raw_hashes = None
                    continue
            out.append("\n" if ch == "\n" else " ")
            i += 1
            continue

        if in_string:
            if ch == "\\" and i + 1 < n:
                out.append("  ")
                i += 2
                continue
            if ch == '"':
                in_string = False
                out.append('"')
            else:
                out.append("\n" if ch == "\n" else " ")
            i += 1
            continue

        if ch == "r" and nxt in ('"', "#"):
            j = i + 1
            while j < n and source[j] == "#":
                j += 1
            if j < n and source[j] == '"':
                raw_hashes = j - (i + 1)
                out.append(source[i : j + 1])
                i = j + 1
                continue

        if ch == "'":
            if i + 2 < n and nxt == "\\" and i + 3 < n and source[i + 3] == "'":
                out.append(source[i : i + 4])
                i += 4
                continue
            if i + 2 < n and nxt != "'" and nxt != "\n" and source[i + 2] == "'":
                out.append(source[i : i + 3])
                i += 3
                continue

        if ch == '"':
            in_string = True
            out.append('"')
            i += 1
            continue

        out.append(ch)
        i += 1

    return "".join(out)


def extract_paren_body(source: str, open_paren_idx: int) -> str:
    """Return text inside matching parentheses starting at open_paren_idx."""
    depth = 0
    in_string = False
    i = open_paren_idx
    n = len(source)
    while i < n:
        ch = source[i]
        if in_string:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return source[open_paren_idx + 1 : i]
        i += 1
    return source[open_paren_idx + 1 :]


def check_suppressions() -> list[str]:
    errors: list[str] = []
    for base in SCAN_ROOTS:
        if not base.exists():
            continue
        for rs_file in sorted(base.rglob("*.rs")):
            raw = rs_file.read_text(encoding="utf-8")
            no_comments = strip_comments_keep_strings(raw)
            masked = mask_strings(no_comments)
            for match in ATTR_START_RE.finditer(masked):
                line_no = masked.count("\n", 0, match.start()) + 1
                is_inner = match.group(1) == "!"
                kind = match.group(2)
                open_paren_idx = match.end() - 1
                body = extract_paren_body(no_comments, open_paren_idx)

                if is_inner:
                    msg = (
                        f"File-wide `#![{kind}(...)]` suppression is forbidden; "
                        "scope it to the specific item with `reason = \"...\"`."
                    )
                    report_error(rs_file, line_no, msg)
                    errors.append(f"{rs_file.relative_to(ROOT)}:{line_no}: {msg}")
                    continue

                reason_match = REASON_RE.search(body)
                if not reason_match or not reason_match.group(1).strip():
                    msg = (
                        f"`#[{kind}(...)]` must include a non-empty `reason = \"...\"` "
                        "explaining why the suppression is necessary."
                    )
                    report_error(rs_file, line_no, msg)
                    errors.append(f"{rs_file.relative_to(ROOT)}:{line_no}: {msg}")
                    continue

                # Remove the reason = "..." clause and verify at least one lint name remains.
                without_reason = REASON_RE.sub("", body)
                lint_tokens = [
                    tok.strip()
                    for tok in without_reason.split(",")
                    if tok.strip()
                ]
                if not lint_tokens:
                    msg = f"`#[{kind}(...)]` must name at least one lint."
                    report_error(rs_file, line_no, msg)
                    errors.append(f"{rs_file.relative_to(ROOT)}:{line_no}: {msg}")

    return errors


def parse_debt(raw: str, label: str) -> dict[str, int]:
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise ValueError(f"Invalid JSON in {label}: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError(f"{label} must be a JSON object mapping rule -> entry.")
    totals: dict[str, int] = {}
    for rule, entry in data.items():
        if not isinstance(rule, str) or not rule.strip():
            raise ValueError(f"{label} contains an empty rule name.")
        if not isinstance(entry, dict):
            raise ValueError(f"{label}[{rule!r}] must be an object.")
        reason = entry.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            raise ValueError(f"{label}[{rule!r}] must have a non-empty string `reason`.")
        files = entry.get("files")
        if not isinstance(files, dict):
            raise ValueError(f"{label}[{rule!r}].files must be an object mapping path -> count.")
        total = 0
        for path, count in files.items():
            if not isinstance(path, str) or not isinstance(count, int) or isinstance(count, bool) or count < 0:
                raise ValueError(
                    f"{label}[{rule!r}].files[{path!r}] must be a non-negative integer."
                )
            total += count
        totals[rule] = total
    return totals


def check_debt_ledger() -> list[str]:
    errors: list[str] = []
    if not DEBT_FILE.exists():
        msg = "Missing `.code-guard-debt.json` debt ledger."
        report_error(DEBT_FILE, None, msg)
        return [msg]

    try:
        current = parse_debt(DEBT_FILE.read_text(encoding="utf-8"), ".code-guard-debt.json")
    except ValueError as exc:
        report_error(DEBT_FILE, None, str(exc))
        return [str(exc)]

    proc = subprocess.run(
        ["git", "show", "HEAD:.code-guard-debt.json"],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        # First commit introducing `.code-guard-debt.json`; no HEAD baseline yet.
        return errors

    try:
        head_debt = parse_debt(proc.stdout, "HEAD:.code-guard-debt.json")
    except ValueError as exc:
        report_error(DEBT_FILE, None, str(exc))
        return [str(exc)]

    for rule, head_count in head_debt.items():
        cur_count = current.get(rule, 0)
        if cur_count > head_count:
            msg = (
                f"Debt for rule `{rule}` increased from {head_count} (HEAD) to {cur_count}. "
                "Fix the violations instead of adding debt."
            )
            report_error(DEBT_FILE, None, msg)
            errors.append(msg)

    return errors


def main() -> int:
    errors = check_suppressions()
    errors.extend(check_debt_ledger())
    if errors:
        print(f"Code guard failed with {len(errors)} violation(s).", file=sys.stderr)
        return 1
    print("Code guard OK (suppressions and debt ledger).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
