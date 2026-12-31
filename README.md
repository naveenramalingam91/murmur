# Murmur

**Murmur** is a **100% offline, privacy-first, Wispr Flow-like voice dictation and editing tool** for **macOS, Windows, Linux, Android, iOS/iPadOS, and Chromium/Firefox/ChromeOS browsers** — powered by quantized INT4 Zipformer models supporting **75 languages** (including English, Tamil, Hindi, Telugu, Kannada, Malayalam, Arabic, Chinese, Japanese, Korean, Spanish, French, German, and more) with **zero cloud audio upload**.

---

## Key Capabilities

- **75-Language Offline Speech Recognition**: Powered by embedded [`tinyasr`](src/lib.rs) (INT4 Zipformer, ~30–38 MiB per pack, ~40 MiB streaming RAM) with automatic spoken language identification (`tinylid`, 78 languages), Silero VAD speech gating, and automatic paragraph breaks (`tinypar`).
- **Two-Stage Dictation Pipeline**:
  - **Live streaming** while speaking (real-time waveform HUD + open/committed preview + progressive `tinylid` auto-LID switching with PCM replay).
  - **Full-context second pass** on stop (`beam=4`) for maximum accuracy.
- **Tier 1 Deterministic Cleanup (< 1 ms, Always Offline)**:
  - Multilingual filler removal (`um`, `uh`, `like`, `you know`, etc.), stutter collapse, spoken formatting commands (`new line`, `new paragraph`, `bullet point`, `scratch that`), personal dictionary canonicalization + acoustic `ContextGraph` biasing, voice snippets/macros, and per-app tone styling (`chat`, `email`, `code`, `terminal`).
- **Tier 2 Optional Offline Smart Polish & Command Mode (`murmur-llm`)**:
  - Zero-latency deterministic backtracking (`"Tuesday actually Wednesday"` → `"Wednesday"`).
  - Strict localhost-only OpenAI-compatible local SLM backend (`127.0.0.1` / `::1` only — never calls remote hosts) supporting curated multilingual GGUF models (`Qwen3-0.6B`, `Gemma-3-1B`, `Qwen3-1.7B`) via `llama-server` or Ollama for grammar polish and **Command Mode** rewriting of selected text.
- **Privacy by Architecture**: All audio, transcripts, SQLite history, dictionary entries, and models remain strictly on device.

---

## Supported Platforms

| Platform | Implementation | Key OS Features |
|---|---|---|
| **macOS** (13+, Apple Silicon & Intel) | `apps/desktop` (Tauri v2 + Rust) | Global hotkey (`Alt+Space`), floating HUD pill, `CGEvent` clipboard-preserving paste, Accessibility window-title biasing, menu bar tray |
| **Windows** (10/11, x64 & ARM64) | `apps/desktop` (Tauri v2 + Rust) | Global hotkey, floating HUD pill, `SendInput` paste (`Ctrl+V` / `Ctrl+Shift+V` in terminals) with `Win+V` clipboard-history exclusion |
| **Linux** (Wayland & X11) | `apps/desktop` + `murmur` CLI IPC | `wtype`/`wl-clipboard` (Wayland) & `xdotool` (X11), plus `murmur toggle` Unix socket IPC for Hyprland/Sway/GNOME/foot pedals |
| **Android** (10+) | `apps/android` (Kotlin + Jetpack Compose + UniFFI) | System-wide Voice IME (`InputMethodService`), optional Floating Bubble (`AccessibilityService`), Foreground Mic Service, big-core CPU pinning |
| **iOS / iPadOS** (16+) | `apps/ios` (SwiftUI + UniFFI XCFramework) | Two-process architecture: Container App (`AVAudioEngine` + ASR) + ultra-light `< 20 MiB` Keyboard Extension via App Group & Darwin IPC, Live Activity / Dynamic Island, Action Button App Intent |
| **Chrome / Edge / Brave / Firefox / ChromeOS** | `apps/extension` (Manifest V3 + WASM) | Runs `tinyasr` WebAssembly inside an MV3 Offscreen Document with IndexedDB model caching and floating caret mic injection into inputs, textareas, and `contenteditable` editors |

---

## Architecture

```text
murmur/
├── src/ & include/             # Embedded zero-dependency tinyasr ASR/LID/VAD/TinyPar engine (Apache-2.0)
├── models/
│   ├── manifest.json           # SHA-256 manifest for 3 core assets + 37 active packs (75 languages)
│   ├── silero_vad.onnx.gz      # Bundled Silero VAD (1.9 MiB)
│   ├── tinylid.bin.gz          # Bundled 78-language TinyLID (3.7 MiB)
│   └── tinypar.tpar.gz         # Bundled paragraph formatter (700 KiB)
├── crates/
│   ├── murmur-audio/           # Streaming Catmull-Rom 16 kHz resampler, RMS meter, replay buffer, WAV I/O
│   ├── murmur-models/          # Manifest router (BCP-47/aliases), SHA-256 downloader/cache, thread-safe LRU
│   ├── murmur-postprocess/     # Tier 1 cleanup: fillers, stutters, voice commands, dictionary, snippets, tone
│   ├── murmur-llm/             # Tier 2 backtracking + localhost-only offline SLM polish & Command Mode
│   ├── murmur-store/           # Local SQLite database (history, FTS/search, WPM stats, dictionary, snippets)
│   ├── murmur-engine/          # #![forbid(unsafe_code)] dictation orchestrator & progressive auto-LID
│   ├── murmur-desktop-os/      # cpal mic capture, foreground app context, safe paste, permissions, local IPC
│   ├── murmur-ffi/             # UniFFI 0.28 mobile bridge (Kotlin & Swift) + Android big-core pinning
│   └── murmur-cli/             # `murmur` CLI (models, transcribe, bench, dict, snippet, history, desktop IPC)
├── apps/
│   ├── desktop/                # Tauri v2 host (`src-tauri/`) + React/Vite/TypeScript Studio & HUD (`ui/`)
│   ├── android/                # Android Voice IME, Floating Bubble & Jetpack Compose app
│   ├── ios/                    # XcodeGen project: Container App, <20 MiB Keyboard Extension & Live Activity
│   └── extension/              # Offline Manifest V3 WebAssembly browser extension
├── web/                        # Prebuilt tinyasr WebAssembly SIMD binaries used by the browser extension
└── scripts/                    # Manifest generator & platform build scripts (Android, iOS, Extension)
```

---

## Language Packs (On-Demand Offline Download)

To keep this repository lightweight (~12 MiB instead of 1.7 GiB), only the 3 small core assets (`silero_vad.onnx.gz`, `tinylid.bin.gz`, `tinypar.tpar.gz`) and `models/manifest.json` are tracked in Git.

All **37 active INT4 Zipformer language packs (75 languages, ~30–38 MiB each)** are downloaded on demand with **SHA-256 verification** from HuggingFace (`https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models`) on first use — or unpacked completely offline if placed in `./models/`:

```bash
# List all 37 packs covering 75 languages
cargo run -p murmur-cli -- models list

# Resolve any BCP-47 tag or dialect alias (e.g. Tamil, Traditional Chinese, Kurmanji)
cargo run -p murmur-cli -- models resolve ta-IN
cargo run -p murmur-cli -- models resolve zh-TW

# Download/unpack & SHA-256 verify English or Tamil packs locally
cargo run -p murmur-cli -- models prepare en
cargo run -p murmur-cli -- models prepare ta
```

---

## Quick Start

### Prerequisites

- **Rust** (stable, edition 2024 support — `rustc >= 1.85`)
- **Node.js 22+** (for Desktop UI)
- **Linux desktop deps** (Ubuntu/Debian):
  ```bash
  sudo apt-get install -y \
    libwebkit2gtk-4.1-dev libgtk-3-dev libayatana-appindicator3-dev \
    librsvg2-dev libasound2-dev libxtst-dev libxdo-dev patchelf
  ```

### 1. Run Tests & CLI

```bash
# Run all workspace unit tests & doc tests
cargo test --workspace

# Transcribe a WAV file offline (full-context or simulated live streaming)
cargo run -p murmur-cli -- transcribe sample.wav --lang auto
cargo run -p murmur-cli -- transcribe sample.wav --lang ta --live
```

### 2. Build & Run Murmur Desktop (macOS / Windows / Linux)

```bash
# Build the React/Vite Studio & HUD UI
npm --prefix apps/desktop/ui install
npm --prefix apps/desktop/ui run build

# Run the native Tauri v2 desktop app
cargo run -p murmur-desktop

# Control a running desktop instance from any OS shortcut or foot pedal:
cargo run -p murmur-cli -- toggle
```

See [apps/desktop/README.md](apps/desktop/README.md) for macOS, Windows, and Linux Wayland/X11 setup notes.

### 3. Build Offline Browser Extensions (Chrome / Edge / Brave / Firefox / ChromeOS)

```bash
bash scripts/build-extension.sh
```

This generates both unpacked folders and store-ready `.zip` archives under `apps/extension/dist/`:
- **Chrome / Edge / Brave / ChromeOS**: Load `apps/extension/dist/chrome/` via `chrome://extensions` → **Developer mode** → **Load unpacked** (or upload `murmur-extension-chrome-v0.1.0.zip`).
- **Firefox**: Load `apps/extension/dist/firefox/manifest.json` via `about:debugging#/runtime/this-firefox` → **Load Temporary Add-on** (or upload `murmur-extension-firefox-v0.1.0.zip`).

### 4. Build Mobile Apps (Android & iOS)

```bash
# Android (requires Android NDK & cargo-ndk):
bash scripts/build-android.sh
cd apps/android && ./gradlew assembleRelease bundleRelease

# iOS / iPadOS (requires macOS, Xcode, xcodegen, and aarch64-apple-ios targets):
bash scripts/build-ios.sh
cd apps/ios && xcodegen generate
```

### 5. Automated Multi-Platform Releases (GitHub Actions)

Tagging a release (e.g. `git tag v0.1.0 && git push origin v0.1.0`) or triggering `.github/workflows/release.yml` via `workflow_dispatch` builds and publishes artifacts with `SHA256SUMS.txt` across all 6 platforms:
- **macOS Universal** (`.dmg` + universal `murmur` CLI) — optional `APPLE_CERTIFICATE`, `APPLE_CERTIFICATE_PASSWORD`, `APPLE_SIGNING_IDENTITY`, `APPLE_ID`, `APPLE_PASSWORD`, `APPLE_TEAM_ID` secrets for signing & notarization
- **Windows x64 & ARM64** (`.msi`, NSIS `.exe`, `murmur.exe`)
- **Linux x86_64 & ARM64** (`.deb`, `.AppImage`, `murmur`)
- **Android ARM64 + ARMv7** (`.apk`, `.aab`) — optional `MURMUR_KEYSTORE_BASE64`, `MURMUR_KEYSTORE_PASSWORD`, `MURMUR_KEY_ALIAS`, `MURMUR_KEY_PASSWORD` secrets
- **iOS / iPadOS** (`MurmurCore.xcframework.zip` + `.xcarchive.zip`)
- **Browser Extensions** (`murmur-extension-chrome-v*.zip` + `murmur-extension-firefox-v*.zip`)

### 6. Local Build & GitHub Release Upload (No GitHub Actions Required)

If GitHub Actions metered usage is exhausted (or you want to build and publish directly from your own machine), use [`scripts/local-release.sh`](scripts/local-release.sh) (Linux / macOS) or [`scripts/local-release.ps1`](scripts/local-release.ps1) (Windows). Both scripts require an authenticated [`gh`](https://cli.github.com/) CLI and automatically **merge** newly built artifacts with any assets already on the GitHub Release so `SHA256SUMS.txt` and release notes stay complete across platforms:

```bash
# Linux / macOS — build all targets supported on this host (dry run)
bash scripts/local-release.sh --tag v0.1.0

# Build & upload to GitHub Release v0.1.0 (merges with existing release assets)
bash scripts/local-release.sh --tag v0.1.0 --upload

# Build specific targets only (desktop, cli, android, ios, extension, windows)
bash scripts/local-release.sh --tag v0.1.0 --targets desktop,cli,android,extension --upload

# Cross-compile Windows x64 NSIS installer (.exe) + CLI from Linux/macOS (requires cargo-xwin + nsis + lld)
bash scripts/local-release.sh --tag v0.1.0 --targets windows --upload

# Mark the release as published (remove Draft status) once all platforms are uploaded
bash scripts/local-release.sh --tag v0.1.0 --skip-build --upload --publish
```

```powershell
# Windows (PowerShell) — build MSI/NSIS installers + CLI and merge into Release v0.1.0
.\scripts\local-release.ps1 -Tag v0.1.0 -Upload
```

---

## License & Attribution

Murmur is licensed under the **[Apache License 2.0](LICENSE)**.

This project builds on top of the open-source **[tinyasr](https://github.com/dkaraush/tinyasr)** speech recognition engine and **[TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)** quantized multilingual models (Apache License 2.0). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full upstream credits, dataset licenses (YODAS v3 CC BY 3.0, Silero VAD MIT, kotib.ai), and component attributions.
