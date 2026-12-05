#!/usr/bin/env bash
# On-device run of the 2D measurement (tools/perf2d.zig): install the APK, run it, collect logcat, shots and the phone's temperatures.
# Usage: run.sh [--no-install] APK|- [MODE] [RESULTS_DIR]      MODE: all (default) or a variant number
# Touches only dev.gabkit.devrun (install -r, force-stop, launch), the property debug.gabkit.perf2d.mode and the logcat buffer.
set -euo pipefail
PKG=dev.gabkit.devrun
TAG=GabKitPerf2d
INSTALL=1
if [[ ${1:-} == --no-install ]]; then INSTALL=0; shift; fi
APK=${1:?usage: run.sh [--no-install] APK [MODE] [RESULTS_DIR]}
MODE=${2:-all}
OUT=${3:-artifacts/perf2d/$(date -u +%Y%m%dT%H%M%SZ)}
TIMEOUT=${PERF2D_TIMEOUT:-600}
SHOTS=/sdcard/Android/data/$PKG/files/shots
mkdir -p "$OUT"
temps() { adb shell dumpsys battery | grep -E "temperature|level"; adb shell dumpsys thermalservice | grep -E "Thermal Status|mName=(soc|gpu|skin|battery|cpu)" -A1 | grep -E "Thermal Status|mValue|mName" | head -12; }
{ echo "before:"; temps; } >"$OUT/thermal.txt"
adb shell svc power stayon true
adb shell wm dismiss-keyguard
adb shell am force-stop "$PKG"
if ((INSTALL)); then adb install -r "$APK" | tee "$OUT/install.txt"; fi
adb shell setprop debug.gabkit.perf2d.mode "$MODE"
adb shell rm -rf "$SHOTS"
adb logcat -c
adb shell am start -W -n "$PKG/.MainActivity" >"$OUT/start.txt"
status=timeout
deadline=$((SECONDS + TIMEOUT))
while ((SECONDS < deadline)); do
    sleep 3
    if adb logcat -d -s "$TAG:I" | grep -q "PERF2D END"; then status=done; break; fi
    if [[ -z $(adb shell pidof "$PKG" | tr -d '\r') ]]; then
        sleep 1
        if adb logcat -d -s "$TAG:I" | grep -q "PERF2D END"; then status=done; else status=died; fi
        break
    fi
done
{ echo "after:"; temps; } >>"$OUT/thermal.txt"
adb logcat -d >"$OUT/logcat-full.txt"
adb logcat -d -v raw -s "$TAG:I" >"$OUT/perf2d.log"
grep "^ROW" "$OUT/perf2d.log" >"$OUT/rows.txt" || true
adb pull "$SHOTS" "$OUT/" >"$OUT/pull.txt" 2>&1 || echo "no shots pulled" >&2
cat "$OUT/rows.txt"
echo "perf2d: status=$status mode=$MODE results=$OUT"
[[ $status == done ]]
