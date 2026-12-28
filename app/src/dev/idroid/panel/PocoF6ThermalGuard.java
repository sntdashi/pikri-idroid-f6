// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import android.util.Log;
import java.io.BufferedReader;
import java.io.InputStreamReader;

/**
 * Lightweight Auto-Thermal Guard for POCO F6 (pikri-f6).
 * Active only while Brutal Mode is selected: monitors battery temperature every 6s;
 * steps down to Cool at >= 44.5 C and restores Smart Brutal once cooled to <= 41.0 C.
 */
final class PocoF6ThermalGuard {
    private static final String TAG = "PocoF6Guard";
    private static final int COOL_TRIGGER_DECI_C = 445;   // 44.5 C
    private static final int RESUME_TRIGGER_DECI_C = 410; // 41.0 C

    private static final Object LOCK = new Object();
    private static volatile boolean running = false;
    private static volatile boolean cooling = false;
    private static Thread worker;

    // Smart Brutal: full 3.01 GHz CPU + 1.1 GHz GPU on demand via WALT, zero idle heat burn
    static final String CMD_BRUTAL =
            "echo 20 > /sys/class/thermal/thermal_message/sconfig 2>/dev/null; "
          + "for p in /sys/devices/system/cpu/cpufreq/policy*; do "
          + "  echo walt > $p/scaling_governor 2>/dev/null; "
          + "  cat $p/cpuinfo_min_freq > $p/scaling_min_freq 2>/dev/null; "
          + "  cat $p/cpuinfo_max_freq > $p/scaling_max_freq 2>/dev/null; "
          + "done; "
          + "echo 1 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null; "
          + "echo 50 > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null; "
          + "echo 1 > /proc/sys/walt/sched_asymcap_boost 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null; "
          + "echo 1100000000 > /sys/class/kgsl/kgsl-3d0/devfreq/max_freq 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/max_pwrlevel 2>/dev/null; "
          + "echo 10 > /sys/class/kgsl/kgsl-3d0/min_pwrlevel 2>/dev/null; "
          + "echo 5 > /sys/class/kgsl/kgsl-3d0/default_pwrlevel 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/throttling 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_bus_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_rail_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_no_nap 2>/dev/null; "
          + "echo 100 > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null; "
          + "for d in /sys/class/devfreq/*gpubw* /sys/class/devfreq/*llcc* /sys/class/devfreq/*ddr*; do "
          + "  [ -f $d/min_freq ] && echo 0 > $d/min_freq 2>/dev/null; "
          + "done; "
          + "echo 512 > /sys/block/sda/queue/read_ahead_kb 2>/dev/null; "
          + "echo 0 > /sys/block/sda/queue/iostats 2>/dev/null; "
          + "echo 2 > /sys/block/sda/queue/rq_affinity 2>/dev/null; "
          + "for pid in $(pgrep -f 'libgpuhost|dev.pikri.idroid' 2>/dev/null); do renice -n -10 -p $pid 2>/dev/null; done; true";

    static final String CMD_BALANCED =
            "echo 10 > /sys/class/thermal/thermal_message/sconfig 2>/dev/null; "
          + "for p in /sys/devices/system/cpu/cpufreq/policy*; do "
          + "  echo walt > $p/scaling_governor 2>/dev/null; "
          + "  cat $p/cpuinfo_min_freq > $p/scaling_min_freq 2>/dev/null; "
          + "  cat $p/cpuinfo_max_freq > $p/scaling_max_freq 2>/dev/null; "
          + "done; "
          + "echo 1 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null; "
          + "echo 35 > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null; "
          + "echo 1100000000 > /sys/class/kgsl/kgsl-3d0/devfreq/max_freq 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/max_pwrlevel 2>/dev/null; "
          + "echo 10 > /sys/class/kgsl/kgsl-3d0/min_pwrlevel 2>/dev/null; "
          + "echo 6 > /sys/class/kgsl/kgsl-3d0/default_pwrlevel 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/throttling 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_bus_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_rail_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_no_nap 2>/dev/null; "
          + "echo 80 > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null; "
          + "for d in /sys/class/devfreq/*gpubw* /sys/class/devfreq/*llcc* /sys/class/devfreq/*ddr*; do "
          + "  [ -f $d/min_freq ] && echo 0 > $d/min_freq 2>/dev/null; "
          + "done; true";

    static final String CMD_COOL =
            "echo 0 > /sys/class/thermal/thermal_message/sconfig 2>/dev/null; "
          + "for p in /sys/devices/system/cpu/cpufreq/policy*; do "
          + "  echo walt > $p/scaling_governor 2>/dev/null; "
          + "  cat $p/cpuinfo_min_freq > $p/scaling_min_freq 2>/dev/null; "
          + "done; "
          + "echo 0 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null; "
          + "echo 0 > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null; "
          + "echo 10 > /sys/class/kgsl/kgsl-3d0/min_pwrlevel 2>/dev/null; "
          + "echo 6 > /sys/class/kgsl/kgsl-3d0/default_pwrlevel 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/throttling 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/bus_split 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_bus_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_rail_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_no_nap 2>/dev/null; "
          + "echo 80 > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null; "
          + "for d in /sys/class/devfreq/*gpubw* /sys/class/devfreq/*llcc* /sys/class/devfreq/*ddr*; do "
          + "  [ -f $d/min_freq ] && echo 0 > $d/min_freq 2>/dev/null; "
          + "done; true";

    private PocoF6ThermalGuard() { }

    static String statusTag() {
        if (!running) return "";
        return cooling ? " [Guard: Cooling]" : " [Guard: Active]";
    }

    static void start() {
        synchronized (LOCK) {
            if (running) return;
            running = true;
            cooling = false;
            worker = new Thread(PocoF6ThermalGuard::loop, "pikri-thermal-guard");
            worker.setDaemon(true);
            worker.start();
        }
    }

    static void stop() {
        synchronized (LOCK) {
            running = false;
            cooling = false;
            if (worker != null) {
                worker.interrupt();
                worker = null;
            }
        }
    }

    /** Auto-apply saved POCO F6 profile when Pikri iDroid enters foreground. */
    static void onForeground(android.content.Context ctx) {
        if (ctx == null) return;
        int prof = ctx.getSharedPreferences("panel", android.content.Context.MODE_PRIVATE)
                .getInt("pikri_f6_profile", 0);
        new Thread(() -> {
            if (prof == 1) {
                int temp = readBatteryDeciC();
                start();
                if (temp >= COOL_TRIGGER_DECI_C) {
                    cooling = true;
                    runSu(CMD_COOL);
                } else {
                    runSu(CMD_BRUTAL);
                }
            } else if (prof == 2) {
                stop();
                runSu(CMD_COOL);
            } else {
                stop();
                runSu(CMD_BALANCED);
            }
        }, "pikri-f6-fg").start();
    }

    /** Drop to Cool mode when leaving Pikri iDroid so HyperOS stays cool in background. */
    static void onBackground() {
        stop();
        new Thread(() -> runSu(CMD_COOL), "pikri-f6-bg").start();
    }

    private static final String CMD_KEEP_UNLOCKED =
            "echo 20 > /sys/class/thermal/thermal_message/sconfig 2>/dev/null; "
          + "for p in /sys/devices/system/cpu/cpufreq/policy*; do "
          + "  cat $p/cpuinfo_max_freq > $p/scaling_max_freq 2>/dev/null; "
          + "done; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null; true";

    private static int readBatteryDeciC() {
        try {
            Process p = new ProcessBuilder("su", "-c", "cat /sys/class/power_supply/battery/temp 2>/dev/null").start();
            try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream()))) {
                String line = r.readLine();
                p.waitFor();
                if (line != null && !line.trim().isEmpty()) return Integer.parseInt(line.trim());
            }
        } catch (Exception ignored) { }
        return -1;
    }

    private static void runSu(String cmd) {
        try {
            new ProcessBuilder("su", "-c", cmd).start().waitFor();
        } catch (Exception ignored) { }
    }

    private static void loop() {
        while (running) {
            try {
                Thread.sleep(6000);
            } catch (InterruptedException e) {
                break;
            }
            if (!running) break;
            int temp = readBatteryDeciC();
            if (temp <= 0) continue;
            if (!cooling && temp >= COOL_TRIGGER_DECI_C) {
                cooling = true;
                Log.i(TAG, "Battery " + (temp / 10.0) + "C >= 44.5C: stepping down to Cool");
                runSu(CMD_COOL);
            } else if (cooling && temp <= RESUME_TRIGGER_DECI_C) {
                cooling = false;
                Log.i(TAG, "Battery " + (temp / 10.0) + "C <= 41.0C: restoring Smart Brutal");
                runSu(CMD_BRUTAL);
            } else if (!cooling) {
                // Prevent HyperOS 4 charging daemon from silently re-capping P-cores while < 44.5C
                runSu(CMD_KEEP_UNLOCKED);
            }
        }
    }
}
