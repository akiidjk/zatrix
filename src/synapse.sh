#!/bin/sh
set -eu
# Enable signup only in a disposable copy of the loopback SDK fixture.
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cp "$1/compose.yml" "$1/check.sh" "$fixture/"
sed 's/^enable_registration: false$/enable_registration: true\nenable_registration_without_verification: true/' "$1/homeserver.yaml" > "$fixture/homeserver.yaml"
noop="$fixture/noop.sh"
printf '#!/bin/sh\nexit 0\n' > "$noop"
chmod +x "$noop"
ZATRIX_TEST_ROOT="$fixture" sh "$fixture/check.sh" "$2" "$noop" "$noop" "$noop" "$noop" "$noop" "$noop"
