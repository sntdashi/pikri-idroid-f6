#!/usr/bin/env bash
# Personal fork APK builder for pikri-f6 (Arch Linux, Kotlin/Compose + Gradle).
# Compiles custom libikernel.so (LSE+ThinLTO), libfwprep.so, JNI, merges GPU &
# guest assets from official APK + custom Turnip + H264H7.videoencoder, then
# builds & signs dev.pikri.idroid via Gradle.
set -euo pipefail

REPO="${IDROID_REPO:-/home/pikri/idroid-beta}"
SDK="${ANDROID_HOME:-/home/pikri/Android/Sdk}"
NDK="${ANDROID_NDK:-/home/pikri/android-ndk-r29}"
APP_NAME="${APP_NAME:-Pikri iDroid}"
APP_ID="${APP_ID:-dev.pikri.idroid}"
KEYSTORE="${KEYSTORE:-$HOME/.android/pikri-idroid.keystore}"
KEY_ALIAS="${KEY_ALIAS:-pikri}"
KEY_PASS="${KEY_PASS:-pikrif6idroid}"

CC="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android29-clang"
STRIP="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"

cd "$REPO"
O="build/apk"
rm -rf "$O"
mkdir -p "$O/assets" "$O/lib/arm64-v8a"

VERSION_NAME="$(git describe --tags --match 'v[0-9]*' --dirty 2>/dev/null | sed 's/^v//' || echo '0.14.1')-pikri-f6"
VERSION_CODE="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
printf 'name=%s\ncode=%s\n' "$VERSION_NAME" "$VERSION_CODE" > "$O/version.properties"

echo "==> [1/5] Building optimized libikernel.so (LSE + ThinLTO + -O3)..."
cmake -S . -B build/android-opt -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-33 \
  -DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG -march=armv8.4-a+crc+crypto+lse -mtune=cortex-x4 -fomit-frame-pointer -fno-semantic-interposition -flto=thin" \
  -DCMAKE_EXE_LINKER_FLAGS_RELEASE="-flto=thin -Wl,--lto-O3" >/dev/null
cmake --build build/android-opt -j"$(nproc)"
"$STRIP" --strip-debug -o "$O/lib/arm64-v8a/libikernel.so" build/android-opt/ikernel

echo "==> [2/5] Building custom libfwprep.so..."
ANDROID_NDK="$NDK" sh "$REPO/scripts/build-fwprep.sh" android
cp "$REPO/build/android/fwprep" "$O/lib/arm64-v8a/libfwprep.so"

echo "==> [3/5] Compiling JNI (libidroidpanel.so + libidroidrelay.so + libidroidkeygrab.so)..."
"$CC" -O3 -Wall -Wextra -shared -fPIC -o "$O/lib/arm64-v8a/libidroidpanel.so" app/jni/display.c app/jni/video.c \
  -landroid -lnativewindow -llog -ldl
"$CC" -O3 -Wall -Wextra -fPIE -pie -o "$O/lib/arm64-v8a/libidroidrelay.so" tools/display-relay.c
"$CC" -O3 -Wall -Wextra -fPIE -pie -o "$O/lib/arm64-v8a/libidroidkeygrab.so" app/jni/keygrab.c

echo "==> [4/5] Staging official GPU/guest assets + custom Turnip + H264H7.videoencoder..."
OFFICIAL_APK="$REPO/build/official-apk/base.apk"
if [ -f "$OFFICIAL_APK" ]; then
  mkdir -p "$O/merged"
  unzip -q -o "$OFFICIAL_APK" 'assets/*' 'lib/arm64-v8a/*' -d "$O/merged" 2>/dev/null || true
  cp -a "$O/merged/assets/." "$O/assets/" 2>/dev/null || true
  for so in "$O/merged/lib/arm64-v8a/"*.so; do
    base="$(basename "$so")"
    case "$base" in
      libikernel.so|libfwprep.so|libidroidpanel.so|libidroidrelay.so|libidroidkeygrab.so) ;;
      *) cp -f "$so" "$O/lib/arm64-v8a/" ;;
    esac
  done
  rm -rf "$O/merged"
  echo "    Staged official GPU & guest assets OK."
fi

if [ -f "$REPO/build/turnip-latest/libvulkan_freedreno.so" ]; then
  cp -f "$REPO/build/turnip-latest/libvulkan_freedreno.so" "$O/lib/arm64-v8a/"
  echo "    Bundled custom latest Mesa Turnip (libvulkan_freedreno.so)!"
fi
if [ -f "$REPO/build/guest-airplay/H264H7.videoencoder" ]; then
  mkdir -p "$O/assets/airplay"
  cp -f "$REPO/build/guest-airplay/H264H7.videoencoder" "$O/assets/airplay/"
  echo "    Bundled custom H264H7.videoencoder (replayd + WhatsApp hardware H.264)!"
fi
if [ -e .git ] && revision=$(git describe --always --exclude='*' --abbrev=64 --dirty 2>/dev/null); then
  printf '%s\n' "$revision" > "$O/assets/revision.txt"
fi

echo "==> [5/5] Building & signing Compose APK via Gradle (APP_NAME='$APP_NAME', APP_ID='$APP_ID')..."
if [ ! -f "$KEYSTORE" ]; then
  mkdir -p "$(dirname "$KEYSTORE")"
  keytool -genkeypair -v -keystore "$KEYSTORE" -alias "$KEY_ALIAS" \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass "$KEY_PASS" -keypass "$KEY_PASS" \
    -dname "CN=Pikri F6, OU=iDroid, O=Pikri, L=ID, ST=ID, C=ID" >/dev/null 2>&1
  echo "    Generated personal keystore: $KEYSTORE"
fi

ANDROID_HOME="$SDK" ANDROID_SDK_ROOT="$SDK" ./gradlew :app:assembleRelease \
  -PpikriAppId="$APP_ID" \
  -PpikriAppName="$APP_NAME" \
  -PpikriKeystore="$KEYSTORE" \
  -PpikriKeyAlias="$KEY_ALIAS" \
  -PpikriKeyPass="$KEY_PASS"

OUT_APK="$O/pikri-idroid-f6.apk"
cp -f build/gradle/app/outputs/apk/release/app-release.apk "$OUT_APK"

BT_VERSION="$(ls "$SDK/build-tools" | sort -V | tail -1)"
"$SDK/build-tools/$BT_VERSION/apksigner" verify "$OUT_APK"

echo "==> SUCCESS: $REPO/$OUT_APK ($(du -h "$OUT_APK" | cut -f1), version=$VERSION_NAME)"
