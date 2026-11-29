#!/bin/sh
# Builds Yeet from this checkout and installs it: the Swift `yeet` binary to $PREFIX/bin, and the Web UI (built from web/
# when npm is available) to $PREFIX/share/yeet/webui, where `yeet remote` serves it from.
set -eu

PREFIX=${YEET_PREFIX:-${PREFIX:-"$HOME/.local"}}
ROOT=$(cd "$(dirname "$0")" && pwd)

die() {
  echo "Yeet installer: $*" >&2
  exit 1
}

case "${1:-}" in
  -h|--help)
    echo "Usage: ./install.sh [--no-web]"
    echo "Installs yeet to \$PREFIX/bin and the Web UI to \$PREFIX/share/yeet/webui. PREFIX defaults to \$HOME/.local."
    exit 0
    ;;
esac

command -v swift >/dev/null 2>&1 || die "swift is required"
swift build --package-path "$ROOT" -c release --product yeet
BIN=$(swift build --package-path "$ROOT" -c release --show-bin-path)
mkdir -p "$PREFIX/bin"
install -m 755 "$BIN/yeet" "$PREFIX/bin/yeet.new"
mv -f "$PREFIX/bin/yeet.new" "$PREFIX/bin/yeet"
echo "Installed $PREFIX/bin/yeet"

if [ "${1:-}" != "--no-web" ] && [ -f "$ROOT/web/package.json" ]; then
  if command -v npm >/dev/null 2>&1; then
    (cd "$ROOT/web" && npm ci --silent && npm run build --silent)
  fi
  if [ -f "$ROOT/web/dist/index.html" ]; then
    rm -rf "$PREFIX/share/yeet/webui"
    mkdir -p "$PREFIX/share/yeet"
    cp -R "$ROOT/web/dist" "$PREFIX/share/yeet/webui"
    echo "Installed the Web UI to $PREFIX/share/yeet/webui"
  fi
fi
