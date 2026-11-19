"""Add DEX and stored native libraries, or provision the shared debug key."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile


def pack(output, base, dex, arm64, x86_64):
    shutil.copyfile(base, output)
    with zipfile.ZipFile(output, "a") as apk, zipfile.ZipFile(dex) as dex_zip:
        for name in dex_zip.namelist():
            apk.writestr(zipfile.ZipInfo(name), dex_zip.read(name))
        for abi, library in (("arm64-v8a", arm64), ("x86_64", x86_64)):
            entry = zipfile.ZipInfo(f"lib/{abi}/libmain.so")
            apk.writestr(entry, library.read_bytes())


def debug_key(output, directory, keytool):
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    key = directory / "debug.keystore"
    if not key.is_file():
        with tempfile.TemporaryDirectory(dir=directory) as temp:
            candidate = Path(temp) / key.name
            subprocess.run([
                keytool, "-J-XX:-UsePerfData", "-genkeypair", "-keystore", candidate,
                "-storepass", "android", "-keypass", "android", "-alias", "androiddebugkey",
                "-keyalg", "RSA", "-keysize", "2048", "-validity", "10000",
                "-dname", "CN=Android Debug,O=Android,C=US",
            ], check=True)
            candidate.chmod(0o600)
            try:
                os.link(candidate, key)
            except FileExistsError:
                pass  # Another build generated the machine's key first.
    shutil.copyfile(key, output)
    output.chmod(0o600)


if __name__ == "__main__":
    actions = {"pack": pack, "debug-key": debug_key}
    actions[sys.argv[1]](*map(Path, sys.argv[2:]))
