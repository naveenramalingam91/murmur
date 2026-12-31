#!/usr/bin/env bash
# Local multi-platform build & GitHub Release uploader for Murmur.
#
# Use this whenever GitHub Actions metered usage is exhausted or you want to
# build and upload release artifacts directly from your own Linux/macOS machine.
#
# Examples:
#   # Build all targets supported on this host OS (dry run, no upload)
#   bash scripts/local-release.sh --tag v0.1.0
#
#   # Build and upload to GitHub Release v0.1.0 (merges with existing assets)
#   bash scripts/local-release.sh --tag v0.1.0 --upload
#
#   # Build specific targets only and upload
#   bash scripts/local-release.sh --tag v0.1.0 --targets desktop,cli,extension --upload
#
#   # Publish (undraft) an existing release after all platforms are uploaded
#   bash scripts/local-release.sh --tag v0.1.0 --skip-build --upload --publish

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# ---------------------------------------------------------------------------
# Defaults & CLI parsing
# ---------------------------------------------------------------------------
TAG=""
REPO=""
TARGETS="auto"
OUT_DIR="$ROOT/release-out"
UPLOAD=false
MERGE=true
PUBLISH=false
FORCE_DRAFT=false
SKIP_BUILD=false
CLEAN=false
CONTINUE_ON_ERROR=false
MACOS_UNIVERSAL="${MURMUR_MACOS_UNIVERSAL:-auto}"

usage() {
  cat <<'EOF'
Usage: scripts/local-release.sh [options]

Options:
  --tag <tag>           Release tag (e.g. v0.1.0). Defaults to HEAD tag or Cargo.toml version.
  --repo <owner/repo>   GitHub repo (auto-detected from git remote origin).
  --targets <list>      Comma-separated targets: auto, all, desktop, cli, android, ios, extension, windows
                        (default: auto -> builds targets supported by host OS & installed SDKs;
                        windows cross-compiles Windows x64 NSIS .exe + CLI via cargo-xwin & nsis).
  --out-dir <dir>       Staging directory for built artifacts (default: ./release-out).
  --upload              Create or update the GitHub Release via `gh` CLI.
  --no-merge            Do not download/merge existing release assets into SHA256SUMS & notes.
  --draft               Force the GitHub Release to stay/be created as a Draft.
  --publish             Publish the GitHub Release (mark draft=false).
  --skip-build          Skip building; re-merge, regenerate notes/checksums, and upload.
  --clean               Remove --out-dir before starting.
  --continue-on-error   Continue building remaining targets if one target fails.
  -h, --help            Show this help message.

Environment variables:
  MURMUR_TAURI_BUNDLES       Override Tauri --bundles (default: deb,appimage on Linux; dmg on macOS)
  MURMUR_MACOS_UNIVERSAL     true|false|auto (default: auto; builds universal-apple-darwin if both targets installed)
  MURMUR_KEYSTORE_PATH       Path to Android release keystore (.jks) for signed APK/AAB
  MURMUR_KEYSTORE_BASE64     Base64-encoded Android release keystore (decoded to temp file if PATH unset)
  MURMUR_KEYSTORE_PASSWORD   Android keystore password
  MURMUR_KEY_ALIAS           Android key alias
  MURMUR_KEY_PASSWORD        Android key password
  APPLE_CERTIFICATE, APPLE_CERTIFICATE_PASSWORD, APPLE_SIGNING_IDENTITY,
  APPLE_ID, APPLE_PASSWORD, APPLE_TEAM_ID   Optional macOS signing/notarization env vars
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    --targets) TARGETS="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --upload) UPLOAD=true; shift ;;
    --no-merge) MERGE=false; shift ;;
    --draft) FORCE_DRAFT=true; shift ;;
    --publish) PUBLISH=true; shift ;;
    --skip-build) SKIP_BUILD=true; shift ;;
    --clean) CLEAN=true; shift ;;
    --continue-on-error) CONTINUE_ON_ERROR=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; }

# ---------------------------------------------------------------------------
# Detect host OS, arch, tag, and repo
# ---------------------------------------------------------------------------
UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"

case "$UNAME_S" in
  Linux)  HOST_OS="linux" ;;
  Darwin) HOST_OS="macos" ;;
  MINGW*|MSYS*|CYGWIN*) HOST_OS="windows" ;;
  *) err "Unsupported host OS: $UNAME_S"; exit 1 ;;
esac

case "$UNAME_M" in
  x86_64|amd64)   HOST_ARCH="x86_64" ;;
  arm64|aarch64)  HOST_ARCH="aarch64" ;;
  *) err "Unsupported host arch: $UNAME_M"; exit 1 ;;
esac

if [[ "$HOST_OS" == "linux" ]]; then
  RUST_HOST_TARGET="${HOST_ARCH}-unknown-linux-gnu"
elif [[ "$HOST_OS" == "macos" ]]; then
  RUST_HOST_TARGET="${HOST_ARCH}-apple-darwin"
else
  RUST_HOST_TARGET="${HOST_ARCH}-pc-windows-msvc"
fi

if [[ -z "$TAG" ]]; then
  TAG="$(git describe --tags --exact-match 2>/dev/null || true)"
fi
if [[ -z "$TAG" ]]; then
  CARGO_VER="$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$ROOT/Cargo.toml" | head -n 1)"
  TAG="v${CARGO_VER:-0.1.0}"
fi

if [[ -z "$REPO" ]]; then
  ORIGIN_URL="$(git remote get-url origin 2>/dev/null || true)"
  if [[ "$ORIGIN_URL" =~ github\.com[:/]([^/]+/[^/.]+)(\.git)?$ ]]; then
    REPO="${BASH_REMATCH[1]}"
  fi
fi

# Detect Android SDK / NDK availability
detect_android_sdk() {
  local sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
  if [[ -z "$sdk" ]]; then
    for candidate in /opt/android-sdk "$HOME/Android/Sdk" "$HOME/Library/Android/sdk"; do
      if [[ -d "$candidate" ]]; then
        sdk="$candidate"
        break
      fi
    done
  fi
  if [[ -n "$sdk" && -d "$sdk" ]]; then
    export ANDROID_HOME="$sdk"
    export ANDROID_SDK_ROOT="$sdk"
    if [[ -z "${ANDROID_NDK_HOME:-}" && -d "$sdk/ndk" ]]; then
      local latest_ndk
      latest_ndk="$(ls -1 "$sdk/ndk" | sort -V | tail -n 1 || true)"
      if [[ -n "$latest_ndk" && -d "$sdk/ndk/$latest_ndk" ]]; then
        export ANDROID_NDK_HOME="$sdk/ndk/$latest_ndk"
      fi
    fi
  fi
}

detect_android_sdk

# Resolve targets list
resolve_targets() {
  if [[ "$TARGETS" == "auto" ]]; then
    local list=("desktop" "cli" "extension")
    if [[ -n "${ANDROID_NDK_HOME:-}" ]] && command -v cargo-ndk >/dev/null 2>&1; then
      list+=("android")
    fi
    if [[ "$HOST_OS" == "macos" ]] && command -v xcodebuild >/dev/null 2>&1 && command -v xcodegen >/dev/null 2>&1; then
      list+=("ios")
    fi
    local IFS=,
    echo "${list[*]}"
  elif [[ "$TARGETS" == "all" ]]; then
    if [[ "$HOST_OS" == "macos" ]]; then
      echo "desktop,cli,android,ios,extension"
    else
      echo "desktop,cli,android,extension"
    fi
  else
    echo "$TARGETS"
  fi
}

RESOLVED_TARGETS="$(resolve_targets)"

log "Murmur Local Release Builder"
echo "  Host:    ${HOST_OS}/${HOST_ARCH} (${RUST_HOST_TARGET})"
echo "  Tag:     ${TAG}"
echo "  Repo:    ${REPO:-<not detected>}"
echo "  Targets: ${RESOLVED_TARGETS}"
echo "  Out dir: ${OUT_DIR}"
echo "  Upload:  ${UPLOAD} (merge=${MERGE}, publish=${PUBLISH}, force_draft=${FORCE_DRAFT})"

if [[ "$CLEAN" == "true" ]]; then
  rm -rf "$OUT_DIR"
fi
mkdir -p "$OUT_DIR"

BUILT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/murmur-built.XXXXXX")"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/murmur-stage.XXXXXX")"
TEMP_KEYSTORE=""
cleanup() {
  rm -rf "$BUILT_DIR" "$STAGE_DIR"
  if [[ -n "$TEMP_KEYSTORE" && -f "$TEMP_KEYSTORE" ]]; then
    rm -f "$TEMP_KEYSTORE"
  fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Target builders
# ---------------------------------------------------------------------------
build_desktop_ui() {
  if [[ "${DESKTOP_UI_BUILT:-false}" == "true" ]]; then
    return 0
  fi
  log "Building Desktop UI (apps/desktop/ui)..."
  (
    cd "$ROOT/apps/desktop/ui"
    if [[ ! -d node_modules ]]; then
      npm ci
    fi
    npm run build
  )
  DESKTOP_UI_BUILT=true
}

determine_macos_target() {
  if [[ "$MACOS_UNIVERSAL" == "true" ]]; then
    echo "universal-apple-darwin"
    return
  fi
  if [[ "$MACOS_UNIVERSAL" == "false" ]]; then
    echo "$RUST_HOST_TARGET"
    return
  fi
  local installed
  installed="$(rustup target list --installed 2>/dev/null || true)"
  if echo "$installed" | grep -q '^aarch64-apple-darwin$' && echo "$installed" | grep -q '^x86_64-apple-darwin$'; then
    echo "universal-apple-darwin"
  else
    echo "$RUST_HOST_TARGET"
  fi
}

build_desktop() {
  build_desktop_ui
  local tauri_target="$RUST_HOST_TARGET"
  local bundles="${MURMUR_TAURI_BUNDLES:-}"

  if [[ "$HOST_OS" == "macos" ]]; then
    tauri_target="$(determine_macos_target)"
    bundles="${bundles:-dmg}"
  elif [[ "$HOST_OS" == "linux" ]]; then
    bundles="${bundles:-deb,appimage}"
  else
    bundles="${bundles:-msi,nsis}"
  fi

  log "Building Tauri v2 Desktop Installer (target=${tauri_target}, bundles=${bundles})..."
  (
    cd "$ROOT/apps/desktop/src-tauri"
    if [[ "$HOST_OS" == "macos" && -z "${APPLE_SIGNING_IDENTITY:-}" && -z "${APPLE_CERTIFICATE:-}" ]]; then
      # Ad-hoc sign the .app bundle so macOS TCC binds Info.plist & sealed resources
      # instead of re-prompting for Microphone/Accessibility on every launch.
      export APPLE_SIGNING_IDENTITY="-"
    fi
    APPIMAGE_EXTRACT_AND_RUN=1 npx --yes @tauri-apps/cli@2 build \
      --target "$tauri_target" \
      --bundles "$bundles"
  )

  local bundle_dir="$ROOT/target/${tauri_target}/release/bundle"
  local count=0
  if [[ -d "$bundle_dir" ]]; then
    while IFS= read -r -d '' f; do
      cp "$f" "$BUILT_DIR/"
      cp "$f" "$OUT_DIR/"
      ok "Packaged $(basename "$f")"
      count=$((count + 1))
    done < <(find "$bundle_dir" -maxdepth 2 -type f \( \
      -name '*.dmg' -o -name '*.msi' -o -name '*.exe' -o -name '*.AppImage' -o -name '*.deb' \
    \) ! -name 'linuxdeploy*' -print0)
  fi

  if [[ "$count" -eq 0 ]]; then
    err "No desktop installer bundles found under $bundle_dir"
    return 1
  fi
}

build_cli() {
  if [[ "$HOST_OS" == "macos" && "$(determine_macos_target)" == "universal-apple-darwin" ]]; then
    log "Building universal macOS murmur CLI binary..."
    cargo build --release --target aarch64-apple-darwin -p murmur-cli
    cargo build --release --target x86_64-apple-darwin -p murmur-cli
    mkdir -p "$ROOT/target/universal-apple-darwin/release"
    lipo -create \
      "$ROOT/target/aarch64-apple-darwin/release/murmur" \
      "$ROOT/target/x86_64-apple-darwin/release/murmur" \
      -output "$ROOT/target/universal-apple-darwin/release/murmur"
    local archive="murmur-cli-universal-apple-darwin.tar.gz"
    tar -czf "$BUILT_DIR/$archive" -C "$ROOT/target/universal-apple-darwin/release" murmur
    cp "$BUILT_DIR/$archive" "$OUT_DIR/$archive"
    ok "Packaged $archive"
  else
    log "Building standalone murmur CLI binary (${RUST_HOST_TARGET})..."
    cargo build --release --target "$RUST_HOST_TARGET" -p murmur-cli
    local bin_dir="$ROOT/target/${RUST_HOST_TARGET}/release"
    if [[ -f "$bin_dir/murmur" ]]; then
      local archive="murmur-cli-${RUST_HOST_TARGET}.tar.gz"
      tar -czf "$BUILT_DIR/$archive" -C "$bin_dir" murmur
      cp "$BUILT_DIR/$archive" "$OUT_DIR/$archive"
      ok "Packaged $archive"
    elif [[ -f "$bin_dir/murmur.exe" ]]; then
      local archive="murmur-cli-${RUST_HOST_TARGET}.zip"
      (cd "$bin_dir" && zip -q "$BUILT_DIR/$archive" murmur.exe)
      cp "$BUILT_DIR/$archive" "$OUT_DIR/$archive"
      ok "Packaged $archive"
    else
      err "murmur CLI binary not found in $bin_dir"
      return 1
    fi
  fi
}

build_android() {
  if [[ -z "${ANDROID_HOME:-}" || ! -d "${ANDROID_HOME}" ]]; then
    err "ANDROID_HOME / ANDROID_SDK_ROOT not found. Install Android SDK first."
    return 1
  fi
  if [[ -z "${ANDROID_NDK_HOME:-}" || ! -d "${ANDROID_NDK_HOME}" ]]; then
    err "ANDROID_NDK_HOME not found. Install NDK (e.g. sdkmanager 'ndk;27.2.12479018')."
    return 1
  fi
  if ! command -v cargo-ndk >/dev/null 2>&1; then
    err "cargo-ndk not found. Install via: cargo install cargo-ndk --locked"
    return 1
  fi

  # Ensure Rust Android targets are installed
  local target_triple
  for target_triple in aarch64-linux-android armv7-linux-androideabi; do
    if ! rustup target list --installed | grep -q "^${target_triple}$"; then
      log "Installing Rust target ${target_triple}..."
      rustup target add "$target_triple"
    fi
  done

  log "Building Android Rust UniFFI JNI libs & Kotlin bindings..."
  bash "$ROOT/scripts/build-android.sh"

  local signed="false"
  if [[ -n "${MURMUR_KEYSTORE_PATH:-}" && -f "${MURMUR_KEYSTORE_PATH}" ]]; then
    signed="true"
  elif [[ -n "${MURMUR_KEYSTORE_BASE64:-}" ]]; then
    TEMP_KEYSTORE="$(mktemp "${TMPDIR:-/tmp}/murmur-release.XXXXXX.jks")"
    printf '%s' "$MURMUR_KEYSTORE_BASE64" | base64 -d > "$TEMP_KEYSTORE"
    export MURMUR_KEYSTORE_PATH="$TEMP_KEYSTORE"
    signed="true"
  else
    warn "No MURMUR_KEYSTORE_PATH / MURMUR_KEYSTORE_BASE64 set; building unsigned release APK/AAB."
  fi

  log "Building Android Release APK & AAB (version=${TAG}, signed=${signed})..."
  (
    cd "$ROOT/apps/android"
    chmod +x gradlew
    MURMUR_VERSION_NAME="${TAG#v}" ./gradlew assembleRelease bundleRelease --no-daemon
  )

  local suffix=""
  if [[ "$signed" != "true" ]]; then
    suffix="-unsigned"
  fi

  local apk aab
  apk="$(find "$ROOT/apps/android/app/build/outputs/apk/release" -maxdepth 2 -name '*.apk' | head -n 1 || true)"
  aab="$(find "$ROOT/apps/android/app/build/outputs/bundle/release" -maxdepth 2 -name '*.aab' | head -n 1 || true)"

  local count=0
  if [[ -n "$apk" && -f "$apk" ]]; then
    local name="murmur-android-${TAG}-arm64-armv7${suffix}.apk"
    cp "$apk" "$BUILT_DIR/$name"
    cp "$apk" "$OUT_DIR/$name"
    ok "Packaged $name"
    count=$((count + 1))
  fi
  if [[ -n "$aab" && -f "$aab" ]]; then
    local name="murmur-android-${TAG}-arm64-armv7${suffix}.aab"
    cp "$aab" "$BUILT_DIR/$name"
    cp "$aab" "$OUT_DIR/$name"
    ok "Packaged $name"
    count=$((count + 1))
  fi

  if [[ "$count" -eq 0 ]]; then
    err "No Android APK or AAB produced"
    return 1
  fi
}

build_ios() {
  if [[ "$HOST_OS" != "macos" ]]; then
    err "iOS builds require macOS with Xcode and xcodegen."
    return 1
  fi
  local target_triple
  for target_triple in aarch64-apple-ios aarch64-apple-ios-sim; do
    if ! rustup target list --installed | grep -q "^${target_triple}$"; then
      log "Installing Rust target ${target_triple}..."
      rustup target add "$target_triple"
    fi
  done

  log "Building MurmurCore.xcframework & Swift UniFFI bindings..."
  bash "$ROOT/scripts/build-ios.sh"

  log "Generating Xcode project & building unsigned iOS archive..."
  (
    cd "$ROOT/apps/ios"
    xcodegen generate
    xcodebuild \
      -project MurmurIOS.xcodeproj \
      -scheme MurmurApp \
      -configuration Release \
      -destination 'generic/platform=iOS' \
      -archivePath "$PWD/build/MurmurIOS.xcarchive" \
      CODE_SIGNING_ALLOWED=NO \
      CODE_SIGNING_REQUIRED=NO \
      archive
  )

  local fw_zip="MurmurCore-${TAG}.xcframework.zip"
  local arch_zip="MurmurIOS-${TAG}-unsigned.xcarchive.zip"
  (cd "$ROOT/apps/ios/Frameworks" && zip -qr "$BUILT_DIR/$fw_zip" MurmurCore.xcframework)
  (cd "$ROOT/apps/ios/build" && zip -qr "$BUILT_DIR/$arch_zip" MurmurIOS.xcarchive)
  cp "$BUILT_DIR/$fw_zip" "$OUT_DIR/$fw_zip"
  cp "$BUILT_DIR/$arch_zip" "$OUT_DIR/$arch_zip"
  ok "Packaged $fw_zip and $arch_zip"
}

build_extension() {
  log "Building & verifying Chrome + Firefox MV3 browser extensions..."
  bash "$ROOT/scripts/build-extension.sh"
  node -e '
    const fs = require("fs");
    eval(fs.readFileSync("apps/extension/postprocess.js", "utf8"));
    const out = globalThis.MurmurPostprocess.cleanTranscript("Um, I I think, uh, meet on new line bullet point Friday", { language: "en" });
    if (out !== "I think meet on\n- Friday") throw new Error("unexpected: " + JSON.stringify(out));
  '
  local count=0
  local z
  for z in "$ROOT"/apps/extension/dist/*.zip; do
    [[ -f "$z" ]] || continue
    cp "$z" "$BUILT_DIR/"
    cp "$z" "$OUT_DIR/"
    ok "Packaged $(basename "$z")"
    count=$((count + 1))
  done
  if [[ "$count" -eq 0 ]]; then
    err "No browser extension zip files produced"
    return 1
  fi
}

build_windows() {
  local win_target="${MURMUR_WINDOWS_TARGET:-x86_64-pc-windows-msvc}"
  if ! command -v cargo-xwin >/dev/null 2>&1; then
    err "cargo-xwin is required to cross-compile Windows from ${HOST_OS}. Install via: cargo install --locked cargo-xwin"
    return 1
  fi
  if ! command -v makensis >/dev/null 2>&1; then
    err "nsis (makensis) is required to bundle the Windows NSIS installer. Install via: sudo apt-get install -y nsis lld llvm clang"
    return 1
  fi
  if ! rustup target list --installed | grep -q "^${win_target}$"; then
    log "Installing Rust target ${win_target}..."
    rustup target add "$win_target"
  fi

  build_desktop_ui

  log "Cross-compiling Tauri v2 Windows NSIS installer (${win_target}) via cargo-xwin..."
  (
    cd "$ROOT/apps/desktop/src-tauri"
    npx --yes @tauri-apps/cli@2 build \
      --runner cargo-xwin \
      --target "$win_target" \
      --bundles nsis
  )

  local bundle_dir="$ROOT/target/${win_target}/release/bundle"
  local count=0
  if [[ -d "$bundle_dir" ]]; then
    local f
    while IFS= read -r -d '' f; do
      cp "$f" "$BUILT_DIR/"
      cp "$f" "$OUT_DIR/"
      ok "Packaged $(basename "$f")"
      count=$((count + 1))
    done < <(find "$bundle_dir" -maxdepth 2 -type f \( -name '*.exe' -o -name '*.msi' \) -print0)
  fi
  if [[ "$count" -eq 0 ]]; then
    err "No Windows installer found under $bundle_dir"
    return 1
  fi

  log "Cross-compiling standalone Windows murmur CLI (${win_target}) via cargo-xwin..."
  cargo xwin build --release --target "$win_target" -p murmur-cli
  local bin_dir="$ROOT/target/${win_target}/release"
  if [[ -f "$bin_dir/murmur.exe" ]]; then
    local archive="murmur-cli-${win_target}.zip"
    (cd "$bin_dir" && zip -q "$BUILT_DIR/$archive" murmur.exe)
    cp "$BUILT_DIR/$archive" "$OUT_DIR/$archive"
    ok "Packaged $archive"
  else
    err "murmur.exe not found in $bin_dir"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Run selected targets
# ---------------------------------------------------------------------------
FAILED_TARGETS=()
if [[ "$SKIP_BUILD" != "true" ]]; then
  IFS=',' read -r -a TARGET_ARR <<< "$RESOLVED_TARGETS"
  for raw_t in "${TARGET_ARR[@]}"; do
    t="$(echo "$raw_t" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    [[ -z "$t" ]] && continue
    rc=0
    case "$t" in
      desktop|cli|android|ios|extension|windows)
        set +e
        ( set -euo pipefail; "build_${t}" )
        rc=$?
        set -e
        ;;
      *) err "Unknown target: $t"; exit 2 ;;
    esac
    if [[ "$rc" -ne 0 ]]; then
      FAILED_TARGETS+=("$t")
      if [[ "$CONTINUE_ON_ERROR" != "true" ]]; then
        err "Target '$t' failed (exit $rc). Re-run with --continue-on-error to continue past failures."
        exit "$rc"
      fi
      warn "Target '$t' failed (exit $rc); continuing because --continue-on-error is set."
    fi
  done
else
  log "Skipping build (--skip-build); using existing files in $OUT_DIR..."
  for f in "$OUT_DIR"/*; do
    [[ -f "$f" ]] || continue
    [[ "$(basename "$f")" == "SHA256SUMS.txt" ]] && continue
    cp "$f" "$BUILT_DIR/"
  done
fi

# ---------------------------------------------------------------------------
# Stage merged artifacts (existing GitHub release assets + newly built)
# ---------------------------------------------------------------------------
RELEASE_EXISTS=false
if [[ "$UPLOAD" == "true" ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    err "gh CLI is required for --upload. Install from https://cli.github.com/"
    exit 1
  fi
  if [[ -z "$REPO" ]]; then
    err "Could not detect GitHub repo. Pass --repo owner/repo."
    exit 1
  fi
  if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    RELEASE_EXISTS=true
  fi
fi

if [[ "$UPLOAD" == "true" && "$MERGE" == "true" && "$RELEASE_EXISTS" == "true" ]]; then
  log "Downloading existing assets from GitHub Release ${TAG} to preserve cross-platform checksums..."
  EXISTING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/murmur-existing.XXXXXX")"
  if gh release download "$TAG" --repo "$REPO" --dir "$EXISTING_DIR" 2>/dev/null; then
    for f in "$EXISTING_DIR"/*; do
      [[ -f "$f" ]] || continue
      base="$(basename "$f")"
      [[ "$base" == "SHA256SUMS.txt" ]] && continue
      cp "$f" "$STAGE_DIR/$base"
    done
  else
    warn "No existing downloadable assets found on release ${TAG} (or release has no assets yet)."
  fi
  rm -rf "$EXISTING_DIR"
fi

# Overlay newly built files onto STAGE_DIR (overwriting older copies of same filename)
for f in "$BUILT_DIR"/*; do
  [[ -f "$f" ]] || continue
  cp "$f" "$STAGE_DIR/"
done

# Ensure OUT_DIR also has the final SHA256SUMS.txt & release-notes.md
has_glob() {
  local pattern="$1"
  compgen -G "$STAGE_DIR/$pattern" >/dev/null 2>&1
}

LINUX_STATUS="Pending (build on Linux)"
if has_glob "*.deb" || has_glob "*.AppImage" || has_glob "murmur-cli-*linux*"; then
  LINUX_STATUS="success"
fi

MACOS_STATUS="Pending (build on macOS)"
if has_glob "*.dmg" || has_glob "murmur-cli-*apple-darwin*"; then
  MACOS_STATUS="success"
fi

WINDOWS_STATUS="Pending (build on Windows)"
if has_glob "*.msi" || has_glob "*.exe" || has_glob "murmur-cli-*windows*"; then
  WINDOWS_STATUS="success"
fi

ANDROID_STATUS="Pending (local Android build)"
if has_glob "*.apk" || has_glob "*.aab"; then
  ANDROID_STATUS="success"
fi

IOS_STATUS="Pending (build on macOS)"
if has_glob "*xcframework*.zip" || has_glob "*xcarchive*.zip"; then
  IOS_STATUS="success"
fi

EXT_STATUS="Pending (local build)"
if has_glob "murmur-extension-chrome-*.zip" && has_glob "murmur-extension-firefox-*.zip"; then
  EXT_STATUS="success"
fi

IS_PARTIAL=false
if [[ "$LINUX_STATUS" != "success" || "$MACOS_STATUS" != "success" || "$WINDOWS_STATUS" != "success" || "$ANDROID_STATUS" != "success" || "$IOS_STATUS" != "success" || "$EXT_STATUS" != "success" || "${#FAILED_TARGETS[@]}" -gt 0 ]]; then
  IS_PARTIAL=true
fi

SHOULD_BE_DRAFT=false
if [[ "$PUBLISH" == "true" ]]; then
  SHOULD_BE_DRAFT=false
elif [[ "$FORCE_DRAFT" == "true" || "$IS_PARTIAL" == "true" ]]; then
  SHOULD_BE_DRAFT=true
fi

NOTES_FILE="$ROOT/release-notes.md"
DRAFT_ARGS=()
if [[ "$SHOULD_BE_DRAFT" == "true" ]]; then
  DRAFT_ARGS+=(--is-draft)
fi

log "Generating SHA256SUMS.txt and annotated release notes..."
python3 "$ROOT/scripts/generate-release-notes.py" \
  --tag "$TAG" \
  --artifacts-dir "$STAGE_DIR" \
  --output "$NOTES_FILE" \
  "${DRAFT_ARGS[@]}" \
  --job-status "Desktop — Linux (x86_64/ARM64)=$LINUX_STATUS" \
  --job-status "Desktop — macOS (Universal)=$MACOS_STATUS" \
  --job-status "Desktop — Windows (x64/ARM64)=$WINDOWS_STATUS" \
  --job-status "Android (APK/AAB)=$ANDROID_STATUS" \
  --job-status "iOS / iPadOS (XCFramework/Archive)=$IOS_STATUS" \
  --job-status "Browser Extensions (Chrome/Firefox)=$EXT_STATUS"

cp "$STAGE_DIR/SHA256SUMS.txt" "$OUT_DIR/SHA256SUMS.txt"

log "Staged release artifacts in $OUT_DIR:"
ls -lh "$OUT_DIR/"

# ---------------------------------------------------------------------------
# Upload to GitHub Release (if requested)
# ---------------------------------------------------------------------------
upload_release_assets() {
  if [[ -z "${GH_UPLOAD_TOKEN:-}" ]]; then
    gh release upload "$TAG" "$@" --repo "$REPO" --clobber
    return 0
  fi

  local rel_json rel_id
  rel_json="$(gh release view "$TAG" --repo "$REPO" --json databaseId,assets)"
  rel_id="$(printf '%s' "$rel_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["databaseId"])')"

  local file base existing_id enc_name
  for file in "$@"; do
    base="$(basename "$file")"
    existing_id="$(printf '%s' "$rel_json" | python3 -c '
import json, sys
target = sys.argv[1]
for a in json.load(sys.stdin).get("assets", []):
    if a.get("name") == target:
        url = a.get("apiUrl", "")
        print(url.rsplit("/", 1)[-1] if "/" in url else "")
        break
' "$base")"
    if [[ -n "$existing_id" ]]; then
      gh api -X DELETE "repos/${REPO}/releases/assets/${existing_id}" >/dev/null
    fi
    enc_name="$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' "$base")"
    log "Uploading ${base} via uploads.github.com..."
    curl --fail-with-body -sS -X POST \
      -H "Authorization: Bearer ${GH_UPLOAD_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -H "Content-Type: application/octet-stream" \
      --data-binary "@${file}" \
      "https://uploads.github.com/repos/${REPO}/releases/${rel_id}/assets?name=${enc_name}" \
      >/dev/null
    ok "Uploaded ${base}"
  done
}

if [[ "$UPLOAD" == "true" ]]; then
  UPLOAD_FILES=()
  for f in "$BUILT_DIR"/*; do
    [[ -f "$f" ]] || continue
    UPLOAD_FILES+=("$f")
  done
  UPLOAD_FILES+=("$STAGE_DIR/SHA256SUMS.txt")

  if [[ "$RELEASE_EXISTS" == "true" ]]; then
    log "Updating existing GitHub Release ${TAG} on ${REPO}..."
    upload_release_assets "${UPLOAD_FILES[@]}"
    EDIT_ARGS=(
      --repo "$REPO"
      --title "Murmur ${TAG}"
      --notes-file "$NOTES_FILE"
    )
    if [[ "$PUBLISH" == "true" ]]; then
      EDIT_ARGS+=(--draft=false)
    elif [[ "$FORCE_DRAFT" == "true" ]]; then
      EDIT_ARGS+=(--draft)
    fi
    gh release edit "$TAG" "${EDIT_ARGS[@]}"
  else
    log "Creating GitHub Release ${TAG} on ${REPO} (draft=${SHOULD_BE_DRAFT})..."
    CREATE_ARGS=(
      --repo "$REPO"
      --title "Murmur ${TAG}"
      --notes-file "$NOTES_FILE"
    )
    if [[ "$SHOULD_BE_DRAFT" == "true" ]]; then
      CREATE_ARGS+=(--draft)
    fi
    if [[ -n "${GH_UPLOAD_TOKEN:-}" ]]; then
      gh release create "$TAG" "${CREATE_ARGS[@]}"
      upload_release_assets "$STAGE_DIR"/*
    else
      gh release create "$TAG" "$STAGE_DIR"/* "${CREATE_ARGS[@]}"
    fi
  fi

  RELEASE_URL="$(gh release view "$TAG" --repo "$REPO" --json url --jq .url)"
  ok "GitHub Release updated: ${RELEASE_URL}"
else
  ok "Dry-run build complete! To upload to GitHub Releases, re-run with: --upload"
fi

if [[ "${#FAILED_TARGETS[@]}" -gt 0 ]]; then
  warn "Some targets failed: ${FAILED_TARGETS[*]}"
  exit 1
fi
