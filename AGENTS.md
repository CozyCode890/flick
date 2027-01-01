# Repository instructions

- Do not use Claude for any task unless the user explicitly authorizes it.
- Keep playback and torrent transfers separate. Transfer tests must use generated local fixtures and explicit local peers, without public trackers or DHT.
- Record executed checks in `docs/VALIDATION.md`. Distinguish a passing backend test, a desktop build, and actual interactive playback.

## Code guardrails

- Run `python scripts/check.py` (or `python scripts/check.py --full` for the full loopback integration suite). After a fresh clone, enable the pre-commit hook with `python scripts/install-hooks.py`.
- Shared crates (`crates/*`) and `apps/serve` never depend on GPUI, Blade, windowing stacks, or `libmpv`, and `crates/*` depend strictly downward as declared in `WORKSPACE_CRATE_LAYERS` (`scripts/check-architecture.py`).
- In `apps/desktop`, playback core (`playback.rs`, `av_engine.rs`, `av_software_video.rs`, `gpu_present.rs`) stays decoupled from transfer/fetch/remote services and GPUI, and headless modules (`services.rs`, `remote_*.rs`, `notify.rs`, `store*.rs`, `model.rs`, `queue.rs`, `source.rs`, `streams.rs`) never import GPUI.
- Every workspace member inherits `[lints] workspace = true`, uses `.workspace = true` for shared dependencies pinned in root `Cargo.toml`, and is listed in `knope.toml`.
- When a check or pre-commit hook fails: fix the code. Do not relax lint or architecture rules, do not add debt to `.code-guard-debt.json`, and do not bypass the hook with `--no-verify`.
