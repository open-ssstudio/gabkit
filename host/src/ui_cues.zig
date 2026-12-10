//! Plays the cues that UI clip keys raise (docs/ui-stack.md "Cue keys"): a key with a haptic id goes to `host.haptics`, a
//! key with a sound id goes to the function the game gives, which maps it to its audio the way it maps a `Feel`'s sound
//! ids. A cue is raised from clip time, so nothing here reads a clock, and only a key reached by playing raises one.
const std = @import("std");
const ui = @import("gk_ui");
const haptics = @import("haptics.zig");

/// A game's mapping from a sound id to a play, for example `audio.cues.Bank.play` of the cue it names.
pub const SoundFn = *const fn (context: ?*anyopaque, id: u32) void;

/// Takes the cues `screen`'s clips raised since the last call and plays them: the haptic ids through `host.haptics.play`
/// and the sound ids through `sound` (null drops them). Call it once per frame after `Screen.step`. Allocation-free.
pub fn play(screen: *ui.Screen, context: ?*anyopaque, sound: ?SoundFn) void {
    playCues(screen.takeClipCues(), context, sound);
}

fn playCues(cues: []const ui.clip.Cue, context: ?*anyopaque, sound: ?SoundFn) void {
    for (cues) |cue| {
        if (cue.haptic != 0) haptics.play(cue.haptic);
        if (cue.sound != 0) if (sound) |f| f(context, cue.sound);
    }
}

test "ui_cues.test a haptic id goes to the haptics path and a sound id to the game's function" {
    const Sink = struct {
        var last: u32 = 0;
        var calls: u32 = 0;
        fn sound(context: ?*anyopaque, id: u32) void {
            std.debug.assert(context == null);
            last = id;
            calls += 1;
        }
    };
    const before = haptics.stats().requested;
    const cues = [_]ui.clip.Cue{ .{ .sound = 7, .haptic = 2 }, .{ .sound = 9, .haptic = 0 }, .{ .sound = 0, .haptic = 0 } };
    playCues(&cues, null, Sink.sound);
    try std.testing.expectEqual(before + 1, haptics.stats().requested);
    try std.testing.expectEqual(@as(u32, 2), Sink.calls);
    try std.testing.expectEqual(@as(u32, 9), Sink.last);
    // No sound function: the sound ids are dropped, the haptic still plays.
    playCues(cues[0..1], null, null);
    try std.testing.expectEqual(before + 2, haptics.stats().requested);
    try std.testing.expectEqual(@as(u32, 2), Sink.calls);
}
