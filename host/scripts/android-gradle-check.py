#!/usr/bin/env python3
"""Checks for the Android Gradle packaging path (docs/host.md "Android third-party SDKs").

  android-gradle-check.py merge     manifest fragment merge: duplicates collapse, conflicts fail (needs java)
  android-gradle-check.py firebase  the consumer's SDK variant with the firebase glue: plugins and the Crashlytics block in
                                    the generated build, google-services.json copied into the work directory only, the
                                    unstripped app/symbols libraries carry the APK's build IDs, the consent-first meta-data
                                    in the APK manifest, and a JSON without the app id fails with the plugin's message
                                    (needs the SDK, Gradle and the locked dependencies; skips without the SDK)
  android-gradle-check.py firebase-java  GkFirebase's record handling on the JVM with stubs (needs javac)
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
    ids = list(work.glob("build/generated/**/com_google_firebase_crashlytics_mappingfileid.xml"))
    assert ids, "no Crashlytics mapping id resource generated"
    mapping_id = re.search(r">([0-9a-fA-F-]{16,})<", ids[0].read_text()).group(1)
    assert mapping_id.strip("0-"), "the Crashlytics mapping id is all zeros"

    apk = CONSUMER / "zig-out" / (app_id + ".apk")
    # The id is archived beside mapping.txt, as text and as the resource file the Firebase CLI takes.
    symbols = CONSUMER / "zig-out" / "sdk-symbols"
    archived = (symbols / "mappingFileId.txt").read_text().strip()
    assert archived == mapping_id, "archived mapping id %s, build %s" % (archived, mapping_id)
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
    plan = (project / "build" / "gabkit-gradle.log").read_text()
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
    {"merge": check_merge, "signing": check_signing, "firebase": check_firebase, "firebase-java": check_firebase_java}.get(mode, lambda: sys.exit(__doc__))()
