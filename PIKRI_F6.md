# Pikri iDroid (POCO F6 / HyperOS 4)

Personal `pikri-f6` fork notes for POCO F6 (`peridot`, Snapdragon 8s Gen 3 / Adreno 735, HyperOS 4 / Android 17).

## Build APK (Compose + Gradle)

```bash
PATH="/home/pikri/Android/Sdk/cmake/3.22.1/bin:$PATH" ./scripts/build-pikri-apk.sh
adb install -r build/apk/pikri-idroid-f6.apk
```

## Thermal & GPU Tuning Notes

- Use `/sys/class/kgsl/kgsl-3d0/devfreq/min_freq` (`255000000`) instead of `max_pwrlevel=0` so HyperOS 4 KGSL does not pin idle GPU clocks at 900 MHz.
- Use Qualcomm Vulkan Driver v840 (`qcom-v840`) with `RB_DISABLE_GPU=1` for zero black-tile artifacts.
- `PocoF6ThermalGuard` automatically applies `sconfig=20` (Smart Brutal) on foreground and `sconfig=0` (Cool) on background or >= 44.5°C.
