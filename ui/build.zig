const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gabkit = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const ui = b.addModule("gk_ui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_hash", .module = gabkit.module("gk_hash") }},
    });
    const renderer_enabled = b.option(bool, "renderer", "Build the raylib backend, ui-shot and the text demo") orelse b.isRoot();
    const text_engine = addText(b, target, optimize, ui, renderer_enabled);
    const renderer = if (renderer_enabled) addRenderer(b, ui) else null;
    if (!b.isRoot()) return;

    const tests = b.step("test", "Run UI format, bake, runtime and importer tests");
    if (text_engine) |step| tests.dependOn(step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ui })).step);
    const bake = tool(b, ui, "ui-bake", "tools/bake.zig");
    b.installArtifact(bake);

    const importer = tool(b, ui, "ui-import", "tools/import.zig");
    importer.root_module.addImport("gk_gum", gabkit.module("gk_gum"));
    b.installArtifact(importer);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = importer.root_module })).step);

    // Benchmarks share a fixed ReleaseFast build.
    const fast_gabkit = b.dependency("gabkit", .{ .target = target, .optimize = .ReleaseFast });
    const fast_ui = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "gk_hash", .module = fast_gabkit.module("gk_hash") }},
    });
    fast_ui.addImport("gk_ui_text_api", b.modules.get("gk_ui_text_api").?);
    if (b.modules.get("gk_ui_text")) |shaped| addHostTools(b, tests, bake, ui, fast_ui, shaped, renderer);
}

fn addHostTools(b: *std.Build, tests: *std.Build.Step, bake: *std.Build.Step.Compile, ui: *std.Build.Module, fast_ui: *std.Build.Module, shaped: *std.Build.Module, renderer: ?*std.Build.Module) void {
    const fast_text = b.createModule(textOptions(b, fast_ui.resolved_target.?, .ReleaseFast, shaped.import_table.get("gk_ui_text_api").?, shaped.import_table.get("text_native").?));
    const bench = tool(b, fast_ui, "ui-bench", "tools/bench.zig");
    bench.root_module.addImport("gk_ui_text", fast_text);
    b.installArtifact(bench);
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    b.step("bench", "Run the UI benchmark or twin check").dependOn(&bench_run.step);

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
        .imports = &.{ .{ .name = "gk_ui", .module = ui }, .{ .name = "gk_ui_text", .module = shaped } },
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
    if (renderer) |render| {
        const shot = tool(b, ui, "ui-shot", "tools/shot.zig");
        shot.root_module.addImport("gk_ui_raylib", render);
        shot.root_module.addImport("gk_ui_font_assets", b.modules.get("gk_ui_font_assets").?);
        b.installArtifact(shot);
        const run = b.addRunArtifact(shot);
        run.addPassthruArgs();
        b.step("shot", "Render a UI element to PNG").dependOn(&run.step);
    }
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
        .arm => "arm-linux-androideabi",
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
) Native {
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/text/native.h"),
        .target = target,
        .optimize = .ReleaseFast,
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
            .optimize = .ReleaseFast,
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
        .flags = &.{
            "-std=c++17",    "-fno-exceptions", "-fno-rtti",     "-DHB_NO_MMAP", "-DHB_NO_OPEN",
            "-DHB_NO_COLOR", "-DHB_NO_BITMAP",  "-DHB_NO_PAINT", "-DHB_NO_SVG",  "-fvisibility=hidden",
        },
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

fn addText(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, ui: *std.Build.Module, renderer: bool) ?*std.Build.Step {
    const contract = b.addModule("gk_ui_text_api", .{ .root_source_file = b.path("src/text_api.zig") });
    ui.addImport("gk_ui_text_api", contract);
    if (!(b.option(bool, "text", "Expose the shaped text engine") orelse b.isRoot())) return null;
    const sources = TextSources.get(b) orelse return null;
    const native = textC(b, target, sources, androidSdk(b, target), false);
    const shaped = b.addModule("gk_ui_text", textOptions(b, target, optimize, contract, native.bindings));
    _ = b.addModule("gk_ui_font_assets", .{
        .root_source_file = b.path("tools/font_assets.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "gk_ui", .module = ui }, .{ .name = "gk_ui_text", .module = shaped } },
    });
    if (!b.isRoot()) return null;

    const test_step = b.step("test-text", "Run text engine and Unicode conformance tests");
    if (b.lazyDependency("unicode_ucd", .{})) |ucd| {
        const test_module = b.createModule(textOptions(b, target, optimize, contract, native.bindings));
        test_module.addAnonymousImport("LineBreakTest.txt", .{ .root_source_file = ucd.path("auxiliary/LineBreakTest.txt") });
        test_module.addAnonymousImport("GraphemeBreakTest.txt", .{ .root_source_file = ucd.path("auxiliary/GraphemeBreakTest.txt") });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_module })).step);
    }

    const pack = b.addExecutable(.{
        .name = "ui-font-pack",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/font_pack.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "text_native", .module = textC(b, b.graph.host, sources, null, true).bindings }},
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

    const cross = b.step("cross", "Build the text engine for Android API 29 and iOS");
    for ([_][]const u8{
        "aarch64-linux-android.29", "x86_64-linux-android.29",    "arm-linux-androideabi.29",
        "aarch64-ios.14.0",         "aarch64-ios.14.0-simulator",
    }) |triple| {
        const mobile = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("invalid UI cross target"));
        const sdk = androidSdk(b, mobile);
        const mobile_native = textC(b, mobile, sources, sdk, false);
        const module = b.createModule(textOptions(b, mobile, .ReleaseSafe, contract, mobile_native.bindings));
        const lib = b.addLibrary(.{
            .name = "gabkit_ui_text",
            .linkage = if (sdk == null) .static else .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/text/cross.zig"),
                .strip = true,
                .target = mobile,
                .optimize = .ReleaseSafe,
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
    return render;
}
