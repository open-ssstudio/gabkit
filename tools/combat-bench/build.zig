const std = @import("std");
const ui_build = @import("gabkit_ui");

// Two build modes only, fixed here: `check` and `test` run ReleaseSafe (assertions and overflow checks on, so a
// defect in the per-frame code fails loudly); `bench`, `run` and `siege` run ReleaseFast (what ships is what is timed).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The ReleaseSafe build also turns the host drawer's revision check on: the Siege HUD is cached and patched by
    // revision, and a stale-geometry bug there would otherwise be baked into the golden hashes. Bench is untouched.
    const safe = modules(b, target, .safe, true);
    const fast = modules(b, target, .fast, false);

    const check = executable(b, "combat-check", "src/check.zig", safe);
    const check_run = b.addRunArtifact(check);
    check_run.setCwd(b.path("."));
    check_run.has_side_effects = true;
    b.step("check", "Headless gate: replays, determinism, zero allocation per frame, caps (no GPU)").dependOn(&check_run.step);

    const tests = b.addTest(.{ .root_module = appModule(b, "src/tests.zig", safe) });
    const tests_run = b.addRunArtifact(tests);
    tests_run.setCwd(b.path("."));
    b.step("test", "Unit tests: rules, HUD, world recorder").dependOn(&tests_run.step);

    const app = executable(b, "sunward", "src/main.zig", fast);
    b.installArtifact(app);
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "bench", "bench", "Timed GPU gate against the committed baseline (--record, --shot-dir DIR)" },
        .{ "run", "relay", "Play the portrait battle in a window" },
        .{ "siege", "siege", "Play the 480-enemy siege in a window" },
    }) |entry| {
        const run = b.addRunArtifact(app);
        run.addArg(entry[1]);
        run.addPassthruArgs();
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.stdio = .inherit;
        b.step(entry[0], entry[2]).dependOn(&run.step);
    }

    // The siege's simulation alone on arrays and on World containers: ReleaseFast for the numbers, Debug for what a dev
    // build costs. It needs only the GabKit root module. `world-siege-exe` installs both binaries without running them,
    // so a timing run can be started on its own (`gk-bench-lock zig-out/bin/world-siege`).
    const exe_step = b.step("world-siege-exe", "Build and install world-siege and world-siege-debug without running them");
    for ([_]struct { []const u8, std.builtin.OptimizeMode, []const u8 }{
        .{ "world-siege", .fast, "Siege simulation alone, arrays vs World List/Table, ReleaseFast (--scales, --passes, --ticks, --phases)" },
        .{ "world-siege-debug", .debug, "The same in Debug" },
    }) |entry| {
        const kit = b.dependency("gabkit", .{ .target = target, .optimize = entry[1] });
        const exe = b.addExecutable(.{ .name = entry[0], .root_module = b.createModule(.{
            .root_source_file = b.path("src/world_bench.zig"),
            .target = target,
            .optimize = entry[1],
            .imports = &.{.{ .name = "gabkit", .module = kit.module("gabkit") }},
        }) });
        exe_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        run.has_side_effects = true;
        run.stdio = .inherit;
        b.step(entry[0], entry[2]).dependOn(&run.step);
    }
}

const Modules = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    gabkit: *std.Build.Module,
    host: *std.Build.Module,
    bindings: *std.Build.Module,
    uib: std.Build.LazyPath,
};

fn modules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, check_revision: bool) Modules {
    const kit = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const host_dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize, .@"check-revision" = check_revision });
    // The same arguments the host passes, so host and bindings share one gk_ui.
    const ui_dep = b.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .renderer = false, .text = true });
    const baked = ui_build.addUiBake(b, ui_dep, .{ .project = b.path("assets/hud"), .out_name = "hud.uib" });
    const gabkit = kit.module("gabkit");
    return .{
        .target = target,
        .optimize = optimize,
        .gabkit = gabkit,
        .host = host_dep.module("gk_host"),
        .bindings = baked.bindings,
        .uib = baked.uib,
    };
}

fn appModule(b: *std.Build, root: []const u8, m: Modules) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = m.target,
        .optimize = m.optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "gk_host", .module = m.host },
            .{ .name = "gabkit", .module = m.gabkit },
            .{ .name = "ui_bindings", .module = m.bindings },
        },
    });
    mod.addAnonymousImport("hud.uib", .{ .root_source_file = m.uib });
    return mod;
}

fn executable(b: *std.Build, name: []const u8, root: []const u8, m: Modules) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = appModule(b, root, m) });
}
