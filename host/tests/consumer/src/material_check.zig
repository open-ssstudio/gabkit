//! Consumer check for custom sprite materials (docs/host.md, "Custom materials"): `materials/stripes.frag` is this
//! game's own shader, compiled by `shaders.sh --material` into `materials/compiled` and embedded through
//! `host.addMaterialShader`. The check registers it and draws one sprite, then one instanced particle layer, through it;
//! drawing must build no pipeline (`gpu_counters.violations` stays 0).
const std = @import("std");
const host = @import("gk_host");
const stripes = @import("stripes_material");
const gpu = host.gpu;
const sdl = host.sdl;

const Params = extern struct { tint: [4]f32 };

const Region = extern struct {
    page: u16,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    trim_x: u16,
    trim_y: u16,
    source_w: u16,
    source_h: u16,
    reserved: u16 = 0,
    pivot_x: f32,
    pivot_y: f32,
};

/// A one-page, one-region sheet (an 8 x 8 white square, pivot at its centre): what `loadSpriteSheet` reads from an `anim.SpriteSet`.
const Sheet = struct {
    const Page = struct { width: u32, height: u32 };
    pages: [1]Page = .{.{ .width = 8, .height = 8 }},
    regions: []const Region = &.{.{ .page = 0, .x = 0, .y = 0, .w = 8, .h = 8, .trim_x = 0, .trim_y = 0, .source_w = 8, .source_h = 8, .pivot_x = 4, .pivot_y = 4 }},
    const png = @embedFile("white8.png");
};

/// The consumer's material on a particle layer draws like on a sprite (docs/host.md, "Sprite materials") and, being registered
/// before the frame, builds nothing while drawing.
fn particleLayerCheck(drawer: *gpu.Drawer, device: gpu.Device, id: gpu.MaterialId) !void {
    const sheet = try drawer.loadSpriteSheet(Sheet{}, &.{Sheet.png}, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var target = try gpu.Offscreen.init(device, 16, 16);
    defer target.deinit();
    const red: [4]f32 = .{ 1, 0, 0, 1 };
    const material: gpu.Material = .custom(id, Params{ .tint = red }, 0, null);
    const instances = [_]gpu.ParticleInstance{.{ .x = 8, .y = 8, .scale = 1, .region = 0 }};
    const before = gpu.gpu_counters.violations;
    _ = try drawer.render(target, .{
        .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
        .layers = &.{.{ .particles = .{ .sheet = sheet, .instances = &instances, .material = material } }},
    });
    var pixels: [16 * 16 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    const even = pixels[(4 * 16 + 6) * 4 ..][0..4];
    const odd = pixels[(5 * 16 + 6) * 4 ..][0..4];
    if (!std.mem.eql(u8, even, &.{ 255, 0, 0, 255 }) or !std.mem.eql(u8, odd, &.{ 255, 255, 255, 255 })) {
        std.debug.print("material check failed on a particle layer: even row {any}, odd row {any}\n", .{ even.*, odd.* });
        return error.WrongPixels;
    }
    if (gpu.gpu_counters.violations != before) return error.PipelineBuiltMidFrame;
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    sdl.SDL_SetMainReady();
    if (!sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE) or !sdl.SDL_Init(sdl.SDL_INIT_VIDEO))
        return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch |err| {
        std.debug.print("material check skipped: no GPU device ({s})\n", .{@errorName(err)});
        return;
    };
    defer device.deinit();
    var drawer = try gpu.Drawer.init(gpa.allocator(), device, .{});
    defer drawer.deinit();

    // The consumer's compiled shader must match this host's material ABI, or registration fails loudly.
    std.debug.assert(stripes.abi == gpu.material_abi);
    const id = try drawer.registerMaterial(stripes.desc(gpu.MaterialDesc));

    const white: [8 * 8 * 4]u8 = @splat(255);
    const texture = try drawer.loadRgba(&white, 8, 8, 32);
    defer drawer.releaseTexture(texture);
    var target = try gpu.Offscreen.init(device, 16, 16);
    defer target.deinit();
    const red: [4]f32 = .{ 1, 0, 0, 1 };
    const material: gpu.Material = .custom(id, Params{ .tint = red }, 0, null);
    const sprite: gpu.Sprite = .{
        .texture = texture,
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = .{ .x = 4, .y = 4, .w = 8, .h = 8 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .premultiplied_alpha,
        .material = &material,
    };
    _ = try drawer.render(target, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
    var pixels: [16 * 16 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    const even = pixels[(4 * 16 + 6) * 4 ..][0..4];
    const odd = pixels[(5 * 16 + 6) * 4 ..][0..4];
    if (!std.mem.eql(u8, even, &.{ 255, 0, 0, 255 }) or !std.mem.eql(u8, odd, &.{ 255, 255, 255, 255 })) {
        std.debug.print("material check failed: even row {any}, odd row {any}\n", .{ even.*, odd.* });
        return error.WrongPixels;
    }
    try particleLayerCheck(&drawer, device, id);
    std.debug.print("material check ok: custom material '{s}' (ABI {d}) drew through the consumer's own compiled shader\n", .{ stripes.name, stripes.abi });
}
