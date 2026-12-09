// A game that uses notifications: the strong export replaces the weak default and the link must still succeed.
extern fn gk_ios_notifications_opted_in() c_int;

const opt_in: c_int = 1;
comptime {
    @export(&opt_in, .{ .name = "gk_ios_notifications_enabled" });
}

pub fn main() u8 {
    return @intCast(gk_ios_notifications_opted_in());
}
