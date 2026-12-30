#!/bin/sh
# Draws Zatrix.icns from docs/logo.svg after a change of the logo. Needs rsvg-convert and python3.
set -eu
here=$(dirname "$0")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# More room around the logo, as the icons of macOS have it: 824 of 1024 points.
sed 's/viewBox="0 0 240 240"/viewBox="-14.2 -14.2 268.4 268.4"/' "$here/../../docs/logo.svg" > "$tmp/icon.svg"
for size in 32 64 128 256 512 1024; do rsvg-convert -w "$size" -h "$size" "$tmp/icon.svg" -o "$tmp/$size.png"; done
python3 - "$tmp" "$here/Zatrix.icns" <<'PY'
import pathlib, struct, sys
folder, out = map(pathlib.Path, sys.argv[1:])
kinds = {b"ic11": 32, b"ic12": 64, b"ic07": 128, b"ic08": 256, b"ic09": 512, b"ic10": 1024}
parts = b"".join(kind + struct.pack(">I", 8 + len(png)) + png for kind, png in ((k, (folder / f"{s}.png").read_bytes()) for k, s in kinds.items()))
out.write_bytes(b"icns" + struct.pack(">I", 8 + len(parts)) + parts)
PY
