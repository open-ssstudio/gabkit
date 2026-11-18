//! Fixed-capacity sample series with avg / p95. Samples beyond the capacity are counted as dropped.
const std = @import("std");

pub const cap = 1 << 16;

pub const Summary = struct { n: usize = 0, avg: f32 = 0, p95: f32 = 0, dropped: usize = 0 };

pub const Series = struct {
    v: [cap]f32 = undefined,
    n: usize = 0,
    dropped: usize = 0,

    pub fn add(self: *Series, x: f32) void {
        if (self.n == cap) {
            self.dropped += 1;
            return;
        }
        self.v[self.n] = x;
        self.n += 1;
    }

    pub fn reset(self: *Series) void {
        self.n = 0;
        self.dropped = 0;
    }

    /// Sorts the series in place; call only when it is about to be reset.
    pub fn summarize(self: *Series) Summary {
        if (self.n == 0) return .{ .dropped = self.dropped };
        const s = self.v[0..self.n];
        var sum: f64 = 0;
        for (s) |x| sum += x;
        std.mem.sort(f32, s, {}, std.sort.asc(f32));
        const idx = @min(s.len - 1, (s.len * 95 + 99) / 100 - 1);
        return .{ .n = s.len, .avg = @floatCast(sum / @as(f64, @floatFromInt(s.len))), .p95 = s[idx], .dropped = self.dropped };
    }
};

pub const Frame = struct {
    upd: Series = .{},
    draw: Series = .{},
    gpu: Series = .{},
    frame: Series = .{},

    pub fn reset(self: *Frame) void {
        self.upd.reset();
        self.draw.reset();
        self.gpu.reset();
        self.frame.reset();
    }
};
