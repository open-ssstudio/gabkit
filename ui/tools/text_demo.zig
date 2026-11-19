const builtin = @import("builtin");
const std = @import("std");
const text = @import("gk_ui_text");
const rl = @import("raylib");
const gl = @import("rlgl");
const samples = @import("text_demo_samples.zig");

extern fn gk_text_demo_offscreen_init() bool;
extern fn gk_text_demo_offscreen_deinit() void;

const directory = "artifacts/u3-demo";
const rich_directory = "artifacts/u3b-fix";
const symbols = "U3DemoSymbols.ttf";
const sizes = [_]u16{ 14, 24, 40 };
const zooms = [_]struct { value: f32, label: []const u8 }{
    .{ .value = 1, .label = "1" },
    .{ .value = 2, .label = "2" },
    .{ .value = 8.0 / 3.0, .label = "2.6667" },
    .{ .value = 3, .label = "3" },
};
const ink: rl.Color = .{ .r = 29, .g = 37, .b = 52, .a = 255 };
const paper: rl.Color = .{ .r = 249, .g = 246, .b = 239, .a = 255 };
const dark: rl.Color = .{ .r = 14, .g = 22, .b = 38, .a = 255 };
const light: rl.Color = .{ .r = 237, .g = 251, .b = 255, .a = 255 };

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, directory);
    try cwd.createDirPath(init.io, rich_directory);
    rl.SetTraceLogLevel(rl.LOG_WARNING);
    const offscreen = builtin.os.tag == .linux and gk_text_demo_offscreen_init();
    if (!offscreen) {
        rl.SetConfigFlags(rl.FLAG_WINDOW_HIDDEN);
        rl.InitWindow(64, 64, "GabKit U3 text demo");
        if (!rl.IsWindowReady()) return error.NoGraphicsContext;
    }
    defer if (offscreen) gk_text_demo_offscreen_deinit() else rl.CloseWindow();

    const fragment = try cwd.readFileAlloc(init.io, "render/shaders/sdf.fs", a, .limited(16 << 10));
    defer a.free(fragment);
    const glsl = try std.fmt.allocPrintSentinel(a, "#version 330\n{s}", .{fragment}, 0);
    defer a.free(glsl);
    const shader = rl.LoadShaderFromMemory(null, glsl.ptr);
    defer rl.UnloadShader(shader);
    const bitmap_uniform = rl.GetShaderLocation(shader, "bitmapMode");
    if (!rl.IsShaderValid(shader) or bitmap_uniform < 0) return error.ShaderCompile;

    var engine = try text.Engine.init(a, init.io, .{
        .font_root = "src/text/testdata",
        .atlas = .{ .sdf_pages = 2, .bitmap_pages = 8 },
        .assets = text.bundled_assets ++ [_]text.FontAsset{.{ .path = symbols, .bytes = @embedFile("text_demo_assets/symbols.ttf") }},
    });
    defer engine.deinit();
    var pages: [10]?rl.Texture2D = @splat(null);
    defer for (pages) |maybe| {
        if (maybe) |page| rl.UnloadTexture(page);
    };

    const modes = [_]text.api.GlyphMode{ .sdf, .bitmap };
    var files: usize = 0;
    for (modes) |mode| {
        for (sizes) |size| {
            var style_buf: [40]u8 = undefined;
            const style_name = try std.fmt.bufPrint(&style_buf, "{s}-{d}", .{ @tagName(mode), size });
            const style = try engine.addStyle(.{
                .name = style_name,
                .fonts = text.bundled_fonts,
                .size = @floatFromInt(size),
                .mode = mode,
            });
            if (mode == .sdf and size == sizes[0]) {
                // Exercise a layout with no atlas page before rendering the exported samples.
                try render(&engine, &pages, shader, bitmap_uniform, style, .{ .lang = "en", .text = "" }, 1, .{}, null, offscreen);
            }
            for (zooms) |zoom| {
                for (samples.paragraphs) |paragraph| {
                    var path_buf: [160]u8 = undefined;
                    const path = try std.fmt.bufPrintSentinel(&path_buf, directory ++ "/{s}-{d}px-{s}x-{s}.png", .{
                        paragraph.lang, size, zoom.label, @tagName(mode),
                    }, 0);
                    try render(&engine, &pages, shader, bitmap_uniform, style, paragraph, zoom.value, .{}, path, offscreen);
                    files += 1;
                }
            }
        }
    }
    const effects: text.Effects = .{ .outline = 1.25, .shadow = .{ 2.1, 1.7 }, .glow = 3.4 };
    const effects_style = try engine.addStyle(.{
        .name = "effects",
        .fonts = text.bundled_fonts,
        .size = 36,
        .effects = effects,
    });
    for (samples.paragraphs) |paragraph| {
        var path_buf: [160]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, directory ++ "/{s}-36px-2.6667x-sdf-effects.png", .{paragraph.lang}, 0);
        try render(&engine, &pages, shader, bitmap_uniform, effects_style, paragraph, 8.0 / 3.0, effects, path, offscreen);
        files += 1;
    }
    const symbol_style = try engine.addStyle(.{
        .name = "symbols",
        .fonts = text.bundled_fonts ++ [_]text.FontFile{.{ .path = symbols }},
        .size = 24,
    });
    try render(&engine, &pages, shader, bitmap_uniform, symbol_style, .{ .lang = "en", .text = "© ™ ♥ ▶ ✔" }, 2, .{}, directory ++ "/en-symbols-24px-2x-sdf.png", offscreen);
    files += 1;
    std.debug.print("{d} PNGs in {s}/ ({d} atlas bytes used)\n", .{ files, directory, engine.stats().atlas_bytes });
    const raw: []const text.FontFile = &.{ .{ .path = "NotoSans-test.ttf" }, .{ .path = "NotoSansJP-test.ttf" } };
    const rich_style = try engine.addStyle(.{ .name = "rich-body", .fonts = raw, .size = 24 });
    const italic = try engine.addStyle(.{ .name = "rich-italic", .fonts = raw ++ &[_]text.FontFile{.{ .path = "italic.ttf" }}, .size = 24 });
    const static = try engine.addStyle(.{ .name = "rich-static", .fonts = &.{.{ .path = symbols }}, .size = 24 });
    const names: text.rich.Names = .{
        .styles = &.{ .{ .name = "italic", .value = italic }, .{ .name = "static", .value = static } },
        .palette = &.{.{ .name = "accent", .value = .{ 192, 46, 105, 255 } }},
        .icons = &.{.{ .name = "gem", .value = .{ .id = 1, .advance = 1.3, .bearing = .{ 0.1, 0 }, .width = 1.1, .height = 1.15, .align_to = .center, .inherit_tint = false } }},
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (samples.rich_paragraphs) |paragraph| {
        const args: text.rich.Arguments = @splat(null);
        const buffers = try (try text.rich.Capacity.markup(paragraph.text, args)).alloc(arena.allocator());
        var diag: text.rich.Diagnostic = undefined;
        const parsed = try text.rich.parse(paragraph.text, names, args, buffers, &diag);
        var path_buf: [80]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, rich_directory ++ "/{s}-rich.png", .{paragraph.lang}, 0);
        try render(&engine, &pages, shader, bitmap_uniform, rich_style, .{ .lang = paragraph.lang, .text = parsed.text, .rich = parsed.attrs }, 2, .{}, path, offscreen);
        _ = arena.reset(.retain_capacity);
    }
    const outlined = text.api.Attributes{
        .runs = &.{.{ .cp_start = 8, .cp_end = 15, .style_id = 0 }},
        .styles = &.{.{ .bold = true }},
    };
    try render(&engine, &pages, shader, bitmap_uniform, static, .{ .lang = "en", .text = "♥  ♥  ♥\n♥  ♥  ♥", .rich = outlined }, 2, .{ .outline = 1.25 }, rich_directory ++ "/synthetic-bold-outline.png", offscreen);
    std.debug.print("{d} PNGs in {s}/\n", .{ samples.rich_paragraphs.len + 1, rich_directory });
}

fn render(
    engine: *text.Engine,
    pages: []?rl.Texture2D,
    shader: rl.Shader,
    bitmap_location: c_int,
    style: text.api.StyleId,
    paragraph: samples.Paragraph,
    zoom: f32,
    effects: text.Effects,
    path: ?[:0]const u8,
    offscreen: bool,
) !void {
    const width = 390;
    const margin = 24;
    const spec = engine.styleSpec(style).?;
    const layout = try engine.layout(&.{
        .style = style,
        .text = paragraph.text,
        .rich = paragraph.rich,
        .lang = paragraph.lang,
        .max_width = width,
        .line_height = 1.15,
        .scale = zoom,
    });
    defer engine.release(layout.id);
    const glyphs = engine.glyphs(layout.id);
    const rich = engine.richGlyphs(layout.id);

    for (engine.takeUploads()) |upload| {
        const entry = &pages[upload.atlas];
        if (entry.* == null) {
            const desc = engine.atlasInfo(upload.atlas);
            const image: rl.Image = .{
                .data = @constCast(upload.pixels.ptr),
                .width = @intCast(desc.w),
                .height = @intCast(desc.h),
                .mipmaps = 1,
                .format = rl.PIXELFORMAT_UNCOMPRESSED_GRAYSCALE,
            };
            if (upload.x != 0 or upload.y != 0 or upload.w != desc.w or upload.h != desc.h) return error.IncompleteFirstUpload;
            entry.* = rl.LoadTextureFromImage(image);
            if (!rl.IsTextureValid(entry.*.?)) return error.TextureLoad;
            rl.SetTextureFilter(entry.*.?, if (desc.mode == .sdf) rl.TEXTURE_FILTER_BILINEAR else rl.TEXTURE_FILTER_POINT);
            rl.SetTextureWrap(entry.*.?, rl.TEXTURE_WRAP_CLAMP);
        } else {
            rl.UpdateTextureRec(entry.*.?, .{
                .x = float(upload.x),
                .y = float(upload.y),
                .width = float(upload.w),
                .height = float(upload.h),
            }, upload.pixels.ptr);
        }
    }

    const target = rl.LoadRenderTexture(@intFromFloat(@ceil((width + 2 * margin) * zoom)), @intFromFloat(@ceil((layout.metrics.h + 2 * margin) * zoom)));
    if (!rl.IsRenderTextureValid(target)) return error.RenderTarget;
    defer rl.UnloadRenderTexture(target);

    const bitmap_mode: c_int = @intFromBool(spec.mode == .bitmap);
    rl.SetShaderValue(shader, bitmap_location, &bitmap_mode, rl.SHADER_UNIFORM_INT);
    for (glyphs, 0..) |glyph, i| {
        if (rich.len != 0 and rich[i].kind != .glyph) continue;
        const inverse_page: f32 = 1 / float(engine.atlasInfo(glyph.atlas).w);
        uniform(shader, "atlasTexel", [2]f32{ inverse_page, inverse_page }, rl.SHADER_UNIFORM_VEC2);
        break;
    }
    uniform(shader, "spread", @as(f32, text.sdf_spread), rl.SHADER_UNIFORM_FLOAT);
    const softness = rl.GetShaderLocation(shader, "softness");
    const weight = rl.GetShaderLocation(shader, "syntheticBold");
    const texels_per_canvas = text.sdf_px / spec.size;
    uniform(shader, "outlineWidth", effects.outline * texels_per_canvas, rl.SHADER_UNIFORM_FLOAT);
    uniform(shader, "outlineColor", [4]f32{ 0.07, 0.32, 0.48, 1 }, rl.SHADER_UNIFORM_VEC4);
    uniform(shader, "shadowOffset", [2]f32{ effects.shadow[0] * texels_per_canvas, effects.shadow[1] * texels_per_canvas }, rl.SHADER_UNIFORM_VEC2);
    uniform(shader, "shadowColor", [4]f32{ 0.0, 0.0, 0.02, if (effects.shadow[0] != 0) 0.78 else 0 }, rl.SHADER_UNIFORM_VEC4);
    uniform(shader, "glowWidth", effects.glow * texels_per_canvas, rl.SHADER_UNIFORM_FLOAT);
    uniform(shader, "glowColor", [4]f32{ 0.25, 0.78, 0.92, 0.66 }, rl.SHADER_UNIFORM_VEC4);

    const show_effects = effects.glow > 0;
    rl.BeginTextureMode(target);
    rl.ClearBackground(if (show_effects) dark else paper);
    rl.BeginShaderMode(shader);
    var em: f32 = 0;
    var bold: f32 = -1;
    for (glyphs, 0..) |glyph, i| {
        const attrs: text.api.RichGlyph = if (rich.len != 0) rich[i] else .{ .em = layout.em };
        const x = (glyph.dst.x + margin) * zoom;
        const y = (glyph.dst.y + margin) * zoom;
        if (attrs.kind != .glyph) {
            rl.EndShaderMode();
            const center: rl.Vector2 = .{ .x = x + glyph.dst.w * zoom / 2, .y = y + glyph.dst.h * zoom / 2 };
            if (attrs.kind == .icon) {
                rl.DrawPoly(center, 4, glyph.dst.w * zoom / 2, 0, .{ .r = 27, .g = 104, .b = 98, .a = 255 });
                rl.DrawPoly(center, 4, glyph.dst.w * zoom / 3, 0, .{ .r = 167, .g = 240, .b = 206, .a = 255 });
            } else {
                rl.DrawRectangleRec(.{ .x = x, .y = y, .width = glyph.dst.w * zoom, .height = glyph.dst.h * zoom }, tint(ink, attrs.tint));
            }
            rl.BeginShaderMode(shader);
            continue;
        }
        if (em != attrs.em or bold != attrs.bold) {
            gl.rlDrawRenderBatchActive();
            em = attrs.em;
            bold = attrs.bold;
            const edge = 0.55 * text.sdf_px / (em * zoom);
            const dilation = bold * text.sdf_px * 0.5;
            rl.SetShaderValue(shader, softness, &edge, rl.SHADER_UNIFORM_FLOAT);
            rl.SetShaderValue(shader, weight, &dilation, rl.SHADER_UNIFORM_FLOAT);
        }
        if (attrs.slant != 0) {
            const pivot = (attrs.baseline + margin) * zoom;
            const matrix = [16]f32{
                1,                   0, 0, 0,
                -attrs.slant,        1, 0, 0,
                0,                   0, 1, 0,
                attrs.slant * pivot, 0, 0, 1,
            };
            gl.rlPushMatrix();
            gl.rlMultMatrixf(&matrix);
        }
        rl.DrawTexturePro(pages[glyph.atlas].?, .{
            .x = glyph.src.x,
            .y = glyph.src.y,
            .width = glyph.src.w,
            .height = glyph.src.h,
        }, .{
            .x = if (spec.mode == .bitmap) @round(x) else x,
            .y = if (spec.mode == .bitmap) @round(y) else y,
            .width = glyph.dst.w * zoom,
            .height = glyph.dst.h * zoom,
        }, .{ .x = 0, .y = 0 }, 0, tint(if (show_effects) light else ink, attrs.tint));
        if (attrs.slant != 0) gl.rlPopMatrix();
    }
    rl.EndShaderMode();
    if (offscreen) {
        gl.rlDrawRenderBatchActive();
        gl.rlDisableFramebuffer();
    } else {
        rl.EndTextureMode();
    }
    const output = path orelse return;
    var image = rl.LoadImageFromTexture(target.texture);
    defer rl.UnloadImage(image);
    if (!rl.IsImageValid(image)) return error.ReadPixels;
    rl.ImageFlipVertical(&image);
    if (!rl.ExportImage(image, output.ptr)) return error.WritePng;
}

fn tint(base: rl.Color, rgba: text.api.Tint) rl.Color {
    if (std.mem.eql(u8, &rgba, &text.api.white)) return base;
    return .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] };
}

fn float(value: u32) f32 {
    return @floatFromInt(value);
}

fn uniform(shader: rl.Shader, name: [:0]const u8, value: anytype, kind: c_int) void {
    rl.SetShaderValue(shader, rl.GetShaderLocation(shader, name.ptr), &value, kind);
}
