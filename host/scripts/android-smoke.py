"""Exercise an APK on a private emulator and adb server."""

import argparse
from contextlib import contextmanager
import errno
import fcntl
import os
from pathlib import Path
import re
import shlex
import signal
import socket
import subprocess
import sys
import time


IMAGE = "system-images;android-34;google_apis;x86_64"
AVD = "gabkit-h2-api34"
BACKENDS = (("host", 240), ("swiftshader_indirect", 600))


class LifecycleFailure(RuntimeError):
    pass


def run(args, env, **kwargs):
    return subprocess.run(args, env=env, check=True, timeout=60, **kwargs)


def describe(args):
    return shlex.join(map(str, args))


@contextmanager
def process(args, env, log):
    print(describe(args), flush=True)
    child = None
    pending = []
    signals = (signal.SIGINT, signal.SIGTERM)
    handlers = {sig: signal.signal(sig, lambda caught, _: pending.append(caught)) for sig in signals}
    try:
        try:
            with log.open("w") as output:
                child = subprocess.Popen(args, env=env, stdin=subprocess.DEVNULL, stdout=output,
                                         stderr=subprocess.STDOUT, start_new_session=True)
        finally:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)
        if pending:
            signal.raise_signal(pending[0])
        yield child
    finally:
        if child is not None:
            try:
                signal_group(child, signal.SIGTERM)
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass
            finally:
                signal_group(child, signal.SIGKILL)
                child.wait()


def signal_group(child, sig):
    try:
        os.killpg(child.pid, sig)
    except ProcessLookupError:
        pass


def interrupt(sig, _):
    # Let the cleanup finish if the caller sends another signal.
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    raise KeyboardInterrupt(sig)


def wait_for(reason, seconds, check, *children):
    end = time.monotonic() + seconds
    while (remaining := end - time.monotonic()) > 0:
        for child in children:
            if child.poll() is not None:
                raise RuntimeError(f"{describe(child.args)} exited with status {child.returncode}")
        result = check(remaining)
        if result:
            return result
        time.sleep(max(0, min(1, end - time.monotonic())))
    raise RuntimeError(f"timed out waiting for {reason}")


def ports():
    try:
        server = socket.socket()
    except OSError as error:
        raise RuntimeError(f"socket(AF_INET, SOCK_STREAM) failed while reserving private adb ports: {error}") from error
    try:
        with server:
            server.bind(("127.0.0.1", 0))
            adb_port = server.getsockname()[1]
            for console in range(5584, 5552, -2):
                with socket.socket() as first, socket.socket() as second:
                    try:
                        first.bind(("127.0.0.1", console))
                        second.bind(("127.0.0.1", console + 1))
                        return adb_port, console
                    except OSError as error:
                        if error.errno != errno.EADDRINUSE:
                            raise
    except OSError as error:
        raise RuntimeError(f"cannot reserve private adb/emulator ports on 127.0.0.1: {error}") from error
    raise RuntimeError("all emulator console/adb port pairs are in use")


def adb_ready(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            return True
    except ConnectionRefusedError:
        return False


def exercise(sdk, env, artifacts, apk, options, gpu, boot_timeout):
    server_port, console = ports()
    serial = f"emulator-{console}"
    server_socket = f"tcp:127.0.0.1:{server_port}"
    env = dict(env, ADB_SERVER_SOCKET=server_socket, ANDROID_ADB_SERVER_PORT=str(server_port),
               ADB_LOCAL_TRANSPORT_MAX_PORT="0", ADB_USB="0", ADB_MDNS="0")
    adb = sdk / "platform-tools" / "adb"
    emulator = sdk / "emulator" / "emulator"
    app_id = options.app_id
    activity = [adb, "-s", serial, "shell", "am", "start", "-W", "-n", f"{app_id}/{options.activity}"]
    emulator_args = [
        emulator, "-avd", AVD, "-port", str(console), "-no-window", "-no-audio",
        "-no-snapshot", "-gpu", gpu, "-wipe-data", "-no-boot-anim", "-no-metrics",
    ]

    def query(*args, timeout=10):
        try:
            result = subprocess.run([adb, "-s", serial, *args], env=env, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return None
        return result.stdout.strip() if result.returncode == 0 else None

    def launch():
        result = run(activity, env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(result.stdout, end="", flush=True)
        if "Status: ok" not in result.stdout:
            raise RuntimeError(f"activity failed to launch ({describe(activity)})")

    # adb cannot listen on a named host; `tcp:PORT` binds localhost. Clients still use the full socket above.
    with process([adb, "-L", f"tcp:{server_port}", "nodaemon", "server"], env, artifacts / "adb.log") as server:
        wait_for("the private adb server", 15, lambda _: adb_ready(server_port), server)
        with process(emulator_args, env, artifacts / "emulator.log") as emu:
            started = False
            interrupted = False
            try:
                def booted(remaining):
                    return query("shell", "getprop", "sys.boot_completed", timeout=min(10, remaining)) == "1"

                wait_for("Android boot", boot_timeout, booted, server, emu)
                run([adb, "-s", serial, "shell", "input", "keyevent", "82"], env)
                features = query("shell", "pm", "list", "features") or ""
                feature = re.search(r"android\.hardware\.vulkan\.version=(\d+)", features)
                advertised = vulkan_version(int(feature[1])) if feature else "unreported"
                print(f"{gpu} advertised Vulkan {advertised}", flush=True)
                vkjson = query("shell", "cmd", "gpu", "vkjson") or ""
                (artifacts / "vulkan.json").write_text(vkjson + "\n")
                versions = sorted(set(int(version) for version in re.findall(r'"apiVersion"\s*:\s*(\d+)', vkjson)))
                device_versions = ", ".join(map(vulkan_version, versions))
                if device_versions:
                    print(f"{gpu} device Vulkan {device_versions}", flush=True)
                run([adb, "-s", serial, "install", "-r", apk], env)
                launch()
                pid = wait_for("app process", 15, lambda _: query("shell", "pidof", "-s", app_id), server, emu)

                def app_log(remaining=10):
                    return query("logcat", "-d", f"--pid={pid}", timeout=min(10, remaining))

                def expected_logs(remaining):
                    log = app_log(remaining) or ""
                    return all(marker in log for marker in options.expect_log)

                def snapshot(remaining):
                    log = app_log(remaining)
                    return (log,) if log is not None else None

                if options.expect_log:
                    wait_for("startup logs " + repr(options.expect_log), 45, expected_logs, server, emu)
                started = True
                screen = artifacts / "screen.png"
                with screen.open("wb") as png:
                    run([adb, "-s", serial, "exec-out", "screencap", "-p"], env, stdout=png)
                with screen.open("rb") as png:
                    if png.read(8) != b"\x89PNG\r\n\x1a\n":
                        raise RuntimeError("screencap did not produce a PNG")

                markers = list(options.expect_log)
                lifecycle = options.lifecycle_logs
                if lifecycle:
                    background, foreground, resumed = lifecycle
                    before, = wait_for("pre-HOME logcat snapshot", 15, snapshot, server, emu)
                run([adb, "-s", serial, "shell", "input", "keyevent", "KEYCODE_HOME"], env)
                if lifecycle:
                    def background_log(remaining):
                        log = app_log(remaining)
                        return log if log is not None and log.count(background) > before.count(background) else None

                    before = wait_for(background, 30, background_log, server, emu)
                    markers.extend(lifecycle)
                launch()
                if lifecycle:
                    def resumed_log(remaining):
                        log = app_log(remaining) or ""
                        front = new_marker(log, before, foreground)
                        resumed_frame = new_marker(log, before, resumed)
                        return front is not None and resumed_frame is not None and front < resumed_frame

                    wait_for(f"{foreground} followed by {resumed}", 30, resumed_log, server, emu)
                crash = run([adb, "-s", serial, "logcat", "-b", "crash", "-d"], env,
                            capture_output=True, text=True).stdout
                if f"Process: {app_id}," in crash or f">>> {app_id} <<<" in crash or query("shell", "pidof", "-s", app_id) != pid:
                    raise RuntimeError("app crashed or restarted during the lifecycle smoke")
                for line in (app_log() or "").splitlines():
                    if any(marker in line for marker in markers):
                        print(line, flush=True)
                return device_versions or advertised
            except KeyboardInterrupt:
                interrupted = True
                raise
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                if started:
                    raise LifecycleFailure(str(error)) from error
                raise
            finally:
                if not interrupted and emu.poll() is None and server.poll() is None:
                    with (artifacts / "logcat.txt").open("w") as output:
                        try:
                            subprocess.run([adb, "-s", serial, "logcat", "-d", "-b", "all"],
                                           env=env, stdout=output, stderr=subprocess.STDOUT, timeout=15)
                        except subprocess.TimeoutExpired:
                            print("logcat collection timed out", file=sys.stderr, flush=True)


def new_marker(log, before, marker):
    for match in list(re.finditer(re.escape(marker), log))[before.count(marker):]:
        return match.start()
    return None


def vulkan_version(version):
    return f"{version >> 22 & 0x7f}.{version >> 12 & 0x3ff}.{version & 0xfff}"


def main(options):
    apk = options.apk.resolve()
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or Path.home() / "Android/Sdk")
    manager = sdk / "cmdline-tools" / "latest" / "bin" / "avdmanager"
    for path in (manager, sdk / "platform-tools/adb", sdk / "emulator/emulator",
                 sdk / "system-images/android-34/google_apis/x86_64/system.img"):
        if not path.is_file():
            raise RuntimeError(f"Android smoke requires {path}")
    root = options.cache / "android-smoke"
    avd_home = root / "avd"
    child_home = root / "home"
    android_home = child_home / ".android"
    tmp = root / "tmp"
    for path in (avd_home, android_home, tmp):
        path.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, ANDROID_HOME=str(sdk), ANDROID_SDK_ROOT=str(sdk),
               ANDROID_AVD_HOME=str(avd_home), ANDROID_USER_HOME=str(android_home),
               ANDROID_EMULATOR_HOME=str(android_home), TMPDIR=str(tmp))
    # adb resolves its default key directory from the child process's home.
    env["HOME"] = str(child_home)
    env.pop("ADB_VENDOR_KEYS", None)
    with (root / "smoke.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not (avd_home / f"{AVD}.avd" / "config.ini").is_file():
            args = [manager, "create", "avd", "--name", AVD, "--package", IMAGE, "--device", "pixel_2"]
            print(describe(args), flush=True)
            run(args, env, input="no\n", text=True)
        # A denied loopback socket applies to either GPU backend.
        ports()
        for gpu, boot_timeout in BACKENDS:
            artifacts = options.output / "android-smoke" / gpu
            artifacts.mkdir(parents=True, exist_ok=True)
            try:
                version = exercise(sdk, env, artifacts, apk, options, gpu, boot_timeout)
                print(f"Android lifecycle smoke passed with {gpu} (Vulkan {version})", flush=True)
                return
            except LifecycleFailure:
                raise
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                print(f"{gpu}: {error}. Logs in {artifacts}", file=sys.stderr, flush=True)
        raise RuntimeError("neither GPU backend completed the Android lifecycle smoke")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("app_id")
    parser.add_argument("activity")
    parser.add_argument("cache", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--expect-log", action="append", default=[])
    parser.add_argument("--lifecycle-logs", nargs=3, metavar=("BACKGROUND", "FOREGROUND", "RESUMED"))
    signal.signal(signal.SIGINT, interrupt)
    signal.signal(signal.SIGTERM, interrupt)
    try:
        main(parser.parse_args())
    except KeyboardInterrupt as error:
        sys.exit(128 + error.args[0])
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
