//! The record format between the Java glue (host/android/glue, GkQueue) and the host, and the Swift glue on iOS
//! (host/ios), parsed into plain Zig events. A record is UTF-8 fields separated by U+001F; the first field is the tag.
//! Pure functions, so the Android and iOS paths are tested on the desktop with the exact bytes the glue produces.
//! A malformed record parses to null: the host drops it and logs, it never trusts a field it could not read.

const std = @import("std");
const gk_store = @import("gk_store");

pub const sep: u8 = 0x1f;

pub const AdFormat = enum { rewarded, interstitial };

pub const Fields = struct {
    rest: ?[]const u8,

    pub fn init(record: []const u8) Fields {
        return .{ .rest = record };
    }

    pub fn next(self: *Fields) ?[]const u8 {
        const rest = self.rest orelse return null;
        if (std.mem.indexOfScalar(u8, rest, sep)) |i| {
            self.rest = rest[i + 1 ..];
            return rest[0..i];
        }
        self.rest = null;
        return rest;
    }
};

fn flag(s: []const u8) ?bool {
    if (s.len != 1) return null;
    return switch (s[0]) {
        '1' => true,
        '0' => false,
        else => null,
    };
}

fn int(comptime T: type, s: []const u8) ?T {
    return std.fmt.parseInt(T, s, 10) catch null;
}

/// A product the store reported, with its localized price. Slices point into the record.
pub const ProductView = struct {
    id: []const u8,
    kind: ProductType,
    title: []const u8,
    /// Formatted by the store for the player's locale, currency symbol included.
    price: []const u8,
    /// ISO 4217.
    currency: []const u8,
    micros: i64,
};

pub const ProductType = enum { inapp, subs };

pub const StoreEvent = union(enum) {
    product: ProductView,
    products_done: struct { ok: bool, code: i32 },
    result: gk_store.StoreResult,
    finish_done: struct { transaction_id: []const u8, ok: bool },
    unfinished_done: bool,
    restore_done: bool,
    connection: struct { ready: bool, code: i32 },
};

pub fn parseStore(record: []const u8) ?StoreEvent {
    var f = Fields.init(record);
    const tag = f.next() orelse return null;
    if (std.mem.eql(u8, tag, "product")) {
        const id = f.next() orelse return null;
        const kind = std.meta.stringToEnum(ProductType, f.next() orelse return null) orelse return null;
        const title = f.next() orelse return null;
        const price = f.next() orelse return null;
        const currency = f.next() orelse return null;
        const micros = int(i64, f.next() orelse return null) orelse return null;
        return .{ .product = .{ .id = id, .kind = kind, .title = title, .price = price, .currency = currency, .micros = micros } };
    } else if (std.mem.eql(u8, tag, "products_done")) {
        const ok = flag(f.next() orelse return null) orelse return null;
        const code = int(i32, f.next() orelse return null) orelse return null;
        return .{ .products_done = .{ .ok = ok, .code = code } };
    } else if (std.mem.eql(u8, tag, "result")) {
        const kind = std.meta.stringToEnum(gk_store.StoreResult.Kind, f.next() orelse return null) orelse return null;
        const origin = std.meta.stringToEnum(gk_store.Origin, f.next() orelse return null) orelse return null;
        const product = f.next() orelse return null;
        const txn = f.next() orelse return null;
        const payload = f.next() orelse return null;
        const error_kind = std.meta.stringToEnum(gk_store.types.StoreErrorKind, f.next() orelse return null) orelse return null;
        const code = int(i32, f.next() orelse return null) orelse return null;
        const acknowledged = flag(f.next() orelse return null) orelse return null;
        return .{ .result = .{
            .kind = kind,
            .origin = origin,
            .product_id = product,
            .transaction_id = txn,
            .payload = payload,
            .error_kind = error_kind,
            .error_code = code,
            .acknowledged = acknowledged,
        } };
    } else if (std.mem.eql(u8, tag, "finish_done")) {
        const txn = f.next() orelse return null;
        const ok = flag(f.next() orelse return null) orelse return null;
        return .{ .finish_done = .{ .transaction_id = txn, .ok = ok } };
    } else if (std.mem.eql(u8, tag, "unfinished_done")) {
        return .{ .unfinished_done = flag(f.next() orelse return null) orelse return null };
    } else if (std.mem.eql(u8, tag, "restore_done")) {
        return .{ .restore_done = flag(f.next() orelse return null) orelse return null };
    } else if (std.mem.eql(u8, tag, "connection")) {
        const state = f.next() orelse return null;
        const code = int(i32, f.next() orelse return null) orelse return null;
        if (std.mem.eql(u8, state, "ready")) return .{ .connection = .{ .ready = true, .code = code } };
        if (std.mem.eql(u8, state, "lost")) return .{ .connection = .{ .ready = false, .code = code } };
        return null;
    }
    return null;
}

pub const Geography = enum { unknown, gdpr, other };
pub const ConsentState = enum { unknown, applies, does_not_apply };

pub const AdsEvent = union(enum) {
    /// The SDK finished initializing, consent flow included.
    ready: struct { geography: Geography, consent: ConsentState, test_mode: bool, has_cmp: bool },
    init_failed: []const u8,
    loaded: AdFormat,
    load_failed: struct { format: AdFormat, code: i32, message: []const u8 },
    displayed: AdFormat,
    display_failed: struct { format: AdFormat, code: i32, message: []const u8 },
    clicked: AdFormat,
    hidden: AdFormat,
    reward: struct { format: AdFormat, label: []const u8, amount: i32 },
    /// One paid impression (MAX's revenue listener): revenue in USD, -1 when MAX has no value.
    revenue: struct { format: AdFormat, network: []const u8, ad_unit: []const u8, placement: []const u8, revenue: f64, precision: []const u8 },
    /// The consent form of `showPrivacyOptions` finished. `code` is "0" or the CMP error code name.
    cmp_done: struct { ok: bool, code: []const u8, message: []const u8 },
};

pub fn parseAds(record: []const u8) ?AdsEvent {
    var f = Fields.init(record);
    const tag = f.next() orelse return null;
    if (std.mem.eql(u8, tag, "ready")) {
        const geography = std.meta.stringToEnum(Geography, f.next() orelse return null) orelse return null;
        const consent = std.meta.stringToEnum(ConsentState, f.next() orelse return null) orelse return null;
        const test_mode = flag(f.next() orelse return null) orelse return null;
        const has_cmp = flag(f.next() orelse return null) orelse return null;
        return .{ .ready = .{ .geography = geography, .consent = consent, .test_mode = test_mode, .has_cmp = has_cmp } };
    } else if (std.mem.eql(u8, tag, "init_failed")) {
        return .{ .init_failed = f.next() orelse return null };
    } else if (std.mem.eql(u8, tag, "cmp_done")) {
        const ok = flag(f.next() orelse return null) orelse return null;
        const code = f.next() orelse return null;
        const message = f.next() orelse return null;
        return .{ .cmp_done = .{ .ok = ok, .code = code, .message = message } };
    }
    const format = std.meta.stringToEnum(AdFormat, f.next() orelse return null) orelse return null;
    if (std.mem.eql(u8, tag, "loaded")) return .{ .loaded = format };
    if (std.mem.eql(u8, tag, "displayed")) return .{ .displayed = format };
    if (std.mem.eql(u8, tag, "clicked")) return .{ .clicked = format };
    if (std.mem.eql(u8, tag, "hidden")) return .{ .hidden = format };
    if (std.mem.eql(u8, tag, "load_failed") or std.mem.eql(u8, tag, "display_failed")) {
        const code = int(i32, f.next() orelse return null) orelse return null;
        const message = f.next() orelse return null;
        if (tag[0] == 'l') return .{ .load_failed = .{ .format = format, .code = code, .message = message } };
        return .{ .display_failed = .{ .format = format, .code = code, .message = message } };
    }
    if (std.mem.eql(u8, tag, "reward")) {
        const label = f.next() orelse return null;
        const amount = int(i32, f.next() orelse return null) orelse return null;
        return .{ .reward = .{ .format = format, .label = label, .amount = amount } };
    }
    if (std.mem.eql(u8, tag, "revenue")) {
        const network = f.next() orelse return null;
        const ad_unit = f.next() orelse return null;
        const placement = f.next() orelse return null;
        const revenue = std.fmt.parseFloat(f64, f.next() orelse return null) catch return null;
        // Java's Double.toString writes NaN and Infinity, which parseFloat accepts: no revenue is either.
        if (!std.math.isFinite(revenue)) return null;
        const precision = f.next() orelse return null;
        return .{ .revenue = .{ .format = format, .network = network, .ad_unit = ad_unit, .placement = placement, .revenue = revenue, .precision = precision } };
    }
    return null;
}

pub const IdentityEvent = union(enum) {
    /// A one-time Play Games server auth code for `gk_auth` `PlatformIdentity.play_games`.
    play_games_code: []const u8,
    play_games_error: []const u8,
    /// Game Center identity verification fields (iOS), for `PlatformIdentity.game_center`.
    game_center: struct {
        team_player_id: []const u8,
        bundle_id: []const u8,
        public_key_url: []const u8,
        signature: []const u8,
        salt: []const u8,
        timestamp: u64,
    },
    game_center_error: []const u8,
};

pub fn parseIdentity(record: []const u8) ?IdentityEvent {
    var f = Fields.init(record);
    const tag = f.next() orelse return null;
    if (std.mem.eql(u8, tag, "play_games_code")) return .{ .play_games_code = f.next() orelse return null };
    if (std.mem.eql(u8, tag, "play_games_error")) return .{ .play_games_error = f.next() orelse return null };
    if (std.mem.eql(u8, tag, "game_center_error")) return .{ .game_center_error = f.next() orelse return null };
    if (std.mem.eql(u8, tag, "game_center")) {
        const team = f.next() orelse return null;
        const bundle = f.next() orelse return null;
        const url = f.next() orelse return null;
        const signature = f.next() orelse return null;
        const salt = f.next() orelse return null;
        const timestamp = int(u64, f.next() orelse return null) orelse return null;
        return .{ .game_center = .{ .team_player_id = team, .bundle_id = bundle, .public_key_url = url, .signature = signature, .salt = salt, .timestamp = timestamp } };
    }
    return null;
}

/// The default network changed (GkConnectivity). `online` is the system's validated internet access.
pub const ConnectivityEvent = struct { online: bool, metered: bool };

/// Reads one record of `GkConnectivity`, or null when it is malformed or is not a state record.
pub fn parseConnectivity(record: []const u8) ?ConnectivityEvent {
    var f = Fields.init(record);
    const tag = f.next() orelse return null;
    if (!std.mem.eql(u8, tag, "state")) return null;
    const online = flag(f.next() orelse return null) orelse return null;
    const metered = flag(f.next() orelse return null) orelse return null;
    return .{ .online = online, .metered = metered };
}

/// What `GkNotifications` reports: the permission state (0 not asked yet, 1 granted, 2 denied) or the id of a tapped notification.
pub const NotificationEvent = union(enum) { permission: u8, tapped: u32 };

/// Reads one record of `GkNotifications`, or null when it is malformed. A tapped id is the Java `int` of the game's `u32`.
pub fn parseNotification(record: []const u8) ?NotificationEvent {
    var f = Fields.init(record);
    const tag = f.next() orelse return null;
    const value = f.next() orelse return null;
    if (f.next() != null) return null;
    if (std.mem.eql(u8, tag, "perm")) {
        const state = int(u8, value) orelse return null;
        return if (state <= 2) .{ .permission = state } else null;
    }
    if (std.mem.eql(u8, tag, "tap")) return .{ .tapped = @bitCast(int(i32, value) orelse return null) };
    return null;
}

test "store records parse into the coordinator's types" {
    const rec = "result\x1fpurchased\x1fpurchase\x1fgems_100\x1fGPA.1\x1ftoken\x1funknown\x1f0\x1f0";
    const ev = parseStore(rec).?;
    try std.testing.expectEqual(gk_store.StoreResult.Kind.purchased, ev.result.kind);
    try std.testing.expectEqualStrings("gems_100", ev.result.product_id);
    try std.testing.expectEqualStrings("token", ev.result.payload);
    try std.testing.expect(!ev.result.acknowledged);

    const pending = parseStore("result\x1fpending\x1fstore_update\x1fvip\x1f\x1f\x1funknown\x1f0\x1f1").?;
    try std.testing.expectEqualStrings("", pending.result.transaction_id);
    try std.testing.expect(pending.result.acknowledged);

    const failed = parseStore("result\x1ffailed\x1fpurchase\x1fvip\x1f\x1f\x1falready_owned\x1f7\x1f0").?;
    try std.testing.expectEqual(gk_store.types.StoreErrorKind.already_owned, failed.result.error_kind);
    try std.testing.expectEqual(@as(i32, 7), failed.result.error_code);

    const product = parseStore("product\x1fgems_100\x1finapp\x1f100 Gems\x1f\xe2\x82\xac1,99\x1fEUR\x1f1990000").?;
    try std.testing.expectEqualStrings("\xe2\x82\xac1,99", product.product.price);
    try std.testing.expectEqual(@as(i64, 1990000), product.product.micros);

    try std.testing.expect(parseStore("finish_done\x1fGPA.1\x1f1").?.finish_done.ok);
    try std.testing.expect(!parseStore("unfinished_done\x1f0").?.unfinished_done);
    try std.testing.expect(parseStore("connection\x1flost\x1f-1").?.connection.ready == false);
}

test "malformed store records are refused" {
    try std.testing.expect(parseStore("") == null);
    try std.testing.expect(parseStore("nonsense\x1f1") == null);
    try std.testing.expect(parseStore("result\x1fpurchased\x1fpurchase\x1fgems") == null);
    try std.testing.expect(parseStore("result\x1fbought\x1fpurchase\x1fg\x1ft\x1fp\x1funknown\x1f0\x1f0") == null);
    try std.testing.expect(parseStore("unfinished_done\x1fmaybe") == null);
    try std.testing.expect(parseStore("finish_done\x1fGPA.1") == null);
    try std.testing.expect(parseStore("product\x1fa\x1fb\x1fc\x1fd\x1fe\x1ff") == null);
}

test "ads records" {
    const ready = parseAds("ready\x1fgdpr\x1fapplies\x1f1\x1f1").?;
    try std.testing.expectEqual(Geography.gdpr, ready.ready.geography);
    try std.testing.expect(ready.ready.test_mode);
    try std.testing.expectEqual(AdFormat.rewarded, parseAds("loaded\x1frewarded").?.loaded);
    const failed = parseAds("load_failed\x1finterstitial\x1f204\x1fno fill").?;
    try std.testing.expectEqual(@as(i32, 204), failed.load_failed.code);
    try std.testing.expectEqualStrings("no fill", failed.load_failed.message);
    const reward = parseAds("reward\x1frewarded\x1fcoins\x1f5").?;
    try std.testing.expectEqual(@as(i32, 5), reward.reward.amount);
    try std.testing.expect(parseAds("cmp_done\x1f0\x1fFORM_UNAVAILABLE\x1fno form").?.cmp_done.ok == false);
    try std.testing.expect(parseAds("loaded\x1fbanner") == null);
    try std.testing.expect(parseAds("reward\x1frewarded\x1fcoins") == null);
    const paid = parseAds("revenue\x1finterstitial\x1fAppLovin\x1fabc123\x1f\x1f1.25E-4\x1fexact").?.revenue;
    try std.testing.expectEqual(AdFormat.interstitial, paid.format);
    try std.testing.expectEqualStrings("AppLovin", paid.network);
    try std.testing.expectEqualStrings("", paid.placement);
    try std.testing.expectEqual(@as(f64, 1.25e-4), paid.revenue);
    try std.testing.expectEqualStrings("exact", paid.precision);
    try std.testing.expectEqual(@as(f64, -1), parseAds("revenue\x1frewarded\x1fn\x1fu\x1fp\x1f-1.0\x1fundefined").?.revenue.revenue);
    try std.testing.expect(parseAds("revenue\x1frewarded\x1fn\x1fu\x1fp\x1fmuch\x1fexact") == null);
    try std.testing.expect(parseAds("revenue\x1frewarded\x1fn\x1fu\x1fp\x1fNaN\x1fexact") == null);
    try std.testing.expect(parseAds("revenue\x1frewarded\x1fn\x1fu\x1fp\x1fInfinity\x1fexact") == null);
    try std.testing.expect(parseAds("revenue\x1frewarded\x1fn\x1fu\x1fp\x1f-Infinity\x1fexact") == null);
}

test "identity records" {
    try std.testing.expectEqualStrings("4/abc", parseIdentity("play_games_code\x1f4/abc").?.play_games_code);
    try std.testing.expectEqualStrings("sign_in_failed", parseIdentity("play_games_error\x1fsign_in_failed").?.play_games_error);
    const gc = parseIdentity("game_center\x1fT:1\x1fdev.x\x1fhttps://k\x1fc2ln\x1fc2FsdA==\x1f1700000000000").?;
    try std.testing.expectEqual(@as(u64, 1700000000000), gc.game_center.timestamp);
    try std.testing.expect(parseIdentity("game_center\x1fT:1") == null);
}

test "connectivity records" {
    const wifi = parseConnectivity("state\x1f1\x1f0").?;
    try std.testing.expect(wifi.online and !wifi.metered);
    const cell = parseConnectivity("state\x1f1\x1f1").?;
    try std.testing.expect(cell.online and cell.metered);
    try std.testing.expect(!parseConnectivity("state\x1f0\x1f0").?.online);
    try std.testing.expect(parseConnectivity("state\x1f1") == null);
    try std.testing.expect(parseConnectivity("state\x1f2\x1f0") == null);
    try std.testing.expect(parseConnectivity("lost\x1f1\x1f0") == null);
    try std.testing.expect(parseConnectivity("") == null);
}

test "notification records" {
    try std.testing.expectEqual(NotificationEvent{ .permission = 1 }, parseNotification("perm\x1f1").?);
    try std.testing.expectEqual(NotificationEvent{ .tapped = 42 }, parseNotification("tap\x1f42").?);
    // The Java int is signed: a game id above 2^31 comes back as it went in.
    try std.testing.expectEqual(NotificationEvent{ .tapped = 0xFFFF_FFFE }, parseNotification("tap\x1f-2").?);
    try std.testing.expect(parseNotification("perm\x1f3") == null);
    try std.testing.expect(parseNotification("perm") == null);
    try std.testing.expect(parseNotification("tap\x1f1\x1f2") == null);
    try std.testing.expect(parseNotification("move\x1f1") == null);
}
