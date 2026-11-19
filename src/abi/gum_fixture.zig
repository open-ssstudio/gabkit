//! A small Gum project for the ABI tests and the C# smoke test: one screen `S` with a 50x20 container `Btn` at
//! (10, 10) that takes events, an "AB" text, a sprite and a nine-slice. `main` writes that bake and the
//! texture-free bindings bake to argv[1] and argv[2] (`zig build gum-fixture`).

const std = @import("std");
const gum = @import("gk_gum");

pub const Fixture = gum.layout.Fixture;

fn vs(s: []const u8) gum.data.Value {
    return .{ .str = s };
}

fn vf(f: f32) gum.data.Value {
    return .{ .float = f };
}

/// Fills `fx.d`. Textures: 0 `Kit/t.png`, 1 `Kit/n.png`, 2 the font page. Draw order: two glyphs (font page, table index 2, which the draw list numbers 0), sprite, nine-slice.
pub fn build(fx: *Fixture) !void {
    try fx.build(&.{
        .{ .name = "Btn", .vars = &.{ .{ "Width", vf(50) }, .{ "Height", vf(20) }, .{ "X", vf(10) }, .{ "Y", vf(10) } } },
        .{ .name = "T1", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AB") }, .{ "WidthUnits", .{ .int = 4 } }, .{ "HeightUnits", .{ .int = 4 } }, .{ "Width", vf(0) }, .{ "Height", vf(0) } } },
        .{ .name = "Spr", .base = Fixture.sprite, .vars = &.{.{ "SourceFile", vs("Kit/t.png") }} },
        .{ .name = "NS", .base = Fixture.nine_slice, .vars = &.{.{ "SourceFile", vs("Kit/n.png") }} },
    });
}

/// Texture-free fixture that exercises component paths independently of layout parenting.
pub const bindings_data: gum.data.Data = .{ .elements = &.{
    .{ .name = "Container", .kind = .container },
    .{ .name = "Card", .kind = .component, .base = 0, .instances = &.{
        .{ .name = "Label", .base = 0 },
    } },
    .{
        .name = "Bindings",
        .kind = .screen,
        .instances = &.{ .{ .name = "Card", .base = 1 }, .{ .name = "Play", .base = 0 } },
        .default = .{ .vars = &.{
            .{ .inst = "Play", .name = "Parent", .prop = .Parent, .value = vs("Card") },
            .{ .inst = "Play", .name = "Width", .prop = .Width, .value = vf(25) },
            .{ .inst = "Card", .name = "Width", .prop = .Width, .value = vf(60) },
        } },
    },
    .{ .name = "Small", .kind = .screen },
} };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.InvalidArguments;
    var fx = Fixture.init(arena);
    try build(&fx);
    const bytes = try gum.data.write(arena, &fx.d);
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(init.io, .{ .sub_path = args[1], .data = bytes });
    const bindings_bytes = try gum.data.write(arena, &bindings_data);
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = bindings_bytes });
}
