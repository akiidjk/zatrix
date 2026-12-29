#!/bin/sh
# Makes a .flatpak from an unpacked Linux archive: build.sh <folder> <file>. Needs flatpak-builder.
set -eu
archive=$(realpath "$1") file=$(realpath -m "$2")
here=$(dirname "$(realpath "$0")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
hub=https://dl.flathub.org/repo/flathub.flatpakrepo

cp "$here/org.zatrix.Zatrix.yml" "$tmp/"
ln -s "$archive" "$tmp/archive"
cd "$tmp"
flatpak remote-add --user --if-not-exists flathub "$hub"
flatpak-builder --user --install-deps-from=flathub --disable-rofiles-fuse --repo=repo build org.zatrix.Zatrix.yml
# Whoever installs the file gets the runtime from Flathub too.
flatpak build-bundle --runtime-repo="$hub" repo "$file" org.zatrix.Zatrix stable
