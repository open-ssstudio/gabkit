//! Ads controller tests against the fake MAX: consent ordering, fill, no-fill with exponential backoff, reward,
//! hidden-without-reward, display failure, audio pausing and the glue config string.

const std = @import("std");
const ads = @import("../root.zig").ads;

const testing = std.testing;

const Rig = struct {
    fake: ads.Fake = .{},
    ctl: ads.Controller = undefined,
    paused: bool = false,
    pause_calls: u32 = 0,

    fn hook(context: ?*anyopaque, paused: bool) void {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        self.paused = paused;
        self.pause_calls += 1;
    }

    fn start(self: *Rig) void {
        self.ctl = ads.Controller.create(.{ .fake = &self.fake });
        self.ctl.audio = .{ .context = self, .set_paused = hook };
    }

    fn event(self: *Rig, comptime tag: std.meta.Tag(ads.Event)) !@FieldType(ads.Event, @tagName(tag)) {
        const ev = self.ctl.nextEvent() orelse return error.NoEvent;
        return switch (ev) {
            tag => |p| p,
            else => error.WrongEvent,
        };
    }
};

test "no ad is requested before the consent flow finished" {
    var rig: Rig = .{};
    rig.start();
    rig.ctl.want(.rewarded);
    rig.ctl.want(.interstitial);
    rig.ctl.update(0); // not initialized: nothing may load
    try testing.expectEqual(@as(u32, 0), rig.fake.loads);
    rig.ctl.init(.{});
    try testing.expectEqual(ads.State.initializing, rig.ctl.state);
    rig.ctl.update(1); // the fake reports ready on this step; loads start after it
    try testing.expectEqual(ads.State.ready, rig.ctl.state);
    try testing.expectEqual(@as(u32, 0), rig.fake.requests_before_ready);
    try testing.expectEqual(@as(u32, 2), rig.fake.loads);
    const ready = try rig.event(.ready);
    try testing.expectEqual(ads.ConsentState.does_not_apply, ready.consent);
    try testing.expect(!ready.privacy_options_available);
}

test "fill then show: reward fires, ad closes rewarded, audio pauses and resumes, next ad preloads" {
    var rig: Rig = .{};
    rig.start();
    rig.ctl.init(.{});
    rig.ctl.want(.rewarded);
    rig.ctl.update(0);
    try testing.expect(rig.ctl.isLoaded(.rewarded));
    try testing.expect(rig.ctl.show(.rewarded, "daily", "uid-1:req-9"));
    try testing.expect(!rig.ctl.show(.rewarded, "", "")); // one ad at a time
    try testing.expectEqual(ads.AdStatus.showing, rig.ctl.status(.rewarded));
    rig.ctl.update(1);
    try testing.expect(!rig.paused); // closed in the same step: paused then resumed
    try testing.expectEqual(@as(u32, 2), rig.pause_calls);
    _ = try rig.event(.ready);
    _ = try rig.event(.loaded);
    _ = try rig.event(.shown);
    const reward = try rig.event(.rewarded);
    try testing.expectEqual(@as(i32, 1), reward.amount);
    const closed = try rig.event(.closed);
    try testing.expect(closed.rewarded);
    try testing.expectEqual(@as(u32, 2), rig.fake.loads); // preloaded the next one
    try testing.expect(rig.ctl.isLoaded(.rewarded));
}

test "audio stays paused while the ad is up" {
    var rig: Rig = .{ .fake = .{ .hold_close = true } };
    rig.start();
    rig.ctl.init(.{});
    rig.ctl.want(.interstitial);
    rig.ctl.update(0);
    try testing.expect(rig.ctl.show(.interstitial, "", ""));
    rig.ctl.update(1);
    try testing.expect(rig.paused);
    try testing.expect(rig.ctl.audio_paused);
    rig.ctl.update(2);
    try testing.expect(rig.paused);
    rig.fake.release(.interstitial);
    rig.ctl.update(3);
    try testing.expect(!rig.paused);
}

test "skipped rewarded ad closes without reward" {
    var rig: Rig = .{ .fake = .{ .show_script = &.{.skipped} } };
    rig.start();
    rig.ctl.init(.{});
    rig.ctl.want(.rewarded);
    rig.ctl.update(0);
    try testing.expect(rig.ctl.show(.rewarded, "", ""));
    rig.ctl.update(1);
    while (rig.ctl.nextEvent()) |ev| switch (ev) {
        .rewarded => return error.RewardedASkippedAd,
        .closed => |c| try testing.expect(!c.rewarded),
        else => {},
    };
}

test "no fill retries with exponential backoff and stops growing at the cap" {
    var rig: Rig = .{ .fake = .{ .load_script = &.{ .no_fill, .no_fill, .no_fill, .fill } } };
    rig.start();
    rig.ctl.init(.{ .max_backoff_exponent = 2 });
    rig.ctl.want(.rewarded);
    rig.ctl.update(0); // first load fails: attempt 1 -> 2 s
    try testing.expectEqual(@as(u32, 1), rig.fake.loads);
    _ = try rig.event(.ready);
    try testing.expectEqual(@as(u64, 2000), (try rig.event(.load_failed)).retry_in_ms);
    rig.ctl.update(1999);
    try testing.expectEqual(@as(u32, 1), rig.fake.loads);
    rig.ctl.update(2000); // second fails: attempt 2 -> 4 s
    try testing.expectEqual(@as(u32, 2), rig.fake.loads);
    try testing.expectEqual(@as(u64, 4000), (try rig.event(.load_failed)).retry_in_ms);
    rig.ctl.update(6000); // third fails: attempt 3, capped at 2^2 = 4 s
    try testing.expectEqual(@as(u32, 3), rig.fake.loads);
    try testing.expectEqual(@as(u64, 4000), (try rig.event(.load_failed)).retry_in_ms);
    try testing.expect(!rig.ctl.isLoaded(.rewarded));
    rig.ctl.update(10000); // fills; the backoff resets
    try testing.expect(rig.ctl.isLoaded(.rewarded));
    try testing.expectEqual(@as(u8, 0), rig.ctl.formats[0].attempt);
}

test "a format with no ad unit fails once and is never retried" {
    var rig: Rig = .{ .fake = .{ .load_script = &.{.no_ad_unit} } };
    rig.start();
    rig.ctl.init(.{});
    rig.ctl.want(.rewarded);
    rig.ctl.update(0);
    _ = try rig.event(.ready);
    try testing.expectEqual(@as(u64, 0), (try rig.event(.load_failed)).retry_in_ms);
    for (1..20) |i| rig.ctl.update(i * 100_000);
    try testing.expectEqual(@as(u32, 1), rig.fake.loads);
}

test "default backoff follows 2^min(6, attempt) seconds" {
    var rig: Rig = .{};
    rig.start();
    try testing.expectEqual(@as(u64, 2000), rig.ctl.retryDelayMs(1));
    try testing.expectEqual(@as(u64, 8000), rig.ctl.retryDelayMs(3));
    try testing.expectEqual(@as(u64, 64000), rig.ctl.retryDelayMs(6));
    try testing.expectEqual(@as(u64, 64000), rig.ctl.retryDelayMs(40));
}

test "display failure frees the slot and resumes audio" {
    var rig: Rig = .{ .fake = .{ .show_script = &.{.display_error} } };
    rig.start();
    rig.ctl.init(.{});
    rig.ctl.want(.interstitial);
    rig.ctl.update(0);
    try testing.expect(rig.ctl.show(.interstitial, "", ""));
    rig.ctl.update(1);
    try testing.expect(!rig.paused);
    try testing.expect(rig.ctl.showing == null);
    var failed = false;
    while (rig.ctl.nextEvent()) |ev| switch (ev) {
        .show_failed => |f| {
            failed = true;
            try testing.expectEqual(@as(i32, -4), f.code);
        },
        else => {},
    };
    try testing.expect(failed);
}

test "a failed SDK init stops everything" {
    var rig: Rig = .{ .fake = .{ .init_ok = false } };
    rig.start();
    rig.ctl.want(.rewarded);
    rig.ctl.init(.{});
    rig.ctl.update(0);
    try testing.expectEqual(ads.State.failed, rig.ctl.state);
    try testing.expectEqual(@as(u32, 0), rig.fake.loads);
    try testing.expect(!rig.ctl.show(.rewarded, "", ""));
}

test "privacy options need a CMP and answer when done" {
    var rig: Rig = .{ .fake = .{ .geography = .gdpr, .consent = .applies } };
    rig.start();
    rig.ctl.init(.{});
    rig.ctl.update(0);
    try testing.expect(rig.ctl.privacy_options_available);
    try testing.expect(rig.ctl.showPrivacyOptions());
    try testing.expectEqual(@as(u32, 1), rig.fake.privacy_shown);
    _ = try rig.event(.ready);
    try testing.expect((try rig.event(.privacy_options_done)));

    var other: Rig = .{};
    other.start();
    other.ctl.init(.{});
    other.ctl.update(0);
    try testing.expect(!other.ctl.showPrivacyOptions());

    // A CMP outside GDPR still gets no privacy options entry: AppLovin shows it to GDPR users only.
    var us: Rig = .{ .fake = .{ .geography = .other, .has_cmp = true } };
    us.start();
    us.ctl.init(.{});
    us.ctl.update(0);
    try testing.expect(!us.ctl.privacy_options_available);
    try testing.expect(!us.ctl.showPrivacyOptions());
    try testing.expect(!(try us.event(.ready)).privacy_options_available);
}

test "config validation and glue string" {
    try testing.expectError(error.NoSdkKey, ads.validate(.{}));
    try testing.expectError(error.NoPrivacyPolicy, ads.validate(.{ .sdk_key = "k", .rewarded_unit = "u" }));
    try testing.expectError(error.NoAdUnits, ads.validate(.{ .sdk_key = "k", .privacy_policy_url = "https://x/p" }));
    try ads.validate(.{ .sdk_key = "k", .privacy_policy_url = "https://x/p", .interstitial_unit = "i" });

    var buf: [512]u8 = undefined;
    const s = try ads.configString(&buf, .{ .sdk_key = "KEY", .rewarded_unit = "r1", .privacy_policy_url = "https://x/p", .debug_geography = .gdpr, .verbose_logging = true });
    try testing.expect(std.mem.indexOf(u8, s, "sdk_key=KEY\x1frewarded_unit=r1\x1f") != null);
    try testing.expect(std.mem.indexOf(u8, s, "debug_geography=gdpr\x1fverbose=1\x1fgdpr_alert=0") != null);
    try testing.expectError(error.BadField, ads.configString(&buf, .{ .sdk_key = "a\x1fb" }));
    var tiny: [8]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, ads.configString(&tiny, .{ .sdk_key = "KEY" }));
}

test "the scripted fake backend exists on desktop only" {
    var fake: ads.Fake = .{};
    try testing.expect(ads.backendFor(.linux, false, &fake) == .fake);
    try testing.expect(ads.backendFor(.macos, false, &fake) == .fake);
    try testing.expect(ads.backendFor(.windows, false, &fake) == .fake);
    // iOS has no MAX glue: no backend, so no scripted rewards in a production build.
    try testing.expect(ads.backendFor(.ios, false, &fake) == .none);
    try testing.expect(ads.backendFor(.freestanding, false, &fake) == .none);
    // The android ABI on a non-android build of this test cannot reach the glue either.
    try testing.expect(ads.backendFor(.linux, true, &fake) == .none);

    var ctl = ads.Controller.create(ads.backendFor(.ios, false, &fake));
    ctl.init(.{ .sdk_key = "k", .rewarded_unit = "r", .privacy_policy_url = "https://example.com/p" });
    try testing.expectEqual(ads.State.failed, ctl.state);
    try testing.expect(ctl.nextEvent().? == .init_failed);
}

test "a paid impression reports its revenue after the ad shows" {
    var rig: Rig = .{};
    rig.fake.paid_revenue = 0.0125;
    rig.start();
    rig.ctl.init(.{});
    rig.ctl.want(.interstitial);
    rig.ctl.update(0);
    try testing.expect(rig.ctl.show(.interstitial, "level_end", ""));
    rig.ctl.update(1);
    _ = try rig.event(.ready);
    _ = try rig.event(.loaded);
    _ = try rig.event(.shown);
    const paid = try rig.event(.revenue);
    try testing.expectEqual(ads.Format.interstitial, paid.format);
    try testing.expectEqual(@as(f64, 0.0125), paid.revenue);
    try testing.expectEqualStrings("AppLovin", paid.network.slice());
    try testing.expectEqualStrings("exact", paid.precision.slice());
    _ = try rig.event(.closed);
}
