#!/bin/sh
# Runs the notification probe on a private session bus that can activate no service, so nothing
# reaches the desktop of the user.
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <notify-probe-binary> <fake-server.py>" >&2
    exit 2
fi

for cmd in dbus-run-session python3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Missing required tool for the notification test: $cmd" >&2
        exit 1
    fi
done

tmp=$(mktemp -d)
chmod 700 "$tmp"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/bus.conf" <<EOF
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=$tmp</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

env -i \
    PATH="$PATH" \
    HOME="$tmp" \
    XDG_RUNTIME_DIR="$tmp" \
    ZATRIX_NOTIFY_ISOLATED=1 \
    dbus-run-session --config-file="$tmp/bus.conf" -- sh -eu -c '
        probe="$1"; server="$2"; log="$3"
        "$probe" without-server
        python3 -I "$server" "$log" &
        server_pid=$!
        trap "kill $server_pid 2>/dev/null || true" EXIT
        i=0
        until grep -q Ready "$log" 2>/dev/null; do
            i=$((i + 1))
            [ "$i" -lt 100 ] || { echo "The fake server did not start" >&2; exit 1; }
            sleep 0.05
        done
        "$probe"
    ' _ "$1" "$2" "$tmp/log"

cat >"$tmp/expected" <<EOF
Ready
Notify Zatrix 0 [Room <b>] [&lt;a href=x&gt;&amp;&lt;/a&gt;] ['default', 'Open'] -1 category=im.received desktop-entry=org.zatrix.Zatrix sound-name=message-new-instant
Notify Zatrix 7 [Room] [1 < 2] [] -1 category=im.received desktop-entry=org.zatrix.Zatrix image-data=(2, 1, 8, True, 8, 4, [1, 2, 3, 4, 5, 6, 7, 8]) suppress-sound=True
Close 7
Notify Zatrix 0 [quit] [] [] -1 category=im.received desktop-entry=org.zatrix.Zatrix suppress-sound=True
EOF
diff -u "$tmp/expected" "$tmp/log"
