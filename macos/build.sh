#!/usr/bin/env bash
# Build Downtify.app for macOS.
#
#   macos/build.sh [--clean] [--skip-web]
#
# Puts the built app in macos/build/Downtify.app. The app is self-contained
# for this Mac: the web interface (frontend/dist), the Python server
# (main.py + downtify/) and its virtualenv (from requirements.txt) live in
# Contents/Resources, and a small Objective-C shell (macos/DowntifyApp.m)
# starts the server and shows the interface in a WKWebView window.
#
# Needs: macOS 13+, Xcode Command Line Tools (clang, codesign), node/npm,
# Python 3.11-3.14. The ffmpeg and ffprobe binaries are downloaded from
# ffmpeg.martin-riedl.de (static, signed builds) and bundled in the app.
#
# --clean     build the app from nothing (reinstalls Python packages)
# --skip-web  reuse an existing frontend/dist instead of building it
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="Downtify"
BUILD_DIR="$ROOT/macos/build"
APP="$BUILD_DIR/$APP_NAME.app"
CONTENTS="$APP/Contents"
RES="$CONTENTS/Resources"
PYTHON="${PYTHON:-python3}"
CLEAN=0
SKIP_WEB=0
for arg in "$@"; do
  case "$arg" in
    --clean) CLEAN=1 ;;
    --skip-web) SKIP_WEB=1 ;;
    *) echo "error: unknown option $arg" >&2; exit 1 ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: macos/build.sh builds a macOS app and runs only on macOS" >&2
  exit 1
fi

for tool in clang npm rsync iconutil sips codesign curl unzip; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required (Xcode Command Line Tools: xcode-select --install)" >&2
    exit 1
  fi
done

VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' pyproject.toml | head -1)"
if [[ -z "$VERSION" ]]; then
  echo "error: could not read the version from pyproject.toml" >&2
  exit 1
fi

echo "==> Web interface"
if [[ $SKIP_WEB -eq 0 ]]; then
  if [[ ! -d frontend/node_modules ]]; then
    npm --prefix frontend ci
  fi
  npm --prefix frontend run build
fi
if [[ ! -f frontend/dist/index.html ]]; then
  echo "error: frontend/dist/index.html is missing; run without --skip-web" >&2
  exit 1
fi

if [[ $CLEAN -eq 1 ]]; then
  rm -rf "$APP"
fi
mkdir -p "$CONTENTS/MacOS" "$RES"

echo "==> Python runtime"
VENV="$RES/venv"
if [[ ! -x "$VENV/bin/python" ]]; then
  # --copies: no symlink pointing at the system Python outside the bundle
  # (codesign rejects those).
  "$PYTHON" -m venv --copies "$VENV"
fi
"$VENV/bin/python" -m pip install --disable-pip-version-check --quiet -r requirements.txt

echo "==> Server files"
SERVER="$RES/server"
rm -rf "$SERVER"
mkdir -p "$SERVER/frontend"
rsync -a --exclude '__pycache__' --exclude '*.pyc' main.py downtify "$SERVER/"
rsync -a frontend/dist "$SERVER/frontend/"

echo "==> ffmpeg and ffprobe (bundled)"
BIN="$RES/bin"
mkdir -p "$BIN"
FF_CACHE="$BUILD_DIR/.cache/ffmpeg"
case "$(uname -m)" in
  arm64) FF_ARCH="arm64" ;;
  x86_64) FF_ARCH="amd64" ;;
  *) echo "error: no static ffmpeg for architecture $(uname -m)" >&2; exit 1 ;;
esac
FF_DIR="$FF_CACHE/$FF_ARCH"
if [[ ! -x "$FF_DIR/ffmpeg" || ! -x "$FF_DIR/ffprobe" ]]; then
  echo "    downloading static ffmpeg and ffprobe (macOS $FF_ARCH)"
  mkdir -p "$FF_DIR"
  PAGE="$(curl -fsSL --retry 3 https://ffmpeg.martin-riedl.de/)"
  for name in ffmpeg ffprobe; do
    path="$(printf '%s\n' "$PAGE" | grep -oE \
      "/download/macos/$FF_ARCH/[0-9]+_[^/\"]+/$name\\.zip" \
      | head -1 || true)"
    if [[ -z "$path" ]]; then
      echo "error: no macOS $FF_ARCH $name build found on ffmpeg.martin-riedl.de" >&2
      exit 1
    fi
    url="https://ffmpeg.martin-riedl.de$path"
    tmp="$(mktemp -d)"
    curl -fsSL --retry 3 -o "$tmp/$name.zip" "$url"
    unzip -q -o "$tmp/$name.zip" -d "$tmp"
    found="$(find "$tmp" -type f -name "$name" | head -1)"
    if [[ -z "$found" ]]; then
      echo "error: $name is not in $url" >&2
      rm -rf "$tmp"; exit 1
    fi
    cp "$found" "$FF_DIR/$name"
    chmod 755 "$FF_DIR/$name"
    rm -rf "$tmp"
  done
fi
cp "$FF_DIR/ffmpeg" "$FF_DIR/ffprobe" "$BIN/"
chmod 755 "$BIN/ffmpeg" "$BIN/ffprobe"
"$BIN/ffmpeg" -version | head -1

if [[ ! -x "$BUILD_DIR/make_icon" ]] || \
   [[ macos/make_icon.m -nt "$BUILD_DIR/make_icon" ]]; then
  clang -O2 -fobjc-arc -mmacosx-version-min=13.0 \
    -framework Foundation -framework CoreGraphics -framework ImageIO \
    macos/make_icon.m -o "$BUILD_DIR/make_icon"
fi

echo "==> App icon"
ICONSET="$BUILD_DIR/AppIcon.iconset"
ICON_MASTER="$BUILD_DIR/AppIcon-1024.png"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
"$BUILD_DIR/make_icon" "$ROOT/frontend/public/1024.png" "$ICON_MASTER"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$ICON_MASTER" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$ICON_MASTER" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
rm -rf "$ICONSET"

echo "==> Info.plist"
sed "s/__VERSION__/$VERSION/g" macos/Info.plist > "$CONTENTS/Info.plist"

echo "==> App binary"
clang -O2 -fobjc-arc -mmacosx-version-min=13.0 \
  -framework Cocoa -framework WebKit \
  macos/DowntifyApp.m \
  -o "$CONTENTS/MacOS/$APP_NAME"

echo "==> Sign (ad-hoc, this Mac only)"
codesign --force --deep --sign - "$APP" >/dev/null

printf '\nBuilt %s (version %s)\n' "$APP" "$VERSION"
printf 'Open it with: open "%s"\n' "$APP"
