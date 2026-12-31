#!/usr/bin/env python3
"""Generate structured, annotated GitHub Release notes and SHA256SUMS.txt for Murmur.

Reads:
- Git annotated tag message (if present for the target tag)
- Every release artifact in `--artifacts-dir`
- Per-platform CI job statuses (passed via `--job-status name=result`)

Produces:
- `<artifacts-dir>/SHA256SUMS.txt`
- Markdown release notes written to `--output` with per-asset platform annotations,
  file sizes, SHA-256 hashes, quick install guidance, and git changelog since the previous tag.
"""

from __future__ import annotations

import argparse
import hashlib
import pathlib
import subprocess
import sys


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def human_size(num_bytes: int) -> str:
    size = float(num_bytes)
    for unit in ("B", "KiB", "MiB", "GiB"):
        if size < 1024.0 or unit == "GiB":
            return f"{size:.1f} {unit}" if unit != "B" else f"{int(size)} B"
        size /= 1024.0
    return f"{num_bytes} B"


def classify_artifact(name: str) -> tuple[str, str, str]:
    """Return (platform_label, architecture_label, annotation_note)."""
    lower = name.lower()

    if lower.endswith(".dmg"):
        arch = "Universal (Apple Silicon + Intel)" if "universal" in lower else (
            "Apple Silicon (arm64)" if "aarch64" in lower or "arm64" in lower else "macOS"
        )
        return (
            "macOS 13+",
            arch,
            "Drag **Murmur.app** to Applications; grant Microphone & Accessibility permissions.",
        )

    if lower.endswith(".msi"):
        arch = "ARM64" if "arm64" in lower or "aarch64" in lower else "x64"
        return (
            "Windows 10/11",
            arch,
            "Standard Windows MSI installer (bundles core VAD/LID/TinyPar models).",
        )

    if lower.endswith(".exe"):
        arch = "ARM64" if "arm64" in lower or "aarch64" in lower else "x64"
        return (
            "Windows 10/11",
            arch,
            "NSIS setup installer (per-user install, no admin required).",
        )

    if lower.endswith(".appimage"):
        arch = "ARM64" if "arm64" in lower or "aarch64" in lower else "x86_64"
        return (
            "Linux (Wayland & X11)",
            arch,
            "Portable AppImage (`chmod +x` and run; install `wtype wl-clipboard` on Wayland or `xdotool` on X11).",
        )

    if lower.endswith(".deb"):
        arch = "ARM64" if "arm64" in lower or "aarch64" in lower else "x86_64"
        return (
            "Linux (Debian / Ubuntu)",
            arch,
            "Install via `sudo apt install ./<file>.deb`.",
        )

    if lower.endswith(".apk"):
        signed = "Unsigned release APK (sign before Play/sideload)" if "unsigned" in lower else "Signed Android APK"
        return (
            "Android 10+ (API 29+)",
            "ARM64 + ARMv7",
            f"{signed} — includes Voice Keyboard (IME) & optional Floating Bubble.",
        )

    if lower.endswith(".aab"):
        return (
            "Android 10+ (Google Play)",
            "ARM64 + ARMv7",
            "Android App Bundle for Google Play Console upload.",
        )

    if "xcframework" in lower and lower.endswith(".zip"):
        return (
            "iOS / iPadOS 17+ SDK",
            "ARM64 (Device + Simulator)",
            "Prebuilt `MurmurCore.xcframework` Rust UniFFI static library.",
        )

    if "xcarchive" in lower and lower.endswith(".zip"):
        return (
            "iOS / iPadOS 17+",
            "ARM64",
            "Unsigned Xcode archive (Container App + `< 20 MiB` Keyboard Extension + Live Activity); re-sign with your Apple Team for TestFlight/App Store.",
        )

    if "extension-chrome" in lower and lower.endswith(".zip"):
        return (
            "Chrome / Edge / Brave / ChromeOS",
            "WebAssembly (MV3)",
            "Unzip and load via `chrome://extensions` → Developer mode → Load unpacked (or upload to Chrome Web Store).",
        )

    if "extension-firefox" in lower and lower.endswith(".zip"):
        return (
            "Firefox 121+",
            "WebAssembly (MV3)",
            "Load via `about:debugging` → Load Temporary Add-on (or submit to addons.mozilla.org).",
        )

    if "murmur-cli" in lower:
        if "universal-apple-darwin" in lower:
            plat, arch = "macOS CLI", "Universal (arm64 + x64)"
        elif "apple-darwin" in lower:
            plat = "macOS CLI"
            arch = "Apple Silicon (arm64)" if "aarch64" in lower or "arm64" in lower else "Intel (x64)"
        elif "windows" in lower:
            plat = "Windows CLI"
            arch = "ARM64" if "aarch64" in lower else "x64"
        elif "linux" in lower:
            plat = "Linux CLI"
            arch = "ARM64" if "aarch64" in lower else "x86_64"
        else:
            plat, arch = "CLI Binary", "Native"
        return (
            plat,
            arch,
            "Standalone `murmur` CLI (offline transcription, model prep, dictionary, and `murmur toggle` IPC).",
        )

    if lower == "sha256sums.txt":
        return (
            "Verification",
            "All Platforms",
            "SHA-256 checksums for every artifact in this release (`sha256sum -c SHA256SUMS.txt`).",
        )

    return ("Other", "—", "Release asset.")


def run_git(args: list[str]) -> str:
    try:
        out = subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL, text=True)
        return out.strip()
    except Exception:
        return ""


def get_tag_annotation(tag: str) -> str:
    # For annotated tags, %(contents) returns the tag message; lightweight tags return commit message.
    obj_type = run_git(["cat-file", "-t", f"refs/tags/{tag}"])
    if obj_type == "tag":
        return run_git(["tag", "-l", "--format=%(contents)", tag])
    return ""


def get_changelog(tag: str) -> str:
    prev_tag = run_git(["describe", "--tags", "--abbrev=0", f"{tag}^"])
    if prev_tag:
        log = run_git(["log", f"{prev_tag}..{tag}", "--pretty=format:- %s (`%h`)"])
        header = f"Changes since `{prev_tag}`"
    else:
        log = run_git(["log", "-n", "20", "--pretty=format:- %s (`%h`)"])
        header = "Included Commits"
    if not log:
        return ""
    return f"### {header}\n\n{log}\n"


def status_badge(result: str) -> str:
    r = result.lower()
    if r == "success":
        return "✅ Succeeded"
    if r == "failure":
        return "❌ Failed"
    if r == "cancelled":
        return "⚠️ Cancelled"
    if r == "skipped":
        return "⏭️ Skipped"
    return f"ℹ️ {result}"


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate annotated Murmur release notes & SHA256SUMS.txt")
    parser.add_argument("--tag", required=True, help="Release tag (e.g. v0.1.0)")
    parser.add_argument("--artifacts-dir", required=True, type=pathlib.Path)
    parser.add_argument("--output", required=True, type=pathlib.Path)
    parser.add_argument("--is-draft", action="store_true", help="Mark release notes with partial/draft warning")
    parser.add_argument(
        "--job-status",
        action="append",
        default=[],
        help="Platform build status in key=value form (e.g. desktop=success)",
    )
    args = parser.parse_args()

    artifacts_dir: pathlib.Path = args.artifacts_dir
    if not artifacts_dir.is_dir():
        print(f"error: artifacts directory not found: {artifacts_dir}", file=sys.stderr)
        return 1

    # Gather all files excluding any pre-existing SHA256SUMS.txt, then write fresh SHA256SUMS.txt.
    files = sorted(
        p for p in artifacts_dir.iterdir() if p.is_file() and p.name != "SHA256SUMS.txt"
    )
    checksums: dict[str, str] = {}
    sums_lines: list[str] = []
    for p in files:
        digest = sha256_file(p)
        checksums[p.name] = digest
        sums_lines.append(f"{digest}  {p.name}")

    sums_path = artifacts_dir / "SHA256SUMS.txt"
    sums_path.write_text("\n".join(sums_lines) + ("\n" if sums_lines else ""), encoding="utf-8")

    tag_annotation = get_tag_annotation(args.tag)
    changelog = get_changelog(args.tag)

    lines: list[str] = []
    lines.append(f"# Murmur {args.tag}")
    lines.append("")
    if args.is_draft:
        lines.append(
            "> **Draft Release**: One or more platform build jobs did not complete cleanly. "
            "Review the Platform Build Status table below before publishing publicly."
        )
        lines.append("")

    if tag_annotation:
        lines.append("## Release Annotation")
        lines.append("")
        lines.append(tag_annotation)
        lines.append("")
    else:
        lines.append(
            "100% offline, privacy-first multilingual voice dictation across **75 languages** "
            "(powered by embedded `tinyasr` INT4 Zipformer models + `tinylid` + Silero VAD + `tinypar`)."
        )
        lines.append("")

    if args.job_status:
        lines.append("## Platform Build Status")
        lines.append("")
        lines.append("| Platform Job | Status |")
        lines.append("| :--- | :--- |")
        for entry in args.job_status:
            if "=" in entry:
                k, v = entry.split("=", 1)
                lines.append(f"| **{k}** | {status_badge(v)} |")
        lines.append("")

    lines.append("## Release Artifacts & Annotations")
    lines.append("")
    if files:
        lines.append("| Artifact | Platform | Architecture | Size | SHA-256 (prefix) | Notes |")
        lines.append("| :--- | :--- | :--- | ---: | :--- | :--- |")
        for p in files:
            plat, arch, note = classify_artifact(p.name)
            digest = checksums[p.name]
            lines.append(
                f"| `{p.name}` | {plat} | {arch} | {human_size(p.stat().st_size)} | `{digest[:12]}` | {note} |"
            )
        lines.append(
            f"| `SHA256SUMS.txt` | Verification | All Platforms | {human_size(sums_path.stat().st_size)} | — | Verify all downloads with `sha256sum -c SHA256SUMS.txt` |"
        )
    else:
        lines.append("_No release artifacts were collected for this run._")
    lines.append("")

    lines.append("## Offline Language Packs (75 Languages)")
    lines.append("")
    lines.append(
        "Desktop installers bundle the core `silero_vad`, `tinylid`, and `tinypar` assets. "
        "All 37 language packs (~30–38 MiB each, covering 75 languages including English, Tamil, Hindi, "
        "Telugu, Kannada, Malayalam, Arabic, Chinese, Japanese, Korean, and European languages) "
        "are downloaded on demand with SHA-256 verification on first use or prepared offline via `murmur models prepare <lang>`."
    )
    lines.append("")

    if changelog:
        lines.append(changelog)

    args.output.write_text("\n".join(lines), encoding="utf-8")
    print(f"Generated annotated release notes ({len(files)} artifacts) -> {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
