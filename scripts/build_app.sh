#!/bin/bash
#
# Builds Drumless.app (native Apple Silicon) from source.
#
#   ./scripts/build_app.sh             build, self-test, assemble and open the app
#   ./scripts/build_app.sh --install   …and also copy it to /Applications (or ~/Applications)
#   ./scripts/build_app.sh --no-open   don't launch it at the end
#   ./scripts/build_app.sh --skip-tests
#
# Needs: macOS 14.4+ on Apple Silicon, and Xcode or the Command Line Tools (xcode-select --install).
#
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
APP_NAME="Drumless"
OUT_DIR="$ROOT/build"
APP="$OUT_DIR/$APP_NAME.app"
INSTALL=0
OPEN=1
TESTS=1
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --no-open) OPEN=0 ;;
    --skip-tests) TESTS=0 ;;
    *) echo "Unknown option: ${arg}"; exit 2 ;;
  esac
done

bold() { printf "\033[1m%s\033[0m\n" "$*"; }
fail() { printf "\033[31mError:\033[0m %s\n" "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || fail "This script must run on macOS."
ARCH_FLAG=""
if [[ "$(uname -m)" != "arm64" ]]; then
  echo "Note: this Mac isn't Apple Silicon; building for arm64 anyway (the app runs natively on M-series Macs)."
  ARCH_FLAG="--arch arm64"
fi
OS_VER="$(sw_vers -productVersion)"
IFS=. read -r OS_MAJ OS_MIN _ <<< "$OS_VER"
OS_MIN="${OS_MIN:-0}"
if (( OS_MAJ < 14 || (OS_MAJ == 14 && OS_MIN < 4) )); then
  fail "Drumless needs macOS 14.4 or later (this Mac runs ${OS_VER})."
fi
command -v swift >/dev/null 2>&1 || fail "Swift not found. Install Xcode from the App Store, or run: xcode-select --install"
[[ -d "$ROOT/Resources/DrumSeparator.mlpackage" ]] || fail "Resources/DrumSeparator.mlpackage is missing."

bold "▸ Swift: $(swift --version 2>/dev/null | head -1)"

# The live drum-removal engine is written in Rust. A prebuilt copy ships with the source; if Rust
# is installed (rustup.rs) it is rebuilt from RustEngine/src.
RUST_LIB="$ROOT/RustEngine/lib/macos-arm64/libdrumless_engine.a"
if command -v cargo >/dev/null 2>&1; then
  bold "▸ Building the Rust audio engine ($(cargo --version 2>/dev/null | head -1))…"
  if (cd "$ROOT/RustEngine" && cargo build --release --target aarch64-apple-darwin); then
    cp "$ROOT/RustEngine/target/aarch64-apple-darwin/release/libdrumless_engine.a" "$RUST_LIB"
  else
    echo "Note: the Rust build failed, so the prebuilt engine is used instead."
  fi
else
  bold "▸ Using the prebuilt Rust audio engine (install Rust from https://rustup.rs to rebuild it)"
fi
[[ -f "$RUST_LIB" ]] || fail "RustEngine/lib/macos-arm64/libdrumless_engine.a is missing."

# Downloaded sources carry a quarantine flag; it is harmless for building but strip it anyway.
xattr -dr com.apple.quarantine "$ROOT" 2>/dev/null || true

if [[ $TESTS -eq 1 ]]; then
  bold "▸ Building and running the DSP self-tests (FFT, separation pipeline, beat tracker)…"
  if swift build -c release $ARCH_FLAG --product CoreTests; then
    BIN_DIR="$(swift build -c release $ARCH_FLAG --show-bin-path)"
    if ! "$BIN_DIR/CoreTests"; then
      echo
      echo "⚠️  Some self-tests failed (see above). The app will still be built; please report the output."
      echo
    fi
  else
    echo "⚠️  Could not build the self-tests; continuing with the app."
  fi
fi

bold "▸ Building ${APP_NAME} (release, native Apple Silicon)…"
swift build -c release $ARCH_FLAG --product "$APP_NAME"
BIN_DIR="$(swift build -c release $ARCH_FLAG --show-bin-path)"
[[ -x "$BIN_DIR/$APP_NAME" ]] || fail "Build product not found at $BIN_DIR/$APP_NAME"

bold "▸ Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Compile the Core ML model ahead of time if Xcode's compiler is available;
# otherwise ship the package and let the app compile it once on first launch.
if xcrun --find coremlcompiler >/dev/null 2>&1 && \
   xcrun coremlcompiler compile "$ROOT/Resources/DrumSeparator.mlpackage" "$APP/Contents/Resources" >/dev/null 2>&1 && \
   [[ -d "$APP/Contents/Resources/DrumSeparator.mlmodelc" ]]; then
  echo "  Core ML model compiled ahead of time."
else
  rm -rf "$APP/Contents/Resources/DrumSeparator.mlmodelc"
  cp -R "$ROOT/Resources/DrumSeparator.mlpackage" "$APP/Contents/Resources/"
  echo "  Core ML model will be compiled on first launch (takes a moment once)."
fi

xattr -cr "$APP" 2>/dev/null || true

bold "▸ Signing (ad-hoc, for this Mac)…"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --verbose=1 "$APP" >/dev/null 2>&1 || fail "Code signature verification failed."

if [[ $INSTALL -eq 1 ]]; then
  DEST="/Applications"
  [[ -w "$DEST" ]] || DEST="$HOME/Applications"
  mkdir -p "$DEST"
  rm -rf "$DEST/$APP_NAME.app"
  cp -R "$APP" "$DEST/"
  APP="$DEST/$APP_NAME.app"
  bold "▸ Installed to ${APP}"
fi

echo
bold "✅ Done: ${APP}"
echo "   First launch: allow access to your Music library when asked."
echo "   Live mode (Apple Music streaming): allow Automation (Music) and System Audio Recording when asked."
if [[ $OPEN -eq 1 ]]; then
  open "$APP"
fi
