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
            if (world.cal.day() > world.last_daily) { world.last_daily = world.cal.day(); /* new day */ }
        },
        else => {},
    }
}
```

`Config.clock` makes the host raise `Event.clock` at the first frame, at every return to the foreground and every
`period_s` (60 by default). Until the first event the calendar is empty (`cal.seen == false`): a game shows no daily
state yet. The calendar adds no per-frame work and allocates nothing.

A driven run (`Context.driven`: `--gk-script`, `--gk-record` or `--gk-seed`, and also any fixed step, so `--gk-capture` and
`--gk-fixed-step` runs do not depend on the date) gets no device reading. It gets `ClockConfig.driven` once at the start (2025-01-01 00:00 UTC by default), and nothing at a later foreground,
so a script and a replay repeat on any date. Only the clock treats a fixed step as driven: `engine.settings`, `engine.saves` and the seed rule use `Context.driven` alone.
A test can raise any sample itself (`loop.eventOnce(.{ .clock = ... })`, or `observe` directly on a `Calendar`).

## What the calendar does

`observe` compares each sample with the one before:

| Case | Verdict | `elapsed_s` (what an offline reward counts) | Trusted `now` |
|---|---|---|---|
| First sample | `first` | 0 | the wall clock (or the server time) |
| Same boot, wall clock agrees with the boot clock within `tolerance_s` (120) | `ok` | the boot clock's advance | advances by it |
| Same boot, wall clock behind the boot clock | `set_back` | the boot clock's advance | advances by real time only |
| Same boot, wall clock ahead of the boot clock | `set_forward` | the boot clock's advance | advances by real time only |
| New boot or no boot clock, wall clock not more than the tolerance below the highest wall clock seen (`wall_high`) | `ok` | how far the wall clock rose above `wall_high`, if it did | advances by it |
| New boot or no boot clock, wall clock more than the tolerance below `wall_high` | `set_back` | 0 | holds |

`now` is not the wall time. It is the first sample's time plus every second paid since, until a server sample sets it (and that
sample pays the gap once, when `now` was behind). `now` and `cal.day()` never move back, except to meet a server sample: it
sets `now`, and it sets `day()` to the server's day, so a day that a wrong wall clock pushed ahead comes back. Test a new day
with `cal.day() > stored_day` (or `Observation.new_day`), never `!=`, so a stored day that is ahead waits for the real one.
Otherwise `day()` holds the highest trusted day: a clock set back or a trip west does not lower it. After a `set_back` or
`set_forward` inside a boot the difference stays: the calendar keeps counting real seconds, and the wall clock is compared only
with itself from then on.

Without a boot clock only the wall clock rising above `wall_high` pays. The server never changes `wall_high`, so setting the
clock forward, back and forward again pays once, however often the player goes online in between, and a device clock that is
steadily slow is not behind its own past (the check never compares it with the server). `set_back` is reported at every sample
until the wall clock catches up with `wall_high`, and nothing is paid meanwhile.

What it cannot do, and says so: across a reboot nothing can be compared, so a player who sets the clock forward and
reboots gets the time. A game caps offline progress for that reason (`@min(elapsed_s, cap)`). A platform with no boot clock
(Windows, and Apple platforms until a boot id is read there) sees a clock set back but not one set forward. A server time
closes both: set `Sample.server_s` (the host leaves it empty) from the game's own time call, and `now` takes it. One honest loss
remains: if the network corrects the wall clock back by more than the tolerance and the device then reboots, the next samples are
`set_back` and pay nothing until the wall clock climbs back past its old high, which costs that player the size of the correction.

Two days a game can use: `cal.day()` is trusted and strict (a clock set back locks a daily until real time catches up);
`cal.wallDay()` is what the device shows, for a forgiving game that resets a stored day that is ahead of it when the verdict
says `set_back`. `secondsUntilNextDay()` feeds a countdown. `date.weekOf(day, .monday)` and `date.civil(day)` give week and
month resets.

## Host

`host.device_clock.read()` returns the wall clock (`SDL_GetCurrentTime`), the zone offset (`SDL_TimeToDateTime`, local),
and on Linux and Android `CLOCK_BOOTTIME` (the clock under Java's `SystemClock.elapsedRealtime`, which counts deep sleep) with
a hash of `/proc/sys/kernel/random/boot_id`. Apple platforms report no boot clock yet. The boot id is what keeps two boots
from being compared: without it a reboot that ran longer than the previous boot would look like a clock set forward.

## Not checked on a device yet

Reading `/proc/sys/kernel/random/boot_id` from an Android app is not verified here (an SELinux policy may refuse it on some
phones). When it cannot be read the boot id is 0 and the calendar uses its no-boot-clock rules, which stay safe but cannot see a
clock set forward. Stage 6 checks it on the phone: `gk-ctl` or a log line that prints the sample on a device.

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
