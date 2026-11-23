#!/usr/bin/env python3
"""Checks that every Java method the host looks up over JNI exists in a built APK or AAB with the exact descriptor.

Usage: android-glue-check.py <apk-or-aab> <src/glue_methods.zig> [--expect-classes C1,C2] [--debug]

The expected methods are the `.class`, `.name` and `.sig` literals of host/src/glue_methods.zig (one Method per
line). The check reads the dex files with dexdump (Android SDK build-tools) and requires each method to be public
static in the named class. It also asks apkanalyzer for the packages the dex defines, so a class R8 removed is named in
the failure. Run by tests/consumer's `apk-sdk` step.
"""
import os
import re
import subprocess
import sys
import tempfile
import zipfile


def sdk_root():
    for name in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
        value = os.environ.get(name)
        if value and os.path.isdir(value):
            return value
    default = os.path.expanduser("~/Android/Sdk")
    return default if os.path.isdir(default) else None


def newest(directory):
    entries = sorted(e for e in os.listdir(directory) if re.match(r"^\d+(\.\d+)*$", e))
    return os.path.join(directory, entries[-1]) if entries else None


def find_tool(name, subdir):
    root = sdk_root()
    if root is None:
        return None
    base = os.path.join(root, subdir)
    if not os.path.isdir(base):
        return None
    if subdir == "build-tools":
        base = newest(base)
        if base is None:
            return None
    candidate = os.path.join(base, name) if subdir == "build-tools" else os.path.join(base, "latest", "bin", name)
    return candidate if os.path.isfile(candidate) else None


def parse_expected(path):
    pattern = re.compile(r'\.class = "([^"]+)", \.name = "([^"]+)", \.sig = "([^"]+)"')
    expected = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            match = pattern.search(line)
            if match:
                expected.append(match.groups())
    return expected


def dex_entries(archive):
    with zipfile.ZipFile(archive) as z:
        return [n for n in z.namelist() if re.search(r"(^|/)(classes\d*\.dex|dex/[^/]+\.dex)$", n)]


def dump_methods(dexdump, archive):
    """Returns {(class descriptor, name, signature): access text} for every method in the archive's dex files."""
    found = {}
    with zipfile.ZipFile(archive) as z, tempfile.TemporaryDirectory() as tmp:
        for index, entry in enumerate(dex_entries(archive)):
            dex = os.path.join(tmp, f"{index}.dex")
            with open(dex, "wb") as out:
                out.write(z.read(entry))
            text = subprocess.run([dexdump, dex], check=True, capture_output=True, text=True).stdout
            cls = name = sig = None
            for raw in text.splitlines():
                line = raw.strip()
                if line.startswith("Class descriptor"):
                    cls = line.split("'")[1]
                elif line.startswith("name") and cls:
                    name = line.split("'")[1]
                elif line.startswith("type") and name:
                    sig = line.split("'")[1]
                elif line.startswith("access") and name and sig:
                    found[(cls, name, sig)] = line
                    name = sig = None
    return found


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 2:
        print(__doc__)
        return 2
    archive, methods = args
    dexdump = find_tool("dexdump", "build-tools")
    if dexdump is None:
        print("android-glue-check: dexdump not found (set ANDROID_HOME to an SDK with build-tools)", file=sys.stderr)
        return 2
    expected = parse_expected(methods)
    if not expected:
        print(f"android-glue-check: no methods parsed from {methods}", file=sys.stderr)
        return 2
    found = dump_methods(dexdump, archive)
    failures = []
    for cls, name, sig in expected:
        descriptor = f"L{cls};"
        access = found.get((descriptor, name, sig))
        if access is None:
            others = sorted(s for (c, n, s) in found if c == descriptor and n == name)
            hint = f" (the class has {name} with {others})" if others else (
                "" if any(c == descriptor for (c, _, _) in found) else " (class missing: removed by R8 or not compiled in)")
            failures.append(f"{cls}.{name}{sig} not found{hint}")
        elif "PUBLIC" not in access or "STATIC" not in access:
            failures.append(f"{cls}.{name}{sig} must be public static, dexdump says: {access}")
    analyzer = find_tool("apkanalyzer", "cmdline-tools")
    if analyzer and archive.endswith(".apk"):
        out = subprocess.run([analyzer, "dex", "packages", "--defined-only", archive], capture_output=True, text=True).stdout
        defined = {line.split()[-1] for line in out.splitlines() if line.strip()}
        for cls in sorted({c for c, _, _ in expected}):
            if cls.replace("/", ".") not in defined:
                failures.append(f"apkanalyzer: {cls.replace('/', '.')} is not defined in the dex")
    if failures:
        print("android-glue-check: FAILED")
        for failure in failures:
            print("  " + failure)
        return 1
    classes = sorted({c for c, _, _ in expected})
    print(f"android-glue-check: ok, {len(expected)} JNI methods in {len(classes)} classes found with exact signatures in {os.path.basename(archive)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
