# Recipes

Read this when you need copy-ready code for a common job. Every snippet here was compiled against GabKit (main, or main
plus the pending branches for the fenced ones) and run where a run makes sense. The full scratch games they come from
follow `templates/minimal` (main) and `host/example/engine/game.zig` (engine App).

Names like `mygame`, `Combat`, `stripes` are examples; keep the GabKit calls as they are.

## 1. New game from the template (main)

```sh
cp -r ~/ws/gabkit/templates/minimal mygame && cd mygame
# build.zig.zon: rename .name; the first build rejects the old .fingerprint and prints the value to use
zig fetch --save=gabkit_host <url of the GabKit release tarball>   # or .path = "../gabkit/host" for a checkout
zig build && zig-out/bin/minimal
```

Proof: the window shows "Hello from GabKit". Then split rules from the client (recipe 2).

## 2. Build file: rules apart from the client (main)

```zig
const std = @import("std");
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode") orelse .debug;
    const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    // The core package from the host's builder with the host's arguments: one copy of every core module.
    const core_dep = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const gabkit = core_dep.module("gabkit");

    // Rules: GabKit core and std only. `zig build test` runs them with no SDL.
    const rules = b.createModule(.{
        .root_source_file = b.path("src/rules.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gabkit", .module = gabkit }},
    });
    b.step("test", "Run the headless rules tests").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = rules })).step);

    const game = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_host", .module = dep.module("gk_host") },
            .{ .name = "gk_devtools", .module = dep.module("gk_devtools") },
            .{ .name = "rules", .module = rules },
        },
    });
    const exe = b.addExecutable(.{ .name = "mygame", .root_module = game });
    if (target.result.os.tag == .linux) {
        exe.use_lld = true;
        exe.use_llvm = true;
    }
    b.installArtifact(exe);
}
```

`src/main.zig` keeps the template's `main`, `panic` and `comptime` export blocks; the `Game` struct below grows with
the recipes.

## 3. Headless test of game logic (main)

```zig
//! src/rules.zig: GabKit core and std only.
const std = @import("std");
const gabkit = @import("gabkit");

pub const Battle = struct {
    rng: gabkit.Rng,
    hp: [8]i32 = @splat(100),

    pub fn init(seed: u64) Battle {
        return .{ .rng = gabkit.Rng.init(seed) };
    }

    pub fn step(battle: *Battle) void {
        const target = battle.rng.below(battle.hp.len);
        battle.hp[target] -= @intCast(1 + battle.rng.below(10));
    }
};

test "same seed, same battle" {
    var a: Battle = .init(42);
    var b: Battle = .init(42);
    for (0..600) |_| {
        a.step();
        b.step();
    }
    try std.testing.expectEqualSlices(i32, &a.hp, &b.hp);
}
```

Run: `zig build test`. Proof: the test summary, exit 0. The client seeds it with
`rules.Battle.init(ctx.agent_seed orelse <entropy>)` for a new run (a loaded save restores its own RNG state).

## 4. Add a tunable (main)

```zig
const gk = @import("gk_devtools");

const Combat = struct {
    damage_scale: f32 = 1.0,
    crit_chance: f32 = 0.05,

    pub const tune = .{
        .damage_scale = .{ .min = 0, .max = 4, .step = 0.05, .doc = "Multiplier on every hit." },
        .crit_chance = .{ .min = 0, .max = 1, .step = 0.01 },
    };
};

const Game = struct {
    combat: Combat = .{},
    dev: gk.Dev = .{},
    // ...

    pub fn init(game: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        // ... fields at their final address first
        try game.dev.init(ctx.gpa, .{});
        errdefer if (ctx.dev == null) game.dev.deinit();
        try gk.tune.register(&game.dev, "combat", &game.combat);
        try game.dev.attach(ctx);
    }

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        // ... after the game's own layers (game.layer[0..count]):
        if (game.dev.frame(ctx)) |overlay| {
            game.layer[count] = overlay;
            count += 1;
        }
    }
};
```

Proof: F1 shows `combat.damage_scale`; `gk-ctl set combat.damage_scale 1.5` replies with the staged value;
`gk-ctl get tune` lists it. With agent control off, every call is a no-op and `frame` returns null.

## 5. Add a profiler zone (main)

```zig
pub fn tick(game: *Game, _: *host.app.Context, _: f32) !void {
    const zone = host.profiler.zone("game.battle");
    defer zone.end();
    game.battle.step();
}
```

Proof: `gk-ctl profile top` lists `game.battle`; a script budget on `zone:game.battle` passes.

## 6. Add an asset (main)

`build.zig`:

```zig
const assets = host.gabkit_build.addAssets(b, core_dep, .{ .source = b.path("assets") });
game.addImport("assets", assets.zig_module); // typed ids
b.getInstallStep().dependOn(&b.addInstallBinFile(assets.pack(b, "main"), "main.gkpack").step);
```

Put `assets/hero.png` in the asset root. In the game:

```zig
const assets = @import("assets");
var pack = try host.asset_pack.Pack.open(ctx.gpa, "main.gkpack"); // beside the binary, or in the APK
defer pack.close();
const hero = try pack.loadTexture(&game.drawer, assets.Texture.hero.id()); // hero.texture, .filter, .width, ...
// raw bytes instead: try pack.payload(assets.Texture.hero.id(), .texture)
// release at quit: game.drawer.releaseTexture(hero.texture)
```

Ids are generated from file names (`assets.Texture.hero`); never edit the generated module. Kinds, sidecars and packs:
`docs/assets.md`.

## 7. Add a UI screen (main)

`ui/Main.ui.zon`:

```zig
.{
    .kind = .screen,
    .name = "Main",
    .canvas = .{ 360, 640 },
    .root = .{
        .name = "Main",
        .children = .{
            .{
                .name = "Title",
                .offset = .{ 20, 40 },
                .size = .{ .w = 320, .h = 40 },
                .text = .{ .style = "ui", .str = "Hello", .halign = .start, .valign = .center, .wrap = .none, .tint = "#FFFFFF" },
            },
        },
    },
}
```

`build.zig`:

```zig
// The UI package from the host's builder with the host's own arguments.
const ui_dep = dep.builder.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .renderer = false, .text = true });
const screens = host.gabkit_ui_build.addUiBake(b, ui_dep, .{ .project = b.path("ui"), .out_name = "game.uib" });
game.addImport("ui_bindings", screens.bindings); // typed node handles
game.addAnonymousImport("game.uib", .{ .root_source_file = screens.uib });
```

Game fields and code:

```zig
text: host.text.Engine,
project: ui.Project,
screen: ui.Screen,
layer: [2]gpu.Layer = undefined,

// init: the bytes, project and text engine outlive the screen.
game.text = try host.text.Engine.init(ctx.gpa, .failing, .{});
errdefer game.text.deinit();
_ = try game.text.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts[0..1], .size = 28 });
game.project = try ui.Project.load(ctx.gpa, @embedFile("game.uib"));
errdefer game.project.deinit();
game.screen = try game.project.create(ctx.gpa, "Main", .{ .pixels = ctx.metrics.pixels, .engine = game.text.apiEngine() });
errdefer game.screen.deinit();
try ctx.agent.addScreen(null, &game.screen);
const title = game.screen.node(game.screen.runtime.find("Title").?);
try title.reserveText(32, null); // capacity at load, so later sets do not allocate
try title.set(.text, .{ .literal = "Battle" });

// frame:
game.screen.view = ctx.metrics.apply(&game.screen.runtime);
const ui_frame = try game.screen.collectPaint(true);
game.layer[0] = .{ .ui = .{
    .commands = ui_frame.list.commands,
    .paint_table = ui_frame.list.paint_table,
    .mask_table = ui_frame.list.mask_table,
    .textures = &.{}, // a screen with textures fills a table: host/tools/tooltip-demo.zig
    .canvas_scale = ui_frame.canvas_scale,
} };
var count: usize = 1;
if (game.dev.frame(ctx)) |overlay| { // the dev overlay from recipe 4; drop these lines without it
    game.layer[count] = overlay;
    count += 1;
}
const display: gpu.Frame = .{ .layers = game.layer[0..count], .text = .capture(game.text.apiEngine()) };
_ = game.drawer.present(ctx.window, display) catch |failure| switch (failure) {
    error.SwapchainUnavailable => return,
    else => return failure,
};
host.agent.captureFrame(ctx, &game.drawer, display);

// quit: screen, then project, then text.
game.screen.deinit();
game.project.deinit();
game.text.deinit();
```

Proof: a script `shot` shows "Battle" at the top left; `gk-ctl tree` lists `Main/Title`. For live editing, load
the screen through `host.ui_reload.Reload` instead ([ui.md](ui.md)). With the engine App, attach the screen to the
`engine.ui` plugin instead of drawing it yourself ([game-loop.md](game-loop.md)).

## 8. Material shader with live reload (main)

Copy `host/tests/consumer/materials/stripes.frag` as a start. Compile it into `materials/compiled` with the build option
below (`-Dregenerate-materials=true`) or `host/scripts/shaders.sh GLSLANG_SRC SPIRV_CROSS_SRC --material stripes.frag
--out materials/compiled`, and commit the output: a normal build needs no shader tools.

```zig
// build.zig
const stripes = host.addMaterialShader(b, dep, .{
    .name = "stripes",
    .compiled = "materials/compiled",
    .source = b.path("materials/stripes.frag"),
    .samplers = 1,
    .regenerate = b.option(bool, "regenerate-materials", "Recompile materials/*.frag") orelse false,
});
game.addImport("stripes_material", stripes);
```

```zig
// game
const stripes = @import("stripes_material");
material: gpu.MaterialId,
shaders: if (host.shader_reload.enabled) host.shader_reload.Reload else void = undefined,

// init
try game.drawer.enableMaterials();
game.material = try game.drawer.registerMaterial(stripes.desc(gpu.MaterialDesc));
if (comptime host.shader_reload.enabled) {
    game.shaders = try .init(ctx.gpa, .{ .drawer = &game.drawer });
    try game.shaders.watchMaterial(.{ .id = game.material, .source = "materials/stripes.frag" });
    try game.shaders.attachAgent(&ctx.agent);
    game.shaders.driveFromHost();
}

// quit
if (comptime host.shader_reload.enabled) game.shaders.deinit();
```

Draw with a material value on a sprite or layer (`Params` is an `extern struct` of at most 64 bytes matching the
shader's uniform block):

```zig
const Params = extern struct { tint: [4]f32 };
const m = gpu.Material.custom(game.material, Params{ .tint = .{ 1, 0, 0, 1 } }, 0, null);
```

Proof: edit the `.frag`, save, the frame changes; `gk-ctl get shaders` reports no error.

## 9. Add a shot to the gate (main)

`shots/title.zon`:

```zig
.{
    .seed = 7,
    .steps = .{
        .{ .wait_frames = 30 },
        .{ .shot = "title.png" }, // must be <scene name>.png
        .quit,
    },
}
```

`build.zig`, after the executable:

```zig
_ = host.addShotGate(b, dep, .{
    .exe = exe,
    .scenes = &.{.{ .name = "title", .script = b.path("shots/title.zon") }},
    .assets = &.{.{ .source = assets.pack(b, "main"), .dest = "main.gkpack" }}, // files the game reads at run time
});
```

Run `zig build check-shots`. The first run fails with `no approved shot shots/approved/default/title.png` (exit 2) and
leaves the render in `zig-out/shots/current/default/title.png`: read it, then ask the owner to approve.

<!-- pending: d0-dev-profile -->
## 10. New game with `addGame` and the engine App

`build.zig`:

```zig
const std = @import("std");
const host = @import("gabkit_host");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const game = host.addGame(b, .{ .name = "mygame", .target = target, .create_game = createGame });
    b.installArtifact(game.release); // the default step builds the release profile

    // Headless rules tests: GabKit core only, no SDL. The core comes from the dev profile's host dependency.
    const core = game.dev_dependency.builder.dependency("gabkit", .{ .target = target, .optimize = .debug });
    const rules_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/rules.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{.{ .name = "gabkit", .module = core.module("gabkit") }},
    }) });
    b.step("test", "Run the headless rules tests").dependOn(&b.addRunArtifact(rules_tests).step);

    // The whole game stepped through the engine without a window (links the host; not part of `test`).
    const game_module = createGame(b, game.dev_dependency, target, .debug);
    game_module.addImport("gk_host", game.dev_dependency.module("gk_host"));
    const engine_tests = b.addTest(.{ .root_module = game_module, .use_llvm = true });
    b.step("test-engine", "Step the game headless through the engine").dependOn(&b.addRunArtifact(engine_tests).step);
}

/// Called once per profile with that profile's own host dependency, target and optimize mode.
fn createGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const rules = b.createModule(.{
        .root_source_file = b.path("src/rules.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gabkit", .module = core.module("gabkit") }},
    });
    return b.createModule(.{
        .root_source_file = b.path("src/main.zig"), // imports gk_host, which addGame adds
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "rules", .module = rules }},
    });
}
```

Steps: `zig build dev` (watcher), `zig build dev-build`, `zig build release`, `zig build test`, `zig build test-engine`.
Add `.gk-dev*/` to `.gitignore`.
<!-- /pending -->

<!-- pending: e1-world -->
## 11. Add a World table and a system

`src/rules.zig`:

```zig
const std = @import("std");
const gabkit = @import("gabkit");
const world = gabkit.world;

pub const hz = 30;

pub const Unit = struct {
    pos: [2]f32 = .{ 0, 0 },
    vel: [2]f32 = .{ 0, 0 },
    hp: i32 = 100,
};
const Units = world.Table(Unit, 1024);

pub const Shot = struct { from: Units.Id = .{ .index = 0, .generation = 0 }, damage: i32 = 0 };

pub const World = struct {
    units: Units = .{},
    shots: world.List(Shot, 256) = .{},
    rng: gabkit.Rng = .{}, // random state lives in the World, so snapshots carry it
    kills: u32 = 0,
};

pub fn start(w: *World, ctx: *world.Ctx) !void {
    w.rng = ctx.rng(.combat);
    for (0..32) |_| {
        _ = try w.units.add(.{
            .pos = .{ w.rng.float01() * 360, w.rng.float01() * 640 },
            .vel = .{ w.rng.float01() * 40 - 20, w.rng.float01() * 40 - 20 },
        });
    }
}

pub fn tick(w: *World, ctx: *world.Ctx) !void {
    move(w, ctx.dt);
    try fire(w);
    resolve(w);
}

/// A system is a plain function over the World; `tick` calls them in order.
fn move(w: *World, dt: f32) void {
    var it = w.units.rowsOf(.{ .pos, .vel });
    while (it.next()) |u| {
        u.pos.*[0] += u.vel.*[0] * dt;
        u.pos.*[1] += u.vel.*[1] * dt;
    }
}

fn fire(w: *World) !void {
    if (w.units.count() == 0 or !w.rng.chance(0.2)) return;
    const index = w.rng.below(w.units.capacity());
    const id = w.units.idAt(index) orelse return;
    _ = w.shots.push(.{ .from = id, .damage = w.rng.range(5, 20) }) catch return; // full: drop the shot this tick
}

fn resolve(w: *World) void {
    for (w.shots.col(.from), w.shots.col(.damage)) |from, damage| {
        const unit = w.units.get(from) orelse continue; // stale id: the unit is gone
        unit.hp.* -= damage;
        if (unit.hp.* <= 0) {
            _ = w.units.remove(from);
            w.kills += 1;
        }
    }
    w.shots.clear();
}
```

## 12. Save and restore, replay hash

In the same file (it is its own headless game: `World`, `start`, `tick` are its declarations):

```zig
const testing = std.testing;

fn run(seed: u64, ticks: u32) !u64 {
    var app = try world.App.headless(testing.allocator, .{ .seed = seed }, @This());
    defer app.deinit();
    try app.tick(ticks);
    return app.hash();
}

test "same seed and ticks give the same hash" {
    try testing.expectEqual(try run(7, 600), try run(7, 600));
    try testing.expect(try run(7, 600) != try run(8, 600));
}

test "snapshot and restore continue the same run" {
    var a = try world.App.headless(testing.allocator, .{ .seed = 3 }, @This());
    defer a.deinit();
    try a.tick(300);
    const image = try a.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(image);
    try a.tick(300);

    var b = try world.App.headless(testing.allocator, .{}, @This());
    defer b.deinit();
    var report: world.RestoreReport = .{};
    try b.restore(image, &report);
    try b.tick(300);
    try testing.expectEqual(a.hash(), b.hash());
}
```

For a save file, write `world.snapshot.writeAlloc(gpa, &w, .{ .game_build = N })` to disk with an atomic write (off the
tick), and restore with `world.snapshot.restoreWith(gpa, bytes, &w, &report, .{ .max_container_bytes = limit })`.
<!-- /pending -->

<!-- pending: e2-app -->
## 13. Engine game with a tunable plugin and a zone

Add to `src/rules.zig` (rules still import only `gabkit`):

```zig
/// Tuned values: plain data with `tune` hints. The engine holds them as a plugin's state; rules read them through
/// `ctx.get(Tuning)`, which is null in a plain headless run, so the defaults apply there.
pub const Tuning = struct {
    pub const State = Combat;
};
pub const Combat = struct {
    speed_scale: f32 = 1.0,
    pub const tune = .{ .speed_scale = .{ .min = 0, .max = 4, .step = 0.05, .doc = "Unit speed multiplier." } };
};

pub fn tick(w: *World, ctx: *world.Ctx) !void {
    const combat: Combat = if (ctx.get(Tuning)) |t| t.* else .{};
    move(w, ctx.dt * combat.speed_scale);
    try fire(w);
    resolve(w);
}
```

`src/main.zig`:

```zig
const std = @import("std");
const host = @import("gk_host");
const engine = host.engine;
const rules = @import("rules");

pub const panic = host.crash.panic;
comptime {
    engine.exportMobile(@This());
}

pub const config: engine.Config = .{ .title = "mygame", .width = 360, .height = 640, .hz = rules.hz };
pub const World = rules.World;
pub const tick = rules.tick;

pub fn plugins(app: *engine.App) !void {
    try app.add(engine.defaults);
    try app.add(rules.Tuning);
}

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    try rules.start(world, ctx);
    // Dev tools exist only with a window and agent control; register before `ready` attaches them.
    if (engine.host(ctx) != null)
        try host.tune.register(&ctx.get(engine.devtools).?.dev, "combat", ctx.get(rules.Tuning).?);
}

pub fn draw(world: *const World, f: *engine.Frame) !void {
    const zone = host.profiler.zone("game.draw_units");
    defer zone.end();
    f.clear = .{ .r = 22, .g = 26, .b = 38, .a = 255 };
    var it = world.units.rowsOf(.{ .pos, .vel });
    while (it.next()) |u| {
        const x = u.pos.*[0] + u.vel.*[0] * f.alpha * f.ctx.dt;
        const y = u.pos.*[1] + u.vel.*[1] * f.alpha * f.ctx.dt;
        try f.solid(x - 4, y - 4, 8, 8, .{ .r = 120, .g = 190, .b = 255, .a = 255 });
    }
}

pub fn event(_: *World, ctx: *engine.Ctx, ev: engine.Event) !void {
    if (ev == .back) engine.quit(ctx);
}

pub fn main(init: std.process.Init) !void {
    return engine.main(@This(), init);
}

test "the game ticks headless through the engine" {
    var h = try engine.headless(@This(), std.testing.allocator, .{ .seed = 7 });
    defer h.deinit();
    try h.tick(300);
    try std.testing.expect(h.ticks() == 300);
}
```

Proof: `zig build test` (rules, no SDL) and `zig build test-engine` pass; in the dev build F1 shows
`combat.speed_scale`.
<!-- /pending -->
