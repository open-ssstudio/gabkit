// A game that never mentions notifications: nothing exports the opt-in symbol, and the link must still succeed.
extern fn gk_ios_notifications_opted_in() c_int;

pub fn main() u8 {
    return @intCast(gk_ios_notifications_opted_in());
}
