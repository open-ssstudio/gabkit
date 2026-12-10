//! Device settings at the per-user directory: `load` and `save` for a `gk_save.Settings(Module)` type. The file is
//! `device/<id>.json` beside `saves/`, in the directory the saves plugin uses (`State.root`, or `SDL_GetPrefPath`).
//!
//! A driven run (`Context.driven`) and a headless run with no `State.root` read nothing and write nothing: `load` answers the
//! defaults as `.fresh`, so a script gives the same result on every machine. `save` also does nothing while a logged event is
//! replayed or the World is held in the past (`App.past`, `App.inHistory`): the change was written when it first happened. The
//! call is synchronous and small; call `save` when the player changes a setting, not every frame.

const std = @import("std");
const saves = @import("saves.zig");
const app_mod = @import("app.zig");
const Ctx = app_mod.Ctx;
const appOf = app_mod.appOf;
const hostOf = app_mod.hostOf;

/// The saves root in force, or null for the per-user directory; false when this run must not touch the disk.
fn available(ctx: *Ctx, root: *?[]const u8) bool {
    if (ctx.get(saves)) |s| root.* = s.root;
    if (hostOf(ctx) == null and root.* == null) return false;
    return !saves.State.driven(ctx);
}

/// Reads the settings of `Settings` (a `gk_save.Settings(Module)` type). See `gk_save.settings.Outcome`.
pub fn load(comptime Settings: type, ctx: *Ctx) !Settings.Loaded {
    var root: ?[]const u8 = null;
    if (!available(ctx, &root)) return .{ .value = .{}, .outcome = .fresh };
    const rt = try saves.openRuntimeAt(appOf(ctx), root);
    defer rt.destroy();
    return Settings.load(rt);
}

/// Writes the settings atomically. Does nothing in a run that must not touch the disk.
pub fn save(comptime Settings: type, ctx: *Ctx, value: Settings.Data) !void {
    var root: ?[]const u8 = null;
    const app = appOf(ctx);
    if (app.past or app.inHistory() or !available(ctx, &root)) return;
    const rt = try saves.openRuntimeAt(appOf(ctx), root);
    defer rt.destroy();
    try Settings.save(rt, value);
}
