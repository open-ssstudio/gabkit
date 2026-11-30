# Services: localization, saves, audio, purchases, accounts

Read this when you add strings or a language, write or migrate save files, play sound, or touch purchases, ads or
sign-in.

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
- Save on lifecycle `.background` events before returning (the OS may stop the app right after).
- The sim never receives an `Io`: the client snapshots state and hands bytes to the save code.
- World state saves as a snapshot image (`gabkit.world.snapshot`, [world.md](world.md)) with migration by field name.
  Restore a save with `restoreWith` and a `max_container_bytes` budget near the game's real need.

## Audio (`docs/host.md` "Audio")

- `host.audio.Mixer.init(gpa, options)` sizes clip, voice, bus and stream pools once. Load clips at init
  (`loadWav`, `loadOgg`), then `play(clip, .{ ... })` returns an optional voice handle; `setVoice` changes volume,
  pitch and pan; `setBusDb` sets a bus.
- `play` and `setVoice` fail with `error.InvalidVoice` when a volume, pitch or pan is NaN or infinite, or the pitch is
  <= 0; a finite volume or pan outside its range is clamped. `play` also fails `error.UnknownClip` for a clip id the
  mixer does not have. Values computed from tunables can hit these: check them, or handle the error. Never
  `catch unreachable`.
- Pause game audio on `.background`.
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
