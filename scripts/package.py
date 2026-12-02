#!/usr/bin/env python3
"""Pack GabKit as one fetchable package and prove a game can build against it.

    python3 -I scripts/package.py pack <outdir> --zig <zig> [--allow-dirty]
    python3 -I scripts/package.py test <workdir> --zig <zig> [--android auto|yes|no]

A fetched package may not reach outside its own root with `..`, and the consumer imports the host's build.zig as
`gabkit_host`. So the release tarball is rooted at host/, with the core nested in `gabkit/` and the UI package in `ui/`;
only the host and ui manifests are rewritten (their path dependencies), and each directory ships what its own
build.zig.zon `.paths` lists. The repository layout is unchanged.

Only files git tracks are staged, never the working tree's leftovers (build outputs, keystores, logs). `pack` refuses a
tree with uncommitted or untracked changes under the shipped paths, so a release always equals a commit. `test` accepts
a dirty tree (tracked files are staged as they are on disk, untracked ones are still left out) and prints a warning.
"""
import argparse
import gzip
import io
import os
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
IGNORED = shutil.ignore_patterns(".zig-cache", "zig-out", "zig-pkg", "__pycache__")


def manifest_paths(zon: Path) -> list[str]:
    text = re.sub(r"//[^\n]*", "", zon.read_text())
    block = re.search(r"\.paths\s*=\s*\.\{(.*?)\n?\}\s*,?\s*\n?\}\s*$", text, re.S)
    if not block:
        raise SystemExit(f"{zon}: no .paths block")
    return re.findall(r'"([^"]+)"', block.group(1))


def git(src: Path, *args: str) -> bytes:
    return subprocess.run(["git", "-C", str(src), *args], check=True, capture_output=True).stdout


def stage_package(src: Path, dst: Path) -> list[str]:
    """Copies the tracked files under the manifest's `.paths` of `src` into `dst`; returns the dirty paths under them."""
    rels = manifest_paths(src / "build.zig.zon")
    dirty: list[str] = []
    for rel in rels:
        if not (src / rel).exists():
            raise SystemExit(f"{src / 'build.zig.zon'}: path '{rel}' does not exist")
        tracked = [f for f in git(src, "ls-files", "-z", "--", rel).decode().split("\0") if f]
        if not tracked:
            raise SystemExit(f"{src / 'build.zig.zon'}: path '{rel}' has no tracked files")
        for f in tracked:
            source, target = src / f, dst / f
            if not (source.exists() or source.is_symlink()):
                continue  # deleted in the working tree: reported as dirty below
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_symlink():
                target.symlink_to(os.readlink(source))
            else:
                shutil.copy2(source, target)
    status = git(src, "status", "--porcelain", "-z", "--untracked-files=all", "--", *rels).decode()
    for entry in status.split("\0"):
        if entry:
            dirty.append(f"{src.relative_to(ROOT) if src != ROOT else '.'}: {entry}")
    return dirty


def rewrite(file: Path, old: str, new: str) -> None:
    text = file.read_text()
    if text.count(old) != 1:
        raise SystemExit(f"{file}: expected exactly one `{old}`")
    file.write_text(text.replace(old, new))


def version() -> str:
    return re.search(r'\.version\s*=\s*"([^"]+)"', (ROOT / "build.zig.zon").read_text()).group(1)


def pack(out: Path, zig: str, allow_dirty: bool = False) -> tuple[Path, str]:
    """Writes `<out>/gabkit-<version>.tar.gz`, returns it and the hash `zig fetch` computes for it."""
    name = f"gabkit-{version()}"
    stage = out / "stage" / name
    shutil.rmtree(out / "stage", ignore_errors=True)
    stage.mkdir(parents=True)
    dirty = stage_package(ROOT / "host", stage) + stage_package(ROOT, stage / "gabkit") + stage_package(ROOT / "ui", stage / "ui")
    if dirty:
        listing = "\n".join(f"  {d}" for d in dirty)
        if not allow_dirty:
            raise SystemExit(f"refusing to pack: uncommitted or untracked changes under the shipped paths (a release must equal a commit):\n{listing}")
        print(f"warning: the tree is dirty under the shipped paths; tracked files are packed as they are on disk:\n{listing}", flush=True)
    rewrite(stage / "build.zig.zon", '.gabkit = .{ .path = ".." }', '.gabkit = .{ .path = "gabkit" }')
    rewrite(stage / "build.zig.zon", '.gabkit_ui = .{ .path = "../ui" }', '.gabkit_ui = .{ .path = "ui" }')
    rewrite(stage / "build.zig.zon", '.paths = .{ ', '.paths = .{ "gabkit", "ui", ')
    rewrite(stage / "ui" / "build.zig.zon", '.gabkit = .{ .path = ".." }', '.gabkit = .{ .path = "../gabkit" }')

    tarball = out / f"{name}.tar.gz"
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as tar:
        def normalize(info: tarfile.TarInfo) -> tarfile.TarInfo:
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = 0
            info.mode = 0o755 if info.isdir() or info.mode & 0o100 else 0o644  # independent of the umask
            return info
        for path in sorted([stage, *stage.rglob("*")]):
            tar.add(path, arcname=path.relative_to(stage.parent).as_posix(), recursive=False, filter=normalize)
    with open(tarball, "wb") as f, gzip.GzipFile(fileobj=f, mode="wb", mtime=0) as gz:
        gz.write(raw.getvalue())

    # A throwaway cache keeps the hash computation out of the cache the consumer build starts from.
    probe = out / "hash-cache"
    shutil.rmtree(probe, ignore_errors=True)
    hash_ = subprocess.run([zig, "fetch", tarball.resolve().as_uri()], check=True, capture_output=True, text=True,
                           env={**os.environ, "ZIG_GLOBAL_CACHE_DIR": str(probe.resolve())}).stdout.strip()
    shutil.rmtree(probe, ignore_errors=True)
    return tarball, hash_


def android_available() -> bool:
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT") or str(Path.home() / "Android" / "Sdk")
    return (Path(sdk) / "build-tools").is_dir()


def run(zig: str, cwd: Path, cache: Path, glob: Path, step: str) -> None:
    cmd = [zig, "build", step, "--cache-dir", str(cache), "--summary", "all"]
    print("+", " ".join(cmd), f"(in {cwd}, ZIG_GLOBAL_CACHE_DIR={glob})", flush=True)
    subprocess.run(cmd, cwd=cwd, check=True, env={**os.environ, "ZIG_GLOBAL_CACHE_DIR": str(glob)})


def test(work: Path, zig: str, android: str) -> None:
    work.mkdir(parents=True, exist_ok=True)
    tarball, hash_ = pack(work, zig, allow_dirty=True)
    print(f"packed {tarball} ({tarball.stat().st_size / 1e6:.1f} MB), hash {hash_}", flush=True)

    game = work / "minimal"
    shutil.rmtree(game, ignore_errors=True)
    shutil.copytree(ROOT / "templates" / "minimal", game, ignore=IGNORED)
    # The documented onboarding path: `zig fetch --save` writes the url and hash into the template's zon (a throwaway cache keeps
    # the build below starting from an empty one).
    probe = work / "hash-cache"
    shutil.rmtree(probe, ignore_errors=True)
    subprocess.run([zig, "fetch", "--save=gabkit_host", tarball.resolve().as_uri()], cwd=game, check=True,
                   env={**os.environ, "ZIG_GLOBAL_CACHE_DIR": str(probe.resolve())})
    shutil.rmtree(probe, ignore_errors=True)
    if hash_ not in (game / "build.zig.zon").read_text():
        raise SystemExit("zig fetch --save wrote a hash other than the packed tarball's")

    cache, glob = work / "cache", work / "global-cache"
    shutil.rmtree(cache, ignore_errors=True)
    shutil.rmtree(glob, ignore_errors=True)
    run(zig, game, cache, glob, "install")
    exe = game / "zig-out" / "bin" / "minimal"
    if not exe.exists() and not exe.with_suffix(".exe").exists():
        raise SystemExit("the template built no desktop executable")
    # The dev profile the docs point new games at (`game.dev`, `dev_dependency`, the marker, `release_step`): a one-shot dev-build, not the
    # `dev` watcher. It installs under dev/bin, so the release binary above stays.
    run(zig, game, cache, glob, "dev-build")
    dev_bin = game / "zig-out" / "dev" / "bin"
    if not any((dev_bin / n).exists() for n in ("minimal", "minimal.exe")) or not (game / "zig-out" / "dev" / "assets" / "main.gkpack").exists():
        raise SystemExit("the template's dev-build installed no dev binary or no main.gkpack under zig-out/dev/assets")
    if not (game / "zig-out" / "assets" / "main.gkpack").exists():
        raise SystemExit("the template's install put no main.gkpack under zig-out/assets")
    if android == "yes" or (android == "auto" and android_available()):
        run(zig, game, cache, glob, "apk")
        if not (game / "zig-out" / "minimal.apk").exists():
            raise SystemExit("the template built no APK")
    else:
        print("skipping the APK: no Android SDK", flush=True)
    for leftover in ("cache", "global-cache", "stage"):  # ~1.3 GB; the log and the tarball stay
        shutil.rmtree(work / leftover, ignore_errors=True)
    print("test-package: ok", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["pack", "test"])
    parser.add_argument("dir", type=Path)
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--allow-dirty", action="store_true", help="pack: pack a tree with uncommitted changes (test builds only, never a release)")
    parser.add_argument("--android", choices=["auto", "yes", "no"], default="auto")
    args = parser.parse_args()
    if args.command == "pack":
        tarball, hash_ = pack(args.dir, args.zig, args.allow_dirty)
        print(tarball)
        print(hash_)
    else:
        test(args.dir, args.zig, args.android)


if __name__ == "__main__":
    sys.exit(main())
