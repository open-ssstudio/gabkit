# Continuous integration

GabKit's CI is one GitHub Actions workflow, `.github/workflows/ci.yml`. It runs stage 3 of the release checklist
(`AGENTS.md`, "Build and verify") on GitHub-hosted Ubuntu runners, so a release branch and a tag are checked on a machine
that is not the owner's. The repository is public, which makes standard runners free. The workflow needs no secrets and
has read-only access to the repository (`permissions: contents: read`).

## When it runs

| Trigger | Jobs |
|---|---|
| Push to a `release-*` branch | `test-all`, `cross` |
| Push of a `v*` tag | `test-all`, `cross`, `test-package` |
| Run by hand (Actions tab, "Run workflow") | `test-all`, `cross` on the chosen branch, plus `test-package` when it is a tag |

There is no pull request trigger and no run on `main` or on feature branches. A newer push to the same branch cancels the
run in progress. A tag run is never cancelled.

## What each job runs

| Job | Command | Notes |
|---|---|---|
| `test-all` | `cd suite && zig build test-all -j4 --summary all` | Every package's tests, on Mesa lavapipe (software Vulkan). |
| `cross` | `cd suite && zig build cross -j4 --summary all` | Compile checks for Android arm64 and x86_64, Windows and the consumer builds. libgabkit, the text engine and the SDL host (its Zig code and C files, against Zig's Darwin headers, not linked) also compile for iOS; the host's Objective-C bridge (`ios_bridge.m`) builds only on a Mac, through `xcrun`, and the Swift glue type-check and the ozz probe need `IOS_SDKROOT`, so all three are skipped here. |
| `test-package` | `zig build test-package --summary all` | On `v*` tags and by hand (Run workflow). Start it on the release branch before tagging, or run it locally. Packs the release tarball and builds `templates/minimal` from it in an empty cache, so it uses the network and no cache. |

`-j4` matches the four cores of a standard runner. The local `-j10` figure (cold cache under 11 GB) is the upper bound, so
the 16 GB runner has room.

## What CI leaves out

- **Android Gradle checks that build an APK.** `test-android-gradle` runs inside `test-all`. On the runner its JDK-only
  checks (manifest merge and the `GkFirebase` record tests) run. The three that build the consumer APK through Gradle
  (`profiles`, `distribute`, `firebase`) skip, because the job unsets `ANDROID_HOME`, `ANDROID_SDK_ROOT` and
  `ANDROID_NDK_HOME` and no Android SDK is installed (the runner's own is deleted to free disk). They need SDK
  command-line tools, Gradle and Maven downloads, and each is a way for CI to fail for reasons outside GabKit. They stay a
  local stage 3 step: run `test-android-gradle` on a machine with the SDK.
- **The NDK is installed**, pinned, for `cross` only (below).
- **iOS, the phone, the emulator, the combat bench and anything that needs a real GPU.** These are stages 4 to 6.
- **Shot approval.** CI never approves shots.

## Pins

Change a pin, never to a floating tag: Zig and the NDK in the `env` block of `ci.yml`, the action SHAs in the `uses:`
lines of `ci.yml` and `.github/actions/setup-zig/action.yml`.

| What | Pin | Where it comes from |
|---|---|---|
| Zig | 0.17.1, SHA256 `3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a` | `https://ziglang.org/download/index.json`, entry `0.17.1`, `x86_64-linux` |
| Android NDK | r27b (`27.1.12297006`), SHA256 `33e16af1a6bbabe12cad54b2117085c07eab7e4fa67cdd831805f0e94fd826c1`, SHA1 `6fc476b2e57d7c01ac0c95817746b927035b9749` | The SHA1 is Google's, from `repository2-3.xml`. The SHA256 was computed from the same file. It is the NDK that `host/sdl_android.zig` defaults to |
| `actions/checkout` | `3d3c42e5aac5ba805825da76410c181273ba90b1` (v7.0.1) | Commit SHA, never a tag |
| `actions/cache` | `55cc8345863c7cc4c66a329aec7e433d2d1c52a9` (v6.1.0) | Commit SHA, never a tag |
| Runner | `ubuntu-latest` | Mesa, JDK and Python are the image's. The job prints `vulkaninfo --summary` and `java -version` to show which |

When Zig or the NDK moves, change the version and the hash together, and check the hash against the source above before
committing.

## Cache

`test-all` and `cross` each restore `~/.cache/zig` (the Zig global cache; the `zig-pkg` folders are re-extracted from it), keyed by
the Zig version and a hash of every `build.zig.zon` under the repository root, `host`, `ui`, `suite`, the consumers and
the templates. A changed dependency makes a new key and falls back to the newest older one. The project's own
`.zig-cache` is not cached: a cache entry is never overwritten, so one saved from an old commit would only get staler.

GitHub restores a cache only from the same ref or the default branch, and CI never runs on `main`. So the cache helps
repeated pushes to one release branch; a new `release-*` branch or a tag starts cold and saves an entry of its own. Old
entries age out after seven days unused, within the 10 GB repository quota.

## Using lavapipe locally

The suite already picks lavapipe for headless runs when its ICD is installed and `VK_DRIVER_FILES` is unset
([host.md](host.md), `--gk-headless`). CI installs `mesa-vulkan-drivers` and `libvulkan1`. SDL's X11 and Wayland headers come from
Zig packages. The ui raylib renderer, which the suite turns on, needs `wayland-scanner` while the build is configured and
links Wayland, xkbcommon and GL, so both jobs install `libwayland-dev libxkbcommon-dev libgl-dev libegl-dev`. `test-all`
also installs Mesa's EGL (`libegl1 libegl-mesa0 libgl1-mesa-dri`), or the renderer tests skip.
