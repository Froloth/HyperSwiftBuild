#!/usr/bin/env bash
set -euo pipefail

REPO="Froloth/HyperSwiftBuild"
if [[ -n "${HYPERBUILD_INSTALL_DIR:-}" ]]; then
  INSTALL_DIR="$HYPERBUILD_INSTALL_DIR"
elif [[ -d "/opt/homebrew/bin" && -w "/opt/homebrew/bin" ]]; then
  INSTALL_DIR="/opt/homebrew/bin"
else
  INSTALL_DIR="/usr/local/bin"
fi
VERSION="${HYPERBUILD_VERSION:-latest}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: HyperSwiftBuild requires macOS with Xcode installed." >&2
  exit 1
fi

if [[ "$VERSION" == "latest" ]]; then
  TAG="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')"
else
  TAG="v${VERSION#v}"
fi

VER_NUM="${TAG#v}"
TARBALL="hyperbuild-${VER_NUM}-macos-arm64.tar.gz"
DOWNLOAD_URL="https://github.com/${REPO}/releases/download/${TAG}/${TARBALL}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading HyperSwiftBuild ${TAG} from ${DOWNLOAD_URL}..."
curl -fsSL "$DOWNLOAD_URL" -o "$TMP_DIR/$TARBALL"
tar -xzf "$TMP_DIR/$TARBALL" -C "$TMP_DIR"

if [[ -w "$INSTALL_DIR" ]]; then
  install -m 0755 "$TMP_DIR/bin/hyperbuild" "$INSTALL_DIR/hyperbuild"
  install -m 0755 "$TMP_DIR/bin/hyperbuild-actool" "$INSTALL_DIR/hyperbuild-actool"
  if [[ -f "$TMP_DIR/bin/hyperbuild-ibtool" ]]; then
    install -m 0755 "$TMP_DIR/bin/hyperbuild-ibtool" "$INSTALL_DIR/hyperbuild-ibtool"
  fi
else
  echo "Installing to ${INSTALL_DIR} (requires sudo)..."
  sudo mkdir -p "$INSTALL_DIR"
  sudo install -m 0755 "$TMP_DIR/bin/hyperbuild" "$INSTALL_DIR/hyperbuild"
  sudo install -m 0755 "$TMP_DIR/bin/hyperbuild-actool" "$INSTALL_DIR/hyperbuild-actool"
  if [[ -f "$TMP_DIR/bin/hyperbuild-ibtool" ]]; then
    sudo install -m 0755 "$TMP_DIR/bin/hyperbuild-ibtool" "$INSTALL_DIR/hyperbuild-ibtool"
  fi
fi

echo "Installed:"
"$INSTALL_DIR/hyperbuild" version
