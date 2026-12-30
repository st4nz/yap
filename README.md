# Yap

Tiny offline English push-to-talk dictation for macOS. Types directly into whatever input field is focused—built for talking to AI agents without bloat.

Powered by [tinyasr](https://github.com/dkaraush/tinyasr) (Apache-2.0) and [Silero VAD](https://github.com/snakers4/silero-vad) (MIT).

## Footprint (macOS arm64)

- **Executable:** ~833 KB (single Rust + native AppKit binary, no Electron/SwiftUI/Python runtime)
- **App bundle:** ~36 MB (`Yap.app`, includes quantized INT4 model + VAD)
- **Memory:** ~72 MB physical footprint (`0.0%` idle CPU)

## Build & run

Requires Rust (`cargo`), Xcode Command Line Tools (`clang`), `curl`, and `gunzip`.

```bash
git clone https://github.com/st4nz/yap.git
cd yap
./scripts/download-models.sh
./scripts/build-app.sh
open Yap.app
```

## Use

1. Look for the floating **`Tap to talk`** pill (bottom center, above all Spaces & full-screen apps) and the **mic icon** in the menu bar.
2. Grant **Yap** permission under **System Settings → Privacy & Security**:
   - **Microphone** (captures audio only while recording)
   - **Input Monitoring** (global hotkey detection)
   - **Accessibility** (or **Device Control and Data Access** on macOS 27 — enables live typing into input fields)
3. Click any input field, then **tap the floating pill** or **hold Right Option** to talk. Words type live right at your cursor without stealing focus.

Right-click the pill (or click the menu-bar icon) for:
- **Show floating button**
- **Copy last transcript**
- **Auto-press Enter** (sends straight to your agent)
- **Hold-to-talk key** (`Right Option`, `Right Command`, `Right Control`, `Fn`, `F18`, `F19`)
- **Open Privacy Settings…**

## Headless CLI mode

```bash
./target/release/yap --cli
```

Flags: `--key <right-option|right-cmd|right-ctrl|fn|f18|f19>`, `--enter`, `--stdout`, `--threads <n>`, `--model <path>`, `--vad <path>`.

## Keep macOS permissions across rebuilds

Ad-hoc signing (`codesign --sign -`) changes the binary hash on every build, so macOS resets Accessibility/Input Monitoring permissions. Create a free local certificate once:

1. Open **Keychain Access** → **Certificate Assistant → Create a Certificate…**
2. Name: `Yap Local`, Identity Type: `Self-Signed Root`, Certificate Type: `Code Signing` → **Create**
3. Double-click **Yap Local** → **Trust** → set **Code Signing** to **Always Trust**
4. Rebuild with `./scripts/build-app.sh` (it automatically picks up `Yap Local`).

## License

Apache-2.0. Vendored `vendor/tinyasr` is copyright its authors under Apache-2.0; downloaded models come from [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr).
