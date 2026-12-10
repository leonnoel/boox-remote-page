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
echo "Installed. Restart KOReader (Menu > Exit, then reopen) to load the plugin."
