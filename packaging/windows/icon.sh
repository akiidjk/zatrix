#!/bin/sh
# Draws zatrix.ico from docs/logo.svg after a change of the logo. Needs rsvg-convert and ImageMagick.
set -eu
here=$(dirname "$0")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Without the empty edge of the logo, which small icons have no room for.
sed 's/viewBox="0 0 240 240"/viewBox="10 10 220 220"/' "$here/../../docs/logo.svg" > "$tmp/icon.svg"
for size in 16 20 24 32 40 48 64 256; do rsvg-convert -w "$size" -h "$size" "$tmp/icon.svg" -o "$tmp/$(printf %03d "$size").png"; done
magick "$tmp"/*.png "$here/zatrix.ico"
