#!/bin/sh
# Makes Zatrix.app in a folder from an installed build: bundle.sh <zig-out> <version> <folder>. Needs macOS.
set -eu
out=$1 version=$2 app=$3/Zatrix.app
here=$(dirname "$0")

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# The program looks for its libraries beside itself.
cp "$out/bin/zatrix" "$out/lib/"*.dylib "$app/Contents/MacOS/"
cp "$here/Zatrix.icns" "$app/Contents/Resources/"
cp -R "$out/share/licenses" "$app/Contents/Resources/"

plist=$app/Contents/Info.plist
cp "$here/Info.plist" "$plist"
# Apple takes numbers only, so 0.2.0-rc.1 is 0.2.0 here.
plutil -insert CFBundleShortVersionString -string "${version%%-*}" "$plist"
plutil -insert CFBundleVersion -string "${version%%-*}" "$plist"
plutil -insert LSMinimumSystemVersion -string "$(otool -l "$out/bin/zatrix" | awk '$1 == "minos" { print $2; exit }')" "$plist"
plutil -lint "$plist"

# No identity, which only makes the bundle whole: Gatekeeper still warns about it.
codesign --force --sign - "$app/Contents/MacOS/"*.dylib
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
