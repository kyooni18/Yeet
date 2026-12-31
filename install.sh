#!/bin/sh
# Installs Yeet: the `yeet` binary to $PREFIX/bin and the Web UI to $PREFIX/share/yeet/webui.
#
# By default it downloads the prebuilt release for this OS/arch, so no toolchain is needed
# (this is what `curl -fsSL .../install.sh | sh` uses). Pass --build to build from a source
# checkout with Swift instead. `yeet remote` serves the Web UI from $PREFIX/share/yeet/webui.
set -eu

PREFIX=${YEET_PREFIX:-${PREFIX:-"$HOME/.local"}}
REPO=${YEET_REPO:-"kyooni18/Yeet"}
ROOT=$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo "")

MODE=download
WEB=1
for arg in "$@"; do
  case "$arg" in
    -h|--help)
      echo "Usage: ./install.sh [--build] [--no-web]"
      echo "  (default)  Download the prebuilt release for this OS/arch and install it."
      echo "  --build    Build from this source checkout with Swift (requires swift)."
      echo "  --no-web   Skip installing the Web UI."
      echo "Installs yeet to \$PREFIX/bin and the Web UI to \$PREFIX/share/yeet/webui. PREFIX defaults to \$HOME/.local."
      echo "Env: YEET_PREFIX, YEET_VERSION (e.g. v0.2.3 or latest), YEET_REPO."
      exit 0
      ;;
    --build) MODE=build ;;
    --no-web) WEB=0 ;;
    *) echo "Yeet installer: unknown option: $arg" >&2; exit 2 ;;
  esac
done

die() {
  echo "Yeet installer: $*" >&2
  exit 1
}

install_bin() {
  # $1 = path to the built/extracted yeet binary
  mkdir -p "$PREFIX/bin"
  install -m 755 "$1" "$PREFIX/bin/yeet.new"
  mv -f "$PREFIX/bin/yeet.new" "$PREFIX/bin/yeet"
  echo "Installed $PREFIX/bin/yeet"
}

install_webui() {
  # $1 = path to a built webui directory (contains index.html)
  [ "$WEB" -eq 1 ] || return 0
  [ -f "$1/index.html" ] || return 0
  rm -rf "$PREFIX/share/yeet/webui"
  mkdir -p "$PREFIX/share/yeet"
  cp -R "$1" "$PREFIX/share/yeet/webui"
  echo "Installed the Web UI to $PREFIX/share/yeet/webui"
}

install_searxng() {
  # $1 = path to a built SearXNG folder (contains yeet_search.py)
  [ -f "$1/yeet_search.py" ] || return 0
  rm -rf "$PREFIX/share/yeet/searxng"
  mkdir -p "$PREFIX/share/yeet"
  cp -R "$1" "$PREFIX/share/yeet/searxng"
  echo "Installed SearXNG to $PREFIX/share/yeet/searxng"
}

# A source build makes the SearXNG folder itself; Yeet still works (Exa only) if that is not possible.
build_searxng() {
  command -v python3 >/dev/null 2>&1 || { echo "python3 not found; skipping the bundled SearXNG." >&2; return 0; }
  python3 -I "$ROOT/Scripts/searxng/bundle.py" "$PREFIX/share/yeet/searxng" ||
    echo "Could not build the bundled SearXNG; web search will use Exa only." >&2
}

if [ "$MODE" = build ]; then
  [ -n "$ROOT" ] && [ -f "$ROOT/Package.swift" ] || die "--build must run from a Yeet source checkout"
  command -v swift >/dev/null 2>&1 || die "swift is required for --build"
  swift build --package-path "$ROOT" -c release --product yeet
  BIN=$(swift build --package-path "$ROOT" -c release --show-bin-path)
  install_bin "$BIN/yeet"
  if [ "$WEB" -eq 1 ] && [ -f "$ROOT/web/package.json" ]; then
    if command -v npm >/dev/null 2>&1; then
      (cd "$ROOT/web" && npm ci --silent && npm run build --silent)
    fi
    install_webui "$ROOT/web/dist"
  fi
  build_searxng
  exit 0
fi

# Download mode: fetch the prebuilt release for this OS/arch.
command -v curl >/dev/null 2>&1 || die "curl is required to download a release (or use --build)"
command -v tar  >/dev/null 2>&1 || die "tar is required to unpack a release"

os=$(uname -s)
case "$os" in
  Darwin) os_part=apple-darwin ;;
  Linux)  os_part=unknown-linux-gnu ;;
  *) die "unsupported OS: $os (use --build from source)" ;;
esac
arch=$(uname -m)
case "$arch" in
  arm64|aarch64) arch_part=aarch64 ;;
  x86_64|amd64)  arch_part=x86_64 ;;
  *) die "unsupported architecture: $arch (use --build from source)" ;;
esac
triple="$arch_part-$os_part"

tag=${YEET_VERSION:-latest}
if [ "$tag" = latest ]; then
  # Resolve the latest release tag without an API token via the /releases/latest redirect.
  effective=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" 2>/dev/null || echo "")
  tag=${effective##*/tag/}
  [ -n "$tag" ] && [ "$tag" != "$effective" ] || die "could not resolve the latest release (set YEET_VERSION, e.g. v0.2.3)"
fi
ver=${tag#v}

asset="yeet-$ver-$triple.tar.gz"
url="https://github.com/$REPO/releases/download/$tag/$asset"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

echo "Downloading $asset ($tag)…"
curl -fsSL -o "$tmp/$asset" "$url" || die "download failed: $url"

# Verify the checksum when a checksum tool and the published .sha256 are both available.
sum_tool=""
if command -v sha256sum >/dev/null 2>&1; then sum_tool="sha256sum"
elif command -v shasum >/dev/null 2>&1; then sum_tool="shasum -a 256"; fi
if [ -n "$sum_tool" ] && curl -fsSL -o "$tmp/$asset.sha256" "$url.sha256" 2>/dev/null; then
  expected=$(awk '{print $1}' "$tmp/$asset.sha256")
  actual=$($sum_tool "$tmp/$asset" | awk '{print $1}')
  [ -n "$expected" ] && [ "$expected" = "$actual" ] || die "checksum mismatch for $asset"
  echo "Checksum verified."
fi

tar -xzf "$tmp/$asset" -C "$tmp" || die "could not unpack $asset"
dir="$tmp/yeet-$ver-$triple"
[ -f "$dir/bin/yeet" ] || die "release archive did not contain bin/yeet"

install_bin "$dir/bin/yeet"
install_webui "$dir/share/yeet/webui"
install_searxng "$dir/share/yeet/searxng"

case ":$PATH:" in
  *":$PREFIX/bin:"*) ;;
  *) echo "Note: add $PREFIX/bin to your PATH to run yeet." ;;
esac
echo "Done. Run: yeet --help"
