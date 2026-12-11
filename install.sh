#!/bin/sh
# Installs KOReader (if given an APK) and the Remote page plugin on a
# USB-connected Android e-reader with USB debugging enabled.
# Usage: ./install.sh [koreader.apk]
set -e
cd "$(dirname "$0")"

config=remotepage.koplugin/config.lua
if [ ! -f "$config" ]; then
    cp remotepage.koplugin/config.example.lua "$config"
    echo "Created $config. Fill in your relay server and topic, then run this again."
    exit 1
fi
if grep -qE '^ *(server|topic) = ""' "$config"; then
    echo "Fill in server and topic in $config first."
    exit 1
fi

adb get-state >/dev/null

if [ -n "$1" ]; then
    adb install -r "$1"
fi

# KOReader creates /sdcard/koreader on first launch.
if ! adb shell '[ -d /sdcard/koreader ]'; then
    echo "Open KOReader on the device once (grant storage access), then run this again."
    exit 1
fi

adb shell mkdir -p /sdcard/koreader/plugins
adb push remotepage.koplugin /sdcard/koreader/plugins/
echo "Installed the plugin. Restart KOReader (Menu > Exit, then reopen) to load it."

# Optional: the waker app, which wakes a sleeping device when a message arrives.
if [ -f waker/waker.apk ]; then
    waker=org.booxremotepage.waker
    server=$(sed -n 's/^ *server *= *"\(.*\)".*/\1/p' "$config")
    topic=$(sed -n 's/^ *topic *= *"\(.*\)".*/\1/p' "$config")
    adb install -r waker/waker.apk
    # BOOX freezes newly installed apps.
    adb shell pm enable "$waker" >/dev/null
    # Only exists on Android 13+.
    adb shell pm grant "$waker" android.permission.POST_NOTIFICATIONS 2>/dev/null || true
    # Lets the waker open KOReader from the background.
    adb shell appops set "$waker" SYSTEM_ALERT_WINDOW allow
    adb shell dumpsys deviceidle whitelist "+$waker" >/dev/null
    case "$server$topic" in
        *\'*) echo "The relay address and topic can't contain a single quote."; exit 1 ;;
    esac
    adb shell "am start -n $waker/.SetupActivity --es server '$server' --es topic '$topic'" >/dev/null
    echo "Installed the waker app and started it."
else
    echo "Skipped the waker app (build it with waker/build.sh to wake the device from sleep)."
fi
