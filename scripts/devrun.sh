#!/usr/bin/env bash
# On-device run: install the devrun APK, run it, collect logcat and shots.
# Usage: scripts/devrun.sh APK [MODE] [RESULTS_DIR]
#        scripts/devrun.sh --no-install [MODE] [RESULTS_DIR]   (the APK is already installed, e.g. by hand when adb install
#                                                               is blocked; only checks that dev.gabkit.devrun is installed)
#   MODE: new (default: presets, impostor and sharp) | presets | impostor | sharp | all (new, then the older scenes)
#         | crowd | crowd:N | post | x8 | x7 | x6 | x5 | text | fx2d
#   The live modes (live, live-night, fx2d-live) are driven by hand with gk-ctl, not by this script (docs/host.md "Device runs").
#   RESULTS_DIR: default artifacts/devrun/<UTC timestamp>
# Env: ANDROID_SERIAL picks the device, DEVRUN_TIMEOUT is the wait for the end marker in seconds (default 600).
# Touches only the package dev.gabkit.devrun (install -r, force-stop, launch) plus the property debug.gabkit.devrun.mode
# and the logcat buffer; never installs, uninstalls or stops any other package.
# The 2D measurement APK (host/tests/perf2d, tests/perf2d/run.sh) uses the same app id, so installing either replaces the other. Do not give
# either a new id: a phone may refuse one.
set -euo pipefail

PKG=dev.gabkit.devrun
TAG=GabKitDevRun
INSTALL=1
if [[ ${1:-} == --no-install ]]; then INSTALL=0; shift; fi
if ((INSTALL)); then
    APK=${1:?usage: scripts/devrun.sh [--no-install] APK [MODE] [RESULTS_DIR]}
    shift
fi
MODE=${1:-new}
OUT=${2:-artifacts/devrun/$(date -u +%Y%m%dT%H%M%SZ)}
TIMEOUT=${DEVRUN_TIMEOUT:-600}
SHOTS=/sdcard/Android/data/$PKG/files/shots

if ((INSTALL)); then [[ -f $APK ]] || { echo "devrun: no such APK: $APK" >&2; exit 2; }; fi
[[ $MODE =~ ^(new|presets|impostor|sharp|all|crowd|crowd:[0-9]+|post|x8|x7|x6|x5|text|fx2d)$ ]] || { echo "devrun: bad mode: $MODE" >&2; exit 2; }
mkdir -p "$OUT"

adb get-state >/dev/null
adb shell getprop ro.product.model | tr -d '\r' | tee "$OUT/device.txt"

adb shell am force-stop "$PKG"
if ((INSTALL)); then
    adb install -r "$APK" | tee "$OUT/install.txt"
else
    adb shell pm path "$PKG" | tee "$OUT/install.txt" | grep -q '^package:' || { echo "devrun: $PKG is not installed; install the APK first" >&2; exit 2; }
fi
adb shell setprop debug.gabkit.devrun.mode "$MODE"
adb shell rm -rf "$SHOTS"
adb logcat -c
adb shell am start -W -n "$PKG/.MainActivity" >"$OUT/start.txt"

status=timeout
deadline=$((SECONDS + TIMEOUT))
while ((SECONDS < deadline)); do
    sleep 2
    if adb logcat -d -s "$TAG:I" | grep -q "DEVRUN END"; then status=done; break; fi
    if [[ -z $(adb shell pidof "$PKG" | tr -d '\r') ]]; then
        sleep 1 # the end line may land just before the process exits
        if adb logcat -d -s "$TAG:I" | grep -q "DEVRUN END"; then status=done; else status=died; fi
        break
    fi
done

adb logcat -d >"$OUT/logcat-full.txt"
adb logcat -d -v raw -s "$TAG:I" >"$OUT/devrun.log"
grep "^|" "$OUT/devrun.log" >"$OUT/summary.md" || true
grep "shots directory" "$OUT/devrun.log" || true
adb pull "$SHOTS" "$OUT/" >"$OUT/pull.txt" 2>&1 || echo "devrun: no shots pulled (see $OUT/pull.txt)" >&2

cat "$OUT/summary.md"
echo "devrun: status=$status mode=$MODE results=$OUT"
failures=$(sed -n 's/.*DEVRUN END failures=\([0-9]*\).*/\1/p' "$OUT/devrun.log" | tail -1)
[[ $status == done && ${failures:-1} == 0 ]]
