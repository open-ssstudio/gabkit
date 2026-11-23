#!/usr/bin/env python3
"""Checks for the Android Gradle packaging path (docs/host.md "Android third-party SDKs").

  android-gradle-check.py merge     manifest fragment merge: duplicates collapse, conflicts fail (needs java)
  android-gradle-check.py signing   release build with a relative keystore through the consumer's SDK variant, signature
                                    checks and a scan of the Gradle cache for digests of the passwords (needs the SDK,
                                    Gradle and the network on the first run)
"""
import hashlib
import os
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
    print("manifest merge: ok")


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
    {"merge": check_merge, "signing": check_signing}.get(mode, lambda: sys.exit(__doc__))()
