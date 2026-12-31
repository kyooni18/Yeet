#!/bin/sh
# Builds a release archive of the Swift `yeet`: bin/yeet plus the Remote web UI in share/yeet/webui.
#   YEET_VERSION          release version (default: the source version)
#   YEET_WITHOUT_REMOTE=1 build without Yeet Remote and skip the web UI
#   YEET_TARGET           archive target name (default: the host triple)
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${YEET_PACKAGE_OUT:-"$ROOT/.build/packages"}
cd "$ROOT"
VERSION=${YEET_VERSION:-$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' Sources/YeetService/CLICommands.swift)}
VERSION=${VERSION#v}
node Scripts/verify-release-version.mjs "$VERSION"

case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) HOST=aarch64-apple-darwin ;;
  Darwin-x86_64) HOST=x86_64-apple-darwin ;;
  Linux-aarch64) HOST=aarch64-unknown-linux-gnu ;;
  Linux-x86_64) HOST=x86_64-unknown-linux-gnu ;;
  *) echo "Unsupported host $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
TARGET=${YEET_TARGET:-$HOST}
REMOTE=1
case "${YEET_WITHOUT_REMOTE:-}" in ""|0) ;; *) REMOTE=0 ;; esac

# The Swift runtime is linked in on Linux so the binary runs without a Swift toolchain installed.
case "$HOST" in *linux*) STATIC="--static-swift-stdlib" ;; *) STATIC="" ;; esac
swift build -c release --product yeet $STATIC
BINARY="$(swift build -c release --show-bin-path)/yeet"

if [ "$REMOTE" = 1 ]; then
  (cd web && bun install && bun run build)
fi

NAME="yeet-$VERSION-$TARGET"
STAGE_BASE="$ROOT/.build/package-stage"
STAGE="$STAGE_BASE/$NAME"
rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$OUT"
install -m 755 "$BINARY" "$STAGE/bin/yeet"
if [ "$REMOTE" = 1 ]; then
  mkdir -p "$STAGE/share/yeet"
  cp -R web/dist "$STAGE/share/yeet/webui"
fi
case "${YEET_WITHOUT_SEARXNG:-}" in ""|0) python3 -I Scripts/searxng/bundle.py "$STAGE/share/yeet/searxng" ;; esac
cp README.md CHANGELOG.md LICENSE.txt "$STAGE/"

ACTUAL=$("$STAGE/bin/yeet" --version)
[ "$ACTUAL" = "$VERSION" ] || { echo "Staged yeet reports $ACTUAL, expected $VERSION" >&2; exit 1; }
SMOKE="$ROOT/.build/release-smoke-config"
rm -rf "$SMOKE"
YEET_CONFIG_DIR="$SMOKE" "$STAGE/bin/yeet" model get >/dev/null
rm -rf "$SMOKE"

ARCHIVE="$OUT/$NAME.tar.gz"
rm -f "$ARCHIVE" "$ARCHIVE.sha256"
tar -C "$STAGE_BASE" -czf "$ARCHIVE" "$NAME"
if command -v sha256sum >/dev/null 2>&1; then (cd "$OUT" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256")
else (cd "$OUT" && shasum -a 256 "$NAME.tar.gz" > "$NAME.tar.gz.sha256"); fi
printf 'Created %s\n' "$ARCHIVE"
