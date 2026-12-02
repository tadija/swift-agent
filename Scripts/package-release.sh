#!/bin/sh
# Build and verify the exact archive uploaded by release.yml.
set -eu
product=${2:?usage: package-release.sh PLATFORM PRODUCT}
platform=${1:?usage: package-release.sh macos-arm64|macos-x86_64|linux-arm64|linux-x86_64}
case "$platform:$(uname -s):$(uname -m)" in
  macos-arm64:Darwin:arm64|macos-x86_64:Darwin:x86_64|linux-arm64:Linux:aarch64|linux-x86_64:Linux:x86_64) ;;
  *) echo "Platform does not match native host: $platform" >&2; exit 1 ;;
esac
root=$(pwd)
cd "$root"
version=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^" ]*\)".*/\1/p' "Sources/$product/agent.json")
name=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "Sources/$product/agent.json")
if [ "${GITHUB_REF_TYPE:-}" = tag ]; then
  [ "$GITHUB_REF_NAME" = "$version" ] || { echo 'Tag must equal <agent.json version>' >&2; exit 1; }
fi
export MACOSX_DEPLOYMENT_TARGET=13.0
swift --version
set -- -c release
case "$platform" in linux-*) set -- "$@" --static-swift-stdlib ;; esac
swift build "$@" --product "$product"
bin=$(swift build "$@" --show-bin-path)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT HUP INT TERM
mkdir -p "$stage/package" "$stage/unpacked" "$stage/home" "$stage/work" dist
cp "$bin/$product" README.md LICENSE "$stage/package/"
archive="$product-$version-$platform.tar.gz"
tar -czf "dist/$archive" -C "$stage/package" .
tar -xzf "dist/$archive" -C "$stage/unpacked"
executable="$stage/unpacked/$product"
# Restrict HOME/config and leave the source tree; no source or resource path is supplied.
cd "$stage/work"
export HOME="$stage/home" XDG_CONFIG_HOME="$stage/home/config" XDG_DATA_HOME="$stage/home/data"
reported=$("$executable" --version)
case "$reported" in "$name $version"|"$name $version ("*")") ;; *) echo "Unexpected identity: $reported" >&2; exit 1;; esac
"$executable" --help > help.txt
grep -F "Usage: $product " help.txt
"$executable" init
[ -s "$product.json" ]
"$executable" missions documentation > mission.md
[ -s mission.md ]
if [ -f "$root/Sources/$product/prompt.md" ]; then
  "$executable" config --prompt > prompt.md
  heading=$(sed -n '/[^[:space:]]/{p;q;}' "$root/Sources/$product/prompt.md")
  grep -F -- "$heading" prompt.md
fi
case "$platform" in
  macos-*)
    otool -L "$executable" > "$root/dist/$archive.dependencies.txt"
    # Reject dependencies on a build machine or non-system package manager.
    awk 'NR > 1 && $1 !~ /^\/System\/Library\// && $1 !~ /^\/usr\/lib\// { print; bad=1 } END { exit bad }' "$root/dist/$archive.dependencies.txt"
    ;;
  linux-*)
    ldd "$executable" > "$root/dist/$archive.dependencies.txt"
    if grep -E 'not found|libswift|libFoundation|libdispatch|/swift/' "$root/dist/$archive.dependencies.txt"; then exit 1; fi
    ;;
esac
cd "$root/dist"
if command -v sha256sum >/dev/null 2>&1; then
  sha256sum "$archive" > "$archive.sha256"
  sha256sum -c "$archive.sha256"
else
  shasum -a 256 "$archive" > "$archive.sha256"
  shasum -a 256 -c "$archive.sha256"
fi
