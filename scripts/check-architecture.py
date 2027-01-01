#!/usr/bin/env python3
"""Enforce Flick's crate dependency boundaries and test isolation constraints.

Checks:
  1. Crate dependency boundaries (via `cargo tree --locked`):
     - `crates/*` and `apps/serve` (`--workspace --exclude flick`) never pull in
       GPUI, Blade, windowing stacks, or libmpv (`gpui`, `blade-graphics`,
       `cocoa`, `metal`, `winit`, `libmpv*`).
     - `flick-core` never depends on higher workspace crates (`flick-fetch`,
       `flick-torrent`, `flick-remote`, `flick-cast`, `flick-control`,
       `flick-network`, `flick-tags`, `flick-serve`, `flick`).
  2. Test isolation constraints (static scan):
     - Transfer tests (`crates/flick-torrent/tests/`, `apps/serve/tests/`) never
       reference public trackers (`udp://`, `http(s)://tracker`, `wss://tracker`,
       `PUBLIC_TRACKERS`, etc.) or enable DHT/public discovery.
     - Non-ignored async link-download tests (`crates/flick-fetch/`) do not
       reference live internet URLs (only loopback and RFC 2606/6761 test
       domains are allowed).

Usage:
  python scripts/check-architecture.py
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parent.parent

FORBIDDEN_NON_DESKTOP_CRATES = frozenset({
    "gpui",
    "blade-graphics",
    "cocoa",
    "metal",
    "winit",
    "libmpv",
    "libmpv2",
    "libmpv-sys",
    "libmpv2-sys",
})

FORBIDDEN_CORE_DEPS = frozenset({
    "flick",
    "flick-serve",
    "flick-fetch",
    "flick-torrent",
    "flick-remote",
    "flick-cast",
    "flick-control",
    "flick-network",
    "flick-tags",
})

# Allowed workspace dependencies for every non-desktop crate (downward-only DAG).
WORKSPACE_CRATE_LAYERS: dict[str, frozenset[str]] = {
    "flick-core": frozenset(),
    "flick-cast": frozenset(),
    "flick-control": frozenset(),
    "flick-network": frozenset(),
    "flick-tags": frozenset(),
    "flick-torrent": frozenset(),
    "flick-fetch": frozenset({"flick-core"}),
    "flick-remote": frozenset({"flick-core", "flick-fetch", "flick-torrent"}),
    "flick-serve": frozenset({"flick-core", "flick-fetch", "flick-remote", "flick-torrent"}),
}

TRANSFER_TEST_DIRS = (
    ROOT / "crates" / "flick-torrent" / "tests",
    ROOT / "apps" / "serve" / "tests",
)

LINK_FETCH_TEST_DIRS = (
    ROOT / "crates" / "flick-fetch" / "src",
    ROOT / "crates" / "flick-fetch" / "tests",
)

FORBIDDEN_TRANSFER_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\budp://", re.IGNORECASE), "public UDP tracker URL (`udp://`)"),
    (
        re.compile(r"\b(?:https?|wss?)://tracker\b", re.IGNORECASE),
        "public tracker URL (`http(s)://tracker` / `ws(s)://tracker`)",
    ),
    (
        re.compile(r"\b(?:https?|wss?)://[^\"'\s]+/announce\b", re.IGNORECASE),
        "tracker announce URL",
    ),
    (re.compile(r"\bPUBLIC_TRACKERS\b"), "reference to `PUBLIC_TRACKERS`"),
    (
        re.compile(r"\bpublic_discovery\s*(?::|=)\s*true\b"),
        "enabling `public_discovery` (DHT / public trackers)",
    ),
    (re.compile(r"\bDhtSessionConfig\b"), "enabling DHT (`DhtSessionConfig`)"),
    (re.compile(r"\benable_dht\b"), "enabling DHT (`enable_dht`)"),
    (
        re.compile(r"\bdisable_trackers\s*:\s*false\b"),
        "enabling trackers (`disable_trackers: false`)",
    ),
)

URL_LITERAL_RE = re.compile(r'"((?:https?)://[^"\s{}]+)"')

ALLOWED_TEST_HOSTS = frozenset({
    "127.0.0.1",
    "localhost",
    "::1",
    "example.com",
    "example.org",
    "example.net",
})

ALLOWED_TEST_HOST_SUFFIXES = (
    ".localhost",
    ".example",
    ".example.com",
    ".example.org",
    ".example.net",
    ".invalid",
    ".test",
)


def report_error(path: Path | None, line: int | None, message: str) -> None:
    if path is not None:
        rel = path.relative_to(ROOT).as_posix()
        loc = f"file={rel},line={line}" if line is not None else f"file={rel}"
        print(f"::error {loc}::{message}", file=sys.stderr)
    else:
        print(f"::error::{message}", file=sys.stderr)


def run_cargo_tree(extra_args: list[str]) -> list[str]:
    cmd = [
        "cargo",
        "tree",
        "--locked",
        *extra_args,
        "--edges",
        "normal",
        "--prefix",
        "none",
        "--format",
        "{p}",
    ]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(
            f"Command failed ({proc.returncode}): {' '.join(cmd)}\n{proc.stderr.strip()}"
        )
    crates: list[str] = []
    for raw in proc.stdout.splitlines():
        line = raw.strip()
        if not line:
            continue
        crates.append(line.split()[0])
    return crates


def check_dependency_boundaries() -> list[str]:
    errors: list[str] = []

    non_desktop = sorted(set(run_cargo_tree(["--workspace", "--exclude", "flick"])))
    bad_non_desktop = [
        crate
        for crate in non_desktop
        if crate in FORBIDDEN_NON_DESKTOP_CRATES or crate.startswith("libmpv")
    ]
    if bad_non_desktop:
        msg = (
            "crates/* and apps/serve must never depend on desktop/playback crates; "
            f"found: {', '.join(bad_non_desktop)}"
        )
        report_error(ROOT / "Cargo.toml", None, msg)
        errors.append(msg)

    core_deps = sorted(set(run_cargo_tree(["-p", "flick-core"])))
    bad_core = [crate for crate in core_deps if crate in FORBIDDEN_CORE_DEPS]
    if bad_core:
        msg = (
            "flick-core must never depend on higher workspace crates; "
            f"found: {', '.join(bad_core)}"
        )
        report_error(ROOT / "crates" / "flick-core" / "Cargo.toml", None, msg)
        errors.append(msg)

    all_workspace_crates = frozenset({"flick", *WORKSPACE_CRATE_LAYERS.keys()})
    for crate_dir in sorted((ROOT / "crates").iterdir()):
        if crate_dir.is_dir() and (crate_dir / "Cargo.toml").exists():
            if crate_dir.name not in WORKSPACE_CRATE_LAYERS:
                msg = (
                    f"Workspace crate `{crate_dir.name}` is not registered in "
                    "WORKSPACE_CRATE_LAYERS in scripts/check-architecture.py"
                )
                report_error(crate_dir / "Cargo.toml", None, msg)
                errors.append(msg)

    for crate, allowed in WORKSPACE_CRATE_LAYERS.items():
        if crate == "flick-core":
            continue
        deps = sorted(set(run_cargo_tree(["-p", crate])))
        disallowed = [
            dep
            for dep in deps
            if dep != crate and dep in all_workspace_crates and dep not in allowed
        ]
        if disallowed:
            manifest = (
                ROOT / "apps" / "serve" / "Cargo.toml"
                if crate == "flick-serve"
                else ROOT / "crates" / crate / "Cargo.toml"
            )
            allowed_desc = ", ".join(sorted(allowed)) if allowed else "none"
            msg = (
                f"Crate `{crate}` violates downward-only layering; disallowed workspace "
                f"dependency: {', '.join(disallowed)} (allowed: {allowed_desc})"
            )
            report_error(manifest, None, msg)
            errors.append(msg)

    return errors


def strip_rust_comments(source: str) -> str:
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
            # Skip Rust character literals such as '"' or '\'' without
            # confusing lifetimes like `'static` or `'a`.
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


def check_transfer_test_isolation() -> list[str]:
    errors: list[str] = []
    for test_dir in TRANSFER_TEST_DIRS:
        if not test_dir.exists():
            continue
        for rs_file in sorted(test_dir.rglob("*.rs")):
            cleaned = strip_rust_comments(rs_file.read_text(encoding="utf-8"))
            for line_no, line in enumerate(cleaned.splitlines(), start=1):
                for pattern, description in FORBIDDEN_TRANSFER_PATTERNS:
                    if pattern.search(line):
                        msg = f"Transfer test must stay local-only (found {description})"
                        report_error(rs_file, line_no, msg)
                        errors.append(f"{rs_file.relative_to(ROOT)}:{line_no}: {msg}")
    return errors


def is_allowed_test_url(url: str) -> bool:
    parsed = urlparse(url)
    host = (parsed.hostname or "").lower()
    if not host:
        return True
    if host in ALLOWED_TEST_HOSTS:
        return True
    return any(host.endswith(suffix) for suffix in ALLOWED_TEST_HOST_SUFFIXES)


def iter_async_tests(cleaned: str):
    """Yield (fn_name, ignored, start_line, body_lines) for #[tokio::test] functions."""
    lines = cleaned.splitlines()
    i = 0
    n = len(lines)
    while i < n:
        if not re.search(r"#\[\s*(?:tokio::)?test\b", lines[i]):
            i += 1
            continue

        is_async_attr = bool(re.search(r"#\[\s*tokio::test\b", lines[i]))
        ignored = False
        # Check contiguous attributes above #[tokio::test] too (e.g. #[ignore] above).
        up = i - 1
        while up >= 0 and lines[up].strip().startswith("#["):
            if re.search(r"#\[\s*ignore\b", lines[up]):
                ignored = True
            up -= 1
        j = i
        while j < n:
            stripped = lines[j].strip()
            if re.search(r"#\[\s*ignore\b", stripped):
                ignored = True
            if re.search(r"\bfn\s+([A-Za-z_][A-Za-z0-9_]*)", stripped):
                break
            j += 1

        if j >= n:
            break

        fn_match = re.search(r"\b(async\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)", lines[j])
        if not fn_match:
            i = j + 1
            continue

        is_async = is_async_attr or bool(fn_match.group(1))
        fn_name = fn_match.group(2)

        # Find opening brace and walk until matching closing brace.
        brace_depth = 0
        started = False
        body_lines: list[tuple[int, str]] = []
        k = j
        while k < n:
            line = lines[k]
            for ch in line:
                if ch == "{":
                    brace_depth += 1
                    started = True
                elif ch == "}":
                    brace_depth -= 1
            body_lines.append((k + 1, line))
            k += 1
            if started and brace_depth == 0:
                break

        if is_async:
            yield fn_name, ignored, j + 1, body_lines
        i = k


def check_link_download_test_isolation() -> list[str]:
    errors: list[str] = []
    for base_dir in LINK_FETCH_TEST_DIRS:
        if not base_dir.exists():
            continue
        for rs_file in sorted(base_dir.rglob("*.rs")):
            cleaned = strip_rust_comments(rs_file.read_text(encoding="utf-8"))
            for fn_name, ignored, _start_line, body_lines in iter_async_tests(cleaned):
                if ignored:
                    continue
                for line_no, line in body_lines:
                    for match in URL_LITERAL_RE.finditer(line):
                        url = match.group(1)
                        if not is_allowed_test_url(url):
                            msg = (
                                f"Non-ignored async test `{fn_name}` references live URL `{url}`; "
                                "use a loopback server or RFC 2606 test domain"
                            )
                            report_error(rs_file, line_no, msg)
                            errors.append(f"{rs_file.relative_to(ROOT)}:{line_no}: {msg}")
    return errors


DESKTOP_SRC = ROOT / "apps" / "desktop" / "src"

DESKTOP_NO_GPUI_MODULES = (
    "playback.rs",
    "playback_actor.rs",
    "services.rs",
    "remote_serve.rs",
    "remote_discovery.rs",
    "remote_keep.rs",
    "remote_quality.rs",
    "notify.rs",
    "store.rs",
    "store/index.rs",
    "store/persistence.rs",
    "store/remote.rs",
    "store/torrent_integrity.rs",
    "model.rs",
    "queue.rs",
    "source.rs",
    "streams.rs",
)

DESKTOP_PLAYBACK_CORE_MODULES = (
    "playback.rs",
    "av_engine.rs",
    "av_software_video.rs",
    "gpu_present.rs",
)

DESKTOP_NO_PLAYBACK_MODULES = (
    "remote_serve.rs",
    "remote_discovery.rs",
    "remote_keep.rs",
    "remote_quality.rs",
    "notify.rs",
    "store.rs",
    "model.rs",
    "queue.rs",
)

GPUI_REF_RE = re.compile(r"\bgpui::|\buse\s+gpui\b")
TRANSFER_REF_RE = re.compile(
    r"\b(?:flick_torrent|flick_fetch|flick_remote)\b|\bcrate::services\b"
)
PLAYBACK_REF_RE = re.compile(r"\bcrate::playback(?:_actor)?\b|\blibmpv\b")


def _mask_rust_strings(source: str) -> str:
    """Replace contents of Rust string literals with spaces while keeping line numbers."""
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


def check_desktop_module_boundaries() -> list[str]:
    """Keep desktop playback, transfer, and headless modules decoupled from each other and GPUI."""
    errors: list[str] = []

    def scan(rel_paths: tuple[str, ...], pattern: re.Pattern[str], rule_desc: str) -> None:
        for rel in rel_paths:
            path = DESKTOP_SRC / rel
            if not path.exists():
                continue
            code = _mask_rust_strings(strip_rust_comments(path.read_text(encoding="utf-8")))
            for line_no, line in enumerate(code.splitlines(), 1):
                match = pattern.search(line)
                if match:
                    msg = f"Desktop module boundary violation ({rule_desc}): found `{match.group(0)}`"
                    report_error(path, line_no, msg)
                    errors.append(f"{path.relative_to(ROOT)}:{line_no}: {msg}")

    scan(DESKTOP_NO_GPUI_MODULES, GPUI_REF_RE, "headless desktop module must not depend on GPUI")
    scan(
        DESKTOP_PLAYBACK_CORE_MODULES,
        GPUI_REF_RE,
        "playback core module must not depend on GPUI",
    )
    scan(
        DESKTOP_PLAYBACK_CORE_MODULES,
        TRANSFER_REF_RE,
        "playback core module must stay separate from torrent/fetch/remote transfer services",
    )
    scan(
        DESKTOP_NO_PLAYBACK_MODULES,
        PLAYBACK_REF_RE,
        "non-playback desktop module must not depend on playback/libmpv",
    )
    return errors


def check_workspace_manifests() -> list[str]:
    """Enforce workspace-wide manifest conventions:
    - Every member inherits `[lints] workspace = true`.
    - Shared dependencies declared in root `[workspace.dependencies]` must use
      `workspace = true` instead of duplicating versions.
    - Every workspace member is registered in `knope.toml`'s `versioned_files`.
    """
    errors: list[str] = []
    root_manifest = ROOT / "Cargo.toml"
    knope_path = ROOT / "knope.toml"

    ws_deps: set[str] = set()
    in_ws_deps = False
    for raw_line in root_manifest.read_text(encoding="utf-8").splitlines():
        s = raw_line.strip()
        if s == "[workspace.dependencies]":
            in_ws_deps = True
            continue
        if in_ws_deps:
            if s.startswith("["):
                break
            m = re.match(r"^([A-Za-z0-9_-]+)\s*=", s)
            if m:
                ws_deps.add(m.group(1))

    knope_text = knope_path.read_text(encoding="utf-8") if knope_path.exists() else ""
    member_manifests = sorted(
        [
            ROOT / "apps" / "desktop" / "Cargo.toml",
            ROOT / "apps" / "serve" / "Cargo.toml",
            *(ROOT / "crates").glob("*/Cargo.toml"),
        ]
    )

    for manifest in member_manifests:
        if not manifest.exists():
            continue
        text = manifest.read_text(encoding="utf-8")
        lines = text.splitlines()
        section = ""
        pkg_name: str | None = None
        has_ws_lints = False

        for line_no, raw_line in enumerate(lines, 1):
            s = raw_line.strip()
            if not s or s.startswith("#"):
                continue
            if s.startswith("["):
                section = s
                continue
            if section == "[package]" and pkg_name is None:
                m_pkg = re.match(r'^name\s*=\s*"([^"]+)"', s)
                if m_pkg:
                    pkg_name = m_pkg.group(1)
            elif section == "[lints]":
                if re.match(r"^workspace\s*=\s*true\b", s):
                    has_ws_lints = True
            elif "dependencies]" in section:
                m_dep = re.match(r"^([A-Za-z0-9_-]+)(?:\.([A-Za-z0-9_-]+))?\s*=\s*(.+)$", s)
                if m_dep:
                    dep_name, subkey, rhs = m_dep.group(1), m_dep.group(2), m_dep.group(3)
                    if dep_name in ws_deps:
                        uses_ws = (subkey == "workspace" and rhs.startswith("true")) or (
                            "workspace" in rhs and "true" in rhs
                        )
                        if not uses_ws:
                            msg = (
                                f"Dependency `{dep_name}` is pinned in root `[workspace.dependencies]`; "
                                f"use `{dep_name}.workspace = true` (or `workspace = true`) instead of duplicating its version"
                            )
                            report_error(manifest, line_no, msg)
                            errors.append(f"{manifest.relative_to(ROOT)}:{line_no}: {msg}")

        if not has_ws_lints:
            msg = "Workspace member must inherit workspace lints via `[lints]\\nworkspace = true`"
            report_error(manifest, None, msg)
            errors.append(f"{manifest.relative_to(ROOT)}: {msg}")

        if pkg_name and knope_text:
            knope_re = re.compile(
                r'\{\s*path\s*=\s*"Cargo\.lock"\s*,\s*dependency\s*=\s*"'
                + re.escape(pkg_name)
                + r'"\s*\}'
            )
            if not knope_re.search(knope_text):
                msg = (
                    f"Workspace crate `{pkg_name}` ({manifest.relative_to(ROOT).as_posix()}) "
                    "is missing from `knope.toml` `versioned_files`"
                )
                report_error(knope_path, None, msg)
                errors.append(f"knope.toml: {msg}")

    return errors


def check_manifest_layering() -> list[str]:
    """Check direct [dependencies] in each crate manifest against WORKSPACE_CRATE_LAYERS."""
    errors: list[str] = []
    all_workspace_crates = frozenset({"flick", *WORKSPACE_CRATE_LAYERS.keys()})
    dep_re = re.compile(r"^([A-Za-z0-9_-]+)(?:\.[A-Za-z0-9_-]+)*\s*=")
    for crate, allowed in WORKSPACE_CRATE_LAYERS.items():
        manifest = (
            ROOT / "apps" / "serve" / "Cargo.toml"
            if crate == "flick-serve"
            else ROOT / "crates" / crate / "Cargo.toml"
        )
        if not manifest.exists():
            continue
        section = ""
        for line_no, raw_line in enumerate(manifest.read_text(encoding="utf-8").splitlines(), 1):
            stripped = raw_line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            if stripped.startswith("["):
                section = stripped
                continue
            if section != "[dependencies]":
                continue
            m = dep_re.match(stripped)
            if not m:
                continue
            dep = m.group(1)
            if dep != crate and dep in all_workspace_crates and dep not in allowed:
                allowed_desc = ", ".join(sorted(allowed)) if allowed else "none"
                msg = (
                    f"Crate `{crate}` violates downward-only layering; disallowed workspace "
                    f"dependency `{dep}` (allowed: {allowed_desc})"
                )
                report_error(manifest, line_no, msg)
                errors.append(f"{manifest.relative_to(ROOT)}:{line_no}: {msg}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--skip-cargo",
        action="store_true",
        help="Skip `cargo tree` dependency checks and run only static test isolation checks.",
    )
    args = parser.parse_args()

    errors: list[str] = []
    errors.extend(check_workspace_manifests())
    errors.extend(check_manifest_layering())
    errors.extend(check_desktop_module_boundaries())
    if not args.skip_cargo:
        errors.extend(check_dependency_boundaries())
    errors.extend(check_transfer_test_isolation())
    errors.extend(check_link_download_test_isolation())

    if errors:
        print(f"Architecture check failed with {len(errors)} violation(s).", file=sys.stderr)
        return 1

    scope = "static test isolation" if args.skip_cargo else "dependency boundaries and test isolation"
    print(f"Architecture constraints OK ({scope}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
