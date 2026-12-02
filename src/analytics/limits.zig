//! Firebase Analytics limits and the name rules (`docs/analytics.md` "Limits"). The catalog checks them at compile time;
//! `logDynamic` and the user property and user id calls check them at run time.
const std = @import("std");

/// Event and param names: 1 to 40 characters.
pub const max_name = 40;
/// Params per event.
pub const max_params = 25;
/// A text param value, in UTF-16 code units (Firebase counts Java characters). Longer values are cut.
pub const max_text = 100;
/// Distinct event names per app user.
pub const max_events = 500;
/// Event names GabKit logs itself: the four store funnel events and `ad_impression`. A catalog shares the 500.
pub const gabkit_events = 5;
/// User property names and values; properties per app.
pub const max_property_name = 24;
pub const max_property_value = 36;
pub const max_properties = 25;
/// User id, in characters.
pub const max_user_id = 256;

pub const reserved_prefixes = [_][]const u8{ "firebase_", "google_", "ga_" };

/// `FirebaseAnalytics.Event`'s reserved names: the SDK drops an event logged under one of them.
pub const reserved_events = [_][]const u8{
    "ad_activeview",                  "ad_click",                       "ad_exposure",
    "ad_query",                       "ad_reward",                      "adunit_exposure",
    "app_background",                 "app_clear_data",                 "app_exception",
    "app_remove",                     "app_store_refund",               "app_store_subscription_cancel",
    "app_store_subscription_convert", "app_store_subscription_renew",   "app_update",
    "app_upgrade",                    "dynamic_link_app_open",          "dynamic_link_app_update",
    "dynamic_link_first_open",        "error",                          "firebase_campaign",
    "first_open",                     "first_visit",                    "in_app_purchase",
    "notification_dismiss",           "notification_foreground",        "notification_open",
    "notification_receive",           "os_update",                      "session_start",
    "session_start_with_rollout",     "user_engagement",
};

/// Firebase's reserved user property names.
pub const reserved_properties = [_][]const u8{
    "first_open_after_install",
    "first_open_time",
    "first_visit_time",
    "google_allow_ad_personalization_signals",
    "last_deep_link_referrer",
    "user_id",
};

/// Param names that suggest personal data. A nudge, not a guarantee: the catalog and `logDynamic` refuse them.
pub const pii_names = [_][]const u8{ "name", "first_name", "last_name", "full_name", "user_name", "username", "address" };
/// Param names containing one of these are refused too.
pub const pii_parts = [_][]const u8{ "email", "phone" };

pub const Kind = enum { event, param, user_property };

/// Why `name` breaks a rule for `kind`, or null when it is valid. The text completes "`name` is ...".
pub fn problem(name: []const u8, kind: Kind) ?[]const u8 {
    const max: usize = if (kind == .user_property) max_property_name else max_name;
    if (name.len == 0) return "empty";
    if (name.len > max) return switch (kind) {
        .user_property => "longer than 24 characters",
        else => "longer than 40 characters",
    };
    if (!std.ascii.isAlphabetic(name[0])) return "not starting with a letter";
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return "not only letters, digits and underscores";
    for (reserved_prefixes) |p| if (std.mem.startsWith(u8, name, p)) return "under a reserved prefix (firebase_, google_, ga_)";
    switch (kind) {
        .event => for (reserved_events) |r| if (std.mem.eql(u8, name, r)) return "a reserved Firebase event name",
        .user_property => for (reserved_properties) |r| if (std.mem.eql(u8, name, r)) return "a reserved Firebase user property",
        .param => {
            for (pii_names) |r| if (std.mem.eql(u8, name, r)) return "a personal-data name (the PII deny list)";
            for (pii_parts) |r| if (std.mem.indexOf(u8, name, r) != null) return "a personal-data name (the PII deny list)";
        },
    }
    return null;
}

pub fn checkName(name: []const u8, kind: Kind) error{InvalidName}!void {
    if (problem(name, kind) != null) return error.InvalidName;
}

/// The longest prefix of `s` that ends on a UTF-8 boundary and is at most `max` UTF-16 code units. A malformed byte
/// counts as one unit (Java decodes it to U+FFFD).
pub fn cut(s: []const u8, max: usize) []const u8 {
    var i: usize = 0;
    var units: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const len: usize = if (i + n <= s.len) n else 1;
        const u: usize = if (len == 4) 2 else 1;
        if (units + u > max) break;
        units += u;
        i += len;
    }
    return s[0..i];
}

const testing = std.testing;

fn rep(comptime c: u8, comptime n: usize) *const [n]u8 {
    const a: [n]u8 = @splat(c);
    return &a;
}

test "names at the limits" {
    const forty = comptime rep('a', 40);
    try testing.expectEqual(null, problem(forty, .event));
    try testing.expectEqualStrings("longer than 40 characters", problem(forty ++ "b", .event).?);
    try testing.expectEqual(null, problem(comptime rep('a', 24), .user_property));
    try testing.expectEqualStrings("longer than 24 characters", problem(comptime rep('a', 25), .user_property).?);
    try testing.expectError(error.InvalidName, checkName("", .event));
    try testing.expectError(error.InvalidName, checkName("1st", .event));
    try testing.expectError(error.InvalidName, checkName("level-end", .event));
    try testing.expectError(error.InvalidName, checkName("firebase_x", .event));
    try testing.expectError(error.InvalidName, checkName("google_x", .param));
    try testing.expectError(error.InvalidName, checkName("ga_x", .user_property));
    try testing.expectError(error.InvalidName, checkName("session_start", .event));
    try testing.expectError(error.InvalidName, checkName("user_id", .user_property));
    try testing.expectError(error.InvalidName, checkName("email", .param));
    try testing.expectError(error.InvalidName, checkName("player_email", .param));
    try testing.expectError(error.InvalidName, checkName("name", .param));
    try checkName("ad_impression", .event);
    try checkName("item_name", .param);
    try checkName("level_end", .event);
}

test "cut keeps UTF-8 whole and counts UTF-16 units" {
    try testing.expectEqualStrings("abc", cut("abcdef", 3));
    try testing.expectEqualStrings("ab", cut("ab\xc3\xa9", 2));
    try testing.expectEqualStrings("ab\xc3\xa9", cut("ab\xc3\xa9x", 3));
    // U+1F600 is two UTF-16 units: it does not fit in one.
    try testing.expectEqualStrings("a", cut("a\xf0\x9f\x98\x80", 2));
    try testing.expectEqualStrings("a\xf0\x9f\x98\x80", cut("a\xf0\x9f\x98\x80", 3));
    // A truncated sequence at the end counts its lead byte as one unit.
    try testing.expectEqualStrings("a\xe2", cut("a\xe2", 5));
}
