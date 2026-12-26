#!/usr/bin/env bash
# All-in-one custom build & deploy script for iDroid on POCO F6 (peridot / SD 8s Gen 3 / Adreno 735)
# Re-applies all custom patches after an iDroid APK update without wiping iOS data:
#   1. libikernel.so  (-O3 -march=armv8.4-a+crc+crypto+lse -flto=thin, stripped):
#      - kernel/path.cpp: container hard-link copy fallback (WhatsApp images/stickers/VN)
#      - kernel/bsd.cpp:  4x (+12 dB) mic PCM gain boost with fd-close cleanup
#   2. libfwprep.so:
#      - tools/fwprep/launchd.go: permanent callservicesd re-enable (WhatsApp voice/video calls)
#      - tools/fwprep/camera.go:  permanent MinFrameRate=1 (WhatsApp video call anti-FC)
#   3. ISP.mediacapture patch (if pasang-ulang.py is present)
#   4. panel.xml (TURNIP + SAFE), gpu-host.args (TU_DEBUG=noubwc,nolrz,flushall), ikernel.args
#   5. KernelSU / Android tuning script
set -euo pipefail

REPO="${IDROID_REPO:-/home/pikri/idroid-beta}"
NDK="${ANDROID_NDK:-/home/pikri/android-ndk-r29}"
STRIP="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"
ADB_ARGS=()
if [[ -n "${ADB_SERIAL:-}" ]]; then
  ADB_ARGS=(-s "$ADB_SERIAL")
fi

echo "==> [1/5] Building optimized libikernel.so (LSE + ThinLTO + -O3)..."
cd "$REPO"
cmake -S . -B build/android-opt -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-33 \
  -DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG -march=armv8.4-a+crc+crypto+lse -flto=thin" \
  -DCMAKE_EXE_LINKER_FLAGS_RELEASE="-flto=thin -Wl,--lto-O3" >/dev/null
cmake --build build/android-opt -j"$(nproc)"
cp build/android-opt/ikernel build/android-opt/ikernel.stripped
"$STRIP" --strip-debug build/android-opt/ikernel.stripped
IKERNEL_MD5=$(md5sum build/android-opt/ikernel.stripped | awk '{print $1}')
echo "    ikernel.stripped: $(du -h build/android-opt/ikernel.stripped | cut -f1) (md5: $IKERNEL_MD5)"

echo "==> [2/5] Building custom libfwprep.so (callservicesd + MinFrameRate=1)..."
ANDROID_NDK="$NDK" sh "$REPO/scripts/build-fwprep.sh" android
FWPREP_MD5=$(md5sum build/android/fwprep | awk '{print $1}')
echo "    fwprep:           $(du -h build/android/fwprep | cut -f1) (md5: $FWPREP_MD5)"

echo "==> [3/5] Pushing binaries to phone..."
adb "${ADB_ARGS[@]}" push build/android-opt/ikernel.stripped /data/local/tmp/ikernel.custom
adb "${ADB_ARGS[@]}" push build/android/fwprep /data/local/tmp/fwprep.custom

echo "==> [4/5] Installing binaries & configs on phone..."
adb "${ADB_ARGS[@]}" shell su << 'EOF'
set -e
am force-stop dev.idroid.panel
pkill -9 -f 'libikernel[.]so' 2>/dev/null || true
pkill -9 -f 'libgpuhost[.]so' 2>/dev/null || true
sleep 1

APK_DIR=$(dirname $(pm path dev.idroid.panel | head -n1 | cut -d: -f2))
IK_DST="$APK_DIR/lib/arm64/libikernel.so"
FW_DST="$APK_DIR/lib/arm64/libfwprep.so"

# Backup originals once if not already saved
[ -f /sdcard/Download/libikernel.asli ] || cp "$IK_DST" /sdcard/Download/libikernel.asli
[ -f /sdcard/Download/libfwprep.asli ] || cp "$FW_DST" /sdcard/Download/libfwprep.asli

cp /data/local/tmp/ikernel.custom "$IK_DST"
cp /data/local/tmp/fwprep.custom "$FW_DST"
chmod 755 "$IK_DST" "$FW_DST"
chown system:system "$IK_DST" "$FW_DST"
restorecon "$IK_DST" "$FW_DST" 2>/dev/null || true
rm -f /data/local/tmp/ikernel.custom /data/local/tmp/fwprep.custom

# Ensure Turnip SAFE + nolrz,flushall + ikernel.args
XML=/data/data/dev.idroid.panel/shared_prefs/panel.xml
if [ -f "$XML" ]; then
  sed -i 's|<string name="gpu_driver_mode">[^<]*</string>|<string name="gpu_driver_mode">TURNIP</string>|g' "$XML"
  sed -i 's|<string name="turnip_mode">[^<]*</string>|<string name="turnip_mode">SAFE</string>|g' "$XML"
fi
rm -f /data/data/dev.idroid.panel/files/gpu-driver

cat > /data/data/dev.idroid.panel/files/gpu-host.args << 'GPUARGS'
--env
TU_DEBUG=noubwc,nolrz,flushall
GPUARGS

cat > /data/data/dev.idroid.panel/files/ikernel.args << 'IKARGS'
--home-cores
--adaptive-phase
--p-cores
SpringBoard,backboardd,WhatsApp,Preferences,MobileSafari,Camera,Photos,Files,Preview,mediaserverd,cameracaptured
IKARGS

echo 4 > /data/data/dev.idroid.panel/files/mic-gain

UID_PANEL=$(stat -c %u /data/data/dev.idroid.panel)
chown "$UID_PANEL:$UID_PANEL" "$XML" /data/data/dev.idroid.panel/files/gpu-host.args /data/data/dev.idroid.panel/files/ikernel.args /data/data/dev.idroid.panel/files/mic-gain
chmod 660 "$XML"
chmod 644 /data/data/dev.idroid.panel/files/gpu-host.args /data/data/dev.idroid.panel/files/ikernel.args /data/data/dev.idroid.panel/files/mic-gain

# Apply Android kernel tuning immediately if KernelSU module exists
if [ -x /data/adb/modules/idroid-perf-boot/service.sh ]; then
  sh /data/adb/modules/idroid-perf-boot/service.sh >/dev/null 2>&1 &
fi

echo "=== Installed MD5 ==="
md5sum "$IK_DST" "$FW_DST"
EOF

echo "==> [5/5] Done! Buka iDroid di HP lo sekarang."
