# Third-Party Notices & Attributions

Murmur is licensed under the Apache License, Version 2.0 (see `LICENSE`).
It incorporates and builds upon the following open-source projects, models, and datasets:

## 1. tinyasr & TinyASR Models
- **Source**: https://github.com/dkaraush/tinyasr
- **Model Weights**: https://huggingface.co/TelegramMessenger/TinyASR
- **License**: Apache License 2.0
- **Included Files**: Core Rust ASR/LID/VAD/TinyPar engine (`src/`, `include/`, `web/`), `models/silero_vad.onnx.gz`, `models/tinylid.bin.gz`, `models/tinypar.tpar.gz`, and on-demand quantized `.tzf.gz` acoustic models downloaded via `models/manifest.json`.
- **Notes**: `tinyasr`'s core library (`src/`, `include/`) is preserved intact under Apache-2.0; Murmur extends it with higher-level workspace crates (`crates/murmur-*`) and cross-platform applications (`apps/*`).

## 2. Training Datasets & Model Partners (via TinyASR)
- **YODAS v3** (ESPnet): https://huggingface.co/datasets/espnet/yodas3 — licensed under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).
- **Uzbek Model Attribution**: Trained by upstream TinyASR in collaboration with [kotib.ai](https://kotib.ai/).

## 3. Silero VAD
- **Source**: https://github.com/snakers4/silero-vad
- **License**: MIT License
- **Usage**: Bundled as `models/silero_vad.onnx.gz` for voice activity detection and speech-gated language identification.

## 4. Key Runtime & Framework Dependencies
- **Tauri v2** (Apache-2.0 / MIT) — cross-platform desktop host (`apps/desktop`)
- **UniFFI** (MPL-2.0) — Kotlin & Swift FFI code generation (`crates/murmur-ffi`)
- **cpal**, **arboard**, **rusqlite** (SQLite public domain), **ureq**, **serde**, **clap**, **sha2**, **flate2** — Rust ecosystem crates under their respective MIT / Apache-2.0 licenses.
