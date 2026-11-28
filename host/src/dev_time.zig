//! Shared clock controls for the dev panel and the live socket.
pub const Time = struct {
    pub const min_speed = 0.1;
    pub const max_speed = 8.0;

    paused: bool = false,
    step_left: u32 = 0,
    stepped_ticks: u32 = 0,
    interrupted_at: ?u32 = null,
    speed: f32 = 1,
    budget: f32 = 0,
    last_real: u64,
    virt: u64,

    pub fn init(now: u64) Time {
        return .{ .last_real = now, .virt = now };
    }

    pub fn setSpeed(t: *Time, speed: f32) void {
        t.speed = speed;
        t.budget = 0;
    }

    pub fn setPaused(t: *Time, paused: bool) void {
        t.paused = paused;
        if (!paused) t.step_left = 0;
    }

    pub fn interruptStep(t: *Time) void {
        t.interrupted_at = t.stepped_ticks;
        t.step_left = 0;
    }

    /// Continuous virtual time for the ordinary host clock.
    pub fn scaledNow(t: *Time, now: u64) u64 {
        const elapsed = now -| t.last_real;
        t.last_real = now;
        t.virt +%= @intFromFloat(@as(f64, @floatFromInt(elapsed)) * t.speed);
        return t.virt;
    }

    /// Under fixed-step, speed specifies ticks per frame. A paused frame takes at most one requested tick.
    pub fn tickPlan(t: *Time, fixed: bool, planned: u8, max: u8) u8 {
        if (t.paused) {
            if (t.step_left == 0) return 0;
            t.step_left -= 1;
            t.stepped_ticks +%= 1;
            return 1;
        }
        if (!fixed or t.speed == 1) {
            t.budget = 0;
            return planned;
        }
        t.budget += t.speed;
        const whole = @floor(t.budget);
        t.budget -= whole;
        return @intFromFloat(@min(whole, @as(f32, @floatFromInt(max))));
    }
};
