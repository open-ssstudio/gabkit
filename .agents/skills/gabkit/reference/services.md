# Services: localization, saves, audio, purchases, accounts, ads, analytics

Read this when you add strings or a language, write or migrate save files, play sound, or touch purchases, ads,
sign-in, analytics or crash reporting.

## Localization (`docs/loc.md`)

- Strings come from Lokate's GabKit export, baked with `host.gabkit_build.addLocCatalog` into a `gk_loc` catalog with
  typed key enums. Lookups (`Catalog.text`, `Catalog.format`) never allocate. `--pseudo` makes a pseudo-locale for layout
  checks.
- Rules emit string ids, never text. The client turns ids into text.
- Numbers in strings use `{n:SPEC}` specifiers with per-locale symbols (`gabkit.numfmt`).
- Connect a catalog to UI screens with `gk_ui.LocBridge` (`attach` screens, `switchTo` another catalog).

## Saves (`docs/formats/save.md`)

- `gabkit.save`: a versioned save envelope, migrations (`Op`, `Step`), a shape lock that catches unplanned layout
  changes, and a slot `Store`. Saves run through `std.Io` off the tick; writes are atomic (temp file, then rename).
- Save on lifecycle `.background` events before returning (the OS may stop the app right after). The engine App's
  `engine.saves` plugin does it for a game that declares `pub const Save = engine.save.WorldModule(World, .{})`
  (recipe 16); load in `start` with `ctx.get(engine.saves).?.load(ctx)`, catching its error.
- The sim never receives an `Io`: the client snapshots state and hands bytes to the save code.
- World state saves as the `world` module (`gabkit.save.WorldModule`, `doc.putApp` / `doc.applyApp`; recipe 16,
  `docs/world.md#saves`): JSON matched by name, all or nothing, with the App clock in `gk.app`. Mark the World with
  `pub const save = .{ ... }` (or `.all`) and nested types with `save_skip`. Load with `applyApp` in `start` or on a
  headless App (the World's allocator comes from the App), or `applyWorld(M, gpa, world, ...)`. The binary snapshot image is for dev
  tools, replays and rewinds in one build, not for files players keep.
- The envelope nests at most 64 levels and keeps numbers as text: custom migration steps see `.number_string`.
  Set the store's read `limit` near 8 times the largest save.
- Volumes, vsync, haptics and language go in `gabkit.save.Settings(Module)` (`engine.settings.load` and `save`), a separate
  versioned file that is never part of the World or a cloud save (`docs/device-settings.md`). Do not hand-write a prefs file.
- A calendar for daily resets and offline rewards: `Config.clock = .{}`, then `Event.clock` into a `gabkit.clock.Calendar` kept
  in the World (`docs/clock.md`). Never read the wall clock in logic; the sample is the input and a replay records it.

## Audio (`docs/host.md` "Audio")

- `host.audio.Mixer.init(gpa, options)` sizes clip, voice, bus and stream pools once. Load clips at init
  (`loadWav`, `loadOgg`), then `play(clip, .{ ... })` returns an optional voice handle; `setVoice` changes volume,
  pitch and pan; `setBusDb` sets a bus.
- `play` and `setVoice` fail with `error.InvalidVoice` when a volume, pitch or pan is NaN or infinite, or the pitch is
  <= 0; a finite volume or pan outside its range is clamped. `play` also fails `error.UnknownClip` for a clip id the
  mixer does not have. Values computed from tunables can hit these: check them, or handle the error. Never
  `catch unreachable`.
- Pause game audio on `.background`. The `engine.audio` plugin does it for the engine App (and resumes on `.foreground`,
  only what it paused: a game that pauses the mixer itself keeps control); a `host.app.Callbacks` game pauses itself.
  `Mixer.isRunning()` says whether the game wants the device running.
- With the engine App, open the mixer through the `engine.audio` plugin ([game-loop.md](game-loop.md)).

## Purchases (`docs/store.md`)

- `gabkit.store.Coordinator` is the IAP order coordinator with no I/O: feed it store results and server verdicts, drain
  host commands, validation requests and events. The client never grants an entitlement itself.
- Persist its `save()` blobs when `takeDirty()` says so. `gabkit.store.fake` runs a fake store and server in dev builds.
- The platform side is `host.store`.

## Accounts (`docs/auth.md`)

- `gabkit.auth.Session` is the auth protocol core with no I/O: request descriptors out, responses in, single-flight
  refresh, PKCE browser flow, guest and platform sign-in.
- Credentials go to the platform keystore (`host.credentials`) as opaque bytes. PKCE entropy comes from the host CSPRNG,
  never `gabkit.Rng`.

## Ads (`docs/ads.md`)

`host.ads` has the Android MAX glue; iOS is still to port.

## Analytics and Crashlytics (`docs/analytics.md`, `docs/host.md` "Firebase")

- Declare events once: `gk_analytics.Catalog(.{ .level_end = struct { level: u32, result: Result } })`. Firebase's
  limits, reserved names and a short personal-data deny list are compile errors. `logDynamic` is for data-driven names.
- `var an: host.analytics.Analytics(Events)` (it must not move), `an.init(.{})`, `an.log(.level_end, .{ ... })`.
  Engine games `app.add(engine.analytics)` (pump once a frame and on `.background`); others call `an.pump(now_ms)` once
  a frame. Game thread only; nothing allocates.
- Sinks: Firebase on Android with `Glue.firebase`, a `log` sink plus `gk-ctl query analytics` on desktop debug or
  agent-control builds, none elsewhere. A game can add its own sink.
- Android: `.maven.glue.firebase = .{ .google_services = <path build option>, .channel = .dev/.beta/.release }`. Never
  commit a real `google-services.json`; the build copies it only into the generated Gradle project. Rerun the lock
  update step after turning it on.
- Consent first by default: Analytics is off until the game calls `host.firebase.grantConsent(answer)` (analytics storage
  and collection together, so a "no" sends nothing; never turn collection on after a refusal); Crashlytics is on. Offer
  an off switch (`grantConsent(false)`).
- `ad_impression`, `gk_purchase_*` and the `gk_channel` user property are GabKit's: the catalog and `logDynamic` refuse
  them. A game has 24 user property names.
- Never send a `purchase` event (Firebase collects Play purchases; it would count twice): use
  `host.analytics.store.funnel(&an, event)`. MAX revenue goes to `ad_impression` by itself (`forward_ad_revenue`).
- `host.firebase.recordError(name, msg)` for counted non-fatals (one per name a minute), `setScene` for the `gk_scene`
  key (also the freeze report's scene). `host.firebase.offer_crash_share` says whether to offer the crash report share sheet: true on dev and beta,
  false on release, null without the glue (the game decides; the owner rule is dev and beta builds only).
- The freeze watchdog (`docs/host.md` "Freeze watchdog") is on by default (`Config.watchdog`: 5 s, 3 reports a session):
  it reports a game thread that runs no frame (`GkFreeze` in Crashlytics, with frames to `llvm-symbolizer`). Never block
  the game thread for seconds; before a known long synchronous load call `host.watchdog.allowStall(ms)`. Check it with
  `gk-ctl call gk.freeze seconds=8` or `host.firebase.testFreeze(8)` (dev and beta).
- Upload native symbols per release build (`addAndroidApp(...).upload_symbols`, network); archive `<symbols_dir>` too.
- App Distribution: `host.addAppDistribution(b, dep, .{ .source = .{ .app = app }, .groups = &.{"qa"} })` uploads the mapping and
  symbols (`.app` route: the same Gradle run as the APK) then the APK. Credentials only from the environment
  (`GOOGLE_APPLICATION_CREDENTIALS`); the step refuses without them and never takes them as arguments.
  `GABKIT_FIREBASE_DRY_RUN=1` prints the plan. A `profile = .dev` app needs `allow_dev_profile = true`. `docs/host.md` "Distribution".

## Power, thermal and frame cap (`docs/host.md` "Device power and thermal")

- `host.power.status()` gives `.thermal` (`.unknown` on desktop), `.headroom`, `.battery_pct`, `.battery` and `.age_ms`
  from a sampler thread; one atomic load, any thread. Read it in `frame` or `draw`, never `tick`, never into the World.
- Mobile frames are capped at 60 by default (`Config.frame_cap_hz = null`); `0` opts out, `host.power.setFrameCap(hz)`
  changes it live. `app.add(engine.thermal)` caps to 30 at `.severe` thermal status and restores at `.light`.
- `gk-ctl get power`; profiler plots `power.thermal`, `power.headroom`, `power.battery_pct` (-1 unknown).

## Haptics (`docs/host.md` "Haptics")

- `host.haptics.play(id)`: 1 tick, 2 click, 3 heavy_click, 4 double_click; `define(16..255, .{ .effect = ... })` or `.{ .one_shot = .{ .ms, .amplitude } }`
  for your own (table of 32); `oneShot(ms, amplitude)`; `setEnabled(false)` for a settings toggle; `stats()`. No platform call on the frame
  thread; rate limit `Config.haptics.min_interval_ms` (40), `max_ms` 1000. A UI feel's haptic ids play from your `Controls.poll` loop: `if (e.kind == .cue) host.haptics.play(e.haptic);`.
- Android: set `Identity.vibrate = true` in the APK options or haptics do nothing (one log line, `stats().device == .permission_denied`).
  Background cancels and drops plays; a replay plays nothing. iOS: real Taptic feedback (`stats().device` reads `.ready`, every play counts as performed); share and the keyboard inset are real on iOS too. Desktop: counted no-ops. Play from `event`, `frame` or a cue, never
  as a World effect. `gk-ctl get haptics`.
