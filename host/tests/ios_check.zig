//! The iOS compile check of `zig build cross` (docs/host.md "Compile check on Linux"). Zig analyses only what a build
//! reaches, and the iOS-only bodies are reached only on iOS, so this root reaches every one of them: an engine game's
//! exported SDL callbacks (the host app, the engine plugins, the keyboard inset, the reduced-motion read) and the UIKit,
//! notification, StoreKit, Keychain and Game Center entry points that no callback calls by itself. It is compiled, never
//! linked: the Objective-C and Swift halves those entry points call need the iPhoneOS SDK.
const host = @import("gk_host");
const engine = host.engine;

pub const panic = host.crash.panic;

const Game = struct {
    pub const config: engine.Config = .{ .title = "GabKit iOS check" };
    pub const World = struct { ticks: u32 = 0 };

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
    }

    pub fn start(_: *World, _: *engine.Ctx) !void {}

    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.ticks += 1;
    }
};

comptime {
    engine.exportMobile(Game);
    _ = &host.keyboard.bottom;
    _ = &host.accessibility.refresh;
    _ = &host.share.text;
    _ = &host.haptics.start;
    _ = &host.haptics.play;
    _ = &host.power.start;
    // Exports the strong `gk_ios_notifications_enabled`; the archive also holds ios_optin.c's weak default.
    _ = &host.notifications.Notifications.start;
    _ = &host.notifications.Notifications.requestPermission;
    _ = &host.notifications.Notifications.defineChannel;
    _ = &host.notifications.Notifications.schedule;
    _ = &host.notifications.Notifications.cancel;
    _ = &host.notifications.Notifications.cancelAll;
    _ = &host.notifications.Notifications.poll;
    _ = &host.credentials.nativeBackend;
    _ = &host.credentials.nativeKeyBackend;
    _ = &host.credentials.Credentials.load;
    _ = &host.credentials.Credentials.store;
    _ = &host.credentials.Credentials.clear;
    _ = &host.credentials.Credentials.loadSaveKey;
    _ = &host.credentials.Credentials.storeSaveKey;
    _ = &host.identity.nativeBackend;
    _ = &host.identity.Identity.requestGameCenter;
    _ = &host.identity.Identity.poll;
    _ = &host.store.nativeBackend;
    _ = &host.store.Host.start;
    _ = &host.store.Host.refreshProducts;
    _ = &pumpStore;
    _ = &pumpIdentity;
    _ = &pumpCredentials;
}

// The pumps that submit to the platform are generic over the coordinator or session, so they are reached through these.
fn pumpStore(s: *host.store.Host, coord: *host.gk_store.Coordinator(.{}), now: u64) void {
    s.pump(coord, now);
}

fn pumpIdentity(i: *host.identity.Identity, session: *host.gk_auth.Session(.{}), now: u64) ?[]const u8 {
    return i.pump(session, now);
}

fn pumpCredentials(c: *host.credentials.Credentials, session: *host.gk_auth.Session(.{}), now: u64) void {
    c.pump(session, now);
}
