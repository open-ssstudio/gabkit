# Calendar clock (`gk_clock`)

A trusted "now", the local day and a guard against a clock set back, for daily resets and offline rewards. GabKit's frame
clock (`ctx.time`, ticks) counts game time only. A calendar needs the device's clocks, and logic must never read them
(`architecture.md` section 4). So the host reads them and hands them in as an event, and a replay records and replays that
event like a tap.

| Part | Where |
|---|---|
| `Calendar`, `Sample`, `Verdict`, day math (`dayOf`, `weekday`, `weekOf`, `civil`) | `src/clock/` (`gk_clock`, `gabkit.clock`), pure, std only |
| `Event.clock` and `Config.clock` | `host/src/app.zig`, the host reads the clocks with `host.device_clock` |

## Use

```zig
const gk = @import("gabkit");

pub const config: engine.Config = .{ .title = "idle", .clock = .{} }; // opt in

pub const World = struct {
    cal: gk.clock.Calendar = .{},      // plain data: it saves and replays with the World
    last_daily: i64 = -1,
    // ...
};

pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void {
    switch (ev) {
        .clock => |sample| {
            const seen = world.cal.observe(sample, .{});
            world.offline_s += @min(seen.elapsed_s, max_offline_s); // trusted seconds since the last sample
            if (seen.verdict == .set_back) world.flagged = true;     // a game decides what to do about it
            if (world.cal.day() != world.last_daily) { world.last_daily = world.cal.day(); /* new day */ }
        },
        else => {},
    }
}
```

`Config.clock` makes the host raise `Event.clock` at the first frame, at every return to the foreground and every
`period_s` (60 by default). Until the first event the calendar is empty (`cal.seen == false`): a game shows no daily
state yet. The calendar adds no per-frame work and allocates nothing.

A driven run (`--gk-script`, `--gk-record`, `--gk-seed`, a fixed step) gets no device reading. It gets
`ClockConfig.driven` once at the start (2025-01-01 00:00 UTC by default), so a script and a replay repeat on any date.
A test can raise any sample itself (`loop.eventOnce(.{ .clock = ... })`, or `observe` directly on a `Calendar`).

## What the calendar does

`observe` compares each sample with the one before:

| Case | Verdict | `elapsed_s` (what an offline reward counts) | Trusted `now` |
|---|---|---|---|
| First sample | `first` | 0 | the wall clock |
| Same boot, wall clock agrees with the boot clock within `tolerance_s` (120) | `ok` | the wall clock's advance | follows the wall clock |
| Same boot, wall clock behind the boot clock | `set_back` | the boot clock's advance | advances by real time only |
| Same boot, wall clock ahead of the boot clock | `set_forward` | the boot clock's advance | advances by real time only |
| New boot or no boot clock, wall clock forward | `ok` | the wall clock's advance | follows the wall clock |
| New boot or no boot clock, wall clock back more than the tolerance | `set_back` | 0 | holds |

`now` never moves back, so `cal.day()` never repeats a day. After a `set_back` or `set_forward` the difference stays: the
calendar keeps counting real seconds from where trusted time was, and the wall clock is only compared with itself from then
on. Setting the clock back to the true time later is one more `set_back` and costs nothing.

What it cannot do, and says so: across a reboot nothing can be compared, so a player who sets the clock forward and
reboots gets the time. A game caps offline progress for that reason (`@min(elapsed_s, cap)`). A platform with no boot clock
(Windows, and Apple platforms until a boot id is read there) sees a clock set back but not one set forward. A server time
closes both: set `Sample.server_s` (the host leaves it empty) from the game's own time call, and `now` takes it.

Two days a game can use: `cal.day()` is trusted and strict (a clock set back locks a daily until real time catches up);
`cal.wallDay()` is what the device shows, for a forgiving game that resets a stored day that is ahead of it when the verdict
says `set_back`. `secondsUntilNextDay()` feeds a countdown. `date.weekOf(day, .monday)` and `date.civil(day)` give week and
month resets.

## Host

`host.device_clock.read()` returns the wall clock (`SDL_GetCurrentTime`), the zone offset (`SDL_TimeToDateTime`, local),
and on Linux and Android `CLOCK_BOOTTIME` (the clock under Java's `SystemClock.elapsedRealtime`, which counts deep sleep) with
a hash of `/proc/sys/kernel/random/boot_id`. Apple platforms report no boot clock yet. The boot id is what keeps two boots
from being compared: without it a reboot that ran longer than the previous boot would look like a clock set forward.

## Prior art taken

- Android's `SystemClock` documentation: the wall clock "can be set by the user or the phone network", `uptimeMillis` stops in
  deep sleep, `elapsedRealtime` counts it and is monotonic. So the boot clock is `elapsedRealtime`, never uptime.
- Idle and mobile games' usual guard: remember the last wall time and the monotonic time at save, and on the next launch
  compare how far each moved. A player who sets the clock back or forward shows as a difference. The monotonic clock restarts
  at a reboot, so the check works within one boot only. Taken, with a boot id so a reboot is recognised instead of guessed.
- A server time, when the game is online, decides (Android also exposes a network time, `SystemClock.currentNetworkTimeClock`,
  which the user cannot set; it is a hint and not secure). Taken as `Sample.server_s`.
- Clamping, not punishing: a clock set back clamps elapsed time to 0 and holds the day, rather than wiping progress. Taken as
  the `set_back` row.
