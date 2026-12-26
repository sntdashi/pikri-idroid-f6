#!/usr/bin/env bash
# Personal fork APK builder for pikri-f6 (Arch Linux, no macOS/Xcode needed).
# Compiles custom libikernel.so (LSE+ThinLTO), libfwprep.so, JNI, Java/DEX,
# optionally rebrands APP_NAME / APP_ID, merges GPU & guest assets from the
# official installed APK on the phone, zipaligns, and signs with your own key.
set -euo pipefail

REPO="${IDROID_REPO:-/home/pikri/idroid-beta}"
SDK="${ANDROID_HOME:-/home/pikri/Android/Sdk}"
NDK="${ANDROID_NDK:-/home/pikri/android-ndk-r29}"
APP_NAME="${APP_NAME:-Pikri iDroid}"
APP_ID="${APP_ID:-dev.pikri.idroid}"
KEYSTORE="${KEYSTORE:-$HOME/.android/pikri-idroid.keystore}"
KEY_ALIAS="${KEY_ALIAS:-pikri}"
KEY_PASS="${KEY_PASS:-pikrif6idroid}"

JAR="$SDK/platforms/android-37.0/android.jar"
[ -f "$JAR" ] || JAR="$SDK/platforms/android-37/android.jar"
[ -f "$JAR" ] || { echo "Missing Android Platform 37 in $SDK/platforms" >&2; exit 1; }

BT_VERSION="$(ls "$SDK/build-tools" | sort -V | tail -1)"
BT="$SDK/build-tools/$BT_VERSION"
AAPT2="$BT/aapt2"
D8="$BT/d8"
ZIPALIGN="$BT/zipalign"
APKSIGNER="$BT/apksigner"
CC="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android29-clang"
STRIP="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"

cd "$REPO"
O="build/apk"
rm -rf "$O"
mkdir -p "$O/classes" "$O/hidden-classes" "$O/dex" "$O/gen" "$O/lib/arm64-v8a"

echo "==> [1/6] Building optimized libikernel.so (LSE + ThinLTO + -O3)..."
cmake -S . -B build/android-opt -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-33 \
  -DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG -march=armv8.4-a+crc+crypto+lse -mtune=cortex-x4 -fomit-frame-pointer -fno-semantic-interposition -flto=thin" \
  -DCMAKE_EXE_LINKER_FLAGS_RELEASE="-flto=thin -Wl,--lto-O3" >/dev/null
cmake --build build/android-opt -j"$(nproc)"
"$STRIP" --strip-debug -o "$O/lib/arm64-v8a/libikernel.so" build/android-opt/ikernel

echo "==> [2/6] Building custom libfwprep.so..."
ANDROID_NDK="$NDK" sh "$REPO/scripts/build-fwprep.sh" android
cp "$REPO/build/android/fwprep" "$O/lib/arm64-v8a/libfwprep.so"

echo "==> [3/6] Compiling JNI (libidroidpanel.so + libidroidrelay.so)..."
"$CC" -O3 -Wall -Wextra -shared -fPIC -o "$O/lib/arm64-v8a/libidroidpanel.so" app/jni/display.c app/jni/video.c \
  -landroid -lnativewindow -llog -ldl
"$CC" -O3 -Wall -Wextra -fPIE -pie -o "$O/lib/arm64-v8a/libidroidrelay.so" tools/display-relay.c

echo "==> [4/6] Compiling resources, Java & DEX (APP_NAME='$APP_NAME', APP_ID='$APP_ID')..."
cp app/AndroidManifest.xml "$O/AndroidManifest.xml"
sed -i "s|android:label=\"iDroid\"|android:label=\"$APP_NAME\"|g" "$O/AndroidManifest.xml"
if [[ "$APP_ID" != "dev.idroid.panel" ]]; then
  sed -i "s|android:authorities=\"dev\.idroid\.panel\.|android:authorities=\"$APP_ID.|g" "$O/AndroidManifest.xml"
  sed -i "s|android:taskAffinity=\"dev\.idroid\.panel\.|android:taskAffinity=\"$APP_ID.|g" "$O/AndroidManifest.xml"
fi

VERSION_NAME="$(git describe --tags --match 'v[0-9]*' --dirty 2>/dev/null | sed 's/^v//' || echo '0.12.0')-pikri-f6"
VERSION_CODE="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

"$AAPT2" compile --dir app/res -o "$O/res.zip"
LINK_ARGS=(--debug-mode -o "$O/base.apk" -I "$JAR" --manifest "$O/AndroidManifest.xml" --java "$O/gen" \
  --version-code "$VERSION_CODE" --version-name "$VERSION_NAME")
if [[ "$APP_ID" != "dev.idroid.panel" ]]; then
  LINK_ARGS+=(--rename-manifest-package "$APP_ID")
fi
"$AAPT2" link "${LINK_ARGS[@]}" "$O/res.zip"

if [ -d app/hidden-api ]; then
  javac --release 8 -Xlint:-options -cp "$JAR" -d "$O/hidden-classes" $(find app/hidden-api -name '*.java')
fi
JAVAC_CP="$JAR:$O/hidden-classes"
for rj in app/libs/runtime/*.jar; do
  [ -f "$rj" ] && JAVAC_CP="$JAVAC_CP:$rj"
done
javac --release 8 -Xlint:-options -cp "$JAVAC_CP" -d "$O/classes" $(find app/src "$O/gen" -name '*.java')

find "$O/classes" -name '*.class' > "$O/dex-args.txt"
for rj in app/libs/runtime/*.jar; do
  [ -f "$rj" ] && printf '%s\n' "$rj" >> "$O/dex-args.txt"
done
"$D8" --lib "$JAR" --min-api 26 --output "$O/dex" "@$O/dex-args.txt"
(cd "$O/dex" && zip -q -j ../base.apk classes*.dex)

echo "==> [5/6] Packaging native libs & merging official GPU/guest assets..."
OFFICIAL_APK="$REPO/build/official-apk/base.apk"
if [ ! -f "$OFFICIAL_APK" ] && adb get-state >/dev/null 2>&1; then
  mkdir -p "$REPO/build/official-apk"
  PHONE_APK=$(adb shell pm path dev.idroid.panel | head -n1 | tr -d '\r' | cut -d: -f2)
  if [ -n "$PHONE_APK" ]; then
    echo "    Pulling official APK from phone to cache GPU/guest assets..."
    adb pull "$PHONE_APK" "$OFFICIAL_APK" >/dev/null
  fi
fi

if [ -f "$OFFICIAL_APK" ]; then
  mkdir -p "$O/merged"
  # Extract GPU host, Vulkan Turnip/PanVK, and iOS guest assets (skipping binaries we built ourselves)
  unzip -q -o "$OFFICIAL_APK" 'assets/*' 'lib/arm64-v8a/*' -d "$O/merged" 2>/dev/null || true
  cp -f "$O/lib/arm64-v8a/libikernel.so" "$O/merged/lib/arm64-v8a/"
  cp -f "$O/lib/arm64-v8a/libfwprep.so" "$O/merged/lib/arm64-v8a/"
  cp -f "$O/lib/arm64-v8a/libidroidpanel.so" "$O/merged/lib/arm64-v8a/"
  cp -f "$O/lib/arm64-v8a/libidroidrelay.so" "$O/merged/lib/arm64-v8a/"
  if [ -f "$REPO/build/turnip-latest/libvulkan_freedreno.so" ]; then
    cp -f "$REPO/build/turnip-latest/libvulkan_freedreno.so" "$O/merged/lib/arm64-v8a/"
    echo "    Bundled custom latest Mesa Turnip (libvulkan_freedreno.so)!"
  fi
  if [ -f "$REPO/build/guest-airplay/H264H7.videoencoder" ]; then
    mkdir -p "$O/merged/assets/airplay"
    cp -f "$REPO/build/guest-airplay/H264H7.videoencoder" "$O/merged/assets/airplay/"
    echo "    Bundled custom H264H7.videoencoder (replayd + WhatsApp hardware H.264)!"
  fi
  (cd "$O/merged" && zip -q -r ../base.apk assets lib)
  echo "    Merged official GPU & guest assets OK."
else
  (cd "$O" && zip -q -r base.apk lib)
  echo "    [NOTE] Phone unplugged & no build/official-apk/base.apk cached yet."
  echo "           Plug in phone and re-run this script to include GPU/guest assets!"
fi

echo "==> [6/6] Zipaligning & signing APK with personal key..."
if [ ! -f "$KEYSTORE" ]; then
  mkdir -p "$(dirname "$KEYSTORE")"
  keytool -genkeypair -v -keystore "$KEYSTORE" -alias "$KEY_ALIAS" \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass "$KEY_PASS" -keypass "$KEY_PASS" \
    -dname "CN=Pikri F6, OU=iDroid, O=Pikri, L=ID, ST=ID, C=ID" >/dev/null 2>&1
  echo "    Generated personal keystore: $KEYSTORE"
fi

OUT_APK="$O/pikri-idroid-f6.apk"
"$ZIPALIGN" -f -p 4 "$O/base.apk" "$OUT_APK"
"$APKSIGNER" sign --ks "$KEYSTORE" --ks-key-alias "$KEY_ALIAS" \
  --ks-pass "pass:$KEY_PASS" --key-pass "pass:$KEY_PASS" "$OUT_APK"
"$APKSIGNER" verify "$OUT_APK"

echo "==> SUCCESS: $REPO/$OUT_APK ($(du -h "$OUT_APK" | cut -f1))"
