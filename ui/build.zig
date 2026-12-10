const std = @import("std");

/// Whether this package's GabKit dependency has mesh support (the glTF baker: fetches cgltf and meshoptimizer). The
/// `mesh` option of this package, default on only when it is the root package. A project that bakes glTF files passes
/// `.mesh = true` to both `gabkit_ui` and `gabkit` and gets one instance of each module; one that only needs the baker
/// can instead pass `.baker` to `addAssets` (docs/3d.md "Libraries").
fn meshOn(b: *std.Build) bool {
    // Read from the arguments this package was given (not `b.option`, which may be declared once), so this also works
    // from `addUiBake`, which runs in the consumer's build after this package's own build function.
    const o = b.user_input_options.get("mesh") orelse return b.isRoot();
    return switch (o) {
        .flag => true,
        .scalar => |v| std.mem.eql(u8, v, "true"),
        else => false,
    };
}

/// Whether the consumer asked for the animation runtime (`.anim3d = true`, never on by default here): a project that draws
/// skinned meshes with `gk_anim3d` and the host passes it to `gabkit_ui` and `gabkit` alike.
fn anim3dOn(b: *std.Build) bool {
    const o = b.user_input_options.get("anim3d") orelse return false;
    return switch (o) {
        .flag => true,
        .scalar => |v| std.mem.eql(u8, v, "true"),
        else => false,
    };
}

/// Every GabKit dependency of this package must use the same options, or the build holds two copies of its modules.
/// The option is left out when false: a different option set would be a second instance of the dependency next to the
/// one a consuming build already holds.
fn gabkitDep(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Dependency {
    if (meshOn(b) and anim3dOn(b)) return b.dependency("gabkit", .{ .target = target, .optimize = optimize, .mesh = true, .anim3d = true });
    if (meshOn(b)) return b.dependency("gabkit", .{ .target = target, .optimize = optimize, .mesh = true });
    return b.dependency("gabkit", .{ .target = target, .optimize = optimize });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = b.option(bool, "mesh", "Build GabKit's glTF mesh baker (fetches cgltf and meshoptimizer; default: on for the root package)");
    _ = b.option(bool, "anim3d", "Build GabKit's gk_anim3d runtime in the GabKit instance this package uses (so a consumer shares one set of modules with it; default: off)");
    // `suite/build.zig` passes `.suite = true` so the root-only steps (tests, tools, demos) exist although this package is a
    // dependency there: the whole suite then runs as one build graph with one cache.
    const suite = b.option(bool, "suite", "Define this package's root-only steps when it is a dependency (set by suite/build.zig)") orelse false;
    const as_root = b.isRoot() or suite;
    const gabkit = gabkitDep(b, target, optimize);
    const ui = b.addModule("gk_ui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_hash", .module = gabkit.module("gk_hash") },
            .{ .name = "gk_motion", .module = gabkit.module("gk_motion") },
            .{ .name = "gk_dmath", .module = gabkit.module("gk_dmath") },
            .{ .name = "gk_rng", .module = gabkit.module("gk_rng") },
        },
    });
    const renderer_enabled = b.option(bool, "renderer", "Build the raylib backend, ui-shot and the text demo") orelse as_root;
    const text_engine = addText(b, target, optimize, ui, renderer_enabled, as_root);
    const renderer = if (renderer_enabled) addRenderer(b, ui) else null;
    _ = b.addModule("gk_ui_shot_view", .{
        .root_source_file = b.path("tools/shot_view.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_ui", .module = ui }},
    });
    const controls = b.addModule("gk_ui_controls", .{
        .root_source_file = b.path("src/controls/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_ui", .module = ui },
            .{ .name = "gk_ui_policy", .module = gabkit.module("gk_ui_policy") },
        },
    });
    const fx = b.addModule("gk_ui_fx", .{
        .root_source_file = b.path("src/fx/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_ui", .module = ui },
            .{ .name = "gk_particles", .module = gabkit.module("gk_particles") },
            .{ .name = "gk_anim", .module = gabkit.module("gk_anim") },
            .{ .name = "gk_motion", .module = gabkit.module("gk_motion") },
            .{ .name = "gk_rng", .module = gabkit.module("gk_rng") },
        },
    });
    if (!as_root) return;

    const tests = b.step("test", "Run UI format, bake, runtime and renderer tests");
    const controls_tests = b.step("test-controls", "Run the editing model and the text input control");
    const controls_run = &b.addRunArtifact(b.addTest(.{ .root_module = controls })).step;
    tests.dependOn(controls_run);
    controls_tests.dependOn(controls_run);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fx })).step);
    if (renderer) |render| tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = render })).step);
    if (text_engine) |step| tests.dependOn(step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ui })).step);
    const bake = tool(b, ui, "ui-bake", "tools/bake.zig");
    b.installArtifact(bake);
    const glyph_bake: ?*std.Build.Step.Compile = if (b.modules.get("gk_ui_text")) |shaped| glyphBakeTool(b, ui, shaped) else null;
    addAssetTests(b, gabkit, ui, bake, glyph_bake, tests);
    b.installArtifact(tool(b, ui, "ui-reload-check", "tools/reload_check.zig"));

    const consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test", "--summary", "all" });
    consumer.setCwd(b.path("tests/consumer"));
    consumer.has_side_effects = true;
    b.step("test-consumer", "Test the dependent UI bake API").dependOn(&consumer.step);
    tests.dependOn(&consumer.step);

    // Benchmarks share a fixed ReleaseFast build.
    const fast_gabkit = gabkitDep(b, target, .ReleaseFast);
    const fast_ui = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "gk_hash", .module = fast_gabkit.module("gk_hash") },
            .{ .name = "gk_motion", .module = fast_gabkit.module("gk_motion") },
            .{ .name = "gk_dmath", .module = fast_gabkit.module("gk_dmath") },
            .{ .name = "gk_rng", .module = fast_gabkit.module("gk_rng") },
        },
    });
    fast_ui.addImport("gk_ui_text_api", b.modules.get("gk_ui_text_api").?);
    if (b.modules.get("gk_ui_text")) |shaped| {
        addHostTools(b, tests, bake, glyph_bake.?, ui, fast_ui, shaped, renderer);
        const input_run = addControlsTest(b, bake, ui, controls, shaped);
        tests.dependOn(input_run);
        controls_tests.dependOn(input_run);
    }
}

fn addControlsTest(b: *std.Build, bake: *std.Build.Step.Compile, ui: *std.Build.Module, controls: *std.Build.Module, shaped: *std.Build.Module) *std.Build.Step {
    const fixture = b.addRunArtifact(bake);
    fixture.addDirectoryArg(b.path("src/controls/testdata"));
    // The directory argument is not hashed by content: every source in it is a file input, so an edit or a new file rebakes.
    const data = "src/controls/testdata";
    const io = b.graph.io;
    const root = b.root.join(b.allocator, data) catch @panic("out of memory");
    const dir = root.openDir(io, ".", .{ .iterate = true }) catch @panic("cannot read src/controls/testdata");
    defer dir.close(io);
    b.dependOnDirectoryMetadata(b.path(data));
    var walker = dir.walkSelectively(b.allocator) catch @panic("out of memory");
    defer walker.deinit();
    while (walker.next(io) catch @panic("cannot read src/controls/testdata")) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".ui.zon"))
            fixture.addFileInput(b.path(b.fmt("{s}/{s}", .{ data, entry.path })));
    }
    fixture.addArg("-o");
    const blob = fixture.addOutputFileArg("input.uib");
    fixture.addArg("--fonts");
    fixture.addFileArg(b.path("src/controls/testdata/fonts.zon"));
    const module = b.createModule(.{
        .root_source_file = b.path("src/controls/text_input_test.zig"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .imports = &.{
            .{ .name = "gk_ui", .module = ui },
            .{ .name = "gk_ui_text", .module = shaped },
            .{ .name = "gk_ui_controls", .module = controls },
        },
    });
    module.addAnonymousImport("input.uib", .{ .root_source_file = blob });
    module.addAnonymousImport("input.fonts.zon", .{ .root_source_file = blob.dirname().path(b, "input.uib.fonts.zon") });
    return &b.addRunArtifact(b.addTest(.{ .root_module = module })).step;
}

const default_ui_extensions: []const []const u8 = &.{
    ".png",  ".jpg",  ".jpeg", ".webp", ".bmp",
    ".tga",  ".dds",  ".fnt",  ".ttf",  ".otf",
    ".ttc",  ".zon",  ".json",
};

pub const UiBakeOptions = struct {
    /// A common input directory containing the UI sources and every asset they reference.
    project: std.Build.LazyPath,
    /// Case-sensitive file suffixes to stage. Null stages files of every type.
    include_extensions: ?[]const []const u8 = default_ui_extensions,
    /// Case-sensitive file suffixes to skip, taking precedence over include_extensions.
    exclude_extensions: []const []const u8 = &.{},
    out_name: []const u8,
    fonts: ?std.Build.LazyPath = null,
    palette: ?std.Build.LazyPath = null,
    /// A `names.zon` for `ui-bake --rich-names`: the icons of `<icon=name/>` (each `.value` is a PNG path relative to `project`),
    /// plus rich styles and text effects. Without it a rich string may not name an icon.
    rich_names: ?std.Build.LazyPath = null,
    /// Layout files of the game's material shaders (`NAME.layout.zon`; `host.materialLayout(material_module)` gives one from
    /// `addMaterialShader`), so a document's `.materials` may name those shaders. A recompiled shader bakes the screens again.
    material_layouts: []const std.Build.LazyPath = &.{},
    verify: bool = false,
};

pub const UiBake = struct {
    uib: std.Build.LazyPath,
    font_sidecar: ?std.Build.LazyPath,
    binding_source: std.Build.LazyPath,
    bindings: *std.Build.Module,
};

/// Run the native tools even when the dependency's runtime module targets another platform.
pub fn addUiBake(b: *std.Build, dep: *std.Build.Dependency, options: UiBakeOptions) UiBake {
    if (options.out_name.len == 0 or std.mem.indexOfAny(u8, options.out_name, "/\\:") != null or
        !std.mem.endsWith(u8, options.out_name, ".uib")) @panic("addUiBake out_name must be a .uib filename");
    const ui = dep.module("gk_ui");
    const ui_build = dep.builder;
    const native = b.graph.host;
    const gabkit = gabkitDep(ui_build, native, .debug);
    // The dependency's contract imports `gk_numfmt` for its own target. Natively built tools take a native copy: an aarch64
    // numfmt inside the x86_64 Debug bake tool fails in the self-hosted backend (an Android arm64 Debug host bakes its devtools skin).
    const contract = if (ui.resolved_target.?.query.eql(native.query)) dep.module("gk_ui_text_api") else ui_build.createModule(.{
        .root_source_file = dep.path("src/text_api.zig"),
        .imports = &.{.{ .name = "gk_numfmt", .module = gabkit.module("gk_numfmt") }},
    });
    const tools_ui = ui_build.createModule(.{
        .root_source_file = dep.path("src/root.zig"),
        .target = native,
        .optimize = .debug,
        .imports = &.{
            .{ .name = "gk_hash", .module = gabkit.module("gk_hash") },
            .{ .name = "gk_motion", .module = gabkit.module("gk_motion") },
            .{ .name = "gk_dmath", .module = gabkit.module("gk_dmath") },
            .{ .name = "gk_rng", .module = gabkit.module("gk_rng") },
            .{ .name = "gk_ui_text_api", .module = contract },
        },
    });

    // Stage a content-keyed directory so the tools' directory arguments track all inputs.
    const snapshot = stageProject(b, options) catch |err|
        std.debug.panic("addUiBake could not read {f}: {s}", .{ options.project, @errorName(err) });
    const run = b.addRunArtifact(tool(ui_build, tools_ui, "ui-bake", "tools/bake.zig"));
    run.addDirectoryArg(snapshot);
    run.addArg("-o");
    const uib = run.addOutputFileArg(options.out_name);
    run.addArg("--emit-zig");
    const source = run.addOutputFileArg("bindings.zig");
    if (options.fonts) |fonts| {
        run.addArg("--fonts");
        run.addFileArg(fonts);
    }
    if (options.palette) |palette| {
        run.addArg("--palette");
        run.addFileArg(palette);
    }
    if (options.rich_names) |names| {
        run.addArg("--rich-names");
        run.addFileArg(names);
    }
    for (options.material_layouts) |layout| {
        run.addArg("--material-layout");
        run.addFileArg(layout);
    }
    if (options.verify) run.addArg("--verify");
    return .{
        .uib = uib,
        .font_sidecar = if (options.fonts != null) uib.dirname().path(b, b.fmt("{s}.fonts.zon", .{options.out_name})) else null,
        .binding_source = source,
        .bindings = b.createModule(.{
            .root_source_file = source,
            .target = ui.resolved_target,
            .optimize = ui.optimize,
            .imports = &.{.{ .name = "gk_ui", .module = ui }},
        }),
    };
}

fn stageProject(b: *std.Build, options: UiBakeOptions) !std.Build.LazyPath {
    const source = options.project;
    const copy = b.addWriteFiles();
    const filters: std.Build.Step.WriteFile.CopyDirectoryOptions = .{
        .include_extensions = options.include_extensions,
        .exclude_extensions = options.exclude_extensions,
    };
    const root = switch (source) {
        .src_path => |p| try p.owner.root.join(b.allocator, p.sub_path),
        .dependency => |p| try p.dependency.builder.root.join(b.allocator, p.sub_path),
        .cwd_relative => |path| std.Build.Cache.Path.initCwd(path),
        .relative => |p| switch (p.base) {
            .cwd => std.Build.Cache.Path.initCwd(p.sub_path),
            .build_root => try b.root.join(b.allocator, p.sub_path),
            else => return copy.addCopyDirectory(source, "project", filters),
        },
        .generated => return copy.addCopyDirectory(source, "project", filters),
    };

    const io = b.graph.io;
    const dir = try root.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(b.allocator);
    defer walker.deinit();
    errdefer while (walker.stack.items.len != 0) walker.leave(io);
    b.dependOnDirectoryMetadata(source);
    var files: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            const excluded_directories = [_][]const u8{ ".git", ".zig-cache", "zig-pkg", "zig-out", "bin", "obj" };
            for (excluded_directories) |excluded| {
                if (std.mem.eql(u8, entry.basename, excluded)) break;
            } else {
                b.dependOnDirectoryMetadata(source.path(b, entry.path));
                try walker.enter(io, entry);
            }
        } else if (entry.kind == .file and !std.mem.eql(u8, entry.basename, ".git")) {
            if (matchesSuffix(entry.basename, filters.exclude_extensions)) continue;
            if (filters.include_extensions) |included| {
                if (!matchesSuffix(entry.basename, included)) continue;
            }
            try files.append(b.allocator, b.dupe(entry.path));
        }
    }
    std.mem.sortUnstable([]const u8, files.items, {}, struct {
        fn lessThan(_: void, a: []const u8, z: []const u8) bool {
            return std.mem.lessThan(u8, a, z);
        }
    }.lessThan);
    for (files.items) |path| _ = copy.addCopyFile(source.path(b, path), path);
    return copy.getDirectory();
}

fn matchesSuffix(name: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |suffix| if (std.mem.endsWith(u8, name, suffix)) return true;
    return false;
}

fn addHostTools(b: *std.Build, tests: *std.Build.Step, bake: *std.Build.Step.Compile, glyph_bake: *std.Build.Step.Compile, ui: *std.Build.Module, fast_ui: *std.Build.Module, shaped: *std.Build.Module, renderer: ?*std.Build.Module) void {
    const fast_text = b.createModule(textOptions(b, fast_ui.resolved_target.?, .ReleaseFast, shaped.import_table.get("gk_ui_text_api").?, shaped.import_table.get("text_native").?));
    const bench = tool(b, fast_ui, "ui-bench", "tools/bench.zig");
    bench.root_module.addImport("gk_ui_text", fast_text);
    b.installArtifact(bench);
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    b.step("bench", "Run the UI benchmark or twin check").dependOn(&bench_run.step);

    const glyph_run = b.addRunArtifact(glyph_bake);
    glyph_run.addPassthruArgs();
    b.step("glyph-bake", "Bake one glyph atlas per locale from a UI bundle and its locale catalogs").dependOn(&glyph_run.step);

    const fixture = b.addRunArtifact(bake);
    fixture.addDirectoryArg(b.path("tools/testdata/host"));
    for ([_][]const u8{ "Alias.ui.zon", "List.ui.zon", "Row.ui.zon" }) |file|
        fixture.addFileInput(b.path(b.fmt("tools/testdata/host/{s}", .{file})));
    fixture.addArg("-o");
    const fixture_blob = fixture.addOutputFileArg("host.uib");
    fixture.addArg("--emit-zig");
    const fixture_bindings = fixture.addOutputFileArg("host_bindings.zig");
    fixture.addArg("--fonts");
    fixture.addFileArg(b.path("tools/testdata/host/fonts.zon"));
    const example = b.createModule(.{
        .root_source_file = b.path("tools/host_test.zig"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .imports = &.{ .{ .name = "gk_ui", .module = ui }, .{ .name = "gk_ui_text", .module = shaped }, .{ .name = "gk_ui_shot_view", .module = b.modules.get("gk_ui_shot_view").? } },
    });
    example.addAnonymousImport("host.uib", .{ .root_source_file = fixture_blob });
    example.addAnonymousImport("host.fonts.zon", .{ .root_source_file = fixture_blob.dirname().path(b, "host.uib.fonts.zon") });
    example.addAnonymousImport("host_bindings", .{ .root_source_file = fixture_bindings, .imports = &.{.{ .name = "gk_ui", .module = ui }} });
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = example })).step);
    const rich_fixture = b.addRunArtifact(bake);
    rich_fixture.addDirectoryArg(b.path("tools/testdata/rich"));
    rich_fixture.addFileInput(b.path("tools/testdata/rich/Rich.ui.zon"));
    rich_fixture.addFileInput(b.path("tools/testdata/rich/Gold.ui.zon"));
    rich_fixture.addFileInput(b.path("tools/testdata/rich/gem.png"));
    rich_fixture.addArg("-o");
    const rich_blob = rich_fixture.addOutputFileArg("rich.uib");
    rich_fixture.addArg("--rich-names");
    rich_fixture.addFileArg(b.path("tools/testdata/rich/names.zon"));
    rich_fixture.addArg("--fonts");
    rich_fixture.addFileArg(b.path("tools/testdata/rich/fonts.zon"));
    example.addAnonymousImport("rich.uib", .{ .root_source_file = rich_blob });

    // Text effects through a real engine: the hook, the built-ins and the byte-identity of paint without them.
    const text_fx_module = b.createModule(.{
        .root_source_file = b.path("tools/text_fx_test.zig"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .imports = &.{
            .{ .name = "gk_ui", .module = ui },
            .{ .name = "gk_ui_text", .module = shaped },
            .{ .name = "gk_ui_fx", .module = b.modules.get("gk_ui_fx").? },
        },
    });
    text_fx_module.addAnonymousImport("rich.uib", .{ .root_source_file = rich_blob });
    text_fx_module.addAnonymousImport("arabic.ttf", .{ .root_source_file = b.path("src/text/testdata/arabic.ttf") });
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = text_fx_module })).step);

    // A loc key in a .ui.zon text node renders the translation: catalogs baked by gk-loc-bake from the GabKit fixture.
    {
        const gabkit = gabkitDep(b, ui.resolved_target.?, ui.optimize.?);
        const loc_baker = gabkit.namedLazyPath("gk-loc-bake");
        const loc_fixture = b.addRunArtifact(bake);
        loc_fixture.addDirectoryArg(b.path("tools/testdata/loc"));
        loc_fixture.addFileInput(b.path("tools/testdata/loc/Loc.ui.zon"));
        loc_fixture.addArg("-o");
        const loc_blob = loc_fixture.addOutputFileArg("loc.uib");
        loc_fixture.addArg("--fonts");
        loc_fixture.addFileArg(b.path("tools/testdata/loc/fonts.zon"));
        const loc_bake = b.addRunFile(loc_baker);
        loc_bake.addDirectoryArg2(gabkit.path("tests/fixtures/loc/src"), .{ .make_absolute = true });
        const loc_out = loc_bake.addOutputDirectoryArg2("loc", .{});
        const loc_test = b.createModule(.{
            .root_source_file = b.path("tools/loc_test.zig"),
            .target = ui.resolved_target.?,
            .optimize = ui.optimize.?,
            .imports = &.{
                .{ .name = "gk_ui", .module = ui },
                .{ .name = "gk_ui_text", .module = shaped },
                .{ .name = "gk_loc", .module = gabkit.module("gk_loc") },
            },
        });
        loc_test.addAnonymousImport("loc.uib", .{ .root_source_file = loc_blob });
        loc_test.addAnonymousImport("loc.fonts.zon", .{ .root_source_file = loc_blob.dirname().path(b, "loc.uib.fonts.zon") });
        loc_test.addAnonymousImport("loc_en.gkloc", .{ .root_source_file = loc_out.path(b, "en.gkloc") });
        loc_test.addAnonymousImport("loc_vi.gkloc", .{ .root_source_file = loc_out.path(b, "vi-VN.gkloc") });
        loc_test.addAnonymousImport("loc_ja.gkloc", .{ .root_source_file = loc_out.path(b, "ja.gkloc") });
        const loc_run = b.addRunArtifact(b.addTest(.{ .root_module = loc_test }));
        b.step("test-loc", "Run the loc bridge integration test").dependOn(&loc_run.step);
        tests.dependOn(&loc_run.step);

        // ui-glyph-bake over the same fixture, twice: the atlases parse, match their catalogs and rebake identically.
        const glyph_test = b.createModule(.{
            .root_source_file = b.path("tools/glyph_bake_test.zig"),
            .target = ui.resolved_target.?,
            .optimize = ui.optimize.?,
            .imports = &.{
                .{ .name = "gk_ui", .module = ui },
                .{ .name = "gk_ui_text", .module = shaped },
                .{ .name = "gk_loc", .module = gabkit.module("gk_loc") },
            },
        });
        glyph_test.addAnonymousImport("loc.uib", .{ .root_source_file = loc_blob });
        glyph_test.addAnonymousImport("loc.fonts.zon", .{ .root_source_file = loc_blob.dirname().path(b, "loc.uib.fonts.zon") });
        for ([_][]const u8{ "en", "vi-VN", "ja" }) |code| {
            glyph_test.addAnonymousImport(b.fmt("{s}.gkloc", .{code}), .{ .root_source_file = loc_out.path(b, b.fmt("{s}.gkloc", .{code})) });
        }
        for ([_][]const u8{ "a", "b" }) |run_name| {
            const glyph_fixture = b.addRunArtifact(glyph_bake);
            glyph_fixture.addArg("--uib");
            glyph_fixture.addFileArg(loc_blob);
            glyph_fixture.addArg("--font-root");
            glyph_fixture.addDirectoryArg(b.path("src/text/bundled"));
            glyph_fixture.addArg("--loc");
            glyph_fixture.addDirectoryArg(loc_out);
            glyph_fixture.addArg("--page-size");
            glyph_fixture.addArg("512");
            glyph_fixture.addArg(if (run_name[0] == 'a') "--report" else "--depfile");
            _ = glyph_fixture.addOutputFileArg(b.fmt("{s}.txt", .{run_name}));
            glyph_fixture.addArg("-o");
            const atlases = glyph_fixture.addOutputDirectoryArg("glyphs");
            glyph_fixture.expectExitCode(0);
            for ([_][]const u8{ "en", "vi-VN", "ja" }) |code| {
                glyph_test.addAnonymousImport(b.fmt("{s}/{s}.gkga", .{ run_name, code }), .{ .root_source_file = atlases.path(b, b.fmt("{s}.gkga", .{code})) });
            }
        }
        // A font root without the fonts: the bundled copies serve, with a warning, and the depfile names the probed path.
        const fallback = b.addRunArtifact(glyph_bake);
        fallback.addArg("--uib");
        fallback.addFileArg(loc_blob);
        fallback.addArg("--font-root");
        fallback.addDirectoryArg(b.path("src/text/testdata"));
        fallback.addArg("--loc");
        fallback.addDirectoryArg(loc_out);
        fallback.addArgs(&.{ "--page-size", "512", "--depfile" });
        glyph_test.addAnonymousImport("c.txt", .{ .root_source_file = fallback.addOutputFileArg("c.txt") });
        fallback.addArg("-o");
        glyph_test.addAnonymousImport("c/en.gkga", .{ .root_source_file = fallback.addOutputDirectoryArg("glyphs").path(b, "en.gkga") });
        fallback.expectExitCode(0);
        fallback.expectStdErrMatch("NotoSans.ttf.zst: warning: not found; using GabKit's bundled 'NotoSans.ttf.zst'");
        // The fixture's ja strings need characters NotoSans lacks: a warning by default, and with `--strict` the same text as an
        // error that fails the run (exit 1) while the covered locales still bake.
        fallback.expectStdErrMatch("ja: warning: ");
        fallback.expectStdErrMatch("characters no font of style 'title' covers");
        const strict = b.addRunArtifact(glyph_bake);
        strict.addArg("--uib");
        strict.addFileArg(loc_blob);
        strict.addArg("--font-root");
        strict.addDirectoryArg(b.path("src/text/bundled"));
        strict.addArg("--loc");
        strict.addDirectoryArg(loc_out);
        strict.addArgs(&.{ "--page-size", "512", "--strict", "-o" });
        _ = strict.addOutputDirectoryArg("glyphs");
        strict.expectExitCode(1);
        strict.expectStdErrMatch("ja: error: ");
        strict.expectStdErrMatch("characters no font of style 'title' covers");
        const glyph_run_test = b.addRunArtifact(b.addTest(.{ .root_module = glyph_test }));
        glyph_run_test.step.dependOn(&strict.step);
        b.step("test-glyph-bake", "Run ui-glyph-bake over the loc fixture and check its atlases").dependOn(&glyph_run_test.step);
        tests.dependOn(&glyph_run_test.step);
    }
    if (renderer) |render| {
        const shot = tool(b, ui, "ui-shot", "tools/shot.zig");
        shot.root_module.addImport("gk_ui_raylib", render);
        shot.root_module.addImport("gk_ui_shot_view", b.modules.get("gk_ui_shot_view").?);
        shot.root_module.addImport("gk_ui_font_assets", b.modules.get("gk_ui_font_assets").?);
        b.installArtifact(shot);
        const run = b.addRunArtifact(shot);
        run.addPassthruArgs();
        b.step("shot", "Render a UI element to PNG").dependOn(&run.step);
    }
}

/// The unified asset bake with a UI bundle: the whole fixture project through the executable (incremental proof), and
/// the UI bundle through `addAssets` inside the Zig build cache, compiled against its packs and generated bindings.
/// Built like ui-bake (the UI module's gabkit instance), so gk_loc shares gk_hash and gk_numfmt with the UI.
fn glyphBakeTool(b: *std.Build, ui: *std.Build.Module, shaped: *std.Build.Module) *std.Build.Step.Compile {
    const glyph_bake = tool(b, ui, "ui-glyph-bake", "tools/glyph_bake.zig");
    glyph_bake.root_module.addImport("gk_ui_text", shaped);
    glyph_bake.root_module.addImport("gk_loc", gabkitDep(b, ui.resolved_target.?, ui.optimize.?).module("gk_loc"));
    b.installArtifact(glyph_bake);
    return glyph_bake;
}

fn addAssetTests(b: *std.Build, gabkit: *std.Build.Dependency, ui: *std.Build.Module, bake: *std.Build.Step.Compile, glyph_bake: ?*std.Build.Step.Compile, tests: *std.Build.Step) void {
    const step = b.step("test-assets", "Bake the asset fixture project with ui-bake: incremental proof and build helper");
    const e2e = b.addRunFile(gabkit.namedLazyPath("gk-asset-bake-e2e"));
    e2e.addFileArg(gabkit.namedLazyPath("gk-asset-bake"));
    e2e.addDirectoryArg2(gabkit.path("tests/fixtures/assets-project"), .{ .make_absolute = true });
    e2e.addDirectoryArg2(@import("gabkit").localCacheDir(b, "asset-bake-e2e-ui"), .{ .make_absolute = true });
    e2e.addArg("--ui-bake");
    e2e.addFileArg(bake.getEmittedBin());
    e2e.addArg("--overlay");
    e2e.addDirectoryArg2(gabkit.path("tests/fixtures/assets-project-ui"), .{ .make_absolute = true });
    if (glyph_bake) |exe| {
        e2e.addArg("--glyph-bake");
        e2e.addFileArg(exe.getEmittedBin());
    }
    e2e.has_side_effects = true;
    step.dependOn(&e2e.step);

    const gabkit_build = @import("gabkit");
    const baked = gabkit_build.addAssets(b, gabkit, .{
        .source = gabkit.path("tests/fixtures/assets-project-ui"),
        .cache_name = "ui-test",
        .packs = &.{"main"},
        .ui_bake = bake.getEmittedBin(),
        .imports = &.{.{ .name = "gk_ui", .module = ui }},
    });
    const test_module = b.createModule(.{
        .root_source_file = b.path("tools/assets_test.zig"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .imports = &.{
            .{ .name = "gk_ui", .module = ui },
            .{ .name = "gk_assets", .module = gabkit.module("gk_assets") },
            .{ .name = "assets", .module = baked.zig_module },
        },
    });
    test_module.addAnonymousImport("main.gkpack", .{ .root_source_file = baked.pack(b, "main") });
    const run = b.addRunArtifact(b.addTest(.{ .root_module = test_module }));
    step.dependOn(&run.step);
    tests.dependOn(step);
}

fn tool(b: *std.Build, ui: *std.Build.Module, name: []const u8, path: []const u8) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = ui.resolved_target.?,
            .optimize = ui.optimize.?,
            .imports = &.{.{ .name = "gk_ui", .module = ui }},
        }),
    });
}

// ── U3 text ──────────────────────────────────────────────────────────────
const TextSources = struct {
    hb: std.Build.LazyPath,
    ft: std.Build.LazyPath,
    ub: std.Build.LazyPath,
    zs: std.Build.LazyPath,

    fn get(b: *std.Build) ?TextSources {
        const hb = b.lazyDependency("harfbuzz", .{});
        const ft = b.lazyDependency("freetype", .{});
        const ub = b.lazyDependency("unibreak", .{});
        const zs = b.lazyDependency("zstd", .{});
        return .{
            .hb = (hb orelse return null).path("src"),
            .ft = (ft orelse return null).path("."),
            .ub = (ub orelse return null).path("src"),
            .zs = (zs orelse return null).path("lib"),
        };
    }
};

const Android = struct {
    headers: std.Build.LazyPath,
    arch_headers: std.Build.LazyPath,
    libc: std.Build.LazyPath,
};

fn androidSdk(b: *std.Build, target: std.Build.ResolvedTarget) ?Android {
    if (!target.result.abi.isAndroid()) return null;
    const ndk = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse
        b.fmt("{s}/Android/Sdk/ndk/27.1.12297006", .{b.graph.environ_map.get("HOME") orelse "."});
    const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk});
    const triple = switch (target.result.cpu.arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        else => @panic("unsupported UI Android architecture"),
    };
    const headers = b.fmt("{s}/usr/include", .{sysroot});
    const arch_headers = b.fmt("{s}/{s}", .{ headers, triple });
    const crt = b.fmt("{s}/usr/lib/{s}/29", .{ sysroot, triple });
    return .{
        .headers = .{ .cwd_relative = headers },
        .arch_headers = .{ .cwd_relative = arch_headers },
        .libc = b.addWriteFiles().add(b.fmt("{s}.libc", .{triple}), b.fmt(
            "include_dir={s}\nsys_include_dir={s}\ncrt_dir={s}\ncc_dir={s}\nmsvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
            .{ headers, arch_headers, crt, crt },
        )),
    };
}

const Native = struct { bindings: *std.Build.Module, library: *std.Build.Step.Compile };

fn textC(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    sources: TextSources,
    android: ?Android,
    comptime pack: bool,
    optimize: std.builtin.OptimizeMode,
) Native {
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/text/native.h"),
        .target = target,
        .optimize = optimize,
    });
    translate.addIncludePath(sources.hb);
    translate.addIncludePath(sources.ft.path(b, "include"));
    translate.addIncludePath(sources.ub);
    translate.addIncludePath(sources.zs);
    if (android) |sdk| {
        translate.addSystemIncludePath(sdk.arch_headers);
        translate.addSystemIncludePath(sdk.headers);
    }
    const darwin_headers = std.Build.LazyPath.zig_lib.path(b, "libc/include/any-darwin-any");
    if (target.result.os.tag == .ios) translate.addSystemIncludePath(darwin_headers);
    const native = translate.createModule();
    const lib = b.addLibrary(.{
        .name = if (pack) "gk_ui_font_pack_native" else "gk_ui_text_native",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .strip = if (android != null or target.result.os.tag == .ios) true else null,
            .pic = true,
        }),
    });
    if (android) |sdk| lib.setLibCFile(sdk.libc);
    const m = lib.root_module;
    if (target.result.os.tag == .ios) m.addSystemIncludePath(darwin_headers);
    m.addCSourceFile(.{
        .file = sources.hb.path(b, if (pack) "harfbuzz-subset.cc" else "harfbuzz.cc"),
        .flags = &[_][]const u8{
            "-std=c++17",    "-fno-exceptions", "-fno-rtti",     "-DHB_NO_MMAP", "-DHB_NO_OPEN",
            "-DHB_NO_COLOR", "-DHB_NO_BITMAP",  "-DHB_NO_PAINT", "-DHB_NO_SVG",  "-fvisibility=hidden",
        } ++ (if (pack) &[_][]const u8{} else &[_][]const u8{
            "-Dhb_malloc_impl=gk_ui_hb_malloc",
            "-Dhb_calloc_impl=gk_ui_hb_calloc",
            "-Dhb_realloc_impl=gk_ui_hb_realloc",
            "-Dhb_free_impl=gk_ui_hb_free",
        }),
    });
    if (!pack) {
        m.addIncludePath(b.path("src/text"));
        m.addIncludePath(sources.ft.path(b, "include"));
        const ft_visibility = b.root.joinString(b.allocator, "src/text/ft_visibility.h") catch @panic("OOM");
        m.addCSourceFiles(.{
            .root = sources.ft.path(b, "src"),
            .flags = &.{
                "-DFT2_BUILD_LIBRARY", "-DFT_CONFIG_MODULES_H=<ft_modules.h>", "-DFT_CONFIG_OPTIONS_H=<ft_options.h>",
                "-fvisibility=hidden", "-include",                             ft_visibility,
            },
            .files = &.{
                "base/ftbase.c",     "base/ftinit.c",   "base/ftsystem.c",     "base/ftdebug.c",
                "base/ftmm.c",       "base/ftbitmap.c", "truetype/truetype.c", "cff/cff.c",
                "sfnt/sfnt.c",       "psaux/psaux.c",   "psnames/psnames.c",   "pshinter/pshinter.c",
                "autofit/autofit.c", "smooth/smooth.c", "sdf/sdf.c",
            },
        });
        m.addCSourceFiles(.{
            .root = sources.ub,
            .flags = &.{"-fvisibility=hidden"},
            .files = &.{
                "unibreakbase.c",      "unibreakdef.c", "linebreak.c",     "linebreakdata.c", "linebreakdef.c",
                "eastasianwidthdef.c", "emojidef.c",    "graphemebreak.c",
            },
        });
    }
    m.addCSourceFiles(.{
        .root = sources.zs,
        .flags = &.{
            "-DZSTD_DISABLE_ASM", "-DZSTD_NO_UNUSED_FUNCTIONS", "-DZSTD_TRACE=0",
            "-DZSTDLIB_VISIBLE=", "-DZSTDERRORLIB_VISIBLE=",    "-fvisibility=hidden",
        },
        .files = &[_][]const u8{
            "common/debug.c",  "common/entropy_common.c", "common/error_private.c", "common/fse_decompress.c",
            "common/xxhash.c", "common/zstd_common.c",
        } ++ (if (pack) &[_][]const u8{
            "compress/fse_compress.c",             "compress/hist.c",                   "compress/huf_compress.c",
            "compress/zstd_compress.c",            "compress/zstd_compress_literals.c", "compress/zstd_compress_sequences.c",
            "compress/zstd_compress_superblock.c", "compress/zstd_double_fast.c",       "compress/zstd_fast.c",
            "compress/zstd_lazy.c",                "compress/zstd_ldm.c",               "compress/zstd_opt.c",
            "compress/zstd_preSplit.c",
        } else &[_][]const u8{
            "decompress/huf_decompress.c",  "decompress/zstd_ddict.c",
            "decompress/zstd_decompress.c", "decompress/zstd_decompress_block.c",
        }),
    });
    native.linkLibrary(lib);
    return .{ .bindings = native, .library = lib };
}

fn textOptions(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, contract: *std.Build.Module, native: *std.Build.Module) std.Build.Module.CreateOptions {
    return .{
        .root_source_file = b.path("src/text/engine.zig"),
        .target = target,
        .optimize = optimize,
        .imports = b.allocator.dupe(std.Build.Module.Import, &.{
            .{ .name = "gk_ui_text_api", .module = contract },
            .{ .name = "text_native", .module = native },
        }) catch @panic("OOM"),
    };
}

fn addText(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, ui: *std.Build.Module, renderer: bool, as_root: bool) ?*std.Build.Step {
    const gabkit = gabkitDep(b, target, optimize);
    // The native debug scene editor links both the asset baker and this UI. They must share
    // the text contract's module instance. Other build targets keep their own UI contract.
    const native_debug = optimize == .debug and target.query.eql(b.graph.host.query);
    const shared = if (native_debug and meshOn(b) and anim3dOn(b))
        gabkit.builder.modules.get("gk_host_ui_text_api")
    else
        null;
    const contract = shared orelse b.createModule(.{
        .root_source_file = b.path("src/text_api.zig"),
        .imports = &.{.{ .name = "gk_numfmt", .module = gabkit.module("gk_numfmt") }},
    });
    b.modules.put(b.allocator, "gk_ui_text_api", contract) catch @panic("out of memory");
    ui.addImport("gk_ui_text_api", contract);
    if (!(b.option(bool, "text", "Expose the shaped text engine") orelse as_root)) return null;
    const sources = TextSources.get(b) orelse return null;
    const native = textC(b, target, sources, androidSdk(b, target), false, .ReleaseFast);
    const shaped = b.addModule("gk_ui_text", textOptions(b, target, optimize, contract, native.bindings));
    _ = b.addModule("gk_ui_font_assets", .{
        .root_source_file = b.path("tools/font_assets.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "gk_ui", .module = ui }, .{ .name = "gk_ui_text", .module = shaped } },
    });
    if (!as_root) return null;

    const test_step = b.step("test-text", "Run text engine and Unicode conformance tests");
    if (b.lazyDependency("unicode_ucd", .{})) |ucd| {
        const test_module = b.createModule(textOptions(b, target, optimize, contract, native.bindings));
        test_module.addAnonymousImport("LineBreakTest.txt", .{ .root_source_file = ucd.path("auxiliary/LineBreakTest.txt") });
        test_module.addAnonymousImport("GraphemeBreakTest.txt", .{ .root_source_file = ucd.path("auxiliary/GraphemeBreakTest.txt") });
        const run_text = b.addRunArtifact(b.addTest(.{ .root_module = test_module }));
        run_text.setCwd(b.path(".")); // fonts load by relative path; `suite/` builds this package as a dependency
        test_step.dependOn(&run_text.step);
    }

    const pack = b.addExecutable(.{
        .name = "ui-font-pack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/font_pack.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "text_native", .module = textC(b, b.graph.host, sources, null, true, .ReleaseFast).bindings }},
        }),
    });
    b.installArtifact(pack);
    const pack_run = b.addRunArtifact(pack);
    pack_run.addPassthruArgs();
    b.step("font-pack", "Subset and compress a font for a string table").dependOn(&pack_run.step);

    const fast_text = b.createModule(textOptions(b, target, .ReleaseFast, contract, native.bindings));
    const bench = textTool(b, fast_text, "ui-text-bench", "tools/text_demo_bench.zig");
    b.step("text-bench", "Measure warm screen and cold Japanese text").dependOn(&b.addRunArtifact(bench).step);
    const checker = textTool(b, fast_text, "ui-rich-check", "tools/rich_check.zig");
    const check_run = b.addRunArtifact(checker);
    check_run.addPassthruArgs();
    const check_step = b.step("rich-check", "Check a translated ZON or JSON rich-text table");
    check_step.dependOn(&b.addInstallArtifact(checker, .{}).step);
    check_step.dependOn(&check_run.step);
    if (renderer) addTextDemo(b, fast_text);

    // A compile check like the core's `cross`: Debug by default, since nothing consumes the output.
    const cross_optimize = b.option(std.builtin.OptimizeMode, "cross-optimize", "Optimize mode of the cross text engine (default Debug: `cross` is a compile check)") orelse .debug;
    const cross = b.step("cross", "Build the text engine for Android API 29 and iOS (Debug compile check)");
    for ([_][]const u8{
        "aarch64-linux-android.29", "x86_64-linux-android.29",
        "aarch64-ios.14.0",         "aarch64-ios.14.0-simulator",
    }) |triple| {
        const mobile = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("invalid UI cross target"));
        const sdk = androidSdk(b, mobile);
        const mobile_native = textC(b, mobile, sources, sdk, false, cross_optimize);
        const module = b.createModule(textOptions(b, mobile, cross_optimize, contract, mobile_native.bindings));
        const lib = b.addLibrary(.{
            .name = "gabkit_ui_text",
            .linkage = if (sdk == null) .static else .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/text/cross.zig"),
                .strip = true,
                .target = mobile,
                .optimize = cross_optimize,
                .imports = &.{.{ .name = "gk_ui_text", .module = module }},
            }),
        });
        if (sdk) |android| lib.setLibCFile(android.libc);
        const install: std.Build.Step.InstallArtifact.Options = .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("cross/{s}", .{triple}) } },
        };
        cross.dependOn(&b.addInstallArtifact(lib, install).step);
        // Zig leaves static dependencies for the host linker when creating an archive.
        if (sdk == null) cross.dependOn(&b.addInstallArtifact(mobile_native.library, install).step);
    }
    return test_step;
}
fn textTool(b: *std.Build, engine: *std.Build.Module, name: []const u8, source: []const u8) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
        .root_source_file = b.path(source),
        .target = engine.resolved_target.?,
        .optimize = engine.optimize.?,
        .imports = &.{.{ .name = "gk_ui_text", .module = engine }},
    }) });
}

fn addTextDemo(b: *std.Build, engine: *std.Build.Module) void {
    const raylib = b.lazyDependency("raylib", .{
        .target = engine.resolved_target.?,
        .optimize = .ReleaseFast,
        .raudio = false,
        .rmodels = false,
        .linux_display_backend = .Wayland,
    }) orelse return;
    const lib = raylib.artifact("raylib");
    const rl = raylib.module("raylib");
    if (engine.resolved_target.?.result.os.tag == .linux) {
        const gl = b.addSystemCommand(&.{
            "sh", "-c",
            \\mkdir -p artifacts/u3-syslibs
            \\for d in /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/lib /lib64; do
            \\  [ -e "$d/libGL.so" ] && exit 0
            \\  if [ -e "$d/libGL.so.1" ]; then
            \\    ln -sf "$d/libGL.so.1" artifacts/u3-syslibs/libGL.so
            \\    exit $?
            \\  fi
            \\done
        });
        gl.setCwd(b.path("."));
        lib.step.dependOn(&gl.step);
        lib.root_module.addLibraryPath(b.path("artifacts/u3-syslibs"));
        rl.addLibraryPath(b.path("artifacts/u3-syslibs"));
    }
    const demo = textTool(b, engine, "ui-text-demo", "tools/text_demo.zig");
    demo.root_module.addImport("raylib", rl);
    demo.root_module.addImport("rlgl", raylib.module("rlgl"));
    if (engine.resolved_target.?.result.os.tag == .linux) {
        demo.root_module.addIncludePath(raylib.path("src"));
        demo.root_module.addCSourceFile(.{ .file = b.path("render/offscreen_context.c") });
        demo.root_module.linkSystemLibrary("dl", .{});
    }
    b.step("text-demo", "Render the SDF and bitmap PNG comparison").dependOn(&b.addRunArtifact(demo).step);
}
// ── End U3 text ──────────────────────────────────────────────────────────

fn addRenderer(b: *std.Build, ui: *std.Build.Module) ?*std.Build.Module {
    const raylib = b.lazyDependency("raylib", .{
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .raudio = false,
        .rmodels = false,
        .linux_display_backend = .Wayland,
    }) orelse return null;
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("render/c.h"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
    });
    translate.addIncludePath(raylib.path("src"));
    const lib = raylib.artifact("raylib");
    if (ui.resolved_target.?.result.os.tag == .linux) {
        const gl_link = b.addSystemCommand(&.{
            "sh", "-c",
            \\mkdir -p artifacts/syslibs
            \\for d in /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/lib /lib64; do
            \\  [ -e "$d/libGL.so" ] && exit 0
            \\done
            \\for d in /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/lib /lib64; do
            \\  [ -e "$d/libGL.so.1" ] && ln -sf "$d/libGL.so.1" artifacts/syslibs/libGL.so && exit 0
            \\done
            \\exit 0
        });
        gl_link.setCwd(b.path("."));
        lib.step.dependOn(&gl_link.step);
        lib.root_module.addLibraryPath(b.path("artifacts/syslibs"));
    }
    const c = translate.createModule();
    c.linkLibrary(lib);
    if (ui.resolved_target.?.result.os.tag == .linux) c.addLibraryPath(b.path("artifacts/syslibs"));
    const render = b.addModule("gk_ui_raylib", .{
        .root_source_file = b.path("render/renderer.zig"),
        .target = ui.resolved_target.?,
        .optimize = ui.optimize.?,
        .imports = &.{ .{ .name = "gk_ui", .module = ui }, .{ .name = "rl", .module = c } },
    });
    if (ui.resolved_target.?.result.os.tag == .linux) {
        render.addIncludePath(raylib.path("src"));
        render.addCSourceFile(.{ .file = b.path("render/offscreen_context.c") });
        render.linkSystemLibrary("dl", .{});
    }
    // renderer.zig reads GL state with glGetIntegerv; macOS has no libGL, and raylib itself loads GL at run time.
    if (ui.resolved_target.?.result.os.tag == .macos) render.linkFramework("OpenGL", .{});
    return render;
}
