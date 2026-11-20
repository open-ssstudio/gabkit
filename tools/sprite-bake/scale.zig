const std = @import("std");

pub const Scale = struct {
    num: u32 = 1,
    den: u32 = 1,

    pub const diagnostic = "scale must be greater than 0 and at most 1 (decimal or N/D with a reduced denominator up to 4294967295)";
    const Error = error{InvalidScale};
    const max_decimal_den = 4096;

    pub fn parse(text: []const u8) Error!Scale {
        if (std.mem.indexOfScalar(u8, text, '/')) |slash| {
            const num = std.fmt.parseInt(u64, text[0..slash], 10) catch return error.InvalidScale;
            const den = std.fmt.parseInt(u64, text[slash + 1 ..], 10) catch return error.InvalidScale;
            if (num == 0 or num > den) return error.InvalidScale;
            const gcd = std.math.gcd(num, den);
            const reduced_den = std.math.cast(u32, den / gcd) orelse return error.InvalidScale;
            return .{ .num = @intCast(num / gcd), .den = reduced_den };
        }
        return fromDecimal(std.fmt.parseFloat(f64, text) catch return error.InvalidScale);
    }

    pub fn fromDecimal(value: f64) Error!Scale {
        if (!(value > 0 and value <= 1)) return error.InvalidScale;
        if (value <= 1.0 / @as(f64, max_decimal_den)) return .{ .num = 1, .den = max_decimal_den };

        // At this magnitude binary64 fits exactly in 64 fractional bits.
        // Compare absolute errors by cross multiplication, breaking ties by
        // smaller denominator and then smaller numerator.
        const unit: u128 = 1 << 64;
        const target: u128 = @intFromFloat(value * @as(f64, @floatFromInt(unit)));
        var best: Scale = .{};
        var best_error = unit - target;
        for (2..max_decimal_den + 1) |den| {
            const scaled = target * den;
            const num = @max(1, (scaled + unit / 2 - 1) / unit);
            const err = @abs(@as(i128, @intCast(num * unit)) - @as(i128, @intCast(scaled)));
            if (err * best.den < best_error * den) {
                best = .{ .num = @intCast(num), .den = @intCast(den) };
                best_error = err;
            }
        }
        return best;
    }
};
