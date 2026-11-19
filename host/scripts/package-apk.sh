#!/bin/sh
set -eu
if [ "$#" -ne 4 ]; then
    echo "usage: package-apk.sh <android-sdk> <build-tools-version> <platform-api> <out.apk>" >&2
    exit 2
fi
sdk=$1
tools=$sdk/build-tools/$2
api=$3
jar=$sdk/platforms/android-$api/android.jar
case $4 in /*) output=$4 ;; *) output=$PWD/$4 ;; esac
cd "$(dirname "$0")/.."

command -v javac >/dev/null || { echo "JDK required: javac is missing" >&2; exit 1; }
[ -f "$jar" ] || { echo "Android SDK platform missing: $jar" >&2; exit 1; }
[ -d zig-out/android-java ] || { echo "Run zig build cross android-java first" >&2; exit 1; }
mkdir -p artifacts "$(dirname "$output")"
work=$(mktemp -d "$PWD/artifacts/apk.XXXXXX")
trap 'rm -rf "$work"' EXIT
stage=$work/stage
mkdir -p "$work/classes" "$stage/lib/arm64-v8a" "$stage/lib/x86_64"
for abi in arm64-v8a x86_64; do
    cp "zig-out/cross/$abi/libmain.so" "$stage/lib/$abi/libmain.so"
done
find zig-out/android-java -type f -name '*.java' -print > "$work/sources"
printf '%s\n' android/HostActivity.java >> "$work/sources"
javac --release 8 -classpath "$jar" -d "$work/classes" @"$work/sources"
jar cf "$work/classes.jar" -C "$work/classes" .
"$tools/d8" --min-api 29 --lib "$jar" --output "$stage" "$work/classes.jar"
"$tools/aapt2" link -o "$work/base.apk" -I "$jar" --manifest android/AndroidManifest.xml
(cd "$stage" && zip -q -0 -X "$work/base.apk" classes.dex lib/arm64-v8a/libmain.so lib/x86_64/libmain.so)
"$tools/zipalign" -P 16 -f 4 "$work/base.apk" "$work/aligned.apk"

keystore=$PWD/artifacts/debug.keystore
if [ ! -f "$keystore" ]; then
    keytool -genkeypair -keystore "$keystore" -storepass android -keypass android -alias androiddebugkey \
      -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US"
fi
"$tools/apksigner" sign --ks "$keystore" --ks-pass pass:android --key-pass pass:android \
  --out "$output" "$work/aligned.apk"
"$tools/apksigner" verify "$output"
