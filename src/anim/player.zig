const std = @import("std");
const format = @import("set.zig");
const SpriteSet = format.SpriteSet;

pub const EventSink = struct {
    buffer: []format.Event,
    len: usize = 0,
    /// Saturates at maxInt(u64).
    overflow: u64 = 0,

    fn push(sink: *EventSink, events: []const format.Event) void {
        const count = @min(events.len, sink.buffer.len - sink.len);
        @memcpy(sink.buffer[sink.len..][0..count], events[0..count]);
        sink.len += count;
        sink.overflow +|= events.len - count;
    }

    pub fn items(sink: EventSink) []const format.Event {
        return sink.buffer[0..sink.len];
    }
};

/// Presentation only. The simulation decides. Animation describes.
pub const Player = struct {
    elapsed_ms: u32 = 0,
    speed_q16: u32 = 1 << 16,
    clip_id: u16 = 0,
    frame_index: u16 = 0,
    fraction: u16 = 0,
    flags: packed struct(u8) {
        active: bool = false,
        pending_entry: bool = false,
        done: bool = false,
        reverse: bool = false,
        reserved: u4 = 0,
    } = .{},

    pub const Options = struct { restart: bool = false, speed: f32 = 1 };

    /// Starts a raw clip id. Prefer the generated set module's typed play function.
    /// Replaying the active id updates speed in place unless restart is requested.
    pub fn play(player: *Player, id: u16, options: Options) error{InvalidSpeed}!void {
        if (!std.math.isFinite(options.speed) or options.speed < 0 or options.speed >= 65536)
            return error.InvalidSpeed;
        const speed: u32 = @intFromFloat(@as(f64, options.speed) * 65536);
        if (!player.flags.active or player.clip_id != id or options.restart) {
            player.* = .{ .clip_id = id, .flags = .{ .active = true, .pending_entry = true } };
        }
        player.speed_q16 = speed;
    }

    pub fn step(player: *Player, set: SpriteSet, dt_ms: u32, sink: *EventSink) void {
        if (!player.flags.active or player.flags.done or player.clip_id >= set.clips.len) return;
        const clip = set.clips[player.clip_id];
        if (player.frame_index >= clip.frame_count) return;
        const frames = set.frames[clip.first_frame..][0..clip.frame_count];
        const mode: format.Loop = @fromBackingInt(@intCast(clip.loop_mode));
        if (player.flags.pending_entry) {
            player.flags.pending_entry = false;
            emit(set, frames[0], sink);
        }
        const scaled = @as(u64, dt_ms) * player.speed_q16 + player.fraction;
        var remaining = scaled >> 16;
        player.fraction = @truncate(scaled);
        while (remaining != 0) {
            if (mode != .once and player.frame_index == 0 and player.elapsed_ms == 0 and
                (clip.cycle_events == 0 or sink.len == sink.buffer.len))
            {
                const cycle_ms = if (mode == .ping_pong and frames.len > 2)
                    @as(u64, clip.total_ms) * 2 - frames[0].duration_ms - frames[frames.len - 1].duration_ms
                else
                    clip.total_ms;
                sink.overflow +|= (remaining / cycle_ms) * clip.cycle_events;
                remaining %= cycle_ms;
                if (remaining == 0) break;
            }
            const until_entry = frames[player.frame_index].duration_ms - player.elapsed_ms;
            if (remaining < until_entry) {
                player.elapsed_ms += @intCast(remaining);
                break;
            }
            remaining -= until_entry;
            player.elapsed_ms = 0;
            if (player.flags.reverse) {
                player.frame_index -= 1;
                if (player.frame_index == 0) player.flags.reverse = false;
            } else if (player.frame_index + 1 < frames.len) {
                player.frame_index += 1;
            } else switch (mode) {
                .once => {
                    player.flags.done = true;
                    break;
                },
                .loop => player.frame_index = 0,
                .ping_pong => {
                    if (frames.len > 1) player.frame_index -= 1;
                    player.flags.reverse = player.frame_index != 0;
                },
            }
            emit(set, frames[player.frame_index], sink);
        }
    }

    fn emit(set: SpriteSet, entry: format.Frame, sink: *EventSink) void {
        sink.push(set.events[entry.first_event..][0..entry.event_count]);
    }

    /// Returns null before play or if the clip or current frame is outside the supplied set.
    /// Keep using the same set for a playback, or restart when switching sets.
    pub fn frame(player: Player, set: SpriteSet) ?u16 {
        if (!player.flags.active or player.clip_id >= set.clips.len) return null;
        const clip = set.clips[player.clip_id];
        if (player.frame_index >= clip.frame_count) return null;
        return set.frames[clip.first_frame + player.frame_index].region;
    }

    pub fn finished(player: Player) bool {
        return player.flags.done;
    }
};

comptime {
    if (@sizeOf(Player) > 16) @compileError("Player exceeds its per-entity size budget");
}
