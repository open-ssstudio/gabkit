#!/bin/sh
# Package librbench.so into a signed, zipaligned APK.
# usage: package-apk.sh <so> <sdk> <build-tools-version> <platform> <artifacts-dir> <manifest-dir> <out.apk> <version-code> <snkrx-content-dir>
set -eu
SO=$1 SDK=$2 BT=$3 PLAT=$4 ART=$5 SRC=$6 OUT=$7 VC=$8 CONTENT=$9
BTD=$SDK/build-tools/$BT
JAR=$SDK/platforms/android-$PLAT/android.jar
[ -x "$BTD/aapt2" ] || { echo "missing $BTD/aapt2" >&2; exit 1; }
[ -f "$JAR" ] || { echo "missing $JAR" >&2; exit 1; }
command -v java >/dev/null || { echo "no java on PATH (apksigner needs a JRE)" >&2; exit 1; }

mkdir -p "$ART"
ART=$(cd "$ART" && pwd)
SRC=$(cd "$SRC" && pwd)
case $OUT in /*) ;; *) OUT=$PWD/$OUT ;; esac
KS=$ART/debug.keystore
if [ ! -f "$KS" ]; then
  keytool -genkeypair -keystore "$KS" -storepass android -keypass android -alias androiddebugkey \
    -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US" >/dev/null
fi

W=$ART/apk-work
rm -rf "$W"; mkdir -p "$W/stage/lib/arm64-v8a"
cp "$SO" "$W/stage/lib/arm64-v8a/librbench.so"

# Art for the snkrx scenes: copied (git-ignored, under artifacts/) into the APK's assets/ folder.
mkdir -p "$W/assets"
while read -r f; do
  [ -z "$f" ] && continue
  mkdir -p "$W/assets/$(dirname "$f")"
  cp "$CONTENT/$f" "$W/assets/$f" || echo "MISSING asset: $f" >&2
done < "$SRC/../assets.txt"

"$BTD/aapt2" compile "$SRC/res/values/styles.xml" -o "$W/res.zip"
"$BTD/aapt2" link -o "$W/base.apk" -I "$JAR" --manifest "$SRC/AndroidManifest.xml" \
  --min-sdk-version 29 --target-sdk-version 35 --version-code "$VC" --version-name "bench-$VC" \
  -A "$W/assets" "$W/res.zip"

# stored (uncompressed) so the loader maps it straight from the APK; zipalign page-aligns it
(cd "$W/stage" && zip -q -0 -X "$W/base.apk" lib/arm64-v8a/librbench.so)
rm -f "$W/aligned.apk"
"$BTD/zipalign" -f -P 16 4 "$W/base.apk" "$W/aligned.apk"
"$BTD/apksigner" sign --ks "$KS" --ks-pass pass:android --key-pass pass:android --out "$OUT" "$W/aligned.apk"
"$BTD/apksigner" verify "$OUT"
echo "apk: $OUT"
