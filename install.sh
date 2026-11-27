#!/bin/sh
# Builds the Swift yeet-tui binary from this checkout and installs it. The Rust installer for the `yeet` binary lives in
# the Rust repository, so this one installs under a different name and leaves `yeet` alone.
set -eu

PREFIX=${YEET_PREFIX:-${PREFIX:-"$HOME/.local"}}

die() {
  echo "YeetCore installer: $*" >&2
  exit 1
}

need() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

usage() {
  cat <<'EOF'
Usage: ./install.sh --swift

Builds the Swift yeet-tui binary in release mode and installs it to $PREFIX/bin/yeet-tui.

  --swift    Build and install yeet-tui. Required; there is no other mode yet.
  -h|--help  Show this help.

PREFIX defaults to $HOME/.local. Set YEET_PREFIX or PREFIX to install elsewhere.
EOF
}

install_swift() {
  root=$1
  need swift

  printf 'Building yeet-tui from %s...\n' "$root"
  (
    cd "$root"
    swift build -c release --product yeet-tui
  )

  binary="$root/.build/release/yeet-tui"
  [ -x "$binary" ] || die "the build did not produce $binary"

  mkdir -p "$PREFIX/bin"
  install -m 755 "$binary" "$PREFIX/bin/yeet-tui"
  printf 'Installed yeet-tui to %s/bin/yeet-tui\n' "$PREFIX"

  case ":${PATH:-}:" in
    *":$PREFIX/bin:"*) ;;
    *) printf 'Add %s/bin to PATH to run it as yeet-tui.\n' "$PREFIX" ;;
  esac
}

SWIFT=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --swift)
      SWIFT=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1"
      ;;
  esac
  shift
done

if [ "$SWIFT" -eq 0 ]; then
  usage >&2
  exit 2
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
install_swift "$root"
