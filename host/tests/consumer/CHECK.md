# GabKit 0.1.1 device check (GKIT-80.5)

A dev-profile Android app (`src/check_game.zig`) the orchestrator installs on the Xiaomi through Firebase App Distribution and
drives with `gk-ctl --adb`. It checks the 0.1.1 host features on a real phone. Test infrastructure, not a game. Run everything
from `host/tests/consumer`.

## Build and distribute

```sh
KEY=/home/gabins/.config/gabkit/firebase/google-services.json    # by path; never print or copy it
zig build apk-check -Dsdk-app-id=com.ssstudio.gabkit -Dfirebase-config=$KEY -Dcheck-version-code=N
# -> zig-out/gabkit-check.apk (versionName 0.1.1-check; raise N for every upload)
# Plan only. BOTH variables are needed: GABKIT_GRADLE_DRY_RUN makes the Gradle step list its Crashlytics uploads instead of running them
# (GABKIT_FIREBASE_DRY_RUN alone still uploads the mapping and the native symbols), and a placeholder token stands in for credentials.
FIREBASE_TOKEN=placeholder GABKIT_FIREBASE_DRY_RUN=1 GABKIT_GRADLE_DRY_RUN=1 \
  zig build check-distribute -Dsdk-app-id=com.ssstudio.gabkit -Dfirebase-config=$KEY -Dcheck-version-code=N
# Real: uploads the mapping and symbols to Crashlytics, then the APK to the group `all`
zig build check-distribute -Dsdk-app-id=com.ssstudio.gabkit -Dfirebase-config=$KEY -Dcheck-version-code=N -Dcheck-release-notes="0.1.1 check"
```

`check-distribute` needs `GOOGLE_APPLICATION_CREDENTIALS` and the Firebase CLI, and sends to the group `all`. The release notes default to
the subject of the last commit. Desktop: `zig build check-smoke` runs the same game headless (script `check/check.zon`) and
checks every probe below that a desktop can show; its shot is `zig-out/check-smoke/check.png`.

## Driving it

After installing and starting the app (it is debuggable and listens for live control), every command is
`gk-ctl --adb com.ssstudio.gabkit --adb-own COMMAND`; `ANDROID_SERIAL` picks the device. From the build root the same thing is
`zig build apk-check-ctl -Dsdk-app-id=com.ssstudio.gabkit -- COMMAND`. Below it is written as `CTL`:

```sh
CTL="gk-ctl --adb com.ssstudio.gabkit --adb-own"
$CTL wait-ready
```

The app draws the safe area as a green outline, the left and right back-gesture strips and the bottom bar tinted orange, a floating
stick (lower left), the dash button (lower right, with charges) and the haptic button (left of it), a cyan hero square, white dots
at every held contact, and a status row inside the safe area: audio (green running, orange paused, grey none), save written
(green, red on an error), loaded from a save (blue), then the low 8 bits of the tick counter (they blink while the game runs).
Back swipes are counted (`back_events`), not obeyed: leave the app with Home.

## Procedure

1. **Overview.** `$CTL get check` is the one reply the rest refers to: `dashes`, `loaded_from_save`, `saves`
   (`written`, `last_error`, `load_failed`), `haptics` (the same object as `get haptics`), `safe`, `gesture_insets`, `gestures`,
   `exclusion`, `frame_cap`, `viewport`, `audio` (`state` `running` or `paused`), `stack`, `back_events`, `fingers_down`.
2. **Power, metrics, gestures, haptics** (docs/host.md "Device power and thermal", "System bars, cutout and gesture exclusion",
   "Haptics"):
   ```sh
   $CTL get power      # thermal, headroom, battery
   $CTL get metrics    # window, drawable, safe, where the safe area comes from
   $CTL get gestures   # insets (back-swipe strips), requested rects, applied spans, capped:false (immersive)
   $CTL get haptics    # supported, device "ready" (VIBRATE is opted in), counters
   ```
   Expect: bars hidden, `safe.top` equal to the cutout height (`adb shell dumpsys window | grep -i cutout`), left and right `safe` zero
   with gesture navigation, `gesture_insets` left and right above zero, `gestures.applied.left` and `.right` holding spans (the stick
   zone and buttons) and `exclusion.sets` at least 1 with `exclusion.error` null.
3. **Shot.** `$CTL shot check-device.png` (decoded on this side). It shows the notch and the strips, the safe-area outline and the
   controls at the phone's real pixels.
4. **Haptics.**
   ```sh
   for id in 1 2 3 4; do $CTL call check.haptic $id; sleep 1; done    # felt: tick, click, heavy click, double click
   $CTL call check.oneshot 80                                         # one 80 ms buzz
   $CTL get haptics                                                   # requested 5, performed 5, device "ready", failed 0
   ```
   The haptic button on the screen cycles the same four effects (`haptic_presses` in `get check`). `dropped_rate` counts calls closer
   than 40 ms.
5. **Freeze watchdog and Crashlytics.** `gk.freeze` takes seconds (1 to 25), not milliseconds:
   ```sh
   $CTL call gk.freeze seconds=6        # the game thread spins 6 s with no frames; the watchdog fires after 5 s
   ```
   Then in the Firebase console, Crashlytics, the non-fatal `GkFreeze` (symbolized with `zig-out/check-symbols/`), and the log
   line `GabKit freeze ended`. The reply may come after the 30 s default timeout only for longer freezes.
6. **Game thread stack (8 MB).**
   ```sh
   $CTL call check.stack 4096           # {"ok":true,"requested_kb":4096,"depth":64,...}: 64 frames of 64 KB
   $CTL get check                       # stack.last_depth 64
   ```
   The old 1 MB SDLThread stack crashed this at about the 15th frame. The request is capped at 6144 KB (depth 96).
7. **Saves and the background lifecycle.** Move the hero and dash a few times (`dashes` rises), then:
   ```sh
   $CTL get check        # note dashes, saves.written (0 before the first background), audio.state "running"
   adb shell input keyevent KEYCODE_HOME           # background
   adb shell am start -n com.ssstudio.gabkit/.MainActivity       # resume
   $CTL get check        # saves.written 1, saves.last_error null, audio.state "running" again
   ```
   The tone is a quiet 441 Hz loop: it must be silent while the app is away (live control does not answer in the background, so
   `audio.state` "paused" cannot be read then; listen). For the load:
   `adb shell am force-stop com.ssstudio.gabkit`, start it again, `$CTL wait-ready`, `$CTL get check` shows `loaded_from_save` true
   and the same `dashes`. Saves are skipped when nothing changed since the last write, so dash once before backgrounding again.
8. **Fingers.** The stick and the buttons need real touches or scripted fingers; the `.captured` UI-pointer policy keeps the stick
   finger from taking the UI pointer:
   ```sh
   $CTL finger down 0 300,2400           # stick zone, lower left (drawable pixels: see viewport.size)
   $CTL finger move 0 460,2400 --frames 10
   $CTL get check                        # hero moved; fingers_down 1
   $CTL finger up 0
   $CTL tap 1250 2500                    # dash button: dashes +1
   $CTL pinch 720,1200 200 600 --frames 20     # two contacts spreading, drawn as white dots in a shot
   ```
   Coordinates are drawable pixels of the phone (`viewport.size` in `get check`); the dash button is 50 layout units (`unit` pixels
   each) from the right and 70 from the bottom of the safe area.
9. **Frame cap.** `frame_cap` in `get check` is 60 on a phone (`Config.frame_cap_hz` unset). A 120 Hz panel must still show about 16.7
   ms frames: `$CTL profile 30` (frame_ms in the summary, vsync paced) while the app is on screen.
10. **Gesture exclusion.** On a gesture-navigation phone swipe in from the left edge across the stick zone: `back_events` stays 0
    (the zone is excluded, the immersive build is exempt from the 200 dp cap). Swipe in higher up, above the zone: `back_events` rises.

Not checked by this app: ads, store, accounts (the `apk-sdk` variant), and anything that needs a release build.
