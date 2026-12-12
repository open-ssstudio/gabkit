//! Source vocabulary for one GabKit UI component or screen.

const std = @import("std");
const text_api = @import("gk_ui_text_api");
const motion = @import("gk_motion");

pub const Kind = enum {
    /// A named reusable template.
    component,
    /// A top-level view.
    screen,
};

pub const AxisSize = union(enum) {
    /// A fixed size in reference-canvas pixels.
    px: f32,
    /// A percentage of the parent's content extent, with 100 representing the full extent.
    percent: f32,
    /// Takes available space with a weight of one.
    fill,
    /// Takes a weighted share of available space along a stack's main axis.
    fill_weight: f32,
    /// Adds a signed canvas-pixel inset or outset to the parent's content extent.
    parent: f32,
    /// Fits measured content, then adds a signed canvas-pixel term.
    fit: f32,
    /// Takes a percentage of the source region or texture extent.
    texture: f32,
    /// Multiplies the resolved size of the other axis.
    aspect: f32,
    /// Uses the texture aspect, inverting it for height, times this multiplier.
    texture_aspect: f32,

    pub fn usesTexture(size: AxisSize) bool {
        return size == .texture or size == .texture_aspect;
    }
};

pub const Size = struct {
    /// Width mode.
    w: AxisSize = .fill,
    /// Height mode.
    h: AxisSize = .fill,
};

pub const Limits = struct {
    /// Width bound in pixels, if set.
    w: ?f32 = null,
    /// Height bound in pixels, if set.
    h: ?f32 = null,
};

pub const Anchor = enum {
    /// Top edge, at the inline start.
    top_start,
    /// Top edge, centered.
    top,
    /// Top edge, at the inline end.
    top_end,
    /// Inline start edge, centered vertically.
    start,
    /// Center on both axes.
    center,
    /// Inline end edge, centered vertically.
    end,
    /// Bottom edge, at the inline start.
    bottom_start,
    /// Bottom edge, centered.
    bottom,
    /// Bottom edge, at the inline end.
    bottom_end,
    /// Stretch between both edges.
    stretch,
};

pub const Align = enum {
    /// Align to the start edge.
    start,
    /// Center along the axis.
    center,
    /// Align to the end edge.
    end,
    /// Extend along the available axis.
    stretch,
    /// Distribute spare space between siblings on the main axis.
    space_between,
};

pub const Stack = struct {
    /// Reference-canvas pixels between participating siblings.
    gap: f32 = 0,
    /// Distribution along the stack's main axis.
    align_main: Align = .start,
    /// Alignment along the stack's cross axis.
    align_cross: Align = .start,
    /// Uses each child's anchor and pivot, with the previous sibling's far edge as the stack origin.
    gum_positions: bool = false,
};

pub const Layout = union(enum) {
    /// Places children by anchor, pivot and offset.
    free,
    /// Places children along the horizontal axis.
    row: Stack,
    /// Places children along the vertical axis.
    column: Stack,
};

pub const Sprite = struct {
    /// PNG path relative to the document's asset root. Empty hides this renderable.
    tex: []const u8 = "",
    /// Source rectangle in PNG pixels as left, top, width and height.
    region: ?[4]u32 = null,
    /// RGB hex value or palette token.
    tint: []const u8 = "#FFFFFF",
};

pub const Nine = struct {
    /// PNG path relative to the document's asset root. Empty hides this renderable.
    tex: []const u8 = "",
    /// Shared width of the texture's edge strips in pixels.
    border: f32 = 0,
    /// Destination border per source pixel at reference scale.
    border_scale: f32 = 1,
    /// Source rectangle in PNG pixels as left, top, width and height.
    region: ?[4]u32 = null,
    /// RGB hex value or palette token.
    tint: []const u8 = "#FFFFFF",
};

pub const String = union(enum) {
    /// Text used verbatim.
    literal: []const u8,
    /// Entry in the active localization table.
    key: []const u8,
    /// Authored markup compiled by the baker.
    rich: []const u8,
    /// Authored fallback markup and its localization key.
    rich_key: struct { key: []const u8, source: []const u8 },
    /// Binary-only payload produced by the baker.
    baked_rich: BakedRich,

    pub const BakedRich = struct { key: ?[]const u8, wire: []const u8 };
};

pub const VAlign = enum { start, center, end };

pub const Outline = struct {
    width: f32,
    color: [3]u8 = .{ 0, 0, 0 },
};

pub const Shrink = struct { min_scale: f32 = 0.6 };

pub const Text = struct {
    /// Literal or localizable text.
    str: String = .{ .literal = "" },
    /// Name in the host's style catalog.
    style: []const u8,
    /// Existing font asset, when supplied, relative to the document's asset root.
    font_file: ?[]const u8 = null,
    halign: text_api.HAlign = .start,
    valign: VAlign = .start,
    wrap: text_api.Wrap = .word,
    max_lines: u32 = 0,
    line_height: f32 = 1,
    outline: ?Outline = null,
    /// Measures a fit width unwrapped and a fit height against max width if both axes fit.
    fit_unwrapped: bool = false,
    /// RGB hex value or palette token.
    tint: []const u8 = "#FFFFFF",
    shrink: ?Shrink = null,
};

pub const Property = enum {
    /// Width mode.
    w,
    /// Height mode.
    h,
    /// Minimum width.
    min_w,
    /// Minimum height.
    min_h,
    /// Maximum width.
    max_w,
    /// Maximum height.
    max_h,
    /// Horizontal offset.
    x,
    /// Vertical offset.
    y,
    /// Free-placement anchor.
    anchor,
    /// Free-placement pivot.
    pivot,
    /// Container insets.
    padding,
    /// Container layout specification.
    layout,
    /// Spacing between stack children.
    gap,
    /// Participation in flow and fit measurement.
    ignore_layout,
    /// Visibility flag.
    visible,
    /// Child clipping flag.
    clip,
    /// Opacity.
    alpha,
    /// Render texture path.
    tex,
    /// Source texture rectangle.
    region,
    /// Nine-slice border width.
    border,
    /// Renderable color.
    tint,
    /// Literal or localized text.
    text,
    /// Name of the text style.
    style,
    /// Optional text font asset.
    font_file,
    /// Named state selection in the specified category.
    state,
    halign,
    valign,
    wrap,
    max_lines,
    line_height,
    border_scale,
    outline,
    x_percent,
    y_percent,
    shrink,
    /// Counterclockwise paint rotation in degrees.
    rotation,
    /// Place a direct child of a screen root against the full canvas.
    ignore_safe_area,
    /// The node's sprite or nine-slice is a soft mask for every descendant.
    mask,
    /// Draw the mask node's own sprite too (default: the mask shape is invisible).
    mask_show_graphic,
    /// Keep what the mask hides and hide what it keeps.
    mask_invert,
    /// Grows the hit rectangle by this many canvas pixels per side (horizontal, vertical); layout and paint stay.
    hit_padding,
    /// The node is a 3D view: the host draws the scene registered under this id (zero: not a 3D view).
    view3d,
    /// How much of the sprite or nine-slice is drawn, 0 to 1 (`Fill.amount`). Clamped when drawn, so springs may overshoot.
    fill_amount,
    /// How far the tiled sprite is scrolled, in whole repeats (`Tile.offset`). Any finite number; 1 is one whole tile.
    tile_offset,
    /// Mirrors the sprite or nine-slice left to right (`Node.flip_x`).
    flip_x,
    /// Mirrors the sprite or nine-slice top to bottom (`Node.flip_y`).
    flip_y,
};

pub const Value = union(enum) {
    /// Value of a size mode property.
    size: AxisSize,
    /// Scalar pixel value.
    number: f32,
    /// Optional bound in pixels.
    limit: ?f32,
    /// Boolean property value.
    boolean: bool,
    /// Alpha in the inclusive range 0–255.
    byte: u8,
    /// Texture path, tint or style name.
    string: []const u8,
    /// Text payload.
    text: String,
    /// Anchor point.
    anchor: Anchor,
    /// Fractional pivot or symmetric horizontal/vertical padding.
    pair: [2]f32,
    /// Container specification.
    layout: Layout,
    /// Optional source texture rectangle.
    region: ?[4]u32,
    /// Optional font asset path.
    font_file: ?[]const u8,
    /// Selections on a single target.
    state: []const Selection,
    halign: text_api.HAlign,
    valign: VAlign,
    wrap: text_api.Wrap,
    count: u32,
    outline: ?Outline,
    shrink: ?Shrink,
};

pub const Selection = struct {
    /// Empty names the uncategorized group.
    category: []const u8,
    name: []const u8,
};

pub const SelectionKey = struct {
    path: []const u8,
    category: []const u8,

    pub const Set = std.HashMapUnmanaged(SelectionKey, void, Context, std.hash_map.default_max_load_percentage);

    const Context = struct {
        pub fn hash(_: Context, key: SelectionKey) u64 {
            return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, key.path), key.category);
        }

        pub fn eql(_: Context, a: SelectionKey, b: SelectionKey) bool {
            return std.mem.eql(u8, a.path, b.path) and std.mem.eql(u8, a.category, b.category);
        }
    };
};

pub const Patch = struct {
    /// Slash-separated node path relative to the target root. Empty addresses the target root itself.
    node: []const u8 = "",
    /// Property to assign.
    prop: Property,
    /// Typed assignment value.
    value: Value,
};

pub const Exposure = struct {
    /// Name callers use to address this property.
    name: []const u8,
    /// Slash-separated path relative to the document root, or empty for the root.
    node: []const u8 = "",
    /// Property exposed at this path.
    prop: Property,
    /// Category for a state selector. Empty names the uncategorized group.
    category: []const u8 = "",
};

pub const StateConstraint = enum {
    aspect,
    width,
    height,
    texture,
    stack,
    text_wrap,

    pub fn forProperty(prop: Property) ?StateConstraint {
        return switch (prop) {
            .w, .h => .aspect,
            .min_w, .max_w => .width,
            .min_h, .max_h => .height,
            .tex, .region, .border => .texture,
            .layout, .gap => .stack,
            .shrink, .wrap => .text_wrap,
            else => null,
        };
    }
};

pub const StateReset = struct {
    node: []const u8,
    prop: Property,
};

/// Tween between the on-screen values and a selected state's values. Zero duration and delay mean instant. A transition
/// may name a clip instead: the state's values apply at once and the clip plays over them.
pub const Transition = struct {
    duration_ms: f32 = 0,
    /// Any named easing except `unset` and `custom_curve`.
    ease: motion.Ease = .linear,
    delay_ms: f32 = 0,
    /// A clip of the document that declares the transition, played when the state is selected, in place of
    /// `duration_ms`, `ease` and `delay_ms` (which keep their defaults). Wire v13.
    clip: []const u8 = "",

    pub fn valid(t: Transition) bool {
        if (t.clip.len != 0) return t.duration_ms == 0 and t.delay_ms == 0 and t.ease == .linear;
        return nonnegative(t.duration_ms) and nonnegative(t.delay_ms) and
            t.ease != .unset and t.ease != .custom_curve and std.enums.tagName(motion.Ease, t.ease) != null;
    }

    /// No tween and no clip: the state applies at once.
    pub fn instant(t: Transition) bool {
        return t.duration_ms == 0 and t.delay_ms == 0 and t.clip.len == 0;
    }
};

pub const State = struct {
    /// State name within its category.
    name: []const u8,
    /// Assignments applied in order when the state is selected.
    set: []const Patch = &.{},
    /// Baked assignments that restore the instantiated base value. Omitted from ZON.
    reset: []const StateReset = &.{},
    /// Replaces the category's transition when this state is entered. Baked from `Document.transitions`.
    transition: ?Transition = null,
};

pub const Category = struct {
    /// Category name. Empty names the uncategorized group.
    name: []const u8,
    /// Selectable states ordered as authored.
    states: []const State = &.{},
    /// Default transition for entering any state of this category. Baked from `Document.transitions`.
    transition: ?Transition = null,
};

/// Source form of a category's transitions, keyed by category name in `.transitions`.
pub const CategoryTransition = struct {
    /// Empty names the uncategorized group. Taken from the map key, not a field.
    category: []const u8 = "",
    default: Transition = .{},
    states: []const StateTransition = &.{},
};

pub const StateTransition = struct {
    name: []const u8,
    transition: Transition,
};

pub const DynamicPaint = struct {
    transform: bool = false,
    color: bool = false,

    pub fn enabled(hint: DynamicPaint) bool {
        return hint.transform or hint.color;
    }
};

pub const Node = struct {
    /// Unique name among siblings.
    name: []const u8,
    /// A spec wrote this node and its subtree: the editor shows them read-only and refuses to edit them. Source only: the
    /// binary format does not carry it.
    generated: bool = false,
    /// Width and height specifications.
    size: Size = .{},
    /// Minimum measured dimensions.
    min: Limits = .{},
    /// Maximum measured dimensions.
    max: Limits = .{},
    /// Horizontal and vertical displacements in pixels.
    offset: [2]f32 = .{ 0, 0 },
    /// Optional position as a percentage of the parent content extent, plus the pixel offset.
    x_percent: ?f32 = null,
    y_percent: ?f32 = null,
    /// Point of the parent's content box used in free placement.
    anchor: Anchor = .top_start,
    /// Fraction of this node's extent placed on the anchor, measured from start/top.
    pivot: [2]f32 = .{ 0, 0 },
    /// Symmetric horizontal and vertical insets in reference-canvas pixels.
    padding: [2]f32 = .{ 0, 0 },
    /// Layout used for this node's children.
    layout: Layout = .free,
    /// Excludes this node from its parent's flow and fit measurement.
    ignore_layout: bool = false,
    /// Whether this node is visible.
    visible: bool = true,
    /// Whether this node clips its children to its bounds.
    clip: bool = false,
    /// Opacity from 0 (transparent) to 255 (opaque).
    alpha: u8 = 255,
    /// Sprite renderable, when present.
    sprite: ?Sprite = null,
    /// Nine-slice renderable, when present.
    nine: ?Nine = null,
    /// Text renderable, when present.
    text: ?Text = null,
    /// Component name referenced by this node.
    instance: ?[]const u8 = null,
    /// Default state selections on this node.
    state: []const Selection = &.{},
    /// Default-valued properties explicitly written alongside a state selection.
    authored_defaults: u64 = 0,
    /// Assignments relative to an instance or extended root.
    overrides: []const Patch = &.{},
    /// Path to an inherited parent of this child, relative to its declaring parent.
    mount: []const u8 = "",
    /// Locally declared children, in layout and paint order.
    children: []const Node = &.{},
    /// Paint rotation in degrees, counterclockwise about pivot.
    rotation: f32 = 0,
    /// Use the full canvas for placement and clipping when parented directly to a screen root.
    ignore_safe_area: bool = false,
    /// Soft mask: this node's sprite or nine-slice alpha scales every descendant (docs/ui-stack.md, "Soft masks").
    mask: bool = false,
    mask_show_graphic: bool = false,
    mask_invert: bool = false,
    dynamic: DynamicPaint = .{},
    /// UI particle effect drawn at this node's place in the tree (docs/ui-stack.md, "UI particles").
    particles: ?Particles = null,
    /// Canvas pixels the hit rectangle grows by on each side (horizontal, vertical). Layout and painting are unchanged.
    hit_padding: [2]f32 = .{ 0, 0 },
    /// 3D view id the host resolves, zero for none (docs/ui-stack.md, "3D views"). Wire v11; appended last.
    view3d: u16 = 0,
    /// Draws only part of the sprite or nine-slice (docs/ui-stack.md, "Fill"). Wire v12.
    fill: ?Fill = null,
    /// Sampling filter of the sprite or nine-slice; null inherits from the parent, then the host default. Wire v12.
    filter: ?Filter = null,
    /// Repeats the sprite across the node (docs/ui-stack.md, "Tile"). Wire v12.
    tile: ?Tile = null,
    /// Draws the sprite or nine-slice mirrored left to right, as if the texture were flipped (docs/ui-stack.md, "Flip").
    /// Layout, fill and hit testing do not change. A tiled sprite's pattern is mirrored, and `tile.offset` still scrolls
    /// it the same way on screen as unflipped, like a mirrored world sprite. Wire v13.
    flip_x: bool = false,
    /// Draws the sprite or nine-slice mirrored top to bottom, with the same rules as `flip_x`. Wire v13.
    flip_y: bool = false,
    /// The sprite's material: a preset of the document's `.materials`, with values this node changes (docs/ui-stack.md,
    /// "Materials"). Source only: the bake checks it and stores the result in `uib.Node`, so a loaded binary has null here.
    material: ?NodeMaterial = null,
};

/// How a sprite, nine-slice or inline text icon samples its texture when it is not drawn at its source size. Never
/// applies to glyphs.
pub const Filter = enum {
    /// Nearest texel. Crisp at whole-number scales; at 2.5x the art pixels come out two and three screen pixels wide
    /// in turn and shimmer when the sprite moves.
    point,
    /// Bilinear. Smooth, so pixel art looks blurry.
    linear,
    /// Pixel art that stays crisp at any scale: every art pixel is flat and even, and only about one screen pixel at
    /// each pixel edge is smoothed. When an art pixel is smaller than a screen pixel it is `linear` (with mips when the
    /// texture has them). It keeps the sample inside the sprite's source rectangle, so a sprite in an atlas never shows
    /// its neighbour. Call `Drawer.enableSharp` first. Sprites, sprite layers and unmasked UI quads draw it with the
    /// `straight_alpha`, `premultiplied_alpha`, `additive` and `additive_premultiplied` blends. A sprite with a material,
    /// a UI quad under a soft mask, a particle layer, any other blend and a 3D billboard draw `point` instead, which can
    /// shimmer when the art is drawn smaller than its size: use `linear` there (docs/host.md, "Sharp sprites").
    sharp,
};

/// Draws only a part of a sprite or nine-slice, like a progress ring or bar.
pub const Fill = struct {
    /// Fraction drawn. Clamped to 0..1 when drawn, so a spring may overshoot.
    amount: f32 = 1,
    /// A radial sweep, or the edge a bar grows from.
    kind: Shape = .radial,
    /// Radial only: degrees counterclockwise from the top, the same sign as `Node.rotation`.
    start_angle: f32 = 0,
    /// Radial only.
    clockwise: bool = true,

    /// The kind of fill: a sweep around the node or a bar that grows from an edge.
    pub const Shape = enum {
        /// A sweep around the node centre.
        radial,
        /// A bar that grows from the inline start. Mirrors in RTL.
        from_start,
        /// A bar that grows from the inline end. Mirrors in RTL.
        from_end,
        /// A bar that grows from the top edge.
        from_top,
        /// A bar that grows from the bottom edge.
        from_bottom,
    };
};

/// Repeats a whole sprite texture across the node.
pub const Tile = struct {
    /// Canvas pixels per texture pixel. Must be above 0.
    scale: f32 = 1,
    /// Scroll in repeats, so 1 is one whole tile and a 0..1 loop is seamless.
    offset: [2]f32 = .{ 0, 0 },
};

/// Where a UI particle effect emits.
pub const ParticleEmit = enum {
    /// The effect's own `shape`, centred on the node.
    effect,
    /// Uniformly inside the node's rectangle (the effect's shape becomes a rectangle of the node's size).
    area,
    /// On the node's rectangle outline.
    outline,
};

pub const Particles = struct {
    /// Effect id in the registry the host gives `gk_ui_fx`.
    effect: []const u8,
    emit: ParticleEmit = .effect,
    /// Plays at bind and whenever the node becomes visible again; otherwise only `play` / `burst` start it.
    play: bool = true,
    /// Steps with the real-time `dt` (it runs while the game is paused); false steps with the game `dt`.
    realtime: bool = true,
    /// Seed of the node's random stream; 0 derives one from the runtime's stream.
    seed: u32 = 0,
};

pub const CanvasScaler = union(enum) {
    letterbox,
    constant_pixel_size: struct { scale_factor: f32 = 1 },
    scale_with_screen_size: struct {
        reference_resolution: ?[2]f32 = null,
        screen_match_mode: ScreenMatchMode = .match_width_or_height,
        match: f32 = 0,
    },
    constant_physical_size: struct {
        physical_unit: PhysicalUnit = .point,
        fallback_screen_dpi: f32 = 96,
        default_sprite_dpi: f32 = 96,
    },

    pub const ScreenMatchMode = enum { match_width_or_height, expand, shrink };

    pub const PhysicalUnit = enum {
        centimeter,
        millimeter,
        inch,
        point,
        pica,

        pub fn unitsPerInch(unit: PhysicalUnit) f64 {
            return switch (unit) {
                .centimeter => 2.54,
                .millimeter => 25.4,
                .inch => 1,
                .point => 72,
                .pica => 6,
            };
        }
    };

    pub fn valid(scaler: CanvasScaler) bool {
        return switch (scaler) {
            .letterbox => true,
            .constant_pixel_size => |mode| positive(mode.scale_factor),
            .scale_with_screen_size => |mode| blk: {
                if (mode.reference_resolution) |r| {
                    if (!positive(r[0]) or !positive(r[1])) break :blk false;
                }
                break :blk mode.match >= 0 and mode.match <= 1;
            },
            .constant_physical_size => |mode| positive(mode.fallback_screen_dpi) and positive(mode.default_sprite_dpi),
        };
    }

    fn positive(value: f32) bool {
        return std.math.isFinite(value) and value > 0;
    }
};

pub const Document = struct {
    /// Whether this document is a reusable component or top-level screen.
    kind: Kind,
    /// Unique project-wide document name.
    name: []const u8,
    /// Base component of this variant, if any.
    extends: ?[]const u8 = null,
    /// Canvas dimensions in reference pixels when specified by the project.
    canvas: ?[2]f32 = null,
    scaler: CanvasScaler = .letterbox,
    /// Asset directory relative to the bake project root.
    asset_root: []const u8 = ".",
    /// Document's top node.
    root: Node,
    /// Named properties visible to callers of the component.
    exposes: []const Exposure = &.{},
    /// Grouped named assignments.
    states: []const Category = &.{},
    /// Source-only transitions per category. The baker moves them onto `states`.
    transitions: []const CategoryTransition = &.{},
    /// Behavior names to bind on instantiation.
    behaviors: []const []const u8 = &.{},
    /// Names of the events clip keys report, in id order (docs/ui-stack.md, "Clips"). Wire v13.
    events: []const []const u8 = &.{},
    /// Named ease curves that clip blocks can use in place of an ease. Wire v13.
    curves: []const ClipCurve = &.{},
    /// Named animations of this document's nodes, in authoring order, which is their id order. Wire v13.
    clips: []const Clip = &.{},
    /// Material presets the document's sprite nodes name (docs/ui-stack.md, "Materials"). Wire v13.
    materials: []const Material = &.{},
};

// ---- materials (docs/ui-stack.md, "Materials") ----

/// A material preset: a shader the game registers and values for some of its parameters. The names, types and places of
/// the parameters come from the shader's layout, never from the screen.
pub const Material = struct {
    /// Preset name. Taken from the map key, not a field.
    name: []const u8 = "",
    /// A built-in (`flash`, `tint`, `outline`, `dissolve`, `palette`, `grayscale`, `glow`, `cracks`) or a game shader whose
    /// layout file the bake was given.
    shader: []const u8,
    /// Values by parameter name. A parameter left out is zero, or a built-in's default.
    params: []const MaterialParam = &.{},
    /// Texels of room around the sprite for a game shader that draws past its edge, 0 to 16. A built-in outline or glow
    /// works out its own.
    pad: u8 = 0,
    /// The second texture a shader samples (a texture path, as a sprite's `.tex`), or null for none.
    texture: ?[]const u8 = null,
};

/// A value for one parameter: a number, a pair, a list of three or four numbers, or a colour (`#RRGGBB`, `#RRGGBBAA`, a
/// palette token) for a `vec3` or `vec4`.
pub const MaterialParam = struct { name: []const u8, value: ClipValue };

/// A node's material, written `"preset"` or `.{ "preset", .{ .param = value, ... } }`. The node keeps its own copy of the
/// preset's values: changing or animating one changes this node only.
pub const NodeMaterial = struct {
    preset: []const u8,
    /// Values this node changes.
    set: []const MaterialParam = &.{},
};

// ---- clips (docs/ui-stack.md, "Clips") ----

/// A named clip: tracks of blocks on node targets, keys that report events, and other clips it uses.
pub const Clip = struct {
    /// Clip name. Taken from the map key, not a field.
    name: []const u8 = "",
    /// Seconds. Every block, key and use must end by then.
    length: f32,
    /// Plays again from the start when it ends. A looping clip has no `then` and cannot be used by another clip.
    loop: bool = false,
    /// Named times, each a number of seconds or another mark plus an offset.
    marks: []const ClipMark = &.{},
    /// Points that scale, squash and rotation turn about, per node path: 0 to 1 from the left and top of the node.
    pivots: []const ClipPivot = &.{},
    /// What the clip animates: one track per node and target.
    tracks: []const ClipTrack = &.{},
    /// Other clips of this document played on a node, or on a row of nodes one `stagger` apart.
    uses: []const ClipUse = &.{},
    /// Events reported at a time, each optionally bursting a UI particle node.
    keys: []const ClipKey = &.{},
    /// A clip of this document that starts when this one ends.
    then: ?[]const u8 = null,
    /// A clip of this document played in place of this one when reduced motion is on.
    reduced: ?[]const u8 = null,
};

/// A time in a clip: `offset` seconds after the mark `mark`, or after the clip's start when `mark` is empty. Written as a
/// number, a mark name, or `.{ "mark", offset }`.
pub const ClipTime = struct {
    /// A mark of the clip, or empty for the clip's start.
    mark: []const u8 = "",
    /// Seconds after the mark.
    offset: f32 = 0,
};

/// A named time in a clip (`Clip.marks`), which blocks, keys and uses can start at.
pub const ClipMark = struct { name: []const u8, at: ClipTime };

/// The point a node's scale, squash and rotation turn about during a clip (`Clip.pivots`).
pub const ClipPivot = struct {
    /// Node path relative to the clip's root ("" is the root itself).
    node: []const u8,
    /// 0 to 1 from the left and top of the node.
    pivot: [2]f32,
};

/// What a track animates. Paint targets are relative and never lay the screen out again: an offset adds, a scale and a
/// tint multiply, a rotation adds, and each is neutral at rest. Property targets write the node's real value.
pub const ClipTarget = enum {
    /// Canvas pixels added to the paint position (a pair).
    offset,
    /// The horizontal part of `offset`.
    offset_x,
    /// The vertical part of `offset`.
    offset_y,
    /// A uniform paint scale; 1 is rest.
    scale,
    /// The horizontal paint scale alone; 1 is rest.
    scale_x,
    /// The vertical paint scale alone; 1 is rest.
    scale_y,
    /// Height multiplied and width divided by this number; 1 is rest.
    squash,
    /// Degrees counterclockwise added to the paint rotation.
    rotation,
    /// An RGBA multiply of the subtree, written `#RRGGBB`, `#RRGGBBAA` or as a palette token.
    tint,
    /// Opacity, 0 to 255 (the `alpha` property).
    alpha,
    /// The `visible` property. Step blocks only.
    visible,
    /// `fill.amount`; the node needs a `fill`.
    fill_amount,
    /// `tile.offset` (a pair); the node needs a `tile`.
    tile_offset,
    /// The width in canvas pixels; the node's width must be a pixel size. Lays the screen out again.
    w,
    /// The height in canvas pixels; the node's height must be a pixel size. Lays the screen out again.
    h,
    /// A parameter of the node's material, written `.@"material.NAME"`: a `float`, `vec2`, `vec3` or `vec4` of the shader's
    /// block (`ClipTrack.param` names it). Absolute, like a property.
    material,
    /// `PaintTransform.parent_axes`: `true` stretches the paint scale (and squash) along the parent's axes while the node is
    /// turned, `false` along the node's own. Step blocks only.
    parent_axes,

    /// The kind of value its blocks take.
    pub fn valueKind(target: ClipTarget) std.meta.Tag(ClipValue) {
        return switch (target) {
            .offset, .tile_offset => .pair,
            .tint => .color,
            .visible, .parent_axes => .boolean,
            // The parameter's type decides: a number, a pair, or three or four numbers or a colour.
            .material => .numbers,
            else => .number,
        };
    }

    /// The values the target writes, one bit each: two tracks on one node may not share a bit (`.scale` with `.scale_x`).
    pub fn channels(target: ClipTarget) u32 {
        comptime std.debug.assert(std.enums.values(ClipTarget).len + 4 <= 32);
        return switch (target) {
            .offset => 0b11,
            .offset_x => 0b01,
            .offset_y => 0b10,
            .scale => 0b1100,
            .scale_x => 0b0100,
            .scale_y => 0b1000,
            else => @as(u32, 1) << @intCast(@as(u32, @intFromEnum(target)) + 4),
        };
    }

    /// Why `node` cannot take this target, or null when it can. `.material` is checked against the node's baked material
    /// instead, which a source node does not carry.
    pub fn missing(target: ClipTarget, node: Node) ?[]const u8 {
        return switch (target) {
            .fill_amount => if (node.fill == null) "the node has no .fill" else null,
            .tile_offset => if (node.tile == null) "the node has no .tile" else null,
            .w => if (node.size.w != .px) "the node's width is not a pixel size" else null,
            .h => if (node.size.h != .px) "the node's height is not a pixel size" else null,
            else => null,
        };
    }

    /// Whether `lanes` (as `uib.Block` stores a value) is a value this target takes: finite, alpha 0 to 255, squash
    /// above 0, sizes not negative, a flag 0 or 1, colour channels 0 to 1, and unused lanes 0.
    pub fn validLanes(target: ClipTarget, lanes: [4]f32) bool {
        const used: usize = switch (target.valueKind()) {
            .number, .boolean => 1,
            .pair => 2,
            .color, .numbers => 4,
        };
        for (lanes[used..]) |v| if (v != 0) return false;
        for (lanes[0..used]) |v| if (!std.math.isFinite(v)) return false;
        const v = lanes[0];
        return switch (target) {
            .alpha => v >= 0 and v <= 255,
            .squash => v > 0,
            .w, .h => v >= 0,
            .visible, .parent_axes => v == 0 or v == 1,
            .tint => for (lanes) |c| {
                if (c < 0 or c > 1) break false;
            } else true,
            else => true,
        };
    }
};

/// A block's value: a number, a pair, a colour or a flag, as its track's target takes.
pub const ClipValue = union(enum) {
    /// One number.
    number: f32,
    /// Two numbers, x then y.
    pair: [2]f32,
    /// `#RRGGBB`, `#RRGGBBAA` or a palette token.
    color: []const u8,
    /// A flag, for `visible` and `parent_axes`.
    boolean: bool,
    /// Three or four numbers, for a material's `vec3` or `vec4`.
    numbers: []const f32,
};

/// The blocks that animate one target of one node, in time order.
pub const ClipTrack = struct {
    /// Node path relative to the clip's root ("" is the root itself, or the node a `uses` entry names).
    node: []const u8,
    target: ClipTarget,
    /// The parameter name of a `.material` target; empty for every other target.
    param: []const u8 = "",
    /// The track's blocks. Tweens on one track may not overlap.
    blocks: []const ClipBlock,
};

/// One block on a track: a tween sets the value, and a ring, shake or wobble adds an oscillation on top.
pub const ClipBlock = struct {
    /// When the block starts.
    at: ClipTime = .{},
    /// Seconds. Left out, a tween is a step that jumps to `to` at `at`. Oscillations need one.
    dur: ?f32 = null,
    shape: Shape,

    /// What the block does: set the value (`tween`) or add an oscillation on top of it.
    pub const Shape = union(enum) {
        tween: ClipTween,
        ring: ClipRing,
        shake: ClipShake,
        wobble: ClipWobble,
    };
};

/// A block that moves the track's value from `from` to `to`.
pub const ClipTween = struct {
    /// Left out, the block starts from the previous tween's `to` on the track, or from the node's value when the clip
    /// starts if no tween comes before it.
    from: ?ClipValue = null,
    /// The value at the end of the block, held until the next tween starts.
    to: ClipValue,
    /// Any named ease except `unset` and `custom_curve`.
    ease: motion.Ease = .linear,
    /// A name in the document's `.curves`, used in place of `ease`.
    curve: []const u8 = "",
};

/// A kick that rings back to rest: `amount * sin(tau * hz * t) * e^(-t / decay)`, with `t` and `decay` in seconds. This is
/// the motion standard's ring, not `gk_motion`'s punch, which adds a linear fade.
pub const ClipRing = struct { amount: ClipValue, hz: f32, decay: f32 };

/// Random offsets up to `amount` per lane, redrawn `hz` times a second and fading out over the block.
pub const ClipShake = struct {
    /// The largest offset, per lane.
    amount: ClipValue,
    /// How many new offsets a second.
    hz: f32,
    /// Left out, the baker derives one from the clip, the node path and the target, so the shake is the same every run.
    seed: ?u32 = null,
};

/// A plain sine, `amount * sin(tau * hz * t)`, optionally fading in or out over the block.
pub const ClipWobble = struct {
    /// The largest swing, per lane.
    amount: ClipValue,
    /// Swings a second.
    hz: f32,
    fade: Fade = .none,

    /// Whether the wobble keeps its full size, grows from nothing over the block (`in`) or dies away over it (`out`).
    pub const Fade = enum { none, in, out };
};

/// Another clip played on `on`: its node paths are relative to that node. With several nodes, row `i` starts
/// `i * stagger` seconds after `at`.
pub const ClipUse = struct {
    /// A clip of this document, or `"Doc/clip"` for a clip of a library document (a project document or one GabKit ships,
    /// such as `"GkMotion/pop_in"`). The baker copies a library clip's tracks, marks and curves onto the `on` node. A library
    /// clip must have no keys, and a library clip cannot use clips of a third document.
    clip: []const u8,
    /// One node path, or a list of them.
    on: []const []const u8,
    /// When the used clip starts, for the first node.
    at: ClipTime = .{},
    /// Seconds between the starts of one node and the next, when `on` lists several.
    stagger: f32 = 0,
};

/// A moment in a clip that reports an event (`Screen.pollClipEvent`) and can start particles, a sound or a haptic.
pub const ClipKey = struct {
    /// When the key fires.
    at: ClipTime = .{},
    /// A name in the document's `.events`.
    event: []const u8,
    /// A node path with `.particles` whose `.play` is false: the key bursts it.
    burst: ?[]const u8 = null,
    /// A sound id the host maps to its audio, like `Feel.cues` (zero for none). Raised as a clip cue when the playhead
    /// reaches the key (`Screen.takeClipCues`).
    sound: u32 = 0,
    /// A haptic id for `host.haptics.play` (zero for none): 1 to 4 are the standard effects, 16 to 255 the game's own.
    haptic: u32 = 0,
};

/// A custom easing curve a tween names in place of an ease (`ClipTween.curve`).
pub const ClipCurve = struct {
    /// Curve name. Taken from the map key, not a field.
    name: []const u8 = "",
    /// Keys from time 0 to 1, evaluated with `gk_motion.Curve`.
    keys: []const motion.Key,
};

pub fn propertyType(prop: Property) std.meta.Tag(Value) {
    return switch (prop) {
        .w, .h => .size,
        .min_w, .min_h, .max_w, .max_h, .x_percent, .y_percent => .limit,
        .x, .y, .gap, .border, .line_height, .border_scale, .rotation, .fill_amount => .number,
        .halign => .halign,
        .valign => .valign,
        .wrap => .wrap,
        .max_lines, .view3d => .count,
        .anchor => .anchor,
        .pivot, .padding, .hit_padding, .tile_offset => .pair,
        .layout => .layout,
        .ignore_layout, .visible, .clip, .ignore_safe_area, .mask, .mask_show_graphic, .mask_invert, .flip_x, .flip_y => .boolean,
        .alpha => .byte,
        .tex, .tint, .style => .string,
        .state => .state,
        .region => .region,
        .text => .text,
        .font_file => .font_file,
        .outline => .outline,
        .shrink => .shrink,
    };
}

/// Returns null if a node does not support the property.
pub fn property(node: Node, prop: Property) ?Value {
    return switch (prop) {
        .w => .{ .size = node.size.w },
        .h => .{ .size = node.size.h },
        .min_w => .{ .limit = node.min.w },
        .min_h => .{ .limit = node.min.h },
        .max_w => .{ .limit = node.max.w },
        .max_h => .{ .limit = node.max.h },
        .x => .{ .number = node.offset[0] },
        .y => .{ .number = node.offset[1] },
        .x_percent => .{ .limit = node.x_percent },
        .y_percent => .{ .limit = node.y_percent },
        .anchor => .{ .anchor = node.anchor },
        .pivot => .{ .pair = node.pivot },
        .rotation => .{ .number = node.rotation },
        .padding => .{ .pair = node.padding },
        .hit_padding => .{ .pair = node.hit_padding },
        .layout => .{ .layout = node.layout },
        .gap => switch (node.layout) {
            .free => null,
            .row, .column => |stack| .{ .number = stack.gap },
        },
        .ignore_layout => .{ .boolean = node.ignore_layout },
        .visible => .{ .boolean = node.visible },
        .clip => .{ .boolean = node.clip },
        .ignore_safe_area => .{ .boolean = node.ignore_safe_area },
        .mask => .{ .boolean = node.mask },
        .mask_show_graphic => .{ .boolean = node.mask_show_graphic },
        .mask_invert => .{ .boolean = node.mask_invert },
        .view3d => .{ .count = node.view3d },
        .fill_amount => .{ .number = if (node.fill) |f| f.amount else return null },
        .tile_offset => .{ .pair = if (node.tile) |t| t.offset else return null },
        .flip_x => .{ .boolean = if (node.sprite != null or node.nine != null) node.flip_x else return null },
        .flip_y => .{ .boolean = if (node.sprite != null or node.nine != null) node.flip_y else return null },
        .alpha => .{ .byte = node.alpha },
        .tex => .{ .string = if (node.sprite) |s| s.tex else if (node.nine) |n| n.tex else return null },
        .region => .{ .region = if (node.sprite) |s| s.region else if (node.nine) |n| n.region else return null },
        .border => .{ .number = if (node.nine) |n| n.border else return null },
        .border_scale => .{ .number = if (node.nine) |n| n.border_scale else return null },
        .tint => .{ .string = if (node.sprite) |s| s.tint else if (node.nine) |n| n.tint else if (node.text) |t| t.tint else return null },
        .text => .{ .text = if (node.text) |t| t.str else return null },
        .style => .{ .string = if (node.text) |t| t.style else return null },
        .font_file => .{ .font_file = if (node.text) |t| t.font_file else return null },
        .halign => .{ .halign = if (node.text) |t| t.halign else return null },
        .valign => .{ .valign = if (node.text) |t| t.valign else return null },
        .wrap => .{ .wrap = if (node.text) |t| t.wrap else return null },
        .max_lines => .{ .count = if (node.text) |t| t.max_lines else return null },
        .line_height => .{ .number = if (node.text) |t| t.line_height else return null },
        .outline => .{ .outline = if (node.text) |t| t.outline else return null },
        .shrink => .{ .shrink = if (node.text) |t| t.shrink else return null },
        .state => null,
    };
}

pub fn nodeField(n: Node, prop: Property) []const u8 {
    return switch (prop) {
        .w => "size.w",
        .h => "size.h",
        .min_w => "min.w",
        .min_h => "min.h",
        .max_w => "max.w",
        .max_h => "max.h",
        .x, .y => "offset",
        .gap => if (n.layout == .row) "layout.row.gap" else "layout.column.gap",
        .tex => if (n.sprite != null) "sprite.tex" else "nine.tex",
        .region => if (n.sprite != null) "sprite.region" else "nine.region",
        .border => "nine.border",
        .border_scale => "nine.border_scale",
        .fill_amount => "fill.amount",
        .tile_offset => "tile.offset",
        .tint => if (n.sprite != null) "sprite.tint" else if (n.nine != null) "nine.tint" else "text.tint",
        .text => "text.str",
        .style => "text.style",
        .font_file => "text.font_file",
        inline .halign, .valign, .wrap, .max_lines, .line_height, .outline, .shrink => |p| "text." ++ @tagName(p),
        inline else => |p| @tagName(p),
    };
}

pub const property_count = @typeInfo(Property).@"enum".field_names.len;

comptime {
    if (property_count > @bitSizeOf(u64)) @compileError("authored_defaults cannot represent every property");
}

pub fn propertyBit(prop: Property) u64 {
    return @as(u64, 1) << @intCast(@backingInt(prop));
}

pub fn defaultPropertyBits(node: Node) u64 {
    const defaults: Node = .{
        .name = node.name,
        .sprite = if (node.sprite != null) .{} else null,
        .nine = if (node.nine != null) .{} else null,
        .fill = if (node.fill != null) .{} else null,
        .tile = if (node.tile != null) .{} else null,
        .text = if (node.text != null) .{ .style = "" } else null,
        .layout = switch (node.layout) {
            .free => .free,
            .row => .{ .row = .{} },
            .column => .{ .column = .{} },
        },
    };
    var bits: u64 = 0;
    for (std.enums.values(Property)) |prop| {
        const value = property(node, prop) orelse continue;
        if (prop == .layout and node.layout != .free) continue;
        if ((prop == .x or prop == .y) and !equal(node.offset, defaults.offset)) continue;
        if (equal(@as(?Value, value), property(defaults, prop))) bits |= propertyBit(prop);
    }
    return bits;
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn equal(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (T == []const u8) return eql(a, b);
    return switch (@typeInfo(T)) {
        .optional => if (a) |payload| if (b) |other| equal(payload, other) else false else b == null,
        .@"struct" => blk: {
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                if (!equal(@field(a, name), @field(b, name))) break :blk false;
            }
            break :blk true;
        },
        .@"union" => if (std.meta.activeTag(a) != std.meta.activeTag(b)) false else switch (a) {
            inline else => |payload, tag| equal(payload, @field(b, @tagName(tag))),
        },
        .array, .pointer => blk: {
            if (a.len != b.len) break :blk false;
            for (a, b) |left, right| if (!equal(left, right)) break :blk false;
            break :blk true;
        },
        .void => true,
        .float => a == b or (std.math.isNan(a) and std.math.isNan(b)),
        else => a == b,
    };
}

pub fn validString(s: []const u8, allow_empty: bool) bool {
    return (allow_empty or s.len != 0) and std.unicode.utf8ValidateSlice(s) and std.mem.indexOfScalar(u8, s, 0) == null;
}

pub fn nodeName(s: []const u8) bool {
    return validString(s, false) and std.mem.indexOfAny(u8, s, "/.") == null;
}

pub fn nodePath(path: []const u8) bool {
    if (path.len == 0) return true;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| if (!nodeName(segment)) return false;
    return true;
}

pub fn assetPath(s: []const u8) bool {
    return validString(s, false) and s[0] != '/' and std.mem.indexOfAny(u8, s, "\\:") == null;
}

fn nonnegative(v: f32) bool {
    return std.math.isFinite(v) and v >= 0;
}

/// Checks a single property independently of its target and other assignments.
pub fn validValue(prop: Property, v: Value) bool {
    if (v != propertyType(prop)) return false;
    return switch (v) {
        .size => |s| switch (s) {
            .px, .percent, .texture, .aspect, .texture_aspect => |n| nonnegative(n),
            .fill_weight => |n| nonnegative(n) and n > 0,
            .parent, .fit => |n| std.math.isFinite(n),
            .fill => true,
        },
        .number => |n| std.math.isFinite(n) and switch (prop) {
            .border, .border_scale => n >= 0,
            .line_height => n > 0,
            else => true,
        },
        .count => |n| prop != .view3d or n <= std.math.maxInt(u16),
        .limit => |n| if (n) |bound| switch (prop) {
            .x_percent, .y_percent => std.math.isFinite(bound),
            else => nonnegative(bound),
        } else true,
        .pair => |p| if (prop == .tile_offset)
            std.math.isFinite(p[0]) and std.math.isFinite(p[1])
        else
            nonnegative(p[0]) and nonnegative(p[1]) and (prop == .padding or prop == .hit_padding or (p[0] <= 1 and p[1] <= 1)),
        .layout => |layout| switch (layout) {
            .free => true,
            .row, .column => |stack| std.math.isFinite(stack.gap) and stack.align_cross != .space_between,
        },
        .text => |s| switch (s) {
            .literal => |t| validString(t, true),
            .key => |k| validString(k, false),
            .rich => |markup| validString(markup, true),
            .rich_key => |r| validString(r.key, false) and validString(r.source, true),
            .baked_rich => |r| r.key == null or validString(r.key.?, false),
        },
        .string => |s| if (prop == .tex) s.len == 0 or assetPath(s) else validString(s, false),
        .font_file => |maybe| if (maybe) |path| assetPath(path) else true,
        .outline => |maybe| if (maybe) |o| nonnegative(o.width) else true,
        .shrink => |maybe| if (maybe) |s| s.min_scale > 0 and s.min_scale <= 1 else true,
        .state => |selections| blk: {
            if (selections.len == 0) break :blk false;
            for (selections) |selection| {
                if (!validString(selection.category, true) or eql(selection.category, "none") or
                    !validString(selection.name, false)) break :blk false;
            }
            break :blk true;
        },
        else => true,
    };
}

pub fn boundsOrdered(min: ?f32, max: ?f32) bool {
    return min == null or max == null or min.? <= max.?;
}

/// What is wrong with the texture a sprite node names: its region lies outside the texture, its two borders are wider than the sprite, or a tiled sprite names a region.
pub const TextureIssue = enum { region_outside_texture, border_exceeds_extent, tiled_region };

/// `tiled` is a node with a `Tile`: it repeats the whole texture, so it cannot name a region.
pub fn textureIssue(width: u32, height: u32, region: ?[4]u32, border: f32, tiled: bool) ?TextureIssue {
    if (tiled and region != null) return .tiled_region;
    var extent = @min(width, height);
    if (region) |r| {
        if (r[0] > width or r[1] > height or r[2] > width - r[0] or r[3] > height - r[1])
            return .region_outside_texture;
        extent = @min(r[2], r[3]);
        if (extent == 0) return null;
    }
    if (@as(f64, border) * 2 > @as(f64, @floatFromInt(extent))) return .border_exceeds_extent;
    return null;
}
