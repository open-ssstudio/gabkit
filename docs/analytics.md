# Analytics: `gk_analytics` and `host.analytics`

Game events for Firebase Analytics on Android, the dev log on desktop, and any sink a game adds. Crash reporting with
Crashlytics, consent and the Android build are in [host.md](host.md) "Firebase (Analytics and Crashlytics)".

| Piece | What |
|---|---|
| `gk_analytics` (`src/analytics/`, pure) | The event catalog with Firebase's limits checked at compile time, the fixed record queue, the batch format |
| `host.analytics` (`host/src/analytics.zig`) | `Analytics(C)`: log, user id and properties, `pump`, sinks, the store funnel, the agent query |
| `engine.analytics` | Engine plugin: pumps once a frame and on `background` and keeps the Crashlytics keys current |
| `host.firebase` (`host/src/firebase.zig`) | Consent, collection, Crashlytics keys and non-fatals; no-ops without the Android glue |

## Catalog

A game declares its events once. Each event is a name and a param struct:

```zig
const gk_analytics = @import("gk_analytics");
const Result = enum { win, lose, quit };
const Events = gk_analytics.Catalog(.{
    .level_start = struct { level: u32 },
    .level_end = struct { level: u32, result: Result, seconds: f32, boosted: bool = false },
    .shop_open = struct { source: []const u8, offer: ?[]const u8 = null },
});
```

Param types: an integer that fits in `i64` (`u63` at most), a float up to `f64`, `bool` (sent as 0 or 1), an exhaustive
enum (sent as its tag name), `[]const u8` (cut to 100 characters) and an optional of one of these (left out when
null). Each of these is a compile error that names the rule:

- a name that is empty, over 40 characters (24 for a user property), does not start with a letter, or holds anything
  but letters, digits and `_`;
- a reserved prefix (`firebase_`, `google_`, `ga_`) or a reserved event or user property name (`error`,
  `first_open`, `in_app_purchase`, `session_start`, `user_id`, ...);
- one of GabKit's own events (`ad_impression`, `gk_purchase_start`, `gk_purchase_cancel`, `gk_purchase_fail`,
  `gk_purchase_grant`) or its user property `gk_channel`: GabKit logs those itself, and `logDynamic` refuses them too;
- more than 25 params, or more than 500 events counting GabKit's own 5;
- a param named like personal data (`name`, `username`, `address`, or anything containing `email` or `phone`). The
  list is short: it is a nudge, not a guarantee.

A misspelled event or param does not compile, because both are fields.

## Logging

```zig
var an: host.analytics.Analytics(Events) = undefined;   // a global or a long-lived field: it must not move
an.init(.{});                                            // no allocation; the 8 KiB queue is inline
an.log(.level_end, .{ .level = 12, .result = .win, .seconds = 83.5 });
an.setUserId(account_id);                                // gk_auth's opaque id, never an email or a name; null clears
an.setUserProperty("difficulty", "hard");                // cut to 36 characters; null clears; at most 24 names
an.pump(now_ms);                                         // once a frame (engine games: engine.analytics does it)
an.deinit();                                             // pumps what is left
```

- `log` encodes into a fixed byte queue and never allocates. One `pump` hands the whole queue to every sink as one
  batch and empties it. An empty queue costs one branch. The steady frame allocates nothing (GKIT-D101; the engine
  test `host/tests/analytics.zig` checks 500 frames).
- The 8 KiB queue holds about 100 typical events, sized never to fill at a few events a minute. If it does fill, the
  new event is dropped and `stats().dropped` counts it; a debug build logs it once. `AnalyticsSized(C, bytes)` picks
  another size.
- `log`, `logDynamic`, `setUserId`, `setUserProperty` and `pump` run on the game thread only. Debug builds assert it.
- `logDynamic(name, params)` takes a name known only at run time (data-driven content) and checks the same limits,
  returning `error.InvalidName` or `error.TooManyParams`.
- `stats()` returns `logged`, `sent`, `dropped`, `truncated` (texts cut to a limit) and `refused` (a bad dynamic
  name, user id or property).
- One `Analytics` value is active per process (the last `init`). `host.firebase` flushes it before a consent or
  collection change, so records keep their order around the change.

Engine games add the plugin and never call `pump`:

```zig
pub fn plugins(app: *engine.App) !void {
    try app.add(engine.analytics);   // pump in frame, flush and Crashlytics keys on .background
}
```

## Sinks

| Build | Platform sink |
|---|---|
| Android with `Glue.firebase` | `firebase`: one JNI call per non-empty frame, `GkFirebase.send(byte[])` |
| Desktop debug, or any build with agent control | `log`: one `std.log` line per event (scope `gk_analytics`), the last 64 kept for `gk-ctl query analytics` |
| Everything else (release desktop, Android without the glue, iOS) | `none` |

A game adds up to 3 more (`Options.sinks`, 4 in all), for example to send selected events to its own server. A sink
gets the encoded batch on the game thread and must copy what it keeps. `gk_analytics.Reader` walks a batch record by
record; `formatRecord` prints one. `Options.platform_sink = false` keeps only the game's sinks (tests use it with
`host.analytics.Recorder(cap)`).

The agent query `analytics` (registered by `engine.analytics` when the `log` sink is on) answers
`{"platform": "log", "stats": {...}, "recent": [...]}`, so a scripted run can assert that an event fired.

## Batch format

UTF-8. Records are separated by U+001E and fields by U+001F, the glue separators (`host/src/glue_wire.zig`). Texts
have both separators replaced with a space when encoded.

| Record | Fields |
|---|---|
| `e` | event name, then per param: type (`i`, `d` or `s`), name, value |
| `u` | user id; empty clears |
| `p` | user property name, value; empty value clears |
| `c` | consent `analytics_storage`, `ad_storage`, `ad_user_data`, `ad_personalization`: `1`, `0`, or empty for unchanged |
| `k` | collection: analytics, crashlytics: `1`, `0`, or empty for unchanged |

`host.firebase.grantConsent`, `setConsent` and `setCollectionEnabled` send `c` and `k` records straight to the glue;
games never write them into the queue. `grantConsent(answer)` sets `analytics_storage` and Analytics collection to the
same answer, so a refusal sends nothing. Firebase allows 25 user property names; `gk_channel` is GabKit's, so a game
has 24, and `setUserProperty` refuses (and counts in `stats.refused`) a 25th distinct name. Text is cut on a UTF-8
boundary.

## Store funnel

Firebase collects Play purchases by itself once the project is linked to Google Play, and the SDK does not
de-duplicate a manual `purchase` event, so GabKit never sends one. A game that wants the funnel calls
`host.analytics.store.funnel(&an, event)` from its `gk_store` event loop. It logs events with no value:

| `gk_store` event | Analytics event |
|---|---|
| `started` | `gk_purchase_start` (`product`) |
| `cancelled` | `gk_purchase_cancel` (`product`) |
| `failed` | `gk_purchase_fail` (`product`, `error_kind`) |
| `granted` (not `already_granted`) | `gk_purchase_grant` (`product`, `restored`: 1 unless the origin is a purchase) |

These count among GabKit's 5 events (with `ad_impression`, which the Java glue logs).

## Vendor kills and ANRs

A frozen game thread is not an ANR. SDL runs the game on its own thread and Android's ANR watch looks at the UI thread, so a game that stops
drawing gets no ANR dialog and no `REASON_ANR` exit from the system (`host.watchdog` is what notices it, docs/host.md "Freeze watchdog"). Checked on a
Xiaomi with a Mali-G57 (HyperOS, Android 16, 2026-12-06, GKIT-76): `live.set freeze=40` in `dev.gabkit.devrun` stopped the game thread for 40 s with no
touch. The watchdog reported the freeze after 5 s, the system showed no dialog, killed nothing, wrote no `am_anr` event and no `ApplicationExitInfo`, and the app
went on at frame 836 when the freeze ended. What was not checked: repeated taps during the freeze (the phone refuses injected input and nobody was at it), which is
what the first report had (the app killed, no dialog, no Crashlytics ANR event). A vendor may end a stuck app by its own rule, and then the reason the app
reads on the next launch is whatever the system recorded (`signaled`, `other`, `freezer` or `user_requested`, rarely `anr`). So read it, do not expect `anr`.

What the next launch can read:

| Where | What |
|---|---|
| Firebase glue (`Glue.firebase` with Crashlytics) | A non-fatal `GkExit: reason status=N importance=N description=... during_freeze=true or false` for ANR, SIGNALED, OTHER, FREEZER and EXCESSIVE_RESOURCE_USAGE when the app was visible or a reported freeze had not ended. Every other exit is a Crashlytics log line (docs/host.md "Freeze watchdog" and "Firebase") |
| Any Android build, no glue (`host.exit_info`, `Config.exit_info`, on by default) | At start the host reads the newest `ApplicationExitInfo` of the main process (`getProcessName` equals the package) that the system recorded after the one it reported last time, with raw JNI (`getHistoricalProcessExitReasons`, API 30; older devices are skipped by `android_get_device_api_level`). It logs one line (`GabKit last exit: reason status importance at description`) and keeps it. The timestamp of the last one reported is kept in `gk_exit_seen` in the app's internal storage, so a launch reports an exit once. `host.exit_info.last()` returns it and `gk-ctl get exit` shows it. A game with its own analytics can send those fields; there is nothing to upload by default |

Both read the reason, status, importance, time and the system's one-line description. Neither reads the ANR trace (`getTraceInputStream`), which can hold
more than GabKit should keep. The device check, on `dev.gabkit.devrun` (it has no Firebase): after an install `get exit` says `package_updated`, after
`adb shell am force-stop` it says `user_requested` with `[FORCE STOP]` in the description, and after `adb shell am crash` during a freeze it says `crash`. A second launch with no new exit says `null`.

## Ad revenue

With the ads glue, every paid MAX impression arrives as `ads.Event.revenue` (format, network, ad unit, placement,
revenue in USD, precision) for the game's own use. With `Glue.firebase.forward_ad_revenue` (the default) the Java glue
also logs Firebase's `ad_impression` (`ad_platform = "appLovin"`, `ad_source`, `ad_format`, `ad_unit_name`, `value`,
`currency = "USD"`); an impression whose revenue is -1 (MAX's "unknown") is not forwarded. Link AdMob to the Firebase
project or forward from MAX, never both: AdMob impressions mediated through MAX would count twice.
