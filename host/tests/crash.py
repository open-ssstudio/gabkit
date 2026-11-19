import os
from pathlib import Path
import re
import resource
import signal
import subprocess
import sys
import tempfile

image = Path(sys.argv[1]).resolve()
scratch = Path(sys.argv[2])
scratch.mkdir(parents=True, exist_ok=True)
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
build_id = re.search(r"Build ID: ([0-9a-f]+)", subprocess.check_output(
    ["readelf", "-n", image], text=True)).group(1)
segments = []
for line in subprocess.check_output(["readelf", "-lW", image], text=True).splitlines():
    fields = line.split()
    if fields and fields[0] == "LOAD" and "E" in fields[6:-1]:
        vaddr, memsz = int(fields[2], 16), int(fields[5], 16)
        segments.append((vaddr, vaddr + memsz))
assert segments

with tempfile.TemporaryDirectory(dir=scratch, prefix="crash-") as directory:
    env = dict(os.environ, XDG_DATA_HOME=directory, SDL_LOGGING="*=info")
    for mode, status, message in (
        ("panic", -signal.SIGABRT, r"fixture panic\x0astack:"),
        ("segfault", -signal.SIGSEGV, "SIGSEGV"),
        ("callback", 1, "InvalidAppConfig"),
    ):
        failed = subprocess.run([image, mode], env=env, capture_output=True, text=True)
        assert failed.returncode == status, (mode, failed.returncode, failed.stderr)
        report = subprocess.check_output([image, "pending"], env=env, text=True)
        assert report.startswith("GabKit crash report v1\n")
        header, stack = report.split("\nstack:\n")
        stack, logs = stack.split("logs:\n")
        fields = dict(line.split(": ", 1) for line in header.splitlines()[1:])
        assert fields["build-id"] == build_id
        assert fields["os"] == "linux"
        assert fields["app-version"] == "1.2.3"
        assert fields["kind"] == ("signal" if mode == "segfault" else mode)
        assert fields["message"] == message
        base = int(fields["load-base"], 16)
        addrs = [int(addr, 16) - base for addr in stack.splitlines()]
        assert any(lo <= addr < hi for addr in addrs for lo, hi in segments), (mode, addrs)
        if mode == "segfault":
            assert int(fields["fault-address"], 16) == 0x1234
            assert len(addrs) >= 2
            print(report, end="")
        if mode != "callback":
            assert logs.splitlines() == [f"fixture log {i}" for i in range(4, 20)]
    print("Crash reports verified for panic, SIGSEGV and callback failure.")
