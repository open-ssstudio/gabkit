#!/usr/bin/env python3
"""Uploads an Android build to Firebase App Distribution (docs/host.md "Distribution"). Run by `addAppDistribution` as
`python3 -I`; stdlib only.

  firebase-distribute.py --route app|archived --apk APK
      [--app-id ID | --google-services FILE --application-id PACKAGE]
      [--group=G ...] [--tester=EMAIL ...] [--notes-file FILE] [--firebase-cli PATH]
      [--mapping-id-file FILE]      route app: the build's archived Crashlytics mapping id, checked against the APK
      [--symbols-dir DIR]           route archived: mapping.txt, mappingFileId.txt, the resource xml and <abi>/libmain.so
      [--allow-dev]                 distribute a debuggable APK or one with live control (a dev-profile build); refused otherwise

Route `app`: the build step already uploaded the mapping and the symbols (Gradle, the same run that made the APK); only the
distribution runs. Route `archived`: the Firebase CLI uploads the archived mapping, then the symbols, then distributes.

Credentials come only from the inherited environment: GOOGLE_APPLICATION_CREDENTIALS (a service account key file), or the
deprecated FIREBASE_TOKEN. They are never an argument of this script or of the CLI commands it prints. Without either it refuses.
GABKIT_FIREBASE_DRY_RUN prints the commands and runs none (the credentials are still required, the Firebase CLI is not).
"""
import argparse
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile

DRY_RUN_ENV = "GABKIT_FIREBASE_DRY_RUN"
RESOURCE_XML = "com_google_firebase_crashlytics_mappingfileid.xml"
APP_ID = re.compile(r"^\d+:\d+:android:[0-9a-f]+$")
MAPPING_ID = re.compile(r"^[0-9a-fA-F-]{16,}$")


class Refused(Exception):
    pass


def credentials():
    """Which inherited credential the CLI will use. Only its presence and (for a key file) existence are checked."""
    key = os.environ.get("GOOGLE_APPLICATION_CREDENTIALS")
    if key:
        if not os.path.isfile(key):
            raise Refused("GOOGLE_APPLICATION_CREDENTIALS does not name a readable file")
        return "GOOGLE_APPLICATION_CREDENTIALS"
    if os.environ.get("FIREBASE_TOKEN"):
        print("firebase-distribute: FIREBASE_TOKEN is deprecated by the Firebase CLI; prefer GOOGLE_APPLICATION_CREDENTIALS",
              file=sys.stderr)
        return "FIREBASE_TOKEN"
    raise Refused("no credentials: set GOOGLE_APPLICATION_CREDENTIALS to a service account key file (or the deprecated "
                  "FIREBASE_TOKEN) in the environment; they are never read from arguments or files of the repository")


def firebase_cli(given, dry_run):
    if given:
        if not os.path.isfile(given) or not os.access(given, os.X_OK):
            raise Refused("the Firebase CLI %s is not an executable file" % given)
        return given
    found = shutil.which("firebase")
    if found:
        return found
    if dry_run:
        return "firebase"
    raise Refused("the Firebase CLI is not on PATH: install it with `npm i -g firebase-tools`")


def app_id_from_config(path, package):
    """`mobilesdk_app_id` of the client whose package is `package`. Reads the file; prints nothing from it."""
    try:
        with open(path, "r", encoding="utf-8") as handle:
            config = json.load(handle)
    except (OSError, ValueError) as failure:
        raise Refused("cannot read the Firebase config %s: %s" % (path, failure))
    for client in config.get("client", []):
        info = client.get("client_info", {})
        if info.get("android_client_info", {}).get("package_name") == package:
            app_id = info.get("mobilesdk_app_id", "")
            if not APP_ID.match(app_id):
                raise Refused("the Firebase config has no valid mobilesdk_app_id for %s" % package)
            return app_id
    raise Refused("the Firebase config has no client for package %s" % package)


def notes_text(path):
    if path:
        try:
            with open(path, "r", encoding="utf-8") as handle:
                return handle.read()
        except OSError as failure:
            raise Refused("cannot read the release notes %s: %s" % (path, failure))
    result = subprocess.run(["git", "log", "-1", "--format=%s"], capture_output=True, text=True)
    subject = result.stdout.strip() if result.returncode == 0 else ""
    return subject or "GabKit build"


def check_mapping_id(apk, id_file):
    """The APK's resources must carry the archived mapping id, or Crashlytics could never deobfuscate its reports."""
    with open(id_file, "r", encoding="utf-8") as handle:
        mapping_id = handle.read().strip()
    if not MAPPING_ID.match(mapping_id) or not mapping_id.strip("0-"):
        raise Refused("%s does not hold a Crashlytics mapping id" % id_file)
    with zipfile.ZipFile(apk) as archive:
        table = archive.read("resources.arsc")
    if mapping_id.encode() not in table and mapping_id.encode("utf-16-le") not in table:
        raise Refused("the APK does not carry the archived Crashlytics mapping id %s: the symbols and the mapping would not "
                      "match this build (rebuild, then upload from that build)" % mapping_id)
    return mapping_id


DEBUGGABLE_ATTR = 0x0101000F  # android:debuggable
LIVE_CONTROL_MARKERS = (b"gk_net_listen", b"gk: live control on")


def manifest_debuggable(data):
    """Whether a compiled (binary XML) manifest sets android:debuggable to true on any element. Matches the attribute by its
    resource id, not by name, and raises ValueError for data that is not a manifest."""
    if len(data) < 8 or struct.unpack_from("<HH", data, 0) != (0x0003, 8):
        raise ValueError("not a compiled manifest")
    ids = []
    offset = 8
    while offset + 8 <= len(data):
        kind, header, size = struct.unpack_from("<HHI", data, offset)
        if size < 8 or offset + size > len(data):
            raise ValueError("truncated manifest chunk")
        if kind == 0x0180:  # resource id map: one id per string index
            ids = list(struct.unpack_from("<%dI" % ((size - header) // 4), data, offset + header))
        elif kind == 0x0102:  # start element
            body = offset + 16
            first, stride, count = struct.unpack_from("<HHH", data, body + 8)
            for n in range(count):
                _ns, name, _raw, _size, _res0, kind_of_value, value = struct.unpack_from("<IIIHBBI", data, body + first + n * stride)
                if name < len(ids) and ids[name] == DEBUGGABLE_ATTR and kind_of_value == 0x12 and value != 0:
                    return True
        offset += size
    return False


def check_not_dev(apk):
    """A debuggable APK or one with live control must not reach testers by accident (the app route is gated in build.zig;
    this also covers an archived build and an APK built elsewhere)."""
    with zipfile.ZipFile(apk) as archive:
        if manifest_debuggable(archive.read("AndroidManifest.xml")):
            raise Refused("the APK is debuggable (a dev-profile build); pass --allow-dev (allow_dev_profile = true) to distribute it on purpose")
        for name in archive.namelist():
            if name.startswith("lib/") and name.endswith("/libmain.so"):
                library = archive.read(name)
                for marker in LIVE_CONTROL_MARKERS:
                    if marker in library:
                        raise Refused("%s carries live control (%s: a dev-profile build); pass --allow-dev (allow_dev_profile = true) "
                                      "to distribute it on purpose" % (name, marker.decode()))


def plan(args, cli, app_id, notes_path):
    """The commands in order; no secret is in any of them."""
    commands = []
    if args.route == "archived":
        symbols = args.symbols_dir
        id_file = os.path.join(symbols, "mappingFileId.txt")
        if os.path.isfile(id_file):
            commands.append([cli, "crashlytics:mappingfile:upload", "--app=" + app_id,
                             "--resource-file=" + os.path.join(symbols, RESOURCE_XML), os.path.join(symbols, "mapping.txt")])
        commands.append([cli, "crashlytics:symbols:upload", "--app=" + app_id, symbols])
    distribute = [cli, "appdistribution:distribute", args.apk, "--app", app_id, "--release-notes-file", notes_path]
    if args.group:
        distribute += ["--groups", ",".join(args.group)]
    if args.tester:
        distribute += ["--testers", ",".join(args.tester)]
    commands.append(distribute)
    return commands


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--route", choices=["app", "archived"], required=True)
    parser.add_argument("--apk", required=True)
    parser.add_argument("--app-id")
    parser.add_argument("--application-id")
    parser.add_argument("--google-services")
    parser.add_argument("--group", action="append", default=[])
    parser.add_argument("--tester", action="append", default=[])
    parser.add_argument("--notes-file")
    parser.add_argument("--firebase-cli")
    parser.add_argument("--mapping-id-file")
    parser.add_argument("--symbols-dir")
    parser.add_argument("--allow-dev", action="store_true")
    args = parser.parse_args(argv)
    dry_run = bool(os.environ.get(DRY_RUN_ENV))
    try:
        if args.route == "archived" and not args.symbols_dir:
            raise Refused("--route archived needs --symbols-dir")
        which = credentials()
        cli = firebase_cli(args.firebase_cli, dry_run)
        if args.app_id:
            app_id = args.app_id
        elif args.google_services and args.application_id:
            app_id = app_id_from_config(args.google_services, args.application_id)
        else:
            raise Refused("needs --app-id, or --google-services with --application-id")
        if not APP_ID.match(app_id):
            raise Refused("the Firebase app id is not of the form 1:<project number>:android:<hash>")
        id_file = args.mapping_id_file
        if args.route == "archived":
            candidate = os.path.join(args.symbols_dir, "mappingFileId.txt")
            id_file = candidate if os.path.isfile(candidate) else None
        if not os.path.isfile(args.apk):
            raise Refused("the APK %s does not exist" % args.apk)
        if not args.allow_dev:
            check_not_dev(args.apk)
        mapping_id = check_mapping_id(args.apk, id_file) if id_file else None
        notes = notes_text(args.notes_file)
        notes_path = args.notes_file
        print("firebase-distribute: app %s, route %s, credentials from %s, mapping id %s" %
              (app_id, args.route, which, mapping_id or "none (no Crashlytics mapping)"))
        commands = None
        if dry_run:
            commands = plan(args, cli, app_id, notes_path or "<last commit subject>")
            for command in commands:
                print("plan: " + " ".join(command))
            if args.route == "app":
                print("plan: (the mapping and the symbols were uploaded by the build's upload step before this one)")
            print("release notes: " + notes.strip().splitlines()[0] if notes.strip() else "release notes: (empty)")
            return 0
        scratch = None
        if not notes_path:
            import tempfile
            scratch = tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8")
            scratch.write(notes)
            scratch.close()
            notes_path = scratch.name
        try:
            for command in plan(args, cli, app_id, notes_path):
                print("firebase-distribute: " + " ".join(command[1:3]))
                status = subprocess.run(command).returncode
                if status != 0:
                    raise Refused("%s failed with status %d" % (command[1], status))
        finally:
            if scratch:
                os.unlink(scratch.name)
        return 0
    except Refused as failure:
        print("firebase-distribute: " + str(failure), file=sys.stderr)
        return 1
    except (OSError, zipfile.BadZipFile, KeyError, ValueError, struct.error) as failure:
        print("firebase-distribute: %s: %s" % (type(failure).__name__, failure), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
