//! gk_clock: the calendar clock. Day numbers, a trusted "now" and a guard against a clock set back, for daily resets and
//! offline progress. The wall clock never enters logic by itself: the host reads it and hands it in as a `Sample` (the
//! engine host raises it as `Event.clock`, so a replay records and replays it). Docs: docs/clock.md.

/// The calendar clock and its types. The names below are the same types, re-exported for short paths.
pub const calendar = @import("calendar.zig");
pub const Calendar = calendar.Calendar;
pub const Sample = calendar.Sample;
pub const Observation = calendar.Observation;
pub const Verdict = calendar.Verdict;
pub const Options = calendar.Options;

/// Day arithmetic on unix seconds: day numbers, weekdays, weeks and calendar dates. Pure functions with no clock.
pub const date = @import("date.zig");
pub const Civil = date.Civil;
pub const Weekday = date.Weekday;
pub const dayOf = date.dayOf;
pub const secondsUntilNextDay = date.secondsUntilNextDay;
pub const weekday = date.weekday;
pub const weekOf = date.weekOf;
pub const civil = date.civil;

test {
    @import("std").testing.refAllDecls(@This());
}
