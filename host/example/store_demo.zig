//! Store, ads and identity demo (docs/host.md "Store, ads and identity"): lists the store's products with their prices,
//! buys, restores, loads and shows rewarded and interstitial ads, opens the privacy options and asks Play Games for a
//! server auth code. On desktop every backend is a fake; on Android the same code runs Play Billing, AppLovin MAX,
//! Play Games and the Keystore through the GabKit glue.
//!
//! Desktop: `zig build store-demo` (window) or `zig build store-demo-smoke` (headless script, scripts/store.zon and
//! scripts/ads.zon). Fakes are chosen at run time: `--fake-store=success|cancel|pending|fail|owned`,
//! `--fake-ads=fill|nofill|skip`, or the agent commands `fake_store` and `fake_ads`.
//!
//! The "server" is `FakeServer`: it grants without looking at real receipts (`accept_any_platform`). That is a demo
//! stand-in. A game talks to its own server (docs/store.md "Server contract").
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const options = @import("store_demo_options");
const gk_store = host.gk_store;
const gpu = host.gpu;
const ui = host.ui;
const store = host.store;
const ads = host.ads;

pub const panic = host.crash.panic;

comptime {
    if (builtin.abi.isAndroid() or builtin.os.tag == .ios) host.app.Callbacks(Game).exportMobile();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Game).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

const Coord = gk_store.Coordinator(.{});

/// A UUID so the same token serves Play (any printable id up to 64 bytes) and StoreKit (`appAccountToken`).
const account_token = "5b0d6f2e-8c1a-4e57-9a52-0c8a1c1d7f01";

const products = [_]gk_store.Product{
    .{ .id = options.consumable_id, .kind = .consumable },
    .{ .id = options.non_consumable_id, .kind = .non_consumable },
};
const grants = [_]store.ProductGrant{
    .{ .product = options.consumable_id, .entitlement = "gems", .quantity = 100 },
    .{ .product = options.non_consumable_id, .entitlement = "growth_fund" },
};
const fake_listing = [_]store.FakeProduct{
    .{ .id = options.consumable_id, .title = "100 Gems", .price = "$0.99", .currency = "USD", .micros = 990_000 },
    .{ .id = options.non_consumable_id, .title = "Growth Fund", .price = "$4.99", .currency = "USD", .micros = 4_990_000 },
};

const Row = struct { name: []const u8, y: f32, button: bool, text: []const u8, x: f32 = 20, w: f32 = 320 };

/// The demo's analytics events (docs/analytics.md): the log sink on desktop, Firebase with the firebase glue.
const Events = host.analytics.Catalog(.{
    .demo_test = struct { source: []const u8, count: u32 },
});

/// The device-check row (docs/host.md "Firebase"): only in dev and beta builds with the firebase glue.
const firebase_rows = host.firebase.channel != null and host.firebase.channel != .release;
const fb_rows = [_]Row{
    .{ .name = "Fb", .y = 594, .button = false, .text = "firebase: consent pending" },
    .{ .name = "FbEvent", .y = 622, .button = true, .text = "Log test event", .w = 155 },
    .{ .name = "FbConsent", .y = 622, .button = true, .text = "Grant consent", .x = 185, .w = 155 },
    .{ .name = "FbJava", .y = 676, .button = true, .text = "Java crash", .w = 155 },
    .{ .name = "FbNative", .y = 676, .button = true, .text = "Native crash", .x = 185, .w = 155 },
    .{ .name = "FbPanic", .y = 730, .button = true, .text = "Zig panic", .w = 155 },
    .{ .name = "FbAnr", .y = 730, .button = true, .text = "ANR (10 s)", .x = 185, .w = 155 },
    .{ .name = "FbFreeze", .y = 784, .button = true, .text = "Freeze game 8 s", .w = 155 },
    .{ .name = "FbFreezeKill", .y = 784, .button = true, .text = "Freeze 30 s", .x = 185, .w = 155 },
};
const canvas_height: f32 = if (firebase_rows) 844 else 640;
const canvas_width: f32 = 360;
/// Rows fill the width; a screen shorter than the canvas, or one whose system bars cover part of it, scrolls by dragging.
const scaler: ui.schema.CanvasScaler = .{ .scale_with_screen_size = .{ .reference_resolution = .{ canvas_width, canvas_height } } };
const rows = base_rows ++ if (firebase_rows) fb_rows else [_]Row{};
const base_rows = [_]Row{
    .{ .name = "Gems", .y = 8, .button = false, .text = "gems: 0" },
    .{ .name = "Event", .y = 36, .button = false, .text = "store: idle" },
    .{ .name = "AdState", .y = 64, .button = false, .text = "ads: starting" },
    .{ .name = "AdEvent", .y = 92, .button = false, .text = "ad: none" },
    .{ .name = "Coins", .y = 120, .button = false, .text = "coins (UI only): 0" },
    .{ .name = "Cred", .y = 148, .button = false, .text = "cred: none" },
    .{ .name = "Identity", .y = 176, .button = false, .text = "pg: none" },
    .{ .name = "BuyGems", .y = 216, .button = true, .text = "Buy gems" },
    .{ .name = "BuyFund", .y = 270, .button = true, .text = "Buy fund" },
    .{ .name = "Restore", .y = 324, .button = true, .text = "Restore purchases" },
    .{ .name = "ShowRewarded", .y = 378, .button = true, .text = "Watch rewarded ad" },
    .{ .name = "ShowInterstitial", .y = 432, .button = true, .text = "Show interstitial" },
    .{ .name = "Privacy", .y = 486, .button = true, .text = "Privacy options" },
    .{ .name = "SignIn", .y = 540, .button = true, .text = "Play Games sign-in" },
};

const nodes = blk: {
    var arr: [rows.len + 1]ui.uib.Node = undefined;
    arr[0] = .{ .end = rows.len + 1, .component = null, .local = .{ .name = "Root" } };
    for (rows, 1..) |r, i| {
        arr[i] = .{ .end = i + 1, .component = null, .local = .{
            .name = r.name,
            .offset = .{ r.x, r.y },
            .size = .{ .w = .{ .px = r.w }, .h = .{ .px = if (r.button) 46 else 24 } },
            .padding = if (r.button) .{ 10, 12 } else .{ 0, 2 },
            .text = if (r.button)
                .{ .style = "ui", .str = .{ .literal = r.text }, .wrap = .none, .tint = "#101820" }
            else
                .{ .style = "ui", .str = .{ .literal = r.text }, .wrap = .none },
        } };
    }
    break :blk arr;
};

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit store demo", .width = @intFromFloat(canvas_width), .height = @intFromFloat(canvas_height) };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    engine: host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,

    now_ms: u64 = 0,
    coord: *Coord,
    fake_store: store.Fake = .{},
    server: store.FakeServer = .{ .grants = &grants },
    host_store: store.Host = undefined,
    fake_ads: ads.Fake = .{},
    controller: ads.Controller = undefined,
    fake_identity: host.identity.Fake = .{},
    id: host.identity.Identity = undefined,
    cred_memory: host.credentials.Memory = .{},
    creds: host.credentials.Credentials = undefined,

    gems: i64 = 0,
    coins: i64 = 0,
    last_txn: [64]u8 = undefined,
    last_txn_len: usize = 0,
    last_gems: i64 = 0,
    load_script: [1]ads.LoadOutcome = .{.fill},
    show_script: [1]ads.ShowOutcome = .{.reward},
    analytics: host.analytics.Analytics(Events) = .{},
    test_events: u32 = 0,
    ticks: u64 = 0,
    /// Canvas units the rows are scrolled up by, and the pointer's last y in drawable pixels while one is down.
    scroll_y: f32 = 0,
    drag_y: ?f32 = null,
    metrics: ?host.app.Metrics = null,

    pub fn init(game: *Game, ctx: *host.app.Context, argv: [][*c]u8) !void {
        game.* = .{
            .drawer = undefined,
            .engine = undefined,
            .project = undefined,
            .screen = undefined,
            .coord = try a.create(Coord),
        };
        // Real store receipts are only granted with -Dstore-accept-any-platform: the demo has no verifying server.
        game.server.accept_any_platform = options.accept_any_platform;
        game.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer game.drawer.deinit();
        game.engine = try host.text.Engine.init(a, .failing, .{});
        errdefer game.engine.deinit();
        _ = try game.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts[0..1], .size = 20 });
        game.project = .{
            .arena = .init(a),
            .model = .{
                .documents = &.{.{ .name = "StoreDemo", .kind = .screen, .canvas = .{ canvas_width, canvas_height }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
                .nodes = &nodes,
                .textures = &.{},
            },
            .content_hash = 0,
        };
        errdefer game.project.deinit();
        game.screen = try game.project.create(a, "StoreDemo", .{ .pixels = ctx.metrics.pixels, .engine = game.engine.apiEngine() });
        errdefer game.screen.deinit();
        inline for (rows) |r| try game.node(r.name).reserveText(80, null);

        // Fakes first: argv and commands change them at run time.
        game.fake_store.products = &fake_listing;
        game.fake_ads.load_script = &game.load_script;
        game.fake_ads.show_script = &game.show_script;
        for (argv) |raw| {
            const arg = std.mem.span(raw);
            if (std.mem.startsWith(u8, arg, "--fake-store=")) try game.setFakeStore(arg["--fake-store=".len..]);
            if (std.mem.startsWith(u8, arg, "--fake-ads=")) try game.setFakeAds(arg["--fake-ads=".len..]);
        }

        game.coord.initInPlace(.{
            .platform = if (builtin.abi.isAndroid()) .google_play else if (builtin.os.tag == .ios) .app_store else .fake,
            .package_name = options.application_id,
            // Play only lists pending purchases from queryPurchasesAsync; StoreKit delivers them through updates.
            .query_lists_pending = builtin.abi.isAndroid(),
        }, &products);
        game.host_store = store.Host.init(store.nativeBackend(&game.fake_store));
        game.host_store.start(&products);
        game.coord.startup(0);

        game.controller = ads.Controller.create(ads.nativeBackend(&game.fake_ads));
        game.controller.init(.{
            .sdk_key = options.ads_sdk_key,
            .rewarded_unit = options.rewarded_unit,
            .interstitial_unit = options.interstitial_unit,
            .privacy_policy_url = options.privacy_policy_url,
            .terms_url = options.terms_url,
            .test_device_ids = options.test_device_ids,
            .user_id = account_token,
            .debug_geography = if (options.ads_debug_gdpr) .gdpr else .none,
            .verbose_logging = true,
        });
        game.controller.want(.rewarded);
        game.controller.want(.interstitial);

        game.analytics.init(.{});
        host.firebase.setScene("store_demo");

        game.id = host.identity.Identity.init(host.identity.nativeBackend(&game.fake_identity));
        game.creds = host.credentials.Credentials.init(host.credentials.nativeBackend(&game.cred_memory));
        try game.checkCredential();

        try ctx.agent.addScreen(null, &game.screen);
        try ctx.agent.register("buy", game, cmdBuy);
        try ctx.agent.register("restore", game, cmdRestore);
        try ctx.agent.register("fake_store", game, cmdFakeStore);
        try ctx.agent.register("approve", game, cmdApprove);
        try ctx.agent.register("decline", game, cmdDecline);
        try ctx.agent.register("refund", game, cmdRefund);
        try ctx.agent.register("store_query_fails", game, cmdQueryFails);
        try ctx.agent.register("restore_fails", game, cmdRestoreFails);
        try ctx.agent.register("server_mode", game, cmdServerMode);
        try ctx.agent.register("fake_ads", game, cmdFakeAds);
        try ctx.agent.register("show", game, cmdShow);
        try ctx.agent.register("privacy", game, cmdPrivacy);
        try ctx.agent.register("sign_in", game, cmdSignIn);
        try ctx.agent.register("log_event", game, cmdLogEvent);
        try ctx.agent.register("on_screen", game, cmdOnScreen);
        try game.showButtons();
    }

    fn node(game: *Game, path: []const u8) ui.NodeHandle {
        return game.screen.node(game.screen.runtime.find(path).?);
    }

    fn say(game: *Game, path: []const u8, comptime fmt: []const u8, args: anytype) void {
        var buf: [80]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
        game.node(path).set(.text, .{ .literal = text }) catch {};
    }

    // ---- fakes ---------------------------------------------------------------------------------------------

    fn setFakeStore(game: *Game, name: []const u8) !void {
        if (std.mem.eql(u8, name, "success")) game.fake_store.setBehavior(.success) //
        else if (std.mem.eql(u8, name, "cancel")) game.fake_store.setBehavior(.cancel) //
        else if (std.mem.eql(u8, name, "pending")) game.fake_store.setBehavior(.pending_then_approve) //
        else if (std.mem.eql(u8, name, "fail")) game.fake_store.setBehavior(.fail) //
        else if (std.mem.eql(u8, name, "owned")) game.fake_store.setBehavior(.already_owned) //
        else return error.UnknownBehavior;
    }

    fn setFakeAds(game: *Game, name: []const u8) !void {
        if (std.mem.eql(u8, name, "fill")) {
            game.load_script = .{.fill};
            game.show_script = .{.reward};
        } else if (std.mem.eql(u8, name, "nofill")) {
            game.load_script = .{.no_fill};
        } else if (std.mem.eql(u8, name, "skip")) {
            game.load_script = .{.fill};
            game.show_script = .{.skipped};
        } else return error.UnknownBehavior;
        game.fake_ads.load_cursor = 0;
        game.fake_ads.show_cursor = 0;
    }

    // ---- commands ------------------------------------------------------------------------------------------

    fn self(userdata: ?*anyopaque) *Game {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn cmdBuy(userdata: ?*anyopaque, args: []const u8) !void {
        const game = self(userdata);
        try game.coord.beginPurchase(if (args.len == 0) options.consumable_id else args, account_token, game.now_ms);
    }
    fn cmdRestore(userdata: ?*anyopaque, _: []const u8) !void {
        self(userdata).doRestore();
    }
    fn cmdFakeStore(userdata: ?*anyopaque, args: []const u8) !void {
        try self(userdata).setFakeStore(args);
    }
    fn cmdApprove(userdata: ?*anyopaque, _: []const u8) !void {
        self(userdata).fake_store.store.approve();
    }
    fn cmdDecline(userdata: ?*anyopaque, _: []const u8) !void {
        self(userdata).fake_store.store.decline();
    }
    fn cmdQueryFails(userdata: ?*anyopaque, _: []const u8) !void {
        const game = self(userdata);
        game.fake_store.query_failures = 1;
        game.coord.startup(game.now_ms);
    }
    fn cmdRestoreFails(userdata: ?*anyopaque, _: []const u8) !void {
        self(userdata).fake_store.restore_failures = 1;
    }
    fn cmdServerMode(userdata: ?*anyopaque, args: []const u8) !void {
        const game = self(userdata);
        game.server.mode = std.meta.stringToEnum(store.FakeServer.Mode, args) orelse return error.UnknownMode;
    }
    fn cmdRefund(userdata: ?*anyopaque, _: []const u8) !void {
        const game = self(userdata);
        if (game.last_txn_len == 0) return error.NothingToRefund;
        const txn = game.last_txn[0..game.last_txn_len];
        var body_buf: [512]u8 = undefined;
        const body = game.server.refund(txn, &body_buf) orelse return error.UnknownTransaction;
        game.fake_store.store.markRefunded(txn);
        var scratch: [1024]u8 = undefined;
        try game.coord.onServerRevocation(try gk_store.wire.parseRevocation(&scratch, body), game.now_ms);
    }
    fn cmdFakeAds(userdata: ?*anyopaque, args: []const u8) !void {
        try self(userdata).setFakeAds(args);
    }
    fn cmdShow(userdata: ?*anyopaque, args: []const u8) !void {
        self(userdata).doShow(std.meta.stringToEnum(ads.Format, args) orelse return error.UnknownFormat);
    }
    fn cmdPrivacy(userdata: ?*anyopaque, _: []const u8) !void {
        self(userdata).doPrivacy();
    }
    fn cmdSignIn(userdata: ?*anyopaque, _: []const u8) !void {
        self(userdata).doSignIn();
    }
    fn cmdLogEvent(userdata: ?*anyopaque, _: []const u8) !void {
        self(userdata).doLogEvent();
    }
    /// Fails unless the node `args` lies wholly inside the window's safe area: the scroll check in scripts/scroll.zon.
    fn cmdOnScreen(userdata: ?*anyopaque, args: []const u8) !void {
        const game = self(userdata);
        const m = game.metrics orelse return error.NoFrameYet;
        const rt = &game.screen.runtime;
        const info = try game.screen.read(rt.find(args) orelse return error.UnknownNode);
        const top = ui.layout.canvasToDevice(rt, .{ info.rect.x, info.rect.y });
        const bottom = ui.layout.canvasToDevice(rt, .{ info.rect.x + info.rect.w, info.rect.y + info.rect.h });
        if (top[1] < m.safe[1] - 0.5 or bottom[1] > m.pixels[1] - m.safe[3] + 0.5) return error.OffScreen;
    }

    // What the buttons and the commands share.

    fn doBuy(game: *Game, id: []const u8) void {
        game.coord.beginPurchase(id, account_token, game.now_ms) catch |e| game.say("Event", "store: {s}", .{@errorName(e)});
    }
    fn doRestore(game: *Game) void {
        game.coord.restore(game.now_ms);
    }
    fn doShow(game: *Game, format: ads.Format) void {
        const custom = if (format == .rewarded) account_token ++ ":demo" else "";
        if (!game.controller.show(format, "demo", custom)) game.say("AdEvent", "ad: not ready", .{});
    }
    fn doPrivacy(game: *Game) void {
        if (!game.controller.showPrivacyOptions()) game.say("AdEvent", "ad: no privacy options", .{});
    }
    fn doLogEvent(game: *Game) void {
        game.test_events += 1;
        game.analytics.log(.demo_test, .{ .source = "store_demo", .count = game.test_events });
        if (firebase_rows) game.say("Fb", "firebase: demo_test #{d} sent", .{game.test_events});
    }
    fn doFirebase(game: *Game, hit: anytype) void {
        if (comptime !firebase_rows) return;
        const rt = &game.screen.runtime;
        if (hit == rt.find("FbEvent")) game.doLogEvent() //
        else if (hit == rt.find("FbConsent")) {
            // What a game does once the player accepts its analytics consent.
            host.firebase.grantConsent(true);
            game.say("Fb", "firebase: consent granted", .{});
        } else if (hit == rt.find("FbJava")) host.firebase.testCrash(.java) //
        else if (hit == rt.find("FbNative")) host.firebase.testCrash(.native) //
        else if (hit == rt.find("FbPanic")) host.firebase.testCrash(.panic) //
        else if (hit == rt.find("FbAnr")) host.firebase.testCrash(.anr) //
        // The game thread spins: the watchdog reports a GkFreeze after 5 s; 30 s is long enough for a vendor kill.
        else if (hit == rt.find("FbFreeze")) host.firebase.testFreeze(8) //
        else if (hit == rt.find("FbFreezeKill")) host.firebase.testFreeze(30);
    }
    fn doSignIn(game: *Game) void {
        game.id.requestPlayGames(.sign_in, options.play_games_server_client_id, false) catch |e| game.say("Identity", "pg: {s}", .{@errorName(e)});
    }

    // ---- state ---------------------------------------------------------------------------------------------

    fn checkCredential(game: *Game) !void {
        switch (game.creds.load()) {
            .blob => |blob| return game.say("Cred", "cred: loaded {d} bytes", .{blob.len}),
            // Unreadable right now: never overwrite what may still be there.
            .unavailable => return game.say("Cred", "cred: unavailable", .{}),
            .none => {},
        }
        if (game.creds.store("gabkit-demo-credential")) game.say("Cred", "cred: stored", .{}) else game.say("Cred", "cred: store failed", .{});
    }

    fn showButtons(game: *Game) !void {
        for ([_]struct { []const u8, []const u8, []const u8 }{
            .{ "BuyGems", options.consumable_id, "Buy" },
            .{ "BuyFund", options.non_consumable_id, "Buy" },
        }) |b| {
            if (game.host_store.catalog.find(b[1])) |info| {
                game.say(b[0], "{s} {s}", .{ info.title.slice(), info.price.slice() });
            } else game.say(b[0], "{s} {s}", .{ b[2], b[1] });
        }
    }

    fn storeEvents(game: *Game) void {
        while (game.coord.nextEvent()) |ev| {
            host.analytics.store.funnel(&game.analytics, ev);
            game.storeEvent(ev);
        }
    }

    fn storeEvent(game: *Game, ev: gk_store.Event) void {
        switch (ev) {
            .started => game.say("Event", "store: started", .{}),
            .deferred => game.say("Event", "store: deferred", .{}),
            .cancelled => game.say("Event", "store: cancelled", .{}),
            .failed => |f| game.say("Event", "store: failed {s}", .{@tagName(f.error_kind)}),
            .granted => |g| {
                var gems: i64 = 0;
                for (g.grants.slice()) |grant| if (std.mem.eql(u8, grant.entitlement.slice(), "gems")) {
                    gems += grant.quantity;
                };
                game.gems += gems;
                const txn = g.transaction_id.slice();
                @memcpy(game.last_txn[0..txn.len], txn);
                game.last_txn_len = txn.len;
                game.last_gems = gems;
                game.say("Gems", "gems: {d}", .{game.gems});
                game.say("Event", "store: granted {s}", .{@tagName(g.origin)});
            },
            .rejected => |r| game.say("Event", "store: rejected {s}", .{@tagName(r.reason)}),
            .stalled => game.say("Event", "store: stalled", .{}),
            .revoked => |r| {
                game.gems -= game.last_gems;
                game.say("Gems", "gems: {d}", .{game.gems});
                game.say("Event", "store: revoked {s}", .{@tagName(r.reason)});
            },
            .lost => game.say("Event", "store: lost", .{}),
            .deferred_expired => game.say("Event", "store: deferred expired", .{}),
            .unknown_product => game.say("Event", "store: unknown product", .{}),
            .restore_finished => |r| game.say("Event", "store: restore {s} {d}", .{ if (r.ok) "ok" else "failed", r.count }),
        }
    }

    fn adEvents(game: *Game) void {
        while (game.controller.nextEvent()) |ev| switch (ev) {
            .ready => |r| game.say("AdState", "ads: ready {s}", .{@tagName(r.consent)}),
            .init_failed => game.say("AdState", "ads: init failed", .{}),
            .loaded => |f| game.say("AdState", "ads: {s} loaded", .{@tagName(f)}),
            .load_failed => |l| game.say("AdState", "ads: {s} retry {d}s", .{ @tagName(l.format), l.retry_in_ms / 1000 }),
            .shown => |f| game.say("AdEvent", "ad: {s} shown", .{@tagName(f)}),
            .show_failed => |f| game.say("AdEvent", "ad: show failed {d}", .{f.code}),
            .rewarded => |r| {
                // The client reward is for the animation only. A real game credits on the server-to-server callback
                // (docs/ads.md "Reward verification"); this demo has no server, so the counter says so.
                game.coins += r.amount;
                game.say("Coins", "coins (UI only): {d}", .{game.coins});
            },
            .clicked => {},
            .closed => |c| game.say("AdEvent", "ad: closed {s}", .{if (c.rewarded) "rewarded" else "skipped"}),
            .privacy_options_done => |ok| game.say("AdEvent", "ad: privacy {s}", .{if (ok) "done" else "failed"}),
            .revenue => |r| game.say("AdEvent", "ad: {s} paid {d:.6} USD ({s})", .{ @tagName(r.format), r.revenue, r.precision.slice() }),
        };
    }

    fn identityEvents(game: *Game) void {
        while (game.id.poll()) |ev| switch (ev) {
            .play_games_code => |code| game.say("Identity", "pg: code {d} bytes", .{code.len}),
            .play_games_error => |why| game.say("Identity", "pg: {s}", .{why}),
            .game_center => game.say("Identity", "gc: signed", .{}),
            .game_center_error => |why| game.say("Identity", "gc: {s}", .{why}),
        };
    }

    // ---- loop ----------------------------------------------------------------------------------------------

    pub fn event(game: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .foreground => game.host_store.onForeground(game.coord, game.now_ms), // retry, re-query, reload prices
            .background => game.analytics.pump(game.now_ms),
            .pointer_down => |p| game.drag_y = p.y,
            .pointer_move => |p| if (game.drag_y) |last| {
                try game.scroll(ctx, p.position.y - last);
                game.drag_y = p.position.y;
            },
            .pointer_cancel => game.drag_y = null,
            .pointer_up => |p| {
                game.drag_y = null;
                if (p.type != .tap) return;
                try game.scroll(ctx, 0);
                const hit = try game.screen.hitTest(p.position.x, p.position.y, null) orelse return;
                if (hit == game.screen.runtime.find("BuyGems")) game.doBuy(options.consumable_id) //
                else if (hit == game.screen.runtime.find("BuyFund")) game.doBuy(options.non_consumable_id) //
                else if (hit == game.screen.runtime.find("Restore")) game.doRestore() //
                else if (hit == game.screen.runtime.find("ShowRewarded")) game.doShow(.rewarded) //
                else if (hit == game.screen.runtime.find("ShowInterstitial")) game.doShow(.interstitial) //
                else if (hit == game.screen.runtime.find("Privacy")) game.doPrivacy() //
                else if (hit == game.screen.runtime.find("SignIn")) game.doSignIn() //
                else game.doFirebase(hit);
            },
            else => {},
        }
    }

    pub fn tick(game: *Game, _: *host.app.Context, dt: f32) !void {
        game.ticks += 1;
        game.now_ms += @intFromFloat(dt * 1000);
        game.coord.tick(game.now_ms);
        game.host_store.pump(game.coord, game.now_ms);
        try store.serveLocal(game.coord, &game.server, game.now_ms);
        game.host_store.pump(game.coord, game.now_ms);
        game.storeEvents();
        try game.showButtons();
        game.controller.update(game.now_ms);
        game.adEvents();
        game.identityEvents();
        game.analytics.pump(game.now_ms);
        if (host.firebase.enabled) host.firebase.updateKeys(game.ticks, game.now_ms, false);
    }

    /// Applies the view and moves the rows by `dy` drawable pixels, clamped so the first row can sit below the top
    /// inset and the last above the bottom inset.
    fn scroll(game: *Game, ctx: *host.app.Context, dy: f32) !void {
        const m = ctx.metrics;
        game.metrics = m;
        game.screen.view = m.applyWithScaler(&game.screen.runtime, scaler);
        const scale = m.pixels[0] / canvas_width;
        const top = m.safe[1] / scale;
        const shown = m.pixels[1] / scale - top - m.safe[3] / scale;
        game.scroll_y = std.math.clamp(game.scroll_y - dy / scale, 0, @max(0, canvas_height - shown));
        try game.screen.node(0).setPositionOffset(.{ 0, top - game.scroll_y }); // 0: the root
    }

    fn solid(game: *Game, path: []const u8, tint: ui.draw.Color) !gpu.World {
        const rt = &game.screen.runtime;
        const info = try game.screen.read(rt.find(path).?);
        const origin = ui.layout.canvasToDevice(rt, .{ info.rect.x, info.rect.y });
        return .{ .solid = .{ .dst = .{ .x = origin[0], .y = origin[1], .w = info.rect.w * rt.scale, .h = info.rect.h * rt.scale }, .tint = tint } };
    }

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        try game.scroll(ctx, 0);
        const painted = try game.screen.frame();
        var below: [button_count]gpu.World = undefined;
        var n: usize = 0;
        inline for (rows) |r| if (r.button) {
            below[n] = try game.solid(r.name, .{ .r = 181, .g = 205, .b = 178, .a = 255 });
            n += 1;
        };
        const display: gpu.Frame = .{
            .below_ui = &below,
            .ui_commands = painted.list.commands,
            .ui_mask_table = painted.list.mask_table,
            .ui_canvas_scale = painted.canvas_scale,
            .text = .{ .engine = game.engine.apiEngine(), .uploads = painted.uploads },
            .clear = .{ .r = 24, .g = 24, .b = 36, .a = 255 },
        };
        _ = game.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &game.drawer, display);
    }

    const button_count = blk: {
        var count: usize = 0;
        for (rows) |r| count += @intFromBool(r.button);
        break :blk count;
    };

    pub fn quit(game: *Game, ctx: *host.app.Context) void {
        game.analytics.deinit();
        ctx.agent.removeScreen(&game.screen);
        game.screen.deinit();
        game.project.deinit();
        game.engine.deinit();
        game.drawer.deinit();
        a.destroy(game.coord);
    }
};
