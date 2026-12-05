#!/usr/bin/env bash
# On-device run of the 2D measurement (tools/perf2d.zig): install the APK, run it, collect logcat, shots and the phone's temperatures.
# Usage: run.sh [--no-install] APK|- [MODE] [RESULTS_DIR]      MODE: all (default) or a variant number
# Touches only dev.gabkit.devrun (install -r, force-stop, launch), the property debug.gabkit.perf2d.mode, the logcat buffer and, while it runs,
# stay_on_while_plugged_in (restored on exit).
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
temps() { adb shell dumpsys battery | grep -E "temperature|level"; adb shell dumpsys thermalservice | grep -E "Thermal Status|mName=(soc|gpu|skin|battery|cpu)" -A1 | grep -E "Thermal Status|mValue|mName" | head -12 || true; }
{ echo "before:"; temps; } >"$OUT/thermal.txt"
# The screen must stay on while the app runs. The shell cannot `settings put` that setting; `svc power stayon` writes it but names only
# true (15), false (0), ac (1), usb (2) and wireless (4). So: 15 is already what the run needs and is left alone, 0, 1, 2 and 4 are set
# to true for the run and put back on exit, and any other value is left alone.
STAY=$(adb shell settings get global stay_on_while_plugged_in | tr -d '\r')
case $STAY in
    0) BACK=false ;; 1) BACK=ac ;; 2) BACK=usb ;; 4) BACK=wireless ;; 15) BACK= ;;
    *) BACK= ; echo "perf2d: stay_on_while_plugged_in is $STAY, left as it is" >&2 ;;
esac
if [[ $STAY =~ ^(0|1|2|4)$ ]]; then
    trap 'adb shell svc power stayon "$BACK" >/dev/null' EXIT
    adb shell svc power stayon true
fi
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
