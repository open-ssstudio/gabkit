#!/usr/bin/env python3
"""Checks for the Android Gradle packaging path (docs/host.md "Android third-party SDKs").

  android-gradle-check.py merge     manifest fragment merge: duplicates collapse, conflicts fail (needs java)
  android-gradle-check.py firebase  the consumer's SDK variant with the firebase glue: plugins and the Crashlytics block in
                                    the generated build, google-services.json copied into the work directory only, the
                                    unstripped app/symbols libraries carry the APK's build IDs, the consent-first meta-data
                                    in the APK manifest, and a JSON without the app id fails with the plugin's message
                                    (needs the SDK, Gradle and the locked dependencies; skips without the SDK)
  android-gradle-check.py firebase-java  GkFirebase's record handling on the JVM with stubs (needs javac)
  android-gradle-check.py profiles  the consumer's release and dev APKs (Gradle-free and Gradle): the dev ones have INTERNET, are
                                    debuggable and carry live control (`gk_net_listen` in the unstripped libmain.so, the
                                    `gk_listen` intent extra in the dex); the release one has none of it (needs the SDK; skips
                                    without it)
  android-gradle-check.py wrapper   scripts/firebase-distribute.py with a fake `firebase` on PATH: credentials only from the
                                    environment, refusal without them, route order, the mapping id check, the app id lookup, the
                                    default release notes, the dry run (needs python3 and git)
  android-gradle-check.py distribute  the consumer's `sdk-distribute` step as a dry run: the upload plan runs mapping before
                                    symbols, the APK carries the archived mapping id, a dev app is refused (needs the SDK, Gradle
                                    and the locked dependencies; skips without the SDK)
  android-gradle-check.py signing   release build with a relative keystore through the consumer's SDK variant, signature
                                    checks and a scan of the Gradle cache for digests of the passwords (needs the SDK,
                                    Gradle and the network on the first run)
"""
import hashlib
import io
import json
import os
import re
import shutil
import signal
import time
import struct
import zipfile
import subprocess
import sys
import tempfile
from pathlib import Path

HOST = Path(__file__).resolve().parent.parent
TOOL = HOST / "tools" / "AndroidApk.java"
CONSUMER = HOST / "tests" / "consumer"

MANIFEST = """<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
{body}</manifest>
"""


def fragment(directory, name, application="", top=""):
    body = top + ("    <application>\n%s    </application>\n" % application if application else "")
    path = directory / name
    path.write_text(MANIFEST.format(body=body))
    return path


def merge(files, out):
    return subprocess.run(
        ["java", "-XX:-UsePerfData", str(TOOL), "merge-manifests", str(out)] + [str(f) for f in files],
        capture_output=True, text=True)


def check_merge():
    perm = '    <uses-permission android:name="android.permission.INTERNET" />\n'
    meta = '        <meta-data android:name="k" android:value="1" />\n'
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        a = fragment(tmp, "a.xml", meta, perm)
        b = fragment(tmp, "b.xml", meta, perm + '    <uses-permission android:name="android.permission.VIBRATE" />\n')
        out = tmp / "out.xml"
        result = merge([a, b], out)
        assert result.returncode == 0, result.stderr
        text = out.read_text()
        assert text.count("android.permission.INTERNET") == 1, text
        assert text.count("android.permission.VIBRATE") == 1, text
        assert text.count('android:name="k"') == 1, text

        clash = fragment(tmp, "c.xml", '        <meta-data android:name="k" android:value="2" />\n')
        result = merge([a, clash], tmp / "bad.xml")
        assert result.returncode != 0 and "conflicts" in result.stderr, (result.returncode, result.stderr)
        # An attribute only one fragment has changes the declaration (maxSdkVersion drops INTERNET on current devices).
        capped = fragment(tmp, "d.xml", "", '    <uses-permission android:name="android.permission.INTERNET" android:maxSdkVersion="28" />\n')
        plain = fragment(tmp, "e.xml", "", perm)
        for order in ([plain, capped], [capped, plain]):
            result = merge(order, tmp / "cap.xml")
            assert result.returncode != 0 and "conflicts" in result.stderr, (result.returncode, result.stderr)
        # A later fragment's tools:node keeps its namespace although the first fragment never declares it (the
        # Firebase fragment removes the ad id permissions that way).
        tools = tmp / "z.xml"
        tools.write_text('<?xml version="1.0" encoding="utf-8"?>\n'
                         '<manifest xmlns:android="http://schemas.android.com/apk/res/android" '
                         'xmlns:tools="http://schemas.android.com/tools">\n'
                         '    <uses-permission android:name="com.google.android.gms.permission.AD_ID" tools:node="remove" />\n'
                         '</manifest>\n')
        result = merge([a, tools], tmp / "tools.xml")
        assert result.returncode == 0, result.stderr
        import xml.etree.ElementTree as ET
        root = ET.parse(tmp / "tools.xml").getroot()
        removed = [e for e in root.iter("uses-permission")
                   if e.get("{http://schemas.android.com/tools}node") == "remove"]
        assert len(removed) == 1, (tmp / "tools.xml").read_text()
        # The same prefix bound to two namespaces fails instead of silently taking the first.
        clash_ns = tmp / "y.xml"
        clash_ns.write_text('<?xml version="1.0" encoding="utf-8"?>\n'
                            '<manifest xmlns:android="http://schemas.android.com/apk/res/android" '
                            'xmlns:tools="http://example.com/not-tools">\n'
                            '    <uses-permission android:name="android.permission.CAMERA" tools:node="remove" />\n'
                            '</manifest>\n')
        result = merge([tools, clash_ns], tmp / "clash-ns.xml")
        assert result.returncode != 0 and "bind the prefix tools" in result.stderr, (result.returncode, result.stderr)
    print("manifest merge: ok")


def build_id(data):
    """The GNU build ID of an ELF64 little-endian image, as hex; None without one."""
    assert data[:4] == b"\x7fELF" and data[4] == 2 and data[5] == 1, "not an ELF64 LE image"
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    for i in range(shnum):
        base = shoff + i * shentsize
        kind, = struct.unpack_from("<I", data, base + 4)
        if kind != 7:  # SHT_NOTE
            continue
        offset, size = struct.unpack_from("<QQ", data, base + 0x18)
        at = offset
        while at + 12 <= offset + size:
            namesz, descsz, note = struct.unpack_from("<III", data, at)
            name = data[at + 12:at + 12 + namesz]
            desc_at = at + 12 + ((namesz + 3) & ~3)
            if note == 3 and name.rstrip(b"\0") == b"GNU":
                return data[desc_at:desc_at + descsz].hex()
            at = desc_at + ((descsz + 3) & ~3)
    return None


def config_copies(root, config_bytes):
    """Every copy of a google-services.json under root: the file itself, the google-services plugin's generated
    resources, or any small file holding the JSON."""
    found = []
    for path in root.rglob("*"):
        if "processReleaseGoogleServices" in path.parts:
            found.append(path)
            continue
        if not path.is_file() or path.is_symlink():
            continue
        if path.name.startswith("google-services"):
            found.append(path)
            continue
        try:
            if path.stat().st_size <= 65536:
                data = path.read_bytes()
                if data == config_bytes or b'"project_info"' in data:
                    found.append(path)
        except OSError:
            pass
    return found


def check_firebase():
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or Path.home() / "Android/Sdk")
    if not (sdk / "platforms").is_dir():
        print("firebase: skipped (no Android SDK at %s)" % sdk)
        return
    if not (sdk / "cmdline-tools" / "latest" / "bin" / "apkanalyzer").is_file():
        print("firebase: skipped (no cmdline-tools/latest/apkanalyzer under %s)" % sdk)
        return
    app_id = "dev.gabkit.consumer.sdk"
    cache = CONSUMER / ".zig-cache"
    placeholder = CONSUMER / "sdk" / "google-services.json"
    subprocess.run(["zig", "build", "apk-sdk"], cwd=CONSUMER, check=True)
    project = cache / "gabkit-gradle" / app_id
    work = project / "app"
    gradle = (work / "build.gradle.kts").read_text()
    for want in ("alias(libs.plugins.google.services)", "alias(libs.plugins.firebase.crashlytics)",
                 "unstrippedNativeLibsDir = file(\"symbols\")", "mappingFileUploadEnabled = true",
                 'implementation("com.google.firebase:firebase-analytics:24.0.0")',
                 'implementation("com.google.firebase:firebase-crashlytics-ndk:21.1.0")'):
        assert want in gradle, "generated build.gradle.kts lacks " + want
    # The config is in the work directory only while Gradle runs; nothing under the cache root keeps a copy.
    copies = config_copies(cache, placeholder.read_bytes())
    assert not copies, "google-services.json left in the Zig cache: %r" % copies[:5]

    # A normal build runs no upload task, and the app carries a real R8 mapping id (with the upload off the plugin
    # injects zeros, and Crashlytics could never deobfuscate).
    log = (project / "build" / "gabkit-gradle.log").read_text()
    assert "uploadCrashlytics" not in log, "a normal build ran a Crashlytics upload task"
    apk = CONSUMER / "zig-out" / (app_id + ".apk")
    # The id is archived beside mapping.txt, as text and as the resource file the Firebase CLI takes. The APK must carry it. The
    # work directory's own copy is not compared: the SIGTERM and wrong-JSON builds below reuse the directory and inject a new
    # id there, so a later run (whose normal build is a cache hit) would see theirs.
    symbols = CONSUMER / "zig-out" / "sdk-symbols"
    archived = (symbols / "mappingFileId.txt").read_text().strip()
    mapping_id = archived
    assert mapping_id.strip("0-"), "the Crashlytics mapping id is all zeros (with the upload off the plugin injects zeros, and "\
        "Crashlytics could never deobfuscate)"
    assert ">%s<" % archived in (symbols / "com_google_firebase_crashlytics_mappingfileid.xml").read_text()
    with zipfile.ZipFile(apk) as z:
        table = z.read("resources.arsc")
        assert mapping_id.encode() in table or mapping_id.encode("utf-16-le") in table, "the APK lacks mapping id " + mapping_id
        for abi in ("arm64-v8a", "x86_64"):
            shipped = build_id(z.read("lib/%s/libmain.so" % abi))
            symbols = build_id((work / "symbols" / abi / "libmain.so").read_bytes())
            assert shipped and shipped == symbols, "%s: APK build ID %s, symbols %s" % (abi, shipped, symbols)
    analyzer = sdk / "cmdline-tools" / "latest" / "bin" / "apkanalyzer"
    manifest = subprocess.run([str(analyzer), "manifest", "print", str(apk)], capture_output=True, text=True, check=True).stdout
    for name, value in (("firebase_analytics_collection_enabled", "false"),
                        ("google_analytics_default_allow_analytics_storage", "false"),
                        ("google_analytics_default_allow_ad_storage", "false"),
                        ("google_analytics_adid_collection_enabled", "true"),
                        ("firebase_crashlytics_collection_enabled", "true")):
        at = manifest.find('android:name="%s"' % name)
        assert at >= 0, "manifest lacks " + name
        assert 'android:value="%s"' % value in manifest[at:at + 200], "%s is not %s" % (name, value)
    # The SDK variant has ads, so the ad id permission stays.
    assert "com.google.android.gms.permission.AD_ID" in manifest, "the ads build lost AD_ID"

    # The upload step's plan (Gradle --dry-run, offline): both uploads, and neither the inject task (a new random id)
    # nor R8 runs, so the archived pair is what goes up.
    env = dict(os.environ, GABKIT_GRADLE_DRY_RUN="1")
    subprocess.run(["zig", "build", "sdk-firebase-symbols"], cwd=CONSUMER, env=env, check=True)
    plan = (project / "build" / "gabkit-gradle-upload.log").read_text()
    for task in (":app:uploadCrashlyticsSymbolFileRelease", ":app:uploadCrashlyticsMappingFileRelease"):
        assert task in plan, "the upload plan lacks " + task
    for task in ("injectCrashlyticsMappingFileIdRelease", "minifyReleaseWithR8"):
        assert task not in plan, "the upload plan runs " + task
    assert (work / "build" / "crashlytics" / "release" / "mappingFileId.txt").read_text().strip() == archived
    assert not config_copies(cache, placeholder.read_bytes()), "the upload step left google-services.json in the cache"

    # Firebase without ads: the ad id permissions Firebase Analytics declares are gone from the merged manifest.
    subprocess.run(["zig", "build", "apk-firebase-noads"], cwd=CONSUMER, check=True)
    noads = subprocess.run([str(analyzer), "manifest", "print", str(CONSUMER / "zig-out" / "dev.gabkit.consumer.fbnoads.apk")],
                           capture_output=True, text=True, check=True).stdout
    assert "firebase_analytics_collection_enabled" in noads, "the no-ads build lacks the Firebase meta-data"
    for permission in ("com.google.android.gms.permission.AD_ID", "android.permission.ACCESS_ADSERVICES_AD_ID",
                       "android.permission.ACCESS_ADSERVICES_ATTRIBUTION"):
        assert permission not in noads, "the no-ads build still asks for " + permission
    assert not config_copies(cache, placeholder.read_bytes()), "the no-ads build left google-services.json in the cache"

    # SIGTERM while Gradle runs: the tool's shutdown hook stops Gradle and deletes the config copy.
    with tempfile.TemporaryDirectory(dir=CONSUMER / "zig-out") as scratch:
        config = json.loads(placeholder.read_text())
        config["configuration_version"] = "sigterm-check"
        term = Path(scratch) / "google-services-term.json"
        term.write_text(json.dumps(config))
        build = subprocess.Popen(["zig", "build", "apk-sdk", "-Dfirebase-config=" + str(term)], cwd=CONSUMER,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        copy = work / "google-services.json"
        tool = None
        for _ in range(6000):  # up to 10 minutes: the native libraries may rebuild first
            if build.poll() is not None:
                break
            if copy.exists():
                tool = tool_pid(app_id)
                if tool:
                    break
            time.sleep(0.1)
        assert tool, "the tool never copied the config (build exit %r)" % build.poll()
        os.kill(tool, signal.SIGTERM)
        build.wait(timeout=120)
        assert build.returncode != 0, "the stopped build succeeded"
        assert not copy.exists(), "SIGTERM left google-services.json in the work directory"
        assert not config_copies(cache, term.read_bytes()), "SIGTERM left a config copy in the cache"
        left = [pid for pid in os.listdir("/proc") if pid.isdigit() and cwd_in(pid, project)]
        assert not left, "Gradle processes left in the work directory: %r" % left

    # A JSON whose clients do not include the application id fails the build with the plugin's own message, and the
    # failed build leaves no copy behind either.
    with tempfile.TemporaryDirectory(dir=CONSUMER / "zig-out") as scratch:
        wrong = json.loads(placeholder.read_text())
        for client in wrong["client"]:
            client["client_info"]["android_client_info"]["package_name"] = "dev.gabkit.not.this.app"
        bad = Path(scratch) / "google-services-wrong.json"
        bad.write_text(json.dumps(wrong))
        result = subprocess.run(["zig", "build", "apk-sdk", "-Dfirebase-config=" + str(bad)], cwd=CONSUMER,
                                capture_output=True, text=True)
        assert result.returncode != 0 and "No matching client found for package name" in result.stdout + result.stderr, \
            (result.returncode, (result.stdout + result.stderr)[-2000:])
        copies = config_copies(cache, bad.read_bytes())
        assert not copies, "a failed build left google-services.json in the Zig cache: %r" % copies[:5]
    print("firebase: ok (plugins, no config left in the cache, archived mapping id, upload plan, no ad id without ads, "
          "SIGTERM cleanup, symbols build IDs, consent-first meta-data, wrong JSON refused)")


def sdk_root():
    return Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or Path.home() / "Android/Sdk")


def apkanalyzer():
    path = sdk_root() / "cmdline-tools" / "latest" / "bin" / "apkanalyzer"
    return path if path.is_file() else None


def native_libs(apk):
    with zipfile.ZipFile(apk) as z:
        return sorted(n for n in z.namelist() if n.startswith("lib/"))


def apk_manifest(apk):
    analyzer = apkanalyzer()
    return subprocess.run([str(analyzer), "manifest", "print", str(apk)], capture_output=True, text=True, check=True).stdout


DEV_ID = "dev.gabkit.consumer.dev"


def check_profiles():
    sdk = sdk_root()
    if not (sdk / "platforms").is_dir():
        print("profiles: skipped (no Android SDK at %s)" % sdk)
        return
    if not apkanalyzer():
        print("profiles: skipped (no cmdline-tools/latest/apkanalyzer under %s)" % sdk)
        return
    subprocess.run(["zig", "build", "apk", "apk-dev", "apk-dev-gradle", "apk-dev-emulator", "apk-release-debug"], cwd=CONSUMER, check=True)
    out = CONSUMER / "zig-out"
    release = apk_manifest(out / "dev.gabkit.consumer.apk")
    assert "android.permission.INTERNET" not in release, "the release APK asks for INTERNET"
    assert "android.permission.VIBRATE" not in release, "an APK without Identity.vibrate asks for VIBRATE"
    assert "android:debuggable" not in release, "the release APK is debuggable"
    for name, symbols in (("dev.gabkit.consumer.dev.apk", "dev-symbols"), ("dev.gabkit.consumer.devgradle.apk", "dev-gradle-symbols")):
        manifest = apk_manifest(out / name)
        assert "android.permission.INTERNET" in manifest, name + " lacks INTERNET"
        assert manifest.count("android.permission.VIBRATE") == 1, name + " (Identity.vibrate) lacks VIBRATE or repeats it"
        assert re.search(r'android:debuggable\(0x[0-9a-f]+\)="true"|android:debuggable="true"', manifest), name + " is not debuggable"
        with zipfile.ZipFile(out / name) as z:
            dex = b"".join(z.read(n) for n in z.namelist() if n.endswith(".dex"))
        assert b"gk_listen" in dex, name + " has no getArguments override that reads gk_listen"
        assert b"gkSetGestureExclusion" in dex and b"gkGestureInsets" in dex, name + " has no system UI code"
        library = (out / symbols / "arm64-v8a" / "libmain.so").read_bytes()
        assert b"gk_net_listen" in library, name + " has no live control (gk_net_listen)"
        # GKIT-D139: a dev APK ships arm64-v8a only, and nothing of x86_64 is built, stripped or archived.
        assert native_libs(out / name) == ["lib/arm64-v8a/libmain.so"], (name, native_libs(out / name))
        assert not (out / symbols / "x86_64").exists(), name + " archived x86_64 symbols"
    both = ["lib/arm64-v8a/libmain.so", "lib/x86_64/libmain.so"]
    for name in ("dev.gabkit.consumer.apk", DEV_ID + "reldebug.apk", DEV_ID + "emulator.apk"):
        assert native_libs(out / name) == both, (name, native_libs(out / name))
    with zipfile.ZipFile(out / "dev.gabkit.consumer.apk") as z:
        dex = b"".join(z.read(n) for n in z.namelist() if n.endswith(".dex"))
    assert b"gk_listen" not in dex, "the release activity reads launch arguments"
    assert b"gkSetGestureExclusion" in dex and b"gkGestureInsets" in dex, "the release activity has no system UI code"
    for abi in ("arm64-v8a", "x86_64"):
        library = (out / "symbols" / abi / "libmain.so").read_bytes()
        assert b"gk_net_listen" not in library, "release %s libmain.so has live control" % abi
    # A release-profile app on a Debug build still carries no live control, capture or launch arguments.
    for abi in ("arm64-v8a", "x86_64"):
        library = (out / "release-debug-symbols" / abi / "libmain.so").read_bytes()
        assert b"gk_net_listen" not in library, "release+Debug %s libmain.so has live control" % abi
    debug_manifest = apk_manifest(out / (DEV_ID + "reldebug.apk"))
    assert "android:debuggable" not in debug_manifest and "android.permission.INTERNET" not in debug_manifest, \
        "the release+Debug APK is debuggable or has INTERNET"
    with zipfile.ZipFile(out / (DEV_ID + "reldebug.apk")) as z:
        dex = b"".join(z.read(n) for n in z.namelist() if n.endswith(".dex"))
    assert b"gk_listen" not in dex, "the release+Debug activity reads launch arguments"
    # The Gradle dev build has its own work directory, apart from the release build's.
    assert (CONSUMER / ".zig-cache" / "gabkit-gradle" / "dev.gabkit.consumer.devgradle-dev").is_dir(), "no -dev Gradle work directory"
    print("profiles: ok (release, also on Debug, has no INTERNET, debuggable or live control; dev has all three and arm64-v8a only; the Gradle dev build is debuggable)")


FAKE_FIREBASE = """#!/bin/sh
echo "$@" >> "$FAKE_LOG"
prev=""
for a in "$@"; do
  if [ "$prev" = "--release-notes-file" ]; then echo "notes: $(cat "$a")" >> "$FAKE_LOG"; fi
  prev="$a"
done
exit ${FAKE_STATUS:-0}
"""
SECRET = "SECRET-KEY-MARKER-0042"
MAPPING = "0123456789abcdef0123456789abcdef"


def axml(debuggable):
    """A minimal compiled manifest: a resource id map and one element with an android:debuggable attribute."""
    ids = struct.pack("<HHI", 0x0180, 8, 12) + struct.pack("<I", 0x0101000F)
    attribute = struct.pack("<IIIHBBI", 0xFFFFFFFF, 0, 0xFFFFFFFF, 8, 0, 0x12, 0xFFFFFFFF if debuggable else 0)
    element = struct.pack("<HHIII", 0x0102, 16, 36 + len(attribute), 1, 0xFFFFFFFF) + struct.pack(
        "<IIHHHHHH", 0xFFFFFFFF, 0, 20, 20, 1, 0, 0, 0) + attribute
    body = ids + element
    return struct.pack("<HHI", 0x0003, 8, 8 + len(body)) + body


def check_wrapper():
    script = HOST / "scripts" / "firebase-distribute.py"
    with tempfile.TemporaryDirectory(dir=HOST / ".zig-cache" if (HOST / ".zig-cache").is_dir() else None) as tmp:
        tmp = Path(tmp)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        fake = bin_dir / "firebase"
        fake.write_text(FAKE_FIREBASE)
        fake.chmod(0o755)
        log = tmp / "calls.log"
        key = tmp / "key.json"
        key.write_text('{"private_key": "%s"}' % SECRET)
        apk = tmp / "app.apk"
        with zipfile.ZipFile(apk, "w") as z:
            z.writestr("resources.arsc", b"\0\0" + MAPPING.encode("utf-16-le"))
            z.writestr("AndroidManifest.xml", axml(False))
            z.writestr("lib/arm64-v8a/libmain.so", b"\x7fELF release build")
        symbols = tmp / "symbols"
        (symbols / "arm64-v8a").mkdir(parents=True)
        (symbols / "arm64-v8a" / "libmain.so").write_bytes(b"x")
        (symbols / "mapping.txt").write_text("a -> b:\n")
        (symbols / "mappingFileId.txt").write_text(MAPPING + "\n")
        (symbols / "com_google_firebase_crashlytics_mappingfileid.xml").write_text("<resources>%s</resources>" % MAPPING)
        notes = tmp / "notes.txt"
        notes.write_text("Release notes from a file")
        config = tmp / "google-services.json"
        config.write_text(json.dumps({"client": [
            {"client_info": {"mobilesdk_app_id": "1:111111111111:android:aaaaaaaaaaaaaaaa", "android_client_info": {"package_name": "dev.other.app"}}},
            {"client_info": {"mobilesdk_app_id": "1:222222222222:android:bbbbbbbbbbbbbbbb", "android_client_info": {"package_name": "dev.gabkit.check"}}}],
            "api_key": [{"current_key": "AIzaFAKEAPIKEYMARKER"}]}))
        app_id = "1:222222222222:android:bbbbbbbbbbbbbbbb"
        base_env = {k: v for k, v in os.environ.items()
                    if k not in ("GOOGLE_APPLICATION_CREDENTIALS", "FIREBASE_TOKEN", "GABKIT_FIREBASE_DRY_RUN")}
        base_env["PATH"] = "%s:%s" % (bin_dir, base_env.get("PATH", ""))
        base_env["FAKE_LOG"] = str(log)

        def run(args, env_extra=None, drop=(), cwd=tmp):
            env = dict(base_env, **(env_extra or {}))
            for name in drop:
                env.pop(name, None)
            log.write_text("")
            result = subprocess.run([sys.executable, "-I", str(script)] + [str(a) for a in args], capture_output=True, text=True,
                                    env=env, cwd=cwd)
            return result, log.read_text()

        def no_secret(result, calls):
            for text in (result.stdout, result.stderr, calls):
                assert SECRET not in text and str(key) not in text, "the credentials reached output or the CLI's arguments"

        archived = ["--route", "archived", "--apk", apk, "--symbols-dir", symbols, "--app-id", app_id,
                    "--group=qa", "--tester=a@example.com", "--notes-file", notes]
        # No credentials: refused, nothing runs.
        result, calls = run(archived)
        assert result.returncode == 1 and "no credentials" in result.stderr and not calls, (result.stderr, calls)
        # The key file must exist.
        result, calls = run(archived, {"GOOGLE_APPLICATION_CREDENTIALS": str(tmp / "missing.json")})
        assert result.returncode == 1 and not calls, (result.stderr, calls)
        # Archived route: mapping, then symbols, then distribute; credentials only in the environment.
        env = {"GOOGLE_APPLICATION_CREDENTIALS": str(key)}
        result, calls = run(archived, env)
        assert result.returncode == 0, result.stderr
        lines = [l for l in calls.splitlines() if not l.startswith("notes:")]
        assert [l.split()[0] for l in lines] == ["crashlytics:mappingfile:upload", "crashlytics:symbols:upload", "appdistribution:distribute"], lines
        assert "--resource-file=%s" % (symbols / "com_google_firebase_crashlytics_mappingfileid.xml") in lines[0], lines[0]
        assert lines[0].endswith(str(symbols / "mapping.txt")), lines[0]
        assert "--app %s" % app_id in lines[2] and "--groups qa" in lines[2] and "--testers a@example.com" in lines[2], lines[2]
        assert "notes: Release notes from a file" in calls
        no_secret(result, calls)
        # The deprecated token works too, with a warning, and stays out of the arguments.
        result, calls = run(archived, {"FIREBASE_TOKEN": SECRET})
        assert result.returncode == 0 and "deprecated" in result.stderr, result.stderr
        no_secret(result, calls)
        # App route: the build step uploaded the mapping and the symbols; only the distribution runs, after the id check.
        app_route = ["--route", "app", "--apk", apk, "--mapping-id-file", symbols / "mappingFileId.txt", "--app-id", app_id,
                     "--notes-file", notes]
        result, calls = run(app_route, env)
        assert result.returncode == 0, result.stderr
        assert [l.split()[0] for l in calls.splitlines() if not l.startswith("notes:")] == ["appdistribution:distribute"], calls
        # A build whose APK lacks the archived mapping id is refused before anything is uploaded.
        other = tmp / "other-id.txt"
        other.write_text("fedcba9876543210fedcba9876543210\n")
        for args in (["--route", "app", "--apk", apk, "--mapping-id-file", other, "--app-id", app_id],
                     ["--route", "archived", "--apk", tmp / "other.apk", "--symbols-dir", symbols, "--app-id", app_id]):
            if (tmp / "other.apk").exists() is False:
                with zipfile.ZipFile(tmp / "other.apk", "w") as z:
                    z.writestr("AndroidManifest.xml", axml(False))
                    z.writestr("resources.arsc", b"\0\0" + b"fedcba9876543210fedcba9876543210".ljust(40, b"x"))
            result, calls = run(args, env)
            assert result.returncode == 1 and "mapping id" in result.stderr and not calls, (result.stderr, calls)
        # A dev build (debuggable, or live control in its library) is refused on both routes unless --allow-dev says so.
        dev_apks = {}
        for name, manifest, library in (("debuggable", axml(True), b"x"), ("live-control", axml(False), b"x gk_net_listen x"),
                                        ("live-message", axml(False), b"gk: live control on %d")):
            dev_apks[name] = tmp / (name + ".apk")
            with zipfile.ZipFile(dev_apks[name], "w") as z:
                z.writestr("resources.arsc", b"\0\0" + MAPPING.encode("utf-16-le"))
                z.writestr("AndroidManifest.xml", manifest)
                z.writestr("lib/arm64-v8a/libmain.so", library)
            for route in (["--route", "app", "--mapping-id-file", symbols / "mappingFileId.txt"],
                          ["--route", "archived", "--symbols-dir", symbols]):
                result, calls = run(route + ["--apk", dev_apks[name], "--app-id", app_id], env)
                assert result.returncode == 1 and "dev-profile" in result.stderr and not calls, (name, route[1], result.stderr, calls)
                result, calls = run(route + ["--apk", dev_apks[name], "--app-id", app_id, "--allow-dev"], env)
                assert result.returncode == 0 and "appdistribution:distribute" in calls, (name, route[1], result.stderr, calls)
        # The dry run refuses too: it must not announce a plan the real run would reject.
        result, calls = run(["--route", "app", "--apk", dev_apks["debuggable"], "--app-id", app_id], dict(env, GABKIT_FIREBASE_DRY_RUN="1"))
        assert result.returncode == 1 and "plan: " not in result.stdout, result.stdout
        # The app id comes from the same config by package name; only the id is printed.
        result, calls = run(["--route", "app", "--apk", apk, "--google-services", config, "--application-id", "dev.gabkit.check",
                             "--notes-file", notes], env)
        assert result.returncode == 0 and "--app %s" % app_id in calls, (result.stderr, calls)
        assert "AIzaFAKEAPIKEYMARKER" not in result.stdout + result.stderr + calls
        result, calls = run(["--route", "app", "--apk", apk, "--google-services", config, "--application-id", "dev.nobody"], env)
        assert result.returncode == 1 and "no client" in result.stderr and not calls
        # Default release notes: the subject of the last commit of the working directory's repository.
        repo = tmp / "repo"
        repo.mkdir()
        git = ["git", "-c", "user.name=check", "-c", "user.email=check@example.invalid", "-c", "commit.gpgsign=false"]
        subprocess.run(git + ["init", "-q"], cwd=repo, check=True)
        subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "Subject line of the build"], cwd=repo, check=True)
        result, calls = run(["--route", "app", "--apk", apk, "--app-id", app_id], env, cwd=repo)
        assert result.returncode == 0 and "notes: Subject line of the build" in calls, (result.stderr, calls)
        # No Firebase CLI: the install command is named.
        result, calls = run(["--route", "app", "--apk", apk, "--app-id", app_id], dict(env, PATH="/nonexistent"))
        assert result.returncode == 1 and "npm i -g firebase-tools" in result.stderr, result.stderr
        # Dry run: the plan, no call; the credentials are still required.
        result, calls = run(archived, dict(env, GABKIT_FIREBASE_DRY_RUN="1"))
        plan = [l for l in result.stdout.splitlines() if l.startswith("plan: ")]
        assert result.returncode == 0 and not calls and len(plan) == 3, (result.stdout, result.stderr, calls)
        assert plan[0].split()[2] == "crashlytics:mappingfile:upload" and plan[2].split()[2] == "appdistribution:distribute", plan
        no_secret(result, calls)
        result, calls = run(archived, {"GABKIT_FIREBASE_DRY_RUN": "1"})
        assert result.returncode == 1 and "no credentials" in result.stderr
    print("wrapper: ok (credentials from the environment only, refusal, route order, mapping id check, app id lookup, release notes, dry run)")


def check_distribute():
    sdk = sdk_root()
    if not (sdk / "platforms").is_dir():
        print("distribute: skipped (no Android SDK at %s)" % sdk)
        return
    with tempfile.TemporaryDirectory(dir=CONSUMER / "zig-out" if (CONSUMER / "zig-out").is_dir() else None) as scratch:
        key = Path(scratch) / "key.json"
        key.write_text('{"fake": true}')
        env = {k: v for k, v in os.environ.items() if k not in ("FIREBASE_TOKEN",)}
        env.update(GABKIT_FIREBASE_DRY_RUN="1", GOOGLE_APPLICATION_CREDENTIALS=str(key))
        env.pop("GABKIT_GRADLE_DRY_RUN", None)  # the distribution dry run alone must cover the Gradle uploads
        # An earlier normal build puts the app (and its mapping id) in the cache; the dry run builds the same graph.
        result = subprocess.run(["zig", "build", "sdk-distribute"], cwd=CONSUMER, env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stdout + result.stderr
        output = result.stdout + result.stderr
        project = CONSUMER / ".zig-cache" / "gabkit-gradle" / "dev.gabkit.consumer.sdk"
        plan = (project / "build" / "gabkit-gradle-upload.log").read_text()
        mapping, symbols = plan.find(":app:uploadCrashlyticsMappingFileRelease"), plan.find(":app:uploadCrashlyticsSymbolFileRelease")
        assert 0 <= mapping < symbols, "the upload plan does not run the mapping before the symbols"
        archived = (CONSUMER / "zig-out" / "sdk-symbols" / "mappingFileId.txt").read_text().strip()
        assert "mapping id %s" % archived in output, "the distribute step did not check the archived mapping id"
        assert "plan: " in output and "appdistribution:distribute" in output and "--app 1:000000000000:android:0000000000000000" in output, output
        assert "crashlytics:" not in output, "the app route ran the CLI's Crashlytics uploads"
        assert str(key) not in output, "the credentials path reached the output"
        # A dev-profile app is refused unless the game says so.
        result = subprocess.run(["zig", "build", "apk-dev-distribute"], cwd=CONSUMER, env=env, capture_output=True, text=True)
        assert result.returncode != 0 and "allow_dev_profile" in result.stdout + result.stderr, result.stdout + result.stderr
        # No credentials: refused.
        bare = dict(env)
        bare.pop("GOOGLE_APPLICATION_CREDENTIALS")
        result = subprocess.run(["zig", "build", "sdk-distribute"], cwd=CONSUMER, env=bare, capture_output=True, text=True)
        assert result.returncode != 0 and "no credentials" in result.stdout + result.stderr, result.stdout + result.stderr
    print("distribute: ok (dry run: mapping before symbols, archived mapping id in the APK, no CLI Crashlytics step on the app route, dev app refused, credentials required)")


def tool_pid(app_id):
    """The packaging tool's JVM building app_id, or None."""
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            args = Path("/proc/%s/cmdline" % pid).read_bytes().split(b"\0")
        except OSError:
            continue
        if any(a.endswith(b"AndroidApk.java") for a in args) and b"gradle" in args and app_id.encode() in args:
            return int(pid)
    return None


def cwd_in(pid, root):
    try:
        return Path(os.readlink("/proc/%s/cwd" % pid)).is_relative_to(root.resolve())
    except OSError:
        return False


def check_firebase_java():
    """GkFirebase's record handling on the JVM, with stubs for Android and the Firebase SDKs (tests/firebase-java)."""
    javac = shutil.which("javac")
    if javac is None:
        print("firebase-java: skipped (no javac)")
        return
    glue = HOST / "android" / "glue" / "firebase" / "main"
    stubs = HOST / "tests" / "firebase-java"
    with tempfile.TemporaryDirectory(dir=HOST / ".zig-cache" if (HOST / ".zig-cache").is_dir() else None) as out:
        sources = [str(p) for p in stubs.rglob("*.java")] + [str(p) for p in glue.rglob("*.java")]
        subprocess.run([javac, "-J-XX:-UsePerfData", "--release", "11", "-d", out] + sources, check=True)
        result = subprocess.run(["java", "-XX:-UsePerfData", "-cp", out, "dev.gabkit.glue.GkFirebaseTest"],
                                capture_output=True, text=True)
        assert result.returncode == 0, result.stdout + result.stderr
    print("firebase-java: ok (gk_channel after consent, collection fields, revenue filter, freeze frames, exit reasons)")


def digests(password):
    for encoding in ("utf-8", "utf-16-le"):
        raw = hashlib.sha256(password.encode(encoding)).digest()
        yield encoding + " raw", raw
        yield encoding + " hex", raw.hex().encode()


def scan(root, passwords):
    patterns = [(p, label, d) for p in passwords for label, d in digests(p)]
    hits = []
    for path in Path(root).rglob("*"):
        if not path.is_file() or path.is_symlink():
            continue
        data = path.read_bytes()
        for password, label, pattern in patterns:
            if pattern in data:
                hits.append((str(path), label))
        for password in passwords:
            if password.encode() in data:
                hits.append((str(path), "password text"))
    return hits


def check_signing():
    # keytool protects a PKCS12 key with the store password, so both are one value; the key one still goes through a file
    store_pw = key_pw = "Test-Store-Pw-1"
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or Path.home() / "Android/Sdk")
    apksigner = sdk / "build-tools" / "36.0.0" / "apksigner"
    scratch = CONSUMER / ".zig-cache" / "gradle-check"
    scratch.mkdir(parents=True, exist_ok=True)
    keystore = scratch / "test.jks"  # relative below: the build root is the consumer
    keystore.unlink(missing_ok=True)
    subprocess.run(["keytool", "-genkeypair", "-keystore", str(keystore), "-storepass", store_pw, "-keypass", key_pw,
                    "-alias", "rel", "-keyalg", "RSA", "-keysize", "2048", "-validity", "100", "-dname", "CN=GabKit Check"],
                   check=True, capture_output=True)
    (scratch / "key.pw").write_text(key_pw)
    relative = ".zig-cache/gradle-check/test.jks"
    env = dict(os.environ, GK_TEST_STORE_PASSWORD=store_pw)
    subprocess.run(["zig", "build", "apk-sdk-release", "aab-sdk-release", "-Drelease-keystore=" + relative,
                    "-Drelease-key-password-file=.zig-cache/gradle-check/key.pw"], cwd=CONSUMER, env=env, check=True)
    apk = CONSUMER / "zig-out" / "dev.gabkit.consumer.sdkrel.apk"
    aab = CONSUMER / "zig-out" / "dev.gabkit.consumer.sdkrel.aab"
    verify = subprocess.run([str(apksigner), "verify", "--print-certs", str(apk)], capture_output=True, text=True)
    assert verify.returncode == 0 and "CN=GabKit Check" in verify.stdout, verify.stdout + verify.stderr
    verify = subprocess.run(["jarsigner", "-verify", "-verbose", "-certs", str(aab)], capture_output=True, text=True)
    assert "jar verified" in verify.stdout and "CN=GabKit Check" in verify.stdout, verify.stdout + verify.stderr
    hits = scan(CONSUMER / ".zig-cache" / "gabkit-gradle" / "dev.gabkit.consumer.sdkrel", [store_pw])
    assert not hits, "password digests in the Gradle cache: %r" % hits[:5]
    print("signing: ok (relative keystore, APK, AAB jarsigner, no password digest in the Gradle cache)")


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    {"merge": check_merge, "signing": check_signing, "firebase": check_firebase, "firebase-java": check_firebase_java,
     "profiles": check_profiles, "wrapper": check_wrapper, "distribute": check_distribute}.get(mode, lambda: sys.exit(__doc__))()
