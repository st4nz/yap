<div align="center">
  <img src="assets/logo.png" width="96" height="96" alt="Yap app icon" />
  <h1>Yap</h1>
  <p>Tiny, offline English push-to-talk dictation for macOS.<br />Types live into any focused input field—built for talking to AI agents.</p>
  <p>
    <a href="https://github.com/st4nz/yap/releases/latest">Releases</a> ·
    <a href="#measured-footprint">Footprint</a> ·
    <a href="#build-from-source">Build</a> ·
    <a href="#usage">Usage</a> ·
    <a href="#license">License</a>
  </p>
</div>

Yap runs completely on-device using [tinyasr](https://github.com/dkaraush/tinyasr) (quantized INT4 Zipformer, Apache-2.0) and [Silero VAD](https://github.com/snakers4/silero-vad) (MIT). No cloud calls, no Electron, no Python runtime.

## Measured footprint

Measured on macOS `arm64` (`footprint` physical memory, release build):

| Metric | Value |
| --- | --- |
| Executable (`Yap.app/Contents/MacOS/yap`) | **868 KB** |
| App bundle (`Yap.app`, models + icon included) | **37 MB** |
| Models (`en-fa.tzf` + `silero_vad.onnx`) | **33 MB + 2.1 MB** |
| Idle RAM — GUI (`Yap.app`, models unloaded) | **17 MB** |
| Active RAM — GUI (models loaded) | **~68–75 MB** |
| Idle RAM — CLI (`--cli`, models unloaded) | **2.0 MB** (`68 ms` startup) |
| Idle CPU | **0.0%** |

> `tinyasr` does not publish a standalone English-only `.tzf` model. Yap uses `en-fa.tzf` (tied for the smallest pack containing English) and locks recognition to `en`.

## Features

- **Live in-field typing:** streams words directly into the focused input box via `CGEventKeyboardSetUnicodeString` with differential backspace updates and 40 ms partial debouncing. Modifier flags are forced to `0` so held keys (`Right Option`, `Cmd`, `Ctrl`, `Fn`) never corrupt typed text.
- **Tiny idle footprint:** lazy-loads models on first dictation (opening the mic first into a 64 KB zero-alloc ring buffer so the first syllable is never clipped) and automatically unloads them after 120 s of idle time, followed by `malloc_zone_pressure_relief`.
- **Native menu-bar UI:** lightweight `NSPopover` that follows system Light/Dark appearance, shows live permission status (`Microphone`, `Accessibility`, `Input Monitoring`) with click-to-open Settings guidance, includes a non-focus-stealing push-to-talk test box with a live level meter, and tears down hidden views on close.
- **Floating pill:** optional always-on-top, non-activating capsule (`canBecomeKeyWindow = NO`) across all Spaces and full-screen apps. Click to toggle, drag anywhere (position persisted).
- **Auto-updates:** checks GitHub Releases (`releases/latest`) on launch (after 15 s) and every 5 hours via `NSURLSession`, prompts with release notes, downloads and mounts the `.dmg`, swaps `Yap.app` atomically with rollback, and relaunches.

## Install

### Download

Grab the latest `.dmg` from [GitHub Releases](https://github.com/st4nz/yap/releases/latest) (once published), open it, and drag **Yap.app** to `/Applications`.

### Build from source

Requires macOS 12+, Rust (`cargo`), Xcode Command Line Tools (`clang`), `curl`, and `gunzip`.

```bash
git clone https://github.com/st4nz/yap.git
cd yap
./scripts/download-models.sh
./scripts/build-app.sh
open Yap.app
```

To package a distributable `.dmg` locally:

```bash
./scripts/build-dmg.sh
```

Output lands in `dist/Yap-<version>-arm64.dmg`.

## Usage

1. Launch **Yap.app** and click the menu-bar icon.
2. Grant the 3 macOS permissions under **System Settings → Privacy & Security**:
   - **Microphone** — captures audio only while recording (stream closes immediately on release).
   - **Accessibility** (named **Device Control and Data Access** on macOS 27) — enables live typing into focused input fields.
   - **Input Monitoring** — listens globally for the push-to-talk hotkey.
3. Click into any chat/editor input box, then **hold Right Option** (or **tap the floating pill**) and speak.

Toggle **Press Enter after** to auto-submit directly to agents, switch trigger keys (`Right Option`, `Right Command`, `Right Control`, `Fn`, `F18`, `F19`), enable **Launch at login** (`SMAppService`, macOS 13+), or check for updates from the popover footer.

### Headless CLI

```bash
./target/release/yap --cli
```

| Flag | Description | Default |
| --- | --- | --- |
| `--model <PATH>` | Path to `.tzf` model file | Bundled or `models/en-fa.tzf` |
| `--vad <PATH>` | Path to `silero_vad.onnx` | Bundled or `models/silero_vad.onnx` |
| `--key <KEY>` | `right-option`, `right-cmd`, `right-ctrl`, `fn`, `f18`, `f19` | `right-option` |
| `--threads <N>` | Inference threads | `2` |
| `--idle-unload <S>` | Unload models after `S` idle seconds (`0` disables) | `120` |
| `--enter` | Press Return after dictation finishes | Off |
| `--stdout` | Print final transcript to stdout instead of typing (implies `--cli`) | Off |
| `--cli` | Run headless without menu-bar UI or floating pill | Off |

## Keep macOS permissions across rebuilds

Ad-hoc signing (`codesign --sign -`) changes the binary hash on every build, causing macOS to drop Accessibility and Input Monitoring grants. Create a free local self-signed certificate once:

1. Open **Keychain Access** → **Certificate Assistant → Create a Certificate…**
2. Set **Name:** `Yap Local`, **Identity Type:** `Self-Signed Root`, **Certificate Type:** `Code Signing` → **Create**.
3. Double-click **Yap Local** → **Trust** → set **Code Signing** to **Always Trust**.
4. Rebuild with `./scripts/build-app.sh` — it automatically detects and signs with `Yap Local`.

> Rebuilds with Hardened Runtime (`--options runtime`) are intentionally avoided in `build-app.sh` so microphone access works without extra entitlements.

## Architecture

```text
src/
  main.rs       CLI flags, worker loop, lazy model lifecycle, debounced live-typing sync
  audio.rs      cpal CoreAudio capture, 64 KB zero-alloc SPSC ring buffer, linear resampler
  macos.rs      CGEventTap listen-only hotkey, Unicode live typing, AX checks, AppKit FFI
  menubar.m     Native AppKit NSStatusItem popover, non-activating pill, Launch at Login
  updater.m     NSURLSession GitHub Releases checker + atomic .dmg installer
build.rs        Compiles Objective-C modules with clang -Os -fobjc-arc
scripts/        download-models.sh, build-app.sh, build-dmg.sh
vendor/tinyasr/ Vendored zero-dependency tinyasr engine (Apache-2.0)
```

## Releases

Push a `v*` tag to trigger [.github/workflows/release.yml](.github/workflows/release.yml), which downloads models, runs `cargo test`, builds `Yap-<version>-arm64.dmg`, and publishes it to GitHub Releases:

```bash
git tag v0.1.0
git push --tags
```

## Development

```bash
cargo test            # run unit tests (diff sync, debounce, ring buffer, resampler)
cargo build --release # build headless binary (opt-level = "z", fat LTO, strip)
./scripts/build-app.sh
```

See [AGENTS.md](AGENTS.md) for commit conventions (Conventional Commits) and footprint constraints.

## License

Apache-2.0 — see [LICENSE](LICENSE).

- `vendor/tinyasr/` and downloaded `.tzf` models are from [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr) (Apache-2.0).
- Voice activity detection uses [Silero VAD](https://github.com/snakers4/silero-vad) (MIT).
