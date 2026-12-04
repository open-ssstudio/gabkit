//! The impostor manifest (docs/formats/impostor.md): what `impostor-bake` writes beside its atlases and what `gk_impostor` reads. Pure data, no
//! GPU: the baker, the generated `<name>.zig` and the runtime share these types so the format has one home.
//!
//! An impostor set is a list of textures that all share one cell grid. Each cell shows the model in one clip frame seen from one direction.
//! The texture list, the view layout and the outline are open on purpose: emission or depth textures, hemi-octahedral views for static
//! props, and outline meshes for cards can be added without a new layout.
const std = @import("std");

/// Bumped when a field changes meaning. A reader refuses a manifest of another version.
pub const format_version: u32 = 1;
/// Clips one set holds. The runtime keeps their clip table in the frame block.
pub const max_clips: u32 = 16;
/// Corners of a cell's outline polygon at most (`Layout.outline_points`).
pub const max_outline_points: u32 = 8;

/// What a texture holds. Every texture has the atlas size and the cell grid of `Layout`.
pub const TextureKind = enum(u8) {
    /// Display-encoded (gamma 2.2) albedo in rgb and coverage in alpha.
    color,
    /// The surface normal in view space (x right, y up, z towards the camera) as `n * 0.5 + 0.5`; alpha 255 where covered.
    normal,
    /// Reserved: light the model gives off.
    emission,
    /// Reserved: depth of each texel relative to the card.
    depth,
};

/// How a cell index maps to a viewing direction.
pub const ViewLayout = enum(u8) {
    /// `directions` evenly spaced turns about the up axis at the baked camera pitch: direction `k` shows the model turned by `k / directions` of a circle.
    ring,
    /// Reserved: directions on a hemisphere, for props seen from many angles.
    hemi_octahedral,
};

/// One animation of the model, as baked: a run of frames that follow each other in the frame numbering of the whole set.
pub const Clip = struct {
    name: []const u8,
    /// The clip's first frame in the set's frame numbering.
    first_frame: u32,
    frames: u32,
    /// Frames a second at playback.
    fps: f32,
    loop: bool,
};

/// One image of the set.
pub const Texture = struct {
    kind: TextureKind,
    /// Path of the image beside the manifest.
    file: []const u8,
};

/// Everything a reader needs to find a cell in the textures and to place the card in the world. `impostor-bake` writes it as `<name>.zon`, and
/// the generated `<name>.zig` holds it as a constant.
pub const Layout = struct {
    version: u32 = format_version,
    view: ViewLayout = .ring,
    /// Directions per frame.
    directions: u32,
    /// Size of every texture in texels.
    width: u32,
    height: u32,
    /// Cells per row; cell `(frame * directions + direction)` sits at column `i % columns`, row `i / columns`.
    columns: u32,
    /// Cell size in texels.
    cell: [2]u32,
    /// The card in metres at scale 1: half width, the bottom edge (negative: below the feet) and the top edge, measured on the card.
    half_width: f32,
    bottom: f32,
    top: f32,
    /// The height at which a model is lit, metres at scale 1.
    light_height: f32,
    /// Texels per metre the set was baked at.
    pixels_per_metre: f32,
    /// The camera's pitch down from the horizon the set was baked at, radians.
    pitch: f32,
    textures: []const Texture,
    clips: []const Clip,
    /// Corners of each cell's outline polygon, 0 when the card is the whole rectangle (so far always). With `n` corners the cells' points
    /// follow each other in `outline`, in card space from -1 to 1 across the cell.
    outline_points: u32 = 0,
    outline: []const [2]f32 = &.{},

    /// The number of cells the clips fill: every frame from every direction.
    pub fn cellCount(l: Layout) u32 {
        var frames: u32 = 0;
        for (l.clips) |c| frames = @max(frames, c.first_frame + c.frames);
        return frames * l.directions;
    }

    /// Index of the cell that shows `frame` (counted over all clips) from `direction`.
    pub fn cellIndex(l: Layout, frame: u32, direction: u32) u32 {
        return frame * l.directions + direction;
    }

    /// The first texture of `kind`, if the set has one.
    pub fn textureOf(l: Layout, kind: TextureKind) ?Texture {
        for (l.textures) |t| if (t.kind == kind) return t;
        return null;
    }

    /// The index of the clip called `name` in `clips`, which is also the number an `Impostor` uses to pick it.
    pub fn clipIndex(l: Layout, name: []const u8) ?u32 {
        for (l.clips, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return @intCast(i);
        return null;
    }
};

/// What `validate` reports: the manifest is of another version, or its numbers do not add up.
pub const Error = error{ VersionMismatch, BadLayout };

/// Checks what a reader relies on: the version, a non-empty grid that holds every cell, at most `max_clips` clips, a colour texture and a
/// consistent outline.
pub fn validate(l: Layout) Error!void {
    if (l.version != format_version) return error.VersionMismatch;
    if (l.directions == 0 or l.columns == 0 or l.cell[0] == 0 or l.cell[1] == 0 or l.clips.len == 0 or l.clips.len > max_clips) return error.BadLayout;
    if (l.width != l.columns * l.cell[0]) return error.BadLayout;
    const rows = (l.cellCount() + l.columns - 1) / l.columns;
    if (l.height < rows * l.cell[1]) return error.BadLayout;
    if (l.textureOf(.color) == null) return error.BadLayout;
    if (l.outline_points > max_outline_points or l.outline.len != @as(usize, l.outline_points) * l.cellCount()) return error.BadLayout;
}

test "layout validates and indexes cells" {
    const clips = [_]Clip{ .{ .name = "walk", .first_frame = 0, .frames = 4, .fps = 8, .loop = true }, .{ .name = "hit", .first_frame = 4, .frames = 2, .fps = 8, .loop = false } };
    const textures = [_]Texture{.{ .kind = .color, .file = "a-color.png" }};
    var l: Layout = .{
        .directions = 8, .width = 40, .height = 120, .columns = 4, .cell = .{ 10, 10 }, .half_width = 0.5, .bottom = -0.2, .top = 1.5, .light_height = 0.6,
        .pixels_per_metre = 24, .pitch = 0.6, .textures = &textures, .clips = &clips,
    };
    try validate(l);
    try std.testing.expectEqual(@as(u32, 48), l.cellCount());
    try std.testing.expectEqual(@as(u32, 1), l.clipIndex("hit").?);
    try std.testing.expectEqual(@as(u32, 4 * 8 + 3), l.cellIndex(4, 3));
    l.version = 2;
    try std.testing.expectError(error.VersionMismatch, validate(l));
    l.version = 1;
    l.height = 10;
    try std.testing.expectError(error.BadLayout, validate(l));
}
