# Recipes

Read this when you need copy-ready code for a common job. Every complete snippet here was compiled against GabKit main
in a scratch consumer copied from `templates/minimal`, and run where a run makes sense. Recipes 1 to 5 and 12 are the
engine App shape every new game uses ([game-loop.md](game-loop.md)); recipes 6 to 11 are written for a
`host.app.Callbacks` game. Their build lines and GabKit calls carry over to the engine App, except where the engine
owns the piece: UI screens (recipe 12, never recipe 9's own text engine), the dev tools (recipe 5) and the allocator
(`engine.appOf(ctx).gpa`, not `ctx.gpa`). Recipe 7, the zone, is shape-independent. Recipe 17 (rewind and replay) is
for engine games only.

Build lines in recipes 6 to 12 go in `createGame` (recipe 2), which `addGame` calls exactly once per profile: there
`game` is the module being built, `dep` that profile's host dependency, and `target` / `optimize` its arguments. Never
call `createGame` yourself (recipe 2's `test-engine` reuses the dev profile's module): each call builds another module
graph and host. `b.option` and `b.step` stay in `build()` (read an option into a file-level `var` before `addGame`); `addAssets`
called per profile shares one bake between the profiles (recipe 8).

Names like `mygame`, `Combat`, `stripes` are examples; keep the GabKit calls as they are.

## 1. New game from the template

```sh
cp -r <gabkit checkout>/templates/minimal mygame && cd mygame   # or gabkit/templates/minimal in the unpacked tarball
# build.zig.zon: rename .name; the first build rejects the old .fingerprint and prints the value to use
zig fetch --save=gabkit_host <url of the GabKit release tarball>   # or .path = "../gabkit/host" for a checkout
zig build dev            # in the background: the dev watcher builds, launches and relaunches the game
```

Proof: `.gk-dev/gk-dev wait build.zig` prints `"ok":true` and the window shows "Hello from GabKit". `zig build release`
builds the release profile into `zig-out/bin`. Add an `AGENTS.md` and a `CLAUDE.md` (`@AGENTS.md`) to the repo, then
split rules from the client (recipe 2).

## 2. Build file: rules apart from the client (`addGame`)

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

    // The whole game stepped through the engine without a window (links the host; not part of `test`). It reuses the
    // dev profile's module (gk_host already added): calling createGame again would repeat its bakes.
    const engine_tests = b.addTest(.{ .root_module = game.dev.root_module, .use_llvm = true });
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
    const game = b.createModule(.{
        .root_source_file = b.path("src/main.zig"), // imports gk_host, which addGame adds
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "rules", .module = rules }},
    });
    // Recipes 6 to 12 add their build lines here.
    return game;
}
```

Steps: `zig build dev` (watcher), `zig build dev-build`, `zig build check` (compile-only), `zig build release`, `zig build test` (rules, no SDL),
`zig build test-engine`, `zig build gk-ctl -- ARGS`, `zig build gk-ctl-bin`, `zig build gk-prof -- ARGS`, `zig build gk-prof-bin`. Keep the template's `.gitignore` (`.gk-dev*/`).
A game that already has its own `check` step passes `.check_step = null` to `addGame` (a second step of that name panics at
configure time) and wires the compile-only step in: `my_check.dependOn(game.check);`.
Install files the game reads beside its binary as `templates/minimal/build.zig` does (release and dev copies).

## 3. A World table and a system (rules)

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

A fixed array in the World (`cells: [64]Cell = @splat(.{})`) is written and hashed in full, all 64 slots, so give every
slot a value: a default on the field, never `undefined`. In Debug and ReleaseSafe the snapshot, the hash, the live
restart and the save writer panic on a bool, enum or union slot holding garbage (`gk_world: invalid tag 0xaa in union
...; undefined memory in the World?`). Or use a `List` or table, which write only live rows.

## 4. Save and restore, replay hash (rules tests)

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

Run: `zig build test`. Proof: the test summary, exit 0.

For a save file players keep, use the World save module (recipe 16): JSON matched by name that survives new builds.
The snapshot image is for rewinds, replays and dev tools within one build; restore it with
`world.snapshot.restoreWith(gpa, bytes, &w, &report, .{ .max_container_bytes = limit })`. `report.isClean()` says
whether any field was added, dropped, renamed or converted.

## 5. Engine game: `main.zig` with a tunable plugin and a zone

Add to `src/rules.zig`, replacing its `tick` (rules still import only `gabkit`):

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
    // Register before `ready` attaches the dev tools. Headless the plugin is inert, so no guard is needed.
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
`combat.speed_scale`. `draw` interpolates with `f.alpha` and the fixed `f.ctx.dt`; cosmetic animation that is not
tied to ticks uses `f.dt` (real seconds since the last frame).

## 6. Add a tunable (host callbacks)

`createGame`: `game.addImport("gk_devtools", dep.module("gk_devtools"));`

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
        // Until attach hands the Dev to the host, a failure frees it here. `ctx.dev` is `void` without agent control.
        errdefer if (comptime host.devtools.enabled) {
            if (ctx.dev == null) game.dev.deinit();
        } else game.dev.deinit();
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

With the engine App, register on the devtools plugin's `Dev` instead (recipe 5).

Proof: F1 shows `combat.damage_scale`; `gk-ctl set combat.damage_scale 1.5` replies with the staged value;
`gk-ctl get tune` lists it. With agent control off, every call is a no-op and `frame` returns null.

Tune by type (engine game): give a World field's type `pub const tune = ...` (the declaration `host.tune.register`
reads) and it appears in the Tunables window at its World path (`battle.haze`) with no registration. Reset uses the type's
field default.

Drive and check a World from a script or the shell (engine game): `gk-ctl world set battle.wave 3`,
`gk-ctl wait-until world battle.wave '>=' 3`, `gk-ctl expect query boss_alive` (register the query with
`engine.worldQuery(ctx, world, "boss_alive", fn)`; a query with an argument, `fn (*const World, Element) bool`, is
`gk-ctl expect query rune_ready fire`), or in a script
`.{ .wait_until = .{ .world = .{ .path = "battle.wave", .op = .ge, .value = 3 }, .timeout_frames = 600 } }`. A failure
reads `battle.wave is 2, expected >= 3`.

## 7. Add a profiler zone

```zig
pub fn tick(game: *Game, _: *host.app.Context, _: f32) !void {
    const zone = host.profiler.zone("game.battle");
    defer zone.end();
    game.battle.step();
}
```

Proof: `gk-ctl profile top` lists `game.battle`; a script budget on `zone:game.battle` passes.

## 8. Add an asset

`build.zig`:

```zig
// File level: the bake, for the install step and the shot gate (recipe 11).
var release_assets: ?host.gabkit_build.BakedAssets = null;

// In createGame. Both profiles share one bake; each gets a typed-id module that imports its own core.
const core_dep = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
const assets = host.gabkit_build.addAssets(b, core_dep, .{ .source = b.path("assets") });
game.addImport("assets", assets.zig_module); // typed ids
release_assets = assets; // either profile's result: both share one bake

// In build(), after addGame: every *.gkpack beside both profiles (`dev/assets`, and `assets` through `release_step`).
// The game's `Config.asset_root` is "../assets". Give each game's packs distinct names if one build.zig holds several games.
game.installAssets(b, release_assets.?);
b.getInstallStep().dependOn(game.release_step); // `zig build` installs the release binary and its packs
```

Put `assets/hero.png` in the asset root. In the game:

```zig
const assets = @import("assets");
var pack = try host.asset_pack.Pack.open(ctx.gpa, "main.gkpack"); // under the asset root ("../assets" on desktop), or in the APK
defer pack.close();
const hero = try pack.loadTexture(&game.drawer, assets.Texture.hero.id()); // hero.texture, .filter, .width, ...
// raw bytes instead: try pack.payload(assets.Texture.hero.id(), .texture)
// release at quit: game.drawer.releaseTexture(hero.texture)
```

Ids are generated from file names (`assets.Texture.hero`); never edit the generated module. Kinds, sidecars and packs:
`docs/assets.md`.

## 9. Add a UI screen (host callbacks)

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

`build.zig` (`createGame`):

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
if (game.dev.frame(ctx)) |overlay| { // the dev overlay from recipe 6; drop these lines without it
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
the screen through `host.ui_reload.Reload` instead ([ui.md](ui.md)). With the engine App, use recipe 12 instead: the screen
must be created with the `engine.ui` plugin's text engine, or the frame fails `BadAtlasId`.

## 10. Material shader with live reload

Copy `host/tests/consumer/materials/stripes.frag` as a start. Compile it into `materials/compiled` with the build option
below (`-Dregenerate-materials=true`) or `host/scripts/shaders.sh GLSLANG_SRC SPIRV_CROSS_SRC --material stripes.frag
--out materials/compiled`, and commit the output: a normal build needs no shader tools.

```zig
// build.zig, file level, set in build() before addGame:
var regenerate_materials = false;
//   regenerate_materials = b.option(bool, "regenerate-materials", "Recompile materials/*.frag") orelse false;

// createGame:
const stripes = host.addMaterialShader(b, dep, .{
    .name = "stripes",
    .compiled = "materials/compiled",
    .source = b.path("materials/stripes.frag"),
    .samplers = 1,
    .regenerate = regenerate_materials,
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

Draw with a material value on a sprite or layer. `stripes.Params` is generated from `materials/compiled/stripes.layout.zon`
(the shader's own block, written by `--material`), so its member names and offsets match the shader:

```zig
const m = gpu.Material.custom(game.material, stripes.Params{ .tint = .{ 1, 0, 0, 1 } }, 0, null);
```

On a UI node, name it in the screen instead: bake with `.material_layouts = &.{host.materialLayout(stripes)}` in
`addUiBake`, then `.materials = .{ .striped = .{ .shader = "stripes", .params = .{ .tint = "#ff0000" } } }` and
`.material = "striped"` on a sprite node (`host/tests/consumer/materials/ui/Stripes.ui.zon`).

Proof: edit the `.frag`, save, the frame changes; `gk-ctl get shaders` reports no error.

## 11. Add a shot to the gate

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

`build.zig`, in `build()` after `addGame`:

```zig
_ = host.addShotGate(b, game.release_dependency, .{
    .exe = game.release,
    .scenes = &.{.{ .name = "title", .script = b.path("shots/title.zon") }},
    .assets = &.{.{ .source = release_assets.?.pack(b, "main"), .dest = "main.gkpack" }}, // files the game reads at run time
});
```

Run `zig build check-shots`. The first run fails: `shot-diff` prints `no approved shot shots/approved/default/title.png`
and exits 2, and leaves the render in `zig-out/shots/current/default/title.png`. Read it, then ask the owner to approve.

## 12. Engine game: a UI screen

Recipe 9's `ui/Main.ui.zon` and its `addUiBake` lines in `createGame` (the bindings import is optional). The screen
lives in a client plugin: its `State` is at a stable address the App owns, and its hooks run in order around the
`engine.ui` plugin. `src/hud.zig`:

```zig
const host = @import("gk_host");
const engine = host.engine;

/// One screen, painted and registered with agent control by `engine.ui`. Add it after `engine.defaults`.
pub const Hud = struct {
    pub const transient = true; // marks state a snapshot skips; restore does not re-run start today (docs/engine.md)
    pub const State = struct {
        project: ?host.ui.Project = null,
        screen: ?host.ui.Screen = null,
    };

    pub fn start(s: *State, ctx: *engine.Ctx) !void {
        const hc = engine.host(ctx) orelse return; // no window: engine.ui has no text engine, so no screen
        const ui = ctx.get(engine.ui).?;
        // The plugin's own text engine: glyphs land in the atlas engine.ui uploads. Never a second host.text.Engine.
        const text = &ui.engine.?;
        _ = try text.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts[0..1], .size = 28 });
        const gpa = engine.appOf(ctx).gpa; // engine.Ctx has no gpa
        s.project = try host.ui.Project.load(gpa, @embedFile("game.uib"));
        errdefer {
            s.project.?.deinit();
            s.project = null;
        }
        s.screen = try s.project.?.create(gpa, "Main", .{ .pixels = hc.metrics.pixels, .engine = text.apiEngine() });
        errdefer {
            s.screen.?.deinit();
            s.screen = null;
        }
        const screen = &s.screen.?;
        const title = screen.node(screen.runtime.find("Title").?);
        try title.reserveText(32, null); // capacity at load, so later sets do not allocate
        try title.set(.text, .{ .literal = "Battle" });
        try ui.attach(ctx, screen, .{}); // paints it each frame and registers it: no addScreen
    }

    /// Plugins deinit in reverse add order, so this runs before engine.ui frees its text engine.
    pub fn deinit(s: *State, ctx: *engine.Ctx) void {
        if (s.screen) |*screen| {
            ctx.get(engine.ui).?.detach(ctx, screen);
            screen.deinit();
        }
        if (s.project) |*project| project.deinit();
        s.* = .{};
    }
};
```

In `main.zig`: `try app.add(@import("hud.zig").Hud);` after `engine.defaults` in `plugins`. Any
number of screens can be attached at once (the list grows on attach and keeps its capacity on detach; 16 are reserved, so
most games never allocate). A screen with textures passes
`.textures` and `.load` to `attach` ([game-loop.md](game-loop.md)).

Proof: `zig build release`, then `zig-out/bin/mygame --gk-script flows/ui.zon --gk-headless --gk-out artifacts` with a
script that waits, `expect`s `.text = .{ .path = "Title", .equals = "Battle" }` and takes a `shot`; exit 0 and the PNG
shows "Battle" at the top left. `zig build test-engine` still passes (the plugin stands down headless).

## 13. Prewarm text at load or on a locale change

A cold CJK layout costs about 0.7 ms per new glyph, so the first screen in a language hitches. Warm the atlas before the
screen opens, with the engine `engine.ui` owns (`const text = &ui.engine.?;`, as in recipe 12):

```zig
// At load: the Latin set plus every character the string table uses (the distinct characters of the
// concatenated strings; no need to dedupe). Blocks until resident, raster work spread over worker threads;
// `skipped` counts glyphs the atlas had no room for (0 when all fit).
const skipped = try text.prewarmSet(.{ .scripts = &.{.latin}, .glyphs = string_table_text, .lang = "ja" });

// Without stalling a frame (a loading bar or a locale switch): start, then poll once per frame.
try text.prewarmStart(.{ .glyphs = string_table_text, .lang = "ja" });
// each frame, until it returns .done:
if (try text.prewarmPoll(64) == .running) return; // each call is bounded
```

Use the language tag the screens use, and the style ids the screens use (`.styles = &.{ body, title }`; empty warms every
style). `.scale` matters only for bitmap styles. The glyphs are uploaded by the normal frame (`takeUploads`).
Proof: `zig build text-bench` in `ui/` prints the cold, prewarmed and async lines; a prewarmed first layout rasterizes nothing and
allocates about 3.5 KB. `prewarmSet` returns the number of glyphs the atlas had no room for (0 when all fit). Reserved labels (`reserveText` classes) rasterize inline on a miss, so prewarm their characters too.

## 14. Write a crowd of sprite instances from columns

For a `Layer.sprites` crowd (hundreds to ten thousands of sprites), fill the instance slice with `gpu.writeSprites`
from the columns the game already keeps (`Table.col()` slices), never one `SpriteInstance` per call:

```zig
// instances: []gpu.SpriteInstance, allocated once for the most rows (warm: zero allocation per frame)
const shadows = gpu.writeSprites(instances, .{
    .x = pos_x[0..n], .y = pos_y[0..n], .scale = scale[0..n], .live = alive[0..n],
}, .{ .offset = .{ 0, 2 }, .defaults = .{ .region = shadow_region } });
const bodies = gpu.writeSprites(instances[shadows..], .{
    .x = pos_x, .y = pos_y, .scale = scale, .region = frame, .flags = flip_bytes, .flash = flash, .live = alive,
}, .{ .order = y_sorted }); // rows in draw order; `order.len` rows must fit in the slice
layers[k] = .{ .sprites = .{ .sheet = sheet, .instances = instances[0 .. shadows + bodies] } };
```

- Empty columns repeat a default (`SpriteWrite.defaults`); `live` drops rows (free slots, a clip that is not playing).
- The output slice must hold every row, live or not. A `bool` column is a `flags` column through `std.mem.sliceAsBytes`.
- `gpu.writeSpritesSplit` routes rows with a non-zero mask byte to a second slice (dying enemies, a material layer).
- The writer pays off when the columns already exist: written by the sim, or World `Table.col()` slices. Do not copy an
  array of structs into columns per entity just to call it. A game whose state is an array of structs should write
  `SpriteInstance` directly in the loop it already runs (reading a row-struct array in sort order is what makes a plain
  loop slow, so sort first and read in order). Measured on the horde demo, whose entities are structs and whose `update`
  writes the render rows: the copy costs about 61 instructions per entity in `update`, `build` drops 1.13x at 400 to
  1000 enemies and 3.03x at 10,000, and `build` + `update` together is about 15% higher at 400 to 1000 and 35% lower
  at 10,000. Reference: `host/tools/horde.zig`, `docs/host.md` "Writing instances in bulk".
- A short column or output panics in every build mode; an empty `split.mask` splits nothing.

## 15. Bake each locale's glyphs ahead of time

Prewarming (recipe 13) still rasterizes on the device. For a CJK game, bake the glyphs instead: one pack per locale,
loaded before the locale switch, so the first screen in that language rasterizes nothing. Build lines (in `createGame`,
next to recipe 8's `addAssets`; `ui_dep` is the `gabkit_ui` dependency):

```zig
const assets = host.gabkit_build.addAssets(b, core_dep, .{
    .source = b.path("assets"),
    .ui_bake = ui_dep.artifact("ui-bake").getEmittedBin(),
    .glyph_bake = ui_dep.artifact("ui-glyph-bake").getEmittedBin(),
    .imports = &.{.{ .name = "gk_ui", .module = gk_ui }}, // what the generated bindings import
});
// install glyphs-<code>.gkpack beside main.gkpack, as recipe 8 does: assets.pack(b, "glyphs-ja")
```

`assets/ui/game.ui.import.zon` (the `.loc` path is from the asset root; `page_size` must equal the engine's
`atlas.page_size`, 1024 by default):

```zig
.{ .glyphs = .{ .loc = "loc/game.loc", .config = "glyphs.zon" } } // glyphs.zon: .{ .extra = "KMBT" } for idle suffixes
```

In the game, with the engine `engine.ui` owns (`const text = &ui.engine.?;`, recipe 12), before switching the language:

```zig
// In your state: glyphs: host.asset_pack.GlyphAtlases = .{ .allocator = gpa }. On shutdown call
// s.glyphs.deinit(text) before the UI deinits (it unloads its atlases and frees the packs; no takeUploads after it).
if (s.glyphs.switchTo(text, assets.Ui.game.id(), "ja")) |load| {
    std.log.info("ja glyphs: {s}", .{@tagName(load.status)});
} else |e| if (e != error.NotFound) return e; // NotFound: no atlas for this locale, it rasterizes at runtime
try bridge.switchTo(&ja_catalog, "ja", false); // the relayout hits the baked glyphs
```

Each frame, after the engine's `takeUploads`, call `s.glyphs.collect(text)`: it closes the previous locale's pack once
the engine stops borrowing it (at least two takes later, never while a layout drawn from it is alive). Never free a
pack the engine loaded yourself. Each bundle (`assets.Ui.*`) has its own atlas, in the locale's one pack (opened once
for every bundle); load each one the screen shows.

`load.status` is `.loaded`, or `.stale_raster` / `.page_size_mismatch` when the pack was baked by another GabKit
or for another page size: nothing breaks, those glyphs just rasterize at runtime. `text.stats().baked_hits` and
`.rasterized` show which path served a screen. The bake warns about characters no font covers (they rasterize with the
OS fallback font); `.strict = true` or `.strict_locales = .{ "en", "ja" }` in the `.glyphs` settings makes that an error
(the bake exits non-zero), so make shipped locales strict and keep pseudo and dev locales lenient. It fails when the glyphs need more than `.max_pages` pages. Docs: `docs/text.md#baked-glyph-atlases`,
`docs/assets.md#glyph-atlases`.

## 16. Save and resume a run (World save)

The World's saved view as the `world` module of a save envelope, with the App clock (`gk.app`), so a run resumes
after the app is killed. Mark the World and declare `Save`: the `engine.saves` default plugin then writes it on
`.background`, `.terminating` and quit (atomic, synchronous, skipped in driven runs, under the dev watcher, in replays and the
history view, after a failed tick, frame or event hook, and when nothing changed), and the game loads it in `start`:

```zig
pub const World = struct {
    pub const save = .{ .battle, .units };      // or `.all`; derived fields stay out
    battle: Battle = .{},
    units: world.Table(Unit, 512) = .{},
    flow: FlowField = .{},                       // rebuilt after a load
};
pub const Save = engine.save.WorldModule(World, .{ .version = 1 });   // declared in the game module: the plugin saves it

pub fn start(w: *World, ctx: *engine.Ctx) !void {
    buildNewRun(w, ctx);                         // the World a missing save starts from
    // World and clock, all or nothing; false: no save, a corrupt one (set aside by the store), a driven or dev-watcher
    // run, or the plugin is off. Catch the error, never `try`: a `try` fails the launch on every run. A save from a newer
    // build, one that does not apply or an unreadable one sets `load_failed` and stops the automatic saves; the game
    // decides: tell the player or copy the file aside, then `clearLoadFailure()`. After that the old file survives one
    // more save as `.bak` and is then gone.
    const saves = ctx.get(engine.saves).?;
    const loaded = saves.load(ctx) catch |err| blk: {
        std.log.warn("save not loaded: {s}", .{@errorName(err)});
        showSaveProblem(ctx, err);               // or copy saves/run.json aside
        saves.clearLoadFailure();
        break :blk false;
    };
    if (loaded) rebuildDerived(w);
}
```

`ctx.get(engine.saves).?.saveNow(ctx)` writes a checkpoint (a pause menu, a level end); `slot`, `on_background`,
`on_terminating`, `on_quit` and `enabled` are State fields, set in `plugins` after `add(engine.defaults)`. Delete any
save code of your own in `event` or `quit` when moving to the plugin. To write the document yourself (several modules, a
game on `host.app.Callbacks`, or no plugin), save at a frame boundary and load in `start`:

```zig
pub const World = struct {
    pub const save = .{ .battle, .units };      // or `.all`; derived fields stay out
    battle: Battle = .{},
    units: world.Table(Unit, 512) = .{},
    flow: FlowField = .{},                       // rebuilt after a load
};
const RunSave = gabkit.save.WorldModule(World, .{ .version = 1 });

pub fn start(w: *World, ctx: *engine.Ctx) !void {
    buildNewRun(w, ctx);                         // the World a missing save starts from
    var loaded = store.loadDoc("run") catch |e| switch (e) {
        error.NotFound => return,
        else => return e,
    };
    defer loaded.doc.deinit();
    var report: world.RestoreReport = .{};
    // World and clock, all or nothing. Only `start`'s ctx (another hook's panics); the World's allocator comes from
    // the App (`ctx.gpa`), not the document's.
    _ = try loaded.doc.applyApp(RunSave, ctx, &report, .{});
    rebuildDerived(w);
}

fn saveRun(ctx: *engine.Ctx) !void {            // on `.background`, a pause or a checkpoint; never per tick
    var doc = gabkit.save.Doc.init(gpa);         // any allocator
    defer doc.deinit();
    try doc.putApp(RunSave, ctx);
    try store.saveDoc("run", &doc);
}
```

Skip saves when the run is driven (a script, a recording, `--gk-seed`), under `zig build dev` (`engine.appOf(ctx).live`)
and after a failed tick, frame or event hook (`engine.appOf(ctx).aborted`, or `failure != null`). Test the resume: 300 ticks, `putApp` on a
headless App, a new App with `applyApp`, 300 more ticks, the same hash as a straight 600-tick run. Commit
`RunSave.lockEntry()` and `gabkit.save.AppModule` in the shape lock and bump `version` when the saved shape changes;
names migrate added, dropped, renamed and widened fields with no step. Docs: `docs/world.md#saves`,
`docs/formats/world-save.md`.

- Outside `start` (a checkpoint load from a menu), load on the App, or `applyApp(RunSave, ctx, &report, .{ .clock = false })`
  for the World alone; `applyWorld(RunSave, gpa, world, &report, .{})` takes the World's allocator and no clock.
- `Doc.put` and `putText` return `PutError` (`CorruptData` for module data nested deeper than 61 levels or text that is
  not JSON).
- **A custom migration step sees every number as `.number_string`**, never `.integer` or `.float`: `value == .integer`
  compiles, never matches, and the save is quarantined. Read with `gabkit.save.intOf(u64, v) ?u64` or `floatOf(f32, v)
  ?f32` and write with `try gabkit.save.setNumber(arena, slot, n)`. Audit old steps with `grep -rnE '== \.integer|\.integer\b|\.float\b'
  --include=*.zig src` (`docs/formats/save.md` "Numbers in custom steps").

## 17. Rewind a bug, fix the code, replay, hand over the repro

For an engine game under `zig build dev` (or `--gk-listen`): the World's last 30 s are kept, so a bug that took a minute
of play to reach is reproduced by replaying the same inputs on the fixed code. Needs `gk-ctl` (`zig build gk-ctl-bin`),
the game running with the watcher, and a game whose tick reads only the World and `ctx` (check once, step 1).

1. Prove the game replays exactly, once per game: `zig-out/bin/gk-ctl history verify`. Proof: `"deterministic":true`.
   `false` lists `mismatch.paths`: state outside the World decides ticks (a global, the clock, a platform random). Fix
   that first; replay cannot work until then.
2. Play until the bug shows, then go back before it: `gk-ctl rewind -300` (300 ticks back, or `rewind T`; it pauses). Proof: `gk-ctl get engine` has `history.in_history` true and the overlay says `IN HISTORY`.
   `gk-ctl step 10` walks forward from the log with the same frames and events.
3. Edit the code and save. The watcher rebuilds and restarts the game **in history**: it carries the World at the cursor
   and the input log up to the head, and waits paused. `.gk-dev/gk-dev wait FILE...` says `ok`, then `gk-ctl wait-ready`.
   Do not branch before this point (`resume`, a `gk-ctl world set` and the other input steps drop the future or are
   refused with `wrong_state`).
4. Replay the old inputs on the new code: `gk-ctl replay-to head`. Add `--stop-on-diverge` to stop at the first change.
5. Read the reply. `"diverged":null` means the World hashes matched at every carried image: the run did not change
   (the bug is not fixed, or it never touched the World). `"diverged":{"from":90,"to":145,"by":"hash"}` is the first
   interval where the World differs from the old run: the new behaviour starts there; `gk-ctl history diff T` lists the
   fields. `check_skipped` says the check did not run (a World type changed, or the repro came from another build):
   look at the World with `gk-ctl world get`, `shot` and `expect`. `stopped` means a record could not replay, for
   example "a logged edit did not apply".
6. To leave history and keep playing: `gk-ctl resume` (branches, drops the future; the reply has `branched_at`). To go back
   again before the bug: `rewind` starts a new pass.
7. To hand the repro to another session: `gk-ctl history save boss`. It writes `<--gk-out dir>/world/boss.gkimg`
   (the images and the whole log, no size budget). The other session builds with `zig build dev-build` and runs the dev
   binary with `--gk-restore PATH/boss.gkimg --gk-listen`: it opens paused at the oldest image, and `gk-ctl replay-to
   head` plays the recording on its build. Proof: the same `diverged` shape against that build.

Rules:
- **There is no `rewound` hook.** State a plugin or the game derives from the World (an index of units, UI motions,
  particles) is not rewound. Rebuild it from the World when you need it after a rewind, or keep it
  out of plugin state and read the World each frame; otherwise expect it stale.
- **A World tunable must be a plain World field** (`pub const tune` on a struct beside the tables). In history it waits
  until Play branches, so a tuning change cannot rewrite the past.
- **Dev-tool writes are undone in history.** A game command registered with `dev.command` that changes the World puts the
  World back at the cursor; only a branch (`resume`, `world set|spawn|despawn`) makes a change stick.
- A replay is muted and stops the voices it started; a rewind stops them all.
- Release, Android and iOS builds have none of this (it is compiled out). Depth, size and log: `Config.history`
  (`.seconds`, `.max_bytes`, `.log_bytes`), `--gk-history SECONDS` per run (0 turns it off), `HostOptions.history_seconds`
  and `history_mb` in `addGame`. Docs: `docs/dev-loop.md#rewind`, `docs/formats/history.md`, `docs/formats/agent-control.md`.

## 18. A stick and buttons (touch controls)

`gabkit.touch` turns `Event.finger` into a stick value and button edges; the World holds the pad, the rules keep the
charges. Needs `Config.fingers = .{}`; example: `host/example/touch` (`zig build touch-smoke`), doc: `docs/touch.md`.

```zig
const touch = gabkit.touch;

pub const config: engine.Config = .{ .title = "mygame", .width = 360, .height = 640, .hz = 30, .fingers = .{} };

// Units are layout units; the viewport says how many pixels one is.
pub const layout: touch.Layout = .{
    .sticks = &.{.{ .zone = .{ .anchor = .bottom_left, .w = 180, .h = 320 }, .rest = .{ .anchor = .bottom_left, .x = 90, .y = -90 } }},
    .buttons = &.{.{ .at = .{ .anchor = .bottom_right, .x = -60, .y = -70 }, .gate_on_empty = true }},
};

pub const World = struct {
    pad: touch.Pad(layout.sticks.len, layout.buttons.len) = .{}, // plain: hashed, saved and rewound with the World
    hero: gabkit.parts.Body = .{},
    charges: u8 = 2, // the rules own them; the pad mirrors them
};

fn viewport(pixels: [2]f32, safe: [4]f32) touch.Viewport {
    return .{ .size_px = pixels, .safe_px = safe, .unit_px = pixels[0] / 360 };
}

const steer: gabkit.parts.Steering = .{ .max_speed = 200, .max_force = 2000 };

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    world.pad.setCharges(0, world.charges, 0);
    if (engine.host(ctx)) |hc| {
        world.pad.setViewport(viewport(hc.metrics.pixels, hc.metrics.safe));
    } else world.pad.setViewport(viewport(.{ 360, 640 }, .{ 0, 0, 0, 0 })); // headless: no host, no metrics
}

pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void {
    switch (ev) {
        .resized => |m| world.pad.setViewport(viewport(m.pixels, m.safe)),
        .finger => |f| world.pad.feed(&layout, f),
        .back => engine.quit(ctx),
        else => {},
    }
}

pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    const input = world.pad.sample(&layout, ctx.dt); // once per tick; edges since the last sample
    const desired = input.sticks[0].value.scale(steer.max_speed); // -1..1, y down
    gabkit.parts.steering.apply(steer, &world.hero, desired.sub(world.hero.vel).scale(10), ctx.dt);
    for (0..input.buttons[0].presses) |_| {
        if (world.charges == 0) break;
        world.charges -= 1; // dash here
    }
    world.pad.setCharges(0, world.charges, 0);
}
```

Draw from `world.pad.visual(&layout)` (pixels). To keep the system back gesture off the pad on Android, pass
`pad.controlRegions(&layout, &buf)` to `host.gestures.setExclusion` after each `.resized` (it takes the slice as it is; only 200 dp per side edge, from the bottom, is honoured, see `host.gestures.applied()`). Proof: `zig build test` for the
rules (feed `Finger` values to `pad.feed` in a headless test) and a script with `finger_down`, `finger_move` and
`finger_up` steps plus `expect world` on the hero.

## 19. Cheats and tunables for play-testing a mechanic

Engine game. Do this in the same change as the mechanic, so the owner and other agents can reach it without playing ten
minutes first. Register: `give_gold N`, `set_level N`, `skip_time SECONDS`, `spawn KIND N` (an enum argument, so the
console lists the names), `win`, `lose`, and the tunables `god_mode`, `damage_taken`, `gold_gain`. Everything vanishes
without `agent-control` (the `dev.command` and `register` calls are empty stubs).

**Write the World in the command handler, and keep the switches in the World.** The handler runs at the frame boundary; the
rewind history compares the World's hash around it and cuts when it changed, so rewind, replay, `history verify` and the
`state.gkimg` of a play-test mark all include the cheat. A command that only records a request in plugin state for the tick
to apply leaves no trace the history can log, and a replay then loses the cheat. A multiplier is a tunable registered on a
World field (`&world.knobs`): a change is a cut too, it shows in the Tunables window, persists in `tune/overrides.json` and
appears in a mark's `tunables.txt`.

The example's World has `gold`, `level`, `clock`, `foes`, `outcome` and `knobs` fields.

```zig
const engine = host.engine;

pub const Kind = enum { grunt, brute, boss };

/// Switches and multipliers the rules read as `world.knobs`: they show in the Tunables window.
pub const Knobs = struct {
    god_mode: bool = false,
    damage_taken: f32 = 1,
    gold_gain: f32 = 1,
    pub const tune = .{
        .damage_taken = .{ .min = 0, .max = 10, .step = 0.1, .doc = "Damage the player takes." },
        .gold_gain = .{ .min = 0, .max = 100, .step = 0.5, .doc = "Gold earned." },
    };
};

pub const World = struct {
    gold: u32 = 0,
    level: u8 = 1,
    clock: f32 = 0,
    foes: u16 = 0,
    outcome: enum { playing, won, lost } = .playing,
    knobs: Knobs = .{},
};

/// A plugin: add it after `engine.defaults`. The commands write the World at the frame boundary.
pub const Cheats = struct {
    pub const State = struct { world: *World = undefined };

    pub fn start(s: *State, ctx: *engine.Ctx) !void {
        s.world = ctx.world(World);
        const dev = &ctx.get(engine.devtools).?.dev;
        try host.tune.register(dev, "cheat", &s.world.knobs);
        try dev.command("give_gold", giveGold, s, .{ .doc = "Add gold", .args = &.{"amount"} });
        try dev.command("set_level", setLevel, s, .{ .doc = "Jump to a level", .args = &.{"level"} });
        try dev.command("skip_time", skipTime, s, .{ .doc = "Move the clock on", .args = &.{"seconds"} });
        try dev.command("spawn_foe", spawnFoe, s, .{ .doc = "Add foes", .args = &.{ "kind", "count" } });
        try dev.command("win", win, s, .{ .doc = "Win this fight" });
        try dev.command("lose", lose, s, .{ .doc = "Lose this fight" });
    }

    fn giveGold(s: *State, amount: u32) void {
        s.world.gold +|= amount;
    }
    fn setLevel(s: *State, level: u8) void {
        s.world.level = level;
    }
    fn skipTime(s: *State, seconds: f32) void {
        s.world.clock += seconds;
    }
    fn spawnFoe(s: *State, kind: Kind, count: u16) void {
        _ = kind;
        s.world.foes +|= count; // the game's own spawn call goes here
    }
    fn win(s: *State) void {
        s.world.outcome = .won;
    }
    fn lose(s: *State) void {
        s.world.outcome = .lost;
    }
};
```

In the game: `pub fn plugins(app) !void { try app.add(engine.defaults); try app.add(Cheats); }`. Rules read `w.knobs`
(`god_mode`, `damage_taken`, `gold_gain`). Proof: in the console, `spawn_foe ` lists the kinds, `spawn_foe gurnt 1` logs
`Did you mean: spawn_foe grunt 1`, and `host/src/engine/headless_test.zig` ("play-test cheats") compiles and runs this code,
including a run with the history on that verifies, rewinds, replays and marks after the cheats. Then F8 saves a mark of the
moment (`docs/devtools.md` "Play-test mark"); after `--gk-restore state.gkimg`, `gk-ctl replay-to TICK` with the mark's
`tick` reaches it.
