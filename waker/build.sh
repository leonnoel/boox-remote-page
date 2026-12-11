#!/bin/sh
# Builds waker.apk without Gradle. Needs a JDK (17+) and the Android SDK
# platform 33 and build-tools, for example:
#   brew install openjdk@17 && brew install --cask android-commandlinetools
#   sdkmanager "platforms;android-33" "build-tools;34.0.0"
set -e
cd "$(dirname "$0")"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/opt/homebrew/share/android-commandlinetools}}"
PLATFORM="$SDK/platforms/android-33/android.jar"
TOOLS="$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort | tail -1)"
if [ ! -f "$PLATFORM" ] || [ -z "$TOOLS" ]; then
    echo "Android SDK platform 33 and build-tools not found under $SDK (set ANDROID_HOME)."
    exit 1
fi

rm -rf build && mkdir -p build/classes build/dex
"$TOOLS/aapt2" link -o build/base.apk --manifest AndroidManifest.xml -I "$PLATFORM"
javac -source 8 -target 8 -Xlint:-options -cp "$PLATFORM" -d build/classes \
    src/org/booxremotepage/waker/*.java
"$TOOLS/d8" --min-api 27 --lib "$PLATFORM" --output build/dex $(find build/classes -name '*.class')
(cd build/dex && zip -q ../base.apk classes.dex)
"$TOOLS/zipalign" -f 4 build/base.apk build/aligned.apk

# A local signing key, created once. Keep it: updates must be signed with the same key.
if [ ! -f waker.keystore ]; then
    keytool -genkeypair -keystore waker.keystore -storepass android -keypass android \
        -alias waker -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Remote page waker"
fi
"$TOOLS/apksigner" sign --ks waker.keystore --ks-pass pass:android --out waker.apk build/aligned.apk
echo "Built $(pwd)/waker.apk"
