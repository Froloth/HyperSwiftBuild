#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-0.4.0}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
STAGE_DIR="$DIST_DIR/hyperbuild-${VERSION}-macos-arm64"
ARCHIVE_NAME="hyperbuild-${VERSION}-macos-arm64.tar.gz"

echo "[package] Building release binaries for HyperSwiftBuild v${VERSION}..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/bin" "$STAGE_DIR/deploy" "$STAGE_DIR/skills/hyperbuild"

cp "$BIN_DIR/hyperbuild" "$STAGE_DIR/bin/hyperbuild"
cp "$BIN_DIR/hyperbuild-actool" "$STAGE_DIR/bin/hyperbuild-actool"
cp "$BIN_DIR/hyperbuild-ibtool" "$STAGE_DIR/bin/hyperbuild-ibtool"
cp "$BIN_DIR/hyperbuild-swb-service" "$STAGE_DIR/bin/hyperbuild-swb-service"

strip -x \
  "$STAGE_DIR/bin/hyperbuild" \
  "$STAGE_DIR/bin/hyperbuild-actool" \
  "$STAGE_DIR/bin/hyperbuild-ibtool" \
  "$STAGE_DIR/bin/hyperbuild-swb-service"
codesign --force --sign - \
  "$STAGE_DIR/bin/hyperbuild" \
  "$STAGE_DIR/bin/hyperbuild-actool" \
  "$STAGE_DIR/bin/hyperbuild-ibtool" \
  "$STAGE_DIR/bin/hyperbuild-swb-service"

cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/NOTICE" "$ROOT_DIR/README.md" "$STAGE_DIR/"
cp "$ROOT_DIR/deploy/"*.plist "$STAGE_DIR/deploy/"
cp "$ROOT_DIR/skills/hyperbuild/SKILL.md" "$STAGE_DIR/skills/hyperbuild/SKILL.md"

mkdir -p "$DIST_DIR"
tar -C "$STAGE_DIR" -czf "$DIST_DIR/$ARCHIVE_NAME" bin deploy skills LICENSE NOTICE README.md
rm -rf "$STAGE_DIR"

(cd "$DIST_DIR" && shasum -a 256 "$ARCHIVE_NAME" > SHA256SUMS.txt)

echo "[package] Created $DIST_DIR/$ARCHIVE_NAME"
cat "$DIST_DIR/SHA256SUMS.txt"
