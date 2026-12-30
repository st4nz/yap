# AGENTS.md

Instructions for AI coding agents working in **Yap** (`github.com/st4nz/yap`).

## Commit Convention

Always use **Conventional Commits**:

```text
<type>[optional scope]: <short imperative summary>
```

Allowed types: `feat`, `fix`, `docs`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`, `style`.
Examples:
- `feat(pill): hide live transcript text while recording`
- `fix(macos): force modifier flags to zero on live key events`
- `docs: add AGENTS.md with repo rules and commit convention`

## Architecture

- `src/main.rs` — CLI parser, worker loop, differential live-typing sync (`compute_diff`)
- `src/audio.rs` — `cpal` CoreAudio mic capture + continuous linear resampler to 16 kHz mono
- `src/macos.rs` — `CGEventTap` listen-only hotkey listener, `CGEventKeyboardSetUnicodeString` live typing, `AXIsProcessTrusted` checks, AppKit FFI
- `src/menubar.m` — native AppKit `NSStatusItem` menu bar + non-activating draggable floating `NSPanel` pill (compiled by `build.rs` via `clang`)
- `vendor/tinyasr/` — vendored zero-dependency `tinyasr` engine (Apache-2.0); avoid modifying unless necessary

## Commands

- Test: `cargo test`
- Build headless binary: `cargo build --release`
- Build & sign `Yap.app`: `./scripts/build-app.sh`
- Download models: `./scripts/download-models.sh`

## Constraints

- **Keep footprint tiny:** avoid adding new Rust crates or heavy frameworks. Target binary `< 1 MB` and idle physical memory `< 80 MB`.
- **Release profile:** keep `opt-level = "z"`, `lto = "fat"`, `strip = true`, with `tinyasr` at `opt-level = 3`.
- **macOS signing & permissions:** always use `./scripts/build-app.sh` (which signs with `Yap Local` when available). Do **not** add `--options runtime` without audio-input entitlements, and do **not** bypass or modify TCC databases directly. Tell the user before rebuilding if ad-hoc signing is active (it resets macOS permissions).
- **Never commit** `models/`, `target/`, or `*.app/`.
- **Live typing safety:** always call `CGEventSetFlags(ev, 0)` on posted Unicode, Backspace, and Return events so held modifier keys (`Right Option`, `Cmd`, `Ctrl`, `Fn`) never corrupt typed text.
- **UI focus:** keep the floating pill non-activating (`canBecomeKeyWindow = NO`) so clicking it never steals focus from the target input field.
