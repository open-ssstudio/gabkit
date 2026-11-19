"""Run the consumer through its Android lifecycle on a private emulator and adb server."""

from contextlib import contextmanager
import errno
import fcntl
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import time


IMAGE = "system-images;android-34;google_apis;x86_64"
AVD = "gabkit-h2-api34"
FIRST_FRAME = "GabKit first frame submitted"
RESUMED_FRAME = "GabKit resumed frame submitted"
BACKGROUND = "GabKit lifecycle .background"
FOREGROUND = "GabKit lifecycle .foreground"


class LifecycleFailure(RuntimeError):
    pass


def run(args, env, **kwargs):
    return subprocess.run(args, env=env, check=True, timeout=60, **kwargs)


def describe(args):
    return shlex.join(map(str, args))


@contextmanager
def process(args, env, log):
    print(describe(args), flush=True)
    with log.open("w") as output:
        child = subprocess.Popen(args, env=env, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
        try:
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


def wait_for(reason, seconds, check, *children):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        for child in children:
            if child.poll() is not None:
                raise RuntimeError(f"{describe(child.args)} exited with status {child.returncode}")
        result = check()
        if result:
            return result
        time.sleep(1)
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


def exercise(sdk, env, artifacts, apk, app_id, gpu):
    server_port, console = ports()
    serial = f"emulator-{console}"
    server_socket = f"tcp:127.0.0.1:{server_port}"
    env = dict(env, ADB_SERVER_SOCKET=server_socket, ANDROID_ADB_SERVER_PORT=str(server_port),
               ADB_LOCAL_TRANSPORT_MAX_PORT="0", ADB_USB="0", ADB_MDNS="0")
    adb = sdk / "platform-tools" / "adb"
    emulator = sdk / "emulator" / "emulator"
    activity = [adb, "-s", serial, "shell", "am", "start", "-W", "-n", f"{app_id}/.MainActivity"]
    emulator_args = [
        emulator, "-avd", AVD, "-port", str(console), "-no-window", "-no-audio",
        "-no-snapshot", "-gpu", gpu, "-wipe-data", "-no-boot-anim", "-no-metrics",
    ]

    def query(*args):
        result = subprocess.run([adb, "-s", serial, *args], env=env, capture_output=True, text=True, timeout=10)
        return result.stdout.strip() if result.returncode == 0 else ""

    def launch():
        result = run(activity, env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(result.stdout, end="", flush=True)
        if "Status: ok" not in result.stdout:
            raise RuntimeError(f"activity failed to launch ({describe(activity)})")

    def sdl_log():
        return query("logcat", "-d", "-s", "SDL", "SDL/APP")

    # adb cannot listen on a named host; `tcp:PORT` binds localhost. Clients still use the full socket above.
    with process([adb, "-L", f"tcp:{server_port}", "nodaemon", "server"], env, artifacts / "adb.log") as server:
        wait_for("the private adb server", 15, lambda: adb_ready(server_port), server)
        with process(emulator_args, env, artifacts / "emulator.log") as emu:
            started = False
            try:
                wait_for("Android boot", 240, lambda: query("shell", "getprop", "sys.boot_completed") == "1", server, emu)
                run([adb, "-s", serial, "shell", "input", "keyevent", "82"], env)
                features = query("shell", "pm", "list", "features")
                vulkan = next((line for line in features.splitlines() if "android.hardware.vulkan.version" in line), "")
                print(f"{gpu} advertised Vulkan: {vulkan or 'no version feature'}", flush=True)
                vkjson = query("shell", "cmd", "gpu", "vkjson")
                (artifacts / "vulkan.json").write_text(vkjson + "\n")
                versions = sorted(set(int(version) for version in re.findall(r'"apiVersion"\s*:\s*(\d+)', vkjson)))
                for version in versions:
                    print(f"{gpu} device Vulkan {version >> 22 & 0x7f}.{version >> 12 & 0x3ff}.{version & 0xfff}", flush=True)
                run([adb, "-s", serial, "install", "-r", apk], env)
                launch()
                wait_for(FIRST_FRAME, 45, lambda: FIRST_FRAME in sdl_log(), server, emu)
                started = True
                pid = query("shell", "pidof", app_id)
                if not pid:
                    raise RuntimeError("app exited after the first frame")
                screen = artifacts / "screen.png"
                with screen.open("wb") as png:
                    run([adb, "-s", serial, "exec-out", "screencap", "-p"], env, stdout=png)
                with screen.open("rb") as png:
                    if png.read(8) != b"\x89PNG\r\n\x1a\n":
                        raise RuntimeError("screencap did not produce a PNG")

                start = sdl_log().count(BACKGROUND)
                run([adb, "-s", serial, "shell", "input", "keyevent", "KEYCODE_HOME"], env)
                wait_for(BACKGROUND, 30, lambda: sdl_log().count(BACKGROUND) > start, server, emu)
                before = sdl_log()
                launch()
                for marker in (FOREGROUND, RESUMED_FRAME):
                    wait_for(marker, 30, lambda: sdl_log().count(marker) > before.count(marker), server, emu)
                crash = run([adb, "-s", serial, "logcat", "-b", "crash", "-d"], env,
                            capture_output=True, text=True).stdout
                if f"Process: {app_id}," in crash or f">>> {app_id} <<<" in crash or query("shell", "pidof", app_id) != pid:
                    raise RuntimeError("app crashed or restarted during the lifecycle smoke")
                for line in sdl_log().splitlines():
                    if any(marker in line for marker in (FIRST_FRAME, BACKGROUND, FOREGROUND, RESUMED_FRAME)):
                        print(line, flush=True)
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                if started:
                    raise LifecycleFailure(str(error)) from error
                raise
            finally:
                if emu.poll() is None:
                    with (artifacts / "logcat.txt").open("w") as output:
                        try:
                            subprocess.run([adb, "-s", serial, "logcat", "-d", "-b", "all"],
                                           env=env, stdout=output, stderr=subprocess.STDOUT, timeout=15)
                        except subprocess.TimeoutExpired:
                            print("logcat collection timed out", file=sys.stderr, flush=True)


def main(apk, app_id, cache, output):
    sdk = Path(os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or Path.home() / "Android/Sdk")
    manager = sdk / "cmdline-tools" / "latest" / "bin" / "avdmanager"
    for path in (manager, sdk / "platform-tools/adb", sdk / "emulator/emulator",
                 sdk / "system-images/android-34/google_apis/x86_64/system.img"):
        if not path.is_file():
            raise RuntimeError(f"Android smoke requires {path}")
    root = cache / "android-smoke"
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
        passed = []
        lifecycle_failed = []
        for gpu in ("swiftshader_indirect", "host"):
            artifacts = output / "android-smoke" / gpu
            artifacts.mkdir(parents=True, exist_ok=True)
            try:
                exercise(sdk, env, artifacts, apk, app_id, gpu)
                passed.append(gpu)
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                if isinstance(error, LifecycleFailure):
                    lifecycle_failed.append(gpu)
                print(f"{gpu}: {error}. Logs in {artifacts}", file=sys.stderr, flush=True)
        if lifecycle_failed:
            raise RuntimeError(f"Android lifecycle smoke failed after a first frame on {', '.join(lifecycle_failed)}")
        if not passed:
            raise RuntimeError("neither GPU backend completed the Android lifecycle smoke")
        print(f"Android lifecycle smoke passed with {', '.join(passed)}", flush=True)


if __name__ == "__main__":
    apk, app_id, cache, output = sys.argv[1:]
    try:
        main(Path(apk).resolve(), app_id, Path(cache), Path(output))
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
