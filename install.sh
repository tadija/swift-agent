#!/bin/sh
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

PRODUCT_NAME=${PRODUCT_NAME:-swift-agent}
PACKAGE_DIR=${PACKAGE_DIR:-"$script_directory"}
INSTALL_DIR=${INSTALL_DIR:-"$HOME/.local/bin"}

case "${1:-}" in
    -h|--help)
        printf 'Usage: ./install.sh\n\nBuild and install %s from %s.\nOverrides: PRODUCT_NAME, PACKAGE_DIR, INSTALL_DIR\nDefault destination: $HOME/.local/bin\n' "$PRODUCT_NAME" "$PACKAGE_DIR"
        exit 0
        ;;
esac
if [ "$#" -ne 0 ]; then
    printf 'Unexpected argument: %s\nRun ./install.sh --help for usage.\n' "$1" >&2
    exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
    printf 'Swift 6.4+ is required to build %s.\n' "$PRODUCT_NAME" >&2
    exit 1
fi

swift build --package-path "$PACKAGE_DIR" -c release --product "$PRODUCT_NAME"
binary_directory=$(swift build --package-path "$PACKAGE_DIR" -c release --show-bin-path)

mkdir -p "$INSTALL_DIR"
if [ -d "$INSTALL_DIR/$PRODUCT_NAME" ]; then
    printf 'Installation destination is a directory: %s/%s\n' "$INSTALL_DIR" "$PRODUCT_NAME" >&2
    exit 1
fi
# Stage beside the destination so the final rename replaces the binary atomically.
staged_binary=$(mktemp "$INSTALL_DIR/.$PRODUCT_NAME.XXXXXX")
cleanup() {
    if [ -f "$staged_binary" ]; then
        unlink "$staged_binary"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
install -m 755 "$binary_directory/$PRODUCT_NAME" "$staged_binary"
"$staged_binary" --version
mv -f "$staged_binary" "$INSTALL_DIR/$PRODUCT_NAME"
printf 'Installed %s to %s/%s\n' "$PRODUCT_NAME" "$INSTALL_DIR" "$PRODUCT_NAME"
case ":$PATH:" in
    *":$INSTALL_DIR:"*) ;;
    *) printf 'Add this directory to your PATH: %s\n' "$INSTALL_DIR" ;;
esac
