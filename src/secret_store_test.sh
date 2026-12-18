#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <secret-store-probe-binary>" >&2
    exit 2
fi

probe="$1"

for cmd in dbus-run-session gnome-keyring-daemon; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Missing required tool for Linux Secret Service integration test: $cmd" >&2
        exit 1
    fi
done

tmp=$(mktemp -d)
chmod 700 "$tmp"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/home" "$tmp/data" "$tmp/config" "$tmp/cache" "$tmp/runtime" "$tmp/runtime/keyring"
chmod 700 "$tmp/runtime" "$tmp/runtime/keyring"

env -i \
    PATH="$PATH" \
    HOME="$tmp/home" \
    XDG_DATA_HOME="$tmp/data" \
    XDG_CONFIG_HOME="$tmp/config" \
    XDG_CACHE_HOME="$tmp/cache" \
    XDG_RUNTIME_DIR="$tmp/runtime" \
    ZATRIX_SECRET_STORE_ISOLATED=1 \
    ZATRIX_SECRET_STORE_ISOLATED_DIR="$tmp" \
    dbus-run-session -- sh -eu -c '
        probe="$1"
        fifo="$XDG_RUNTIME_DIR/gkd-stdin"
        mkfifo "$fifo"
        gnome-keyring-daemon --foreground --unlock --components=secrets -C "$XDG_RUNTIME_DIR/keyring" <"$fifo" >/dev/null 2>&1 &
        gkd_pid=$!
        trap "kill $gkd_pid 2>/dev/null || true; wait $gkd_pid 2>/dev/null || true" EXIT

        # Provide a synthetic empty passphrase so the isolated login keyring unlocks headlessly.
        printf "\n" >"$fifo"

        i=0
        ready=0
        while [ "$i" -lt 100 ]; do
            if ! kill -0 "$gkd_pid" 2>/dev/null; then
                echo "Private gnome-keyring-daemon exited unexpectedly" >&2
                exit 1
            fi
            if command -v dbus-send >/dev/null 2>&1; then
                if dbus-send --session --dest=org.freedesktop.DBus --type=method_call --print-reply /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner string:org.freedesktop.secrets 2>/dev/null | grep -q "boolean true"; then
                    ready=1
                    break
                fi
            elif [ -S "$XDG_RUNTIME_DIR/keyring/control" ]; then
                ready=1
                break
            fi
            sleep 0.05
            i=$((i + 1))
        done

        if [ "$ready" -ne 1 ]; then
            echo "Timed out waiting for private org.freedesktop.secrets service" >&2
            exit 1
        fi

        "$probe"
    ' _ "$probe"
