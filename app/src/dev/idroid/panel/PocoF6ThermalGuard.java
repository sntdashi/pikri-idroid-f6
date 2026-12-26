// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import android.util.Log;
import java.io.BufferedReader;
import java.io.InputStreamReader;

/**
 * Lightweight Auto-Thermal Guard for POCO F6 (pikri-f6).
 * Active only while Brutal Mode is selected: monitors battery temperature every 6s;
 * steps down to Balanced at >= 46.5 C and restores Brutal once cooled to <= 42.5 C.
 */
final class PocoF6ThermalGuard {
    private static final String TAG = "PocoF6Guard";
    private static final int COOL_TRIGGER_DECI_C = 465;   // 46.5 C
    private static final int RESUME_TRIGGER_DECI_C = 425; // 42.5 C

    private static final Object LOCK = new Object();
    private static volatile boolean running = false;
    private static volatile boolean cooling = false;
    private static Thread worker;

    static final String CMD_BRUTAL =
            "for p in /sys/devices/system/cpu/cpufreq/policy*; do "
          + "  cat $p/cpuinfo_max_freq > $p/scaling_max_freq 2>/dev/null; "
          + "  echo performance > $p/scaling_governor 2>/dev/null; "
          + "done; "
          + "echo 1 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null; "
          + "echo 100 > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null; "
          + "echo 1 > /proc/sys/walt/sched_asymcap_boost 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null; "
          + "echo 1100000000 > /sys/class/kgsl/kgsl-3d0/devfreq/max_freq 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/min_pwrlevel 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/default_pwrlevel 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/throttling 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/bus_split 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/force_bus_on 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/force_rail_on 2>/dev/null; "
          + "echo 500 > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null; "
          + "for d in /sys/class/devfreq/*gpubw* /sys/class/devfreq/*llcc* /sys/class/devfreq/*ddr*; do "
          + "  [ -f $d/max_freq ] && cat $d/max_freq > $d/min_freq 2>/dev/null; "
          + "done; "
          + "echo 512 > /sys/block/sda/queue/read_ahead_kb 2>/dev/null; "
          + "echo 0 > /sys/block/sda/queue/iostats 2>/dev/null; "
          + "echo 2 > /sys/block/sda/queue/rq_affinity 2>/dev/null; "
          + "for pid in $(pgrep -f 'libgpuhost|dev.pikri.idroid' 2>/dev/null); do renice -n -10 -p $pid 2>/dev/null; done; true";

    static final String CMD_BALANCED =
            "for p in /sys/devices/system/cpu/cpufreq/policy*; do "
          + "  cat $p/cpuinfo_max_freq > $p/scaling_max_freq 2>/dev/null; "
          + "  echo walt > $p/scaling_governor 2>/dev/null; "
          + "done; "
          + "echo 1 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null; "
          + "echo 65 > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/thermal_pwrlevel 2>/dev/null; "
          + "echo 1100000000 > /sys/class/kgsl/kgsl-3d0/devfreq/max_freq 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/min_pwrlevel 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/default_pwrlevel 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/throttling 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/force_bus_on 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/force_rail_on 2>/dev/null; "
          + "echo 500 > /sys/class/kgsl/kgsl-3d0/idle_timer 2>/dev/null; "
          + "for d in /sys/class/devfreq/*gpubw* /sys/class/devfreq/*llcc* /sys/class/devfreq/*ddr*; do "
          + "  [ -f $d/min_freq ] && echo 0 > $d/min_freq 2>/dev/null; "
          + "done; true";

    static final String CMD_COOL =
            "for p in /sys/devices/system/cpu/cpufreq/policy*; do echo walt > $p/scaling_governor 2>/dev/null; done; "
          + "echo 0 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null; "
          + "echo 0 > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null; "
          + "echo 10 > /sys/class/kgsl/kgsl-3d0/min_pwrlevel 2>/dev/null; "
          + "echo 6 > /sys/class/kgsl/kgsl-3d0/default_pwrlevel 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/throttling 2>/dev/null; "
          + "echo 1 > /sys/class/kgsl/kgsl-3d0/bus_split 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_clk_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_bus_on 2>/dev/null; "
          + "echo 0 > /sys/class/kgsl/kgsl-3d0/force_rail_on 2>/dev/null; "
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
                Log.i(TAG, "Battery " + (temp / 10.0) + "C >= 46.5C: stepping down to Balanced");
                runSu(CMD_BALANCED);
            } else if (cooling && temp <= RESUME_TRIGGER_DECI_C) {
                cooling = false;
                Log.i(TAG, "Battery " + (temp / 10.0) + "C <= 42.5C: restoring Brutal");
                runSu(CMD_BRUTAL);
            }
        }
    }
}
