//! Constraints and geometry stay in reference-canvas pixels until emission.
const std = @import("std");
const schema = @import("schema.zig");
const tree = @import("tree.zig");
const draw = @import("draw.zig");
const paint = @import("paint.zig");
const text = @import("gk_ui_text_api");
const Tree = tree.Tree;
const Node = tree.Node;
const Index = tree.Index;
const Constraint = tree.Constraint;
const Vec = [2]f32;
pub const Error = text.Error || error{InvalidView};

pub fn defaultView(t: *const Tree, pixels: Vec) Tree.View {
    return .{ .reference = t.document.canvas orelse pixels, .pixels = pixels };
}

pub fn ensure(t: *Tree, view: Tree.View) Error!bool {
    if (!t.laid_out or !schema.equal(t.view, @as(?Tree.View, view))) {
        try full(t, view);
        return true;
    }
    if (t.layout_revision == t.revision) return false;
    errdefer t.laid_out = false;
    var relayout = false;
    for (t.layout_dirty.items) |id| {
        const n = &t.nodes[id];
        if (!n.arrange_dirty or deferHidden(t, id)) continue;
        if (id == 0) {
            try root(t, view);
        } else {
            // The parent's pass owns the boundary's position and its assigned extent.
            const key = n.layout_key orelse continue;
            _ = try measure(t, id, key);
            try arrange(t, id, n.rect, key);
        }
        relayout = true;
    }
    try updateInk(t, 0);
    finish(t);
    return relayout;
}

pub fn full(t: *Tree, view: Tree.View) Error!void {
    t.laid_out = false;
    const scaler = view.scaler orelse t.document.scaler;
    if (!scaler.valid()) return error.InvalidView;
    for (view.pixels ++ .{view.zoom}) |v| {
        if (!std.math.isFinite(v) or v <= 0) return error.InvalidView;
    }
    for (view.safe) |v| {
        if (!std.math.isFinite(v) or v < 0) return error.InvalidView;
    }
    if (scaler == .letterbox or (scaler == .scale_with_screen_size and scaler.scale_with_screen_size.reference_resolution == null)) {
        for (view.reference) |v| {
            if (!std.math.isFinite(v) or v <= 0) return error.InvalidView;
        }
    }
    var reference = view.reference;
    var sprite_unit_scale: f64 = 1;
    const scale: f32 = if (scaler == .letterbox)
        @min(view.pixels[0] / reference[0], view.pixels[1] / reference[1]) * view.zoom
    else blk: {
        const base: f64 = switch (scaler) {
            .letterbox => unreachable,
            .constant_pixel_size => |mode| mode.scale_factor,
            .scale_with_screen_size => |mode| matchScale(view.pixels, mode.reference_resolution orelse reference, mode.screen_match_mode, mode.match),
            .constant_physical_size => |mode| physical: {
                const units = mode.physical_unit.unitsPerInch();
                const dpi = view.screen_dpi orelse mode.fallback_screen_dpi;
                sprite_unit_scale = units / mode.default_sprite_dpi;
                break :physical if (dpi >= 1 and dpi <= 10_000)
                    @as(f64, dpi) / units
                else
                    @as(f64, mode.fallback_screen_dpi) / units;
            },
        };
        for (&reference, view.pixels) |*extent, pixels| {
            extent.* = @floatCast(@as(f64, pixels) / base);
            if (!std.math.isFinite(extent.*) or extent.* <= 0) return error.InvalidView;
        }
        break :blk @floatCast(base * view.zoom);
    };
    if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidView;
    const changed_text_view = scale != t.scale or t.view == null or t.view.?.textDirection() != view.textDirection();
    t.view = view;
    t.scale = scale;
    t.reference = reference;
    t.letterboxed = scaler == .letterbox;
    t.sprite_unit_scale = sprite_unit_scale;
    for (t.nodes) |*n| {
        n.measure_dirty = true;
        n.arrange_dirty = true;
        n.ink_dirty = true;
        n.text_dirty = true;
        if (changed_text_view) {
            // A resize reshapes the text but is not a new text: a typewriter keeps its age.
            const started = n.fx_started;
            t.invalidateText(n);
            n.fx_started = started;
        }
    }
    t.paint_full = true;
    t.emit_epoch +%= 1;
    try root(t, view);
    try updateInk(t, 0);
    finish(t);
}

fn matchScale(pixels: Vec, reference: Vec, mode: schema.CanvasScaler.ScreenMatchMode, match: f32) f64 {
    const x = @as(f64, pixels[0]) / reference[0];
    const y = @as(f64, pixels[1]) / reference[1];
    return switch (mode) {
        .expand => @min(x, y),
        .shrink => @max(x, y),
        .match_width_or_height => if (match == 0 or x == y) x else if (match == 1) y else scaled: {
            const log_x = @log2(x);
            break :scaled @exp2(log_x + (@log2(y) - log_x) * match);
        },
    };
}

fn finish(t: *Tree) void {
    for (t.layout_dirty.items) |id| t.nodes[id].queued = false;
    t.layout_dirty.clearRetainingCapacity();
    t.laid_out = true;
    t.layout_revision = t.revision;
}

fn deferHidden(t: *Tree, start: Index) bool {
    var outermost: ?Index = null;
    var id: ?Index = start;
    while (id) |i| : (id = t.nodes[i].parent) {
        if (!t.nodes[i].p.visible) outermost = i;
    }
    const hidden = outermost orelse return false;
    // Showing the ancestor restarts arrangement. Keep every intervening node on that path dirty.
    var current = start;
    while (current != hidden) {
        t.nodes[current].arrange_dirty = true;
        current = t.nodes[current].parent.?;
    }
    return true;
}

pub fn origin(t: *const Tree) Vec {
    if (!t.letterboxed) return .{ 0, 0 };
    const view = t.view.?;
    const base_scale = t.scale / view.zoom;
    return .{
        @max(0, (view.pixels[0] - view.reference[0] * base_scale) / 2),
        @max(0, (view.pixels[1] - view.reference[1] * base_scale) / 2),
    };
}

/// Transform a canvas point before paint transforms or edge snapping. Layout must be current.
pub fn canvasToDevice(t: *const Tree, point: Vec) Vec {
    const offset = origin(t);
    return .{ point[0] * t.scale + offset[0], point[1] * t.scale + offset[1] };
}

/// Convert drawable-pixel input to canvas units, including points in the margins. Layout must be current.
pub fn deviceToCanvas(t: *const Tree, point: Vec) Vec {
    const offset = origin(t);
    return .{ (point[0] - offset[0]) / t.scale, (point[1] - offset[1]) / t.scale };
}

fn root(t: *Tree, view: Tree.View) Error!void {
    const margin = origin(t);
    var safe: [4]f32 = undefined;
    for (&safe, view.safe, 0..) |*inset, device, i| {
        inset.* = @max(0, device - margin[i % 2]) / t.scale;
    }
    const left = safe[0];
    const top = safe[1];
    var key: Constraint = .{ .available = .{
        @max(0, t.reference[0] - left - safe[2]),
        @max(0, t.reference[1] - top - safe[3]),
    } };
    if (t.nodes[0].p.anchor == .stretch) key.forced = .{ key.available[0], key.available[1] };
    const size = try measure(t, 0, key);
    var rect = placed(&t.nodes[0], .{ left, top }, key.available, size, view.rtl);
    if (t.document.kind == .screen) {
        rect.x = left;
        rect.y = top;
    }
    try arrange(t, 0, rect, key);
}

fn axes(n: *const Node) [2]schema.AxisSize {
    return .{ n.p.size.w, n.p.size.h };
}

fn limits(n: *const Node, i: usize) [2]f32 {
    const low = if (i == 0) n.p.min.w else n.p.min.h;
    const high = if (i == 0) n.p.max.w else n.p.max.h;
    return .{ low orelse 0, high orelse std.math.floatMax(f32) };
}

fn clamp(n: *const Node, i: usize, value: f32) f32 {
    const bounds = limits(n, i);
    return @min(bounds[1], @max(bounds[0], value));
}

fn content(n: *const Node, size: Vec) Vec {
    return .{
        @max(0, size[0] - 2 * n.p.padding[0]),
        @max(0, size[1] - 2 * n.p.padding[1]),
    };
}

fn weight(size: schema.AxisSize) f64 {
    return switch (size) {
        .fill => 1,
        .fill_weight => |w| w,
        else => 0,
    };
}

fn aspectSize(t: *const Tree, n: *const Node, mode: schema.AxisSize, i: usize, other: f32) f32 {
    if (mode == .aspect) return other * mode.aspect;
    const extent = textureExtent(t, n) orelse return textureSize(t, 64, mode.texture_aspect, 1);
    if (extent[1 - i] == 0) return textureSize(t, extent[i], mode.texture_aspect, 1);
    // The DPI conversion cancels in the ratio. The other axis is already in canvas units.
    return extent[i] * (other / extent[1 - i]) * mode.texture_aspect;
}

fn textureSize(t: *const Tree, pixels: f32, multiplier: f32, divisor: f32) f32 {
    if (t.sprite_unit_scale == 1) return pixels * multiplier / divisor;
    return @floatCast(@as(f64, pixels) * multiplier / divisor * t.sprite_unit_scale);
}

fn textureExtent(t: *const Tree, n: *const Node) ?Vec {
    if (schema.property(n.p, .region)) |value| {
        if (value.region) |region| return .{ @floatFromInt(region[2]), @floatFromInt(region[3]) };
    }
    const source = t.textureSource(n) orelse return null;
    return .{ @floatFromInt(source[2]), @floatFromInt(source[3]) };
}

fn normalizeFitWidth(n: *const Node, width: f32, measured: f32) f32 {
    if (!std.math.isFinite(measured)) return width;
    // Padding addition and subtraction can round a fitted width down by a few ULPs.
    const epsilon = 2 * std.math.floatEps(f32) * @max(measured, 2 * n.p.padding[0]);
    return if (@abs(measured - width) <= epsilon) measured else width;
}

fn dependent(mode: schema.AxisSize) bool {
    return mode == .aspect or mode == .texture_aspect;
}

fn measure(t: *Tree, id: Index, key: Constraint) Error!Vec {
    const n = &t.nodes[id];
    if (!n.measure_dirty and schema.equal(n.measure_key, @as(?Constraint, key))) return n.measured;
    const modes = axes(n);
    var size: Vec = .{ 0, 0 };
    var fit = [2]bool{ false, false };
    for (0..2) |i| {
        size[i] = clamp(n, i, key.forced[i] orelse switch (modes[i]) {
            .px => |v| v,
            .percent => |p| if (key.definite[i]) key.available[i] * (p / 100) else 0,
            .parent => |extra| if (key.definite[i]) key.available[i] + extra else 0,
            .texture => |p| textureSize(t, (textureExtent(t, n) orelse Vec{ 64, 64 })[i], p, 100),
            .fill, .fill_weight => if (key.definite[i]) key.available[i] else 0,
            .fit, .aspect, .texture_aspect => 0,
        });
        fit[i] = key.forced[i] == null and modes[i] == .fit;
    }
    for (0..2) |i| {
        if (key.forced[i] == null and dependent(modes[i]) and !fit[1 - i]) {
            size[i] = clamp(n, i, aspectSize(t, n, modes[i], i, size[1 - i]));
        }
    }
    if (n.p.text != null and (fit[0] or fit[1] or n.fit_text_width != null)) {
        n.text_dirty = true;
        t.markPaint(id);
        t.markInk(id);
    }
    n.fit_text_width = null;
    if (fit[0] or fit[1]) {
        var incoming: Vec = undefined;
        var definite: [2]bool = undefined;
        for (0..2) |i| {
            definite[i] = !fit[i] and !(key.forced[i] == null and dependent(modes[i]) and fit[1 - i]);
            incoming[i] = if (definite[i]) size[i] else @min(key.available[i], limits(n, i)[1]);
        }
        const child_key: Constraint = .{ .available = content(n, incoming), .definite = definite };
        var required = try measureChildren(t, n, child_key);
        if (n.p.text) |style| {
            const intrinsic = fit[0] and style.fit_unwrapped;
            // A parent-relative width may still be provisional while an ancestor fits its children.
            // Full-size metrics reserve room for any height the final width can give a shrinking label.
            const provisional = key.forced[0] == null and !key.definite[0] and switch (modes[0]) {
                .percent, .parent, .fill, .fill_weight => true,
                else => false,
            };
            const width = if (intrinsic or (style.shrink != null and (!definite[0] or provisional))) null else child_key.available[0];
            if (try t.textLayout(n, width)) |block| {
                const outline = tree.shrinkOutline(n.p);
                if (fit[0]) n.fit_text_width = block.metrics.w + 2 * outline;
                required[0] = @max(required[0], n.fit_text_width orelse block.metrics.w);
                const height = height: {
                    if (!fit[0] or !fit[1]) break :height block.metrics.h;
                    const max_width = n.p.max.w orelse break :height block.metrics.h;
                    const padding = 2 * n.p.padding[0];
                    const fit_width = if (style.shrink != null)
                        clamp(n, 0, required[0] + padding + modes[0].fit)
                    else if (intrinsic)
                        max_width
                    else
                        break :height block.metrics.h;
                    const available_width = @max(0, fit_width - padding);
                    const measured = n.fit_text_width.?;
                    const wrap_width = if (style.shrink != null) normalizeFitWidth(n, available_width, measured) else available_width;
                    if (wrap_width >= measured) break :height block.metrics.h;
                    break :height if (try t.textLayout(n, wrap_width)) |fitted| fitted.metrics.h else block.metrics.h;
                };
                required[1] = @max(required[1], height);
            }
        }
        for (0..2) |i| {
            if (fit[i]) size[i] = clamp(n, i, required[i] + 2 * n.p.padding[i] + modes[i].fit);
        }
        for (0..2) |i| {
            if (key.forced[i] == null and dependent(modes[i]) and fit[1 - i])
                size[i] = clamp(n, i, aspectSize(t, n, modes[i], i, size[1 - i]));
        }
    }
    n.measured = size;
    n.measure_key = key;
    n.measure_dirty = false;
    return size;
}

fn stackKey(parent: *const Node, n: *const Node, key: Constraint) Constraint {
    var result = key;
    const stack = switch (parent.p.layout) {
        .free => null,
        .row, .column => |stack| stack,
    };
    if (stack == null or (n.p.ignore_layout and !stack.?.gum_positions)) return freeKey(n, key);
    const main: usize = if (parent.p.layout == .row) 0 else 1;
    result.forced[main] = n.allocation;
    if (stack.?.align_cross == .stretch and key.definite[1 - main])
        result.forced[1 - main] = key.available[1 - main];
    return result;
}

fn freeKey(n: *const Node, key: Constraint) Constraint {
    var result = key;
    if (n.p.anchor == .stretch) {
        for (0..2) |i| {
            if (key.definite[i]) result.forced[i] = key.available[i];
        }
    }
    return result;
}

fn positionPercent(n: *const Node, i: usize) ?f32 {
    return if (i == 0) n.p.x_percent else n.p.y_percent;
}

fn contributes(n: *const Node, i: usize) bool {
    if (positionPercent(n, i) != null) return false;
    return switch (axes(n)[i]) {
        .percent, .parent, .fill, .fill_weight => false,
        else => true,
    };
}

fn edgeExtent(c: *const Node, i: usize, anchor: f32, size: f32) f32 {
    const near = c.p.pivot[i] * size - c.p.offset[i];
    const far = (1 - c.p.pivot[i]) * size + c.p.offset[i];
    return if (anchor == 0) @max(0, far) else if (anchor == 1) @max(0, near) else 2 * @max(@abs(near), @abs(far));
}

fn stackCrossExtent(stack: schema.Stack, key: Constraint, child: *const Node, cross: usize, size: f32) f32 {
    if (!stack.gum_positions) return size;
    if (key.definite[cross] or child.p.ignore_layout or !contributes(child, cross)) return 0;
    return edgeExtent(child, cross, points(child.p.anchor)[cross], size);
}

fn measureChildren(t: *Tree, n: *Node, key: Constraint) Error!Vec {
    var required: Vec = .{ 0, 0 };
    var child = n.first;
    if (n.p.layout == .free) {
        while (child) |id| : (child = t.nodes[id].next) {
            const c = &t.nodes[id];
            if (!c.p.visible or t.ignoresSafeArea(c) or c.p.ignore_layout) continue;
            const use = [2]bool{
                !key.definite[0] and contributes(c, 0),
                !key.definite[1] and contributes(c, 1),
            };
            if (!use[0] and !use[1]) continue;
            const size = try measure(t, id, stackKey(n, c, key));
            const anchor = points(c.p.anchor);
            for (0..2) |i| {
                if (use[i]) required[i] = @max(required[i], edgeExtent(c, i, anchor[i], size[i]));
            }
        }
        return required;
    }

    const main: usize = if (n.p.layout == .row) 0 else 1;
    const cross = 1 - main;
    const stack = if (main == 0) n.p.layout.row else n.p.layout.column;
    var count: usize = 0;
    var has_fit_child = false;
    var main_fit_done = false;
    const main_max = if (main == 0) n.p.max.w else n.p.max.h;
    var total_weight: f64 = 0;
    var gum_remaining = key.available[main];
    while (child) |id| : (child = t.nodes[id].next) {
        const c = &t.nodes[id];
        c.allocation = null;
        if (!c.p.visible or t.ignoresSafeArea(c) or (c.p.ignore_layout and !(stack.gum_positions and key.definite[main]))) continue;
        count += 1;
        const mode = axes(c)[main];
        const w = weight(mode);
        if (w != 0 and key.definite[main]) {
            total_weight += w;
        } else {
            const size = try measure(t, id, stackKey(n, c, key));
            if (stack.gum_positions) {
                if (key.definite[main]) {
                    const extent = key.available[main];
                    gum_remaining -= switch (mode) {
                        .px => |v| v,
                        .percent => |p| extent * p / 100,
                        .parent => |extra| extent + extra,
                        else => size[main],
                    };
                    required[main] += size[main];
                } else if (!main_fit_done and contributes(c, main)) {
                    const anchor = points(c.p.anchor)[main];
                    const extent = if (anchor == 0) edgeExtent(c, main, 0, size[main]) else size[main];
                    const gap = if (has_fit_child) stack.gap else 0;
                    // Gum stops at the first gap or child that would exceed the authored maximum.
                    for ([_]f32{ gap, extent }) |part| {
                        const next = required[main] + part;
                        if (main_max != null and next > main_max.?) {
                            main_fit_done = true;
                            break;
                        }
                        required[main] = next;
                    }
                    has_fit_child = true;
                }
            } else {
                required[main] += size[main];
            }
            required[cross] = @max(required[cross], stackCrossExtent(stack, key, c, cross, size[cross]));
        }
    }
    const spacing = stack.gap * @as(f32, @floatFromInt(count -| 1));
    if (!stack.gum_positions or key.definite[main]) required[main] += spacing;
    if (total_weight != 0) {
        if (stack.gum_positions) {
            const room = gum_remaining - spacing;
            child = n.first;
            while (child) |id| : (child = t.nodes[id].next) {
                const c = &t.nodes[id];
                if (!c.p.visible or t.ignoresSafeArea(c)) continue;
                const w = weight(axes(c)[main]);
                if (w != 0) c.allocation = clamp(c, main, room * @as(f32, @floatCast(w / total_weight)));
            }
        } else {
            allocateFill(t, n, main, @max(0, key.available[main] - required[main]), total_weight);
        }
        child = n.first;
        while (child) |id| : (child = t.nodes[id].next) {
            const c = &t.nodes[id];
            if (!c.p.visible or c.allocation == null) continue;
            const size = try measure(t, id, stackKey(n, c, key));
            required[main] += size[main];
            required[cross] = @max(required[cross], stackCrossExtent(stack, key, c, cross, size[cross]));
        }
    }

    if (stack.align_main == .stretch and key.definite[main] and count != 0 and required[main] < key.available[main]) {
        const spare = key.available[main] - required[main];
        const extra = stretchShare(t, n, main, spare, count);
        required[main] = stack.gap * @as(f32, @floatFromInt(count - 1));
        required[cross] = 0;
        child = n.first;
        while (child) |id| : (child = t.nodes[id].next) {
            const c = &t.nodes[id];
            if (!c.p.visible or t.ignoresSafeArea(c) or c.p.ignore_layout) continue;
            c.allocation = clamp(c, main, c.measured[main] + extra);
            const size = try measure(t, id, stackKey(n, c, key));
            required[main] += size[main];
            required[cross] = @max(required[cross], stackCrossExtent(stack, key, c, cross, size[cross]));
        }
    }
    return required;
}

fn stretchShare(t: *const Tree, n: *const Node, main: usize, spare: f32, count: usize) f32 {
    var level: f64 = @as(f64, spare) / @as(f64, @floatFromInt(count));
    var previous_count = count;
    while (true) {
        var capped: f64 = 0;
        var remaining: usize = count;
        var child = n.first;
        while (child) |id| : (child = t.nodes[id].next) {
            const c = &t.nodes[id];
            if (!c.p.visible or t.ignoresSafeArea(c) or c.p.ignore_layout) continue;
            const capacity = @as(f64, limits(c, main)[1]) - c.measured[main];
            if (capacity < level) {
                capped += capacity;
                remaining -= 1;
            }
        }
        if (remaining == 0 or remaining == previous_count) return @floatCast(level);
        previous_count = remaining;
        level = (@as(f64, spare) - capped) / @as(f64, @floatFromInt(remaining));
    }
}

fn allocateFill(t: *Tree, n: *const Node, main: usize, available: f32, total_weight: f64) void {
    // Find the share level for sum(clamp(level * weight, min, max)). Test the aggregate
    // before freezing either side: simultaneous floors and caps can change which side binds.
    var remaining: f64 = available;
    var weights = total_weight;
    while (weights > 0) {
        const level = @max(0, remaining) / weights;
        var difference: f64 = 0;
        var child = n.first;
        while (child) |id| : (child = t.nodes[id].next) {
            const c = &t.nodes[id];
            if (!c.p.visible or t.ignoresSafeArea(c) or c.p.ignore_layout or c.allocation != null) continue;
            const w = weight(axes(c)[main]);
            if (w == 0) continue;
            const bounds = limits(c, main);
            const share = level * w;
            difference += @min(@as(f64, bounds[1]), @max(@as(f64, bounds[0]), share)) - share;
        }
        var frozen = false;
        child = n.first;
        while (child) |id| : (child = t.nodes[id].next) {
            const c = &t.nodes[id];
            if (!c.p.visible or t.ignoresSafeArea(c) or c.p.ignore_layout or c.allocation != null) continue;
            const w = weight(axes(c)[main]);
            if (w == 0) continue;
            const bounds = limits(c, main);
            const share = level * w;
            const bounded = @min(@as(f64, bounds[1]), @max(@as(f64, bounds[0]), share));
            if (difference == 0 or (difference > 0 and bounded > share) or (difference < 0 and bounded < share)) {
                c.allocation = @floatCast(bounded);
                remaining -= bounded;
                weights -= w;
                frozen = true;
            }
        }
        if (!frozen or difference == 0) break;
        // Re-sum to retain small weights that can round away next to large ones.
        weights = 0;
        child = n.first;
        while (child) |id| : (child = t.nodes[id].next) {
            const c = &t.nodes[id];
            if (c.p.visible and !t.ignoresSafeArea(c) and !c.p.ignore_layout and c.allocation == null) weights += weight(axes(c)[main]);
        }
    }
}

fn points(anchor: schema.Anchor) Vec {
    return switch (anchor) {
        .top_start, .stretch => .{ 0, 0 },
        .top => .{ 0.5, 0 },
        .top_end => .{ 1, 0 },
        .start => .{ 0, 0.5 },
        .center => .{ 0.5, 0.5 },
        .end => .{ 1, 0.5 },
        .bottom_start => .{ 0, 1 },
        .bottom => .{ 0.5, 1 },
        .bottom_end => .{ 1, 1 },
    };
}

fn positionOnAxis(n: *const Node, i: usize, anchor: f32, available: f32, size: f32) f32 {
    const origin_at = if (positionPercent(n, i)) |pct| available * pct / 100 else anchor * available;
    return origin_at - n.p.pivot[i] * size + n.p.offset[i];
}

fn placed(n: *const Node, at: Vec, available: Vec, size: Vec, rtl: bool) draw.Rect {
    const anchor = points(n.p.anchor);
    const inline_pos = positionOnAxis(n, 0, anchor[0], available[0], size[0]);
    return .{
        .x = at[0] + if (rtl) available[0] - inline_pos - size[0] else inline_pos,
        .y = at[1] + positionOnAxis(n, 1, anchor[1], available[1], size[1]),
        .w = size[0],
        .h = size[1],
    };
}

fn alignmentOffset(alignment: schema.Align, spare: f32) f32 {
    return switch (alignment) {
        .center => spare / 2,
        .end => spare,
        else => 0,
    };
}

fn arrange(t: *Tree, id: Index, rect: draw.Rect, key: Constraint) Error!void {
    const n = &t.nodes[id];
    const moved = !schema.equal(n.rect, rect);
    n.layout_key = key;
    if (!moved and !n.arrange_dirty) return;
    n.rect = rect;
    n.arrange_dirty = false;
    if (moved) {
        n.text_dirty = true;
        t.markInk(id);
        // A moved clip or paint pivot changes the geometry of its descendants.
        if (n.p.clip or n.p.rotation != 0 or n.paint.rotation != 0 or n.paint.sx != 1 or n.paint.sy != 1) {
            t.markSubtreePaint(id);
        } else t.markPaint(id);
    }
    if (!n.p.visible or n.first == null) return;
    const at: Vec = .{ rect.x + n.p.padding[0], rect.y + n.p.padding[1] };
    const available = content(n, .{ rect.w, rect.h });
    const child_key: Constraint = .{ .available = available };
    const rtl = t.view.?.rtl;
    const main: usize = if (n.p.layout == .column) 1 else 0;
    const cross = 1 - main;
    var stack: schema.Stack = .{};
    var cursor: f32 = 0;
    var gap: f32 = 0;
    if (n.p.layout != .free) {
        stack = if (main == 0) n.p.layout.row else n.p.layout.column;
        const used = try measureChildren(t, n, child_key);
        const spare = available[main] - used[main];
        cursor = alignmentOffset(stack.align_main, spare);
        gap = stack.gap;
        if (stack.align_main == .space_between and spare > 0) {
            var count: usize = 0;
            var child = n.first;
            while (child) |i| : (child = t.nodes[i].next) {
                if (t.nodes[i].p.visible and !t.ignoresSafeArea(&t.nodes[i]) and !t.nodes[i].p.ignore_layout) count += 1;
            }
            if (count > 1) gap += spare / @as(f32, @floatFromInt(count - 1));
        }
    }
    var child = n.first;
    var previous_edge: ?f32 = null;
    var first_in_flow = true;
    while (child) |i| : (child = t.nodes[i].next) {
        const c = &t.nodes[i];
        if (t.ignoresSafeArea(c)) {
            if (!c.p.visible) continue;
            const canvas_key = freeKey(c, .{ .available = t.reference });
            const size = try measure(t, i, canvas_key);
            try arrange(t, i, placed(c, .{ 0, 0 }, t.reference, size, rtl), canvas_key);
            continue;
        }
        const first = first_in_flow;
        first_in_flow = false;
        if (!c.p.visible) continue;
        const ckey = stackKey(n, c, child_key);
        const size = try measure(t, i, ckey);
        var dst: draw.Rect = undefined;
        if (stack.gum_positions) {
            var anchor = points(c.p.anchor);
            if (!first) anchor[main] = 0;
            var pos: Vec = undefined;
            for (0..2) |axis| {
                pos[axis] = positionOnAxis(c, axis, anchor[axis], available[axis], size[axis]);
            }
            if (main == 1 or c.p.x_percent == null) {
                if (previous_edge) |edge| pos[main] += edge + gap;
            }
            previous_edge = pos[main] + size[main];
            if (rtl) pos[0] = available[0] - pos[0] - size[0];
            dst = .{ .x = at[0] + pos[0], .y = at[1] + pos[1], .w = size[0], .h = size[1] };
        } else if (n.p.layout == .free or c.p.ignore_layout) {
            dst = placed(c, at, available, size, rtl);
        } else {
            var pos: Vec = undefined;
            pos[main] = cursor;
            pos[cross] = alignmentOffset(stack.align_cross, available[cross] - size[cross]);
            cursor += size[main] + gap;
            pos[0] += c.p.offset[0];
            pos[1] += c.p.offset[1];
            if (rtl) pos[0] = available[0] - pos[0] - size[0];
            dst = .{ .x = at[0] + pos[0], .y = at[1] + pos[1], .w = size[0], .h = size[1] };
        }
        try arrange(t, i, dst, ckey);
    }
}

fn updateInk(t: *Tree, id: Index) Error!void {
    const n = &t.nodes[id];
    if (!n.ink_dirty) return;
    if (id == 0) t.has_safe_area_bleed = false;
    if (n.p.visible) {
        if (n.text_dirty) try prepareText(t, n);
        var ink = n.own_ink;
        // Hit padding is not drawn and not ink; the hit test's second pass finds it through this flag.
        var padded = n.p.hit_padding[0] != 0 or n.p.hit_padding[1] != 0;
        var child = n.first;
        while (child) |i| : (child = t.nodes[i].next) {
            const c = &t.nodes[i];
            try updateInk(t, i);
            if (c.p.visible and c.hit_padded) padded = true;
            // The scissor bounds descendants. The node's own commands precede it.
            if (c.p.visible) {
                const bleed = t.ignoresSafeArea(c);
                if (bleed) t.has_safe_area_bleed = true;
                if (bleed or !n.p.clip) ink.include(c.subtree_ink.transform((paint.Paint{}).compose(c, t.view.?.rtl)));
            }
        }
        n.subtree_ink = ink;
        n.hit_padded = padded;
    }
    n.ink_dirty = false;
}

fn textAlignment(value: anytype, spare: f32) f32 {
    return switch (value) {
        .start => 0,
        .center => spare / 2,
        .end => spare,
    };
}

fn prepareText(t: *Tree, n: *Node) Error!void {
    n.own_ink = .fromRect(n.rect);
    n.text_block = null;
    if (n.p.text) |style| {
        const pad = n.p.padding;
        const available = content(n, .{ n.rect.w, n.rect.h });
        const width = available[0];
        const wrap_width = if (n.fit_text_width) |measured| normalizeFitWidth(n, width, measured) else width;
        const intrinsic_fits = if (n.fit_text_width) |measured| measured <= wrap_width else false;
        // Reuse the intrinsic layout before subtracting the outline can round its width down.
        if (try t.textLayout(n, if (style.shrink != null and intrinsic_fits) null else wrap_width)) |block| {
            const outline = @min(width / 2, tree.shrinkOutline(n.p));
            const spare = width - 2 * outline - block.metrics.w;
            const start = textAlignment(style.halign, spare);
            const direction = block.direction orelse if (t.view.?.rtl) text.Direction.rtl else .ltr;
            const inset = if (direction == .rtl) spare - start else start;
            const engine = t.engine.?;
            const needs_line_insets = if (style.wrap == .none) spare != 0 else block.metrics.w > wrap_width;
            const has_line_insets = needs_line_insets and engine.lines(block.id).len != 0;
            const line_alignment: Node.TextBlock.LineAlignment = if (!has_line_insets)
                .none
            else if (style.wrap == .none)
                .{ .unwrapped = .{ .spare = spare, .halign = style.halign } }
            else
                .wrapped_overflow;
            const align_block = !has_line_insets and (style.wrap == .none or (block.metrics.lines == 1 and spare < 0));
            const placed_text: Node.TextBlock = .{
                .id = block.id,
                .em = block.em,
                .sdf_base = block.sdf_base,
                .x = n.rect.x + pad[0] + outline + if (align_block) inset else 0,
                .y = n.rect.y + pad[1] + textAlignment(style.valign, available[1] - block.metrics.h),
                .line_alignment = line_alignment,
                .rich_wire = n.text_cache[0].?.rich_wire,
            };
            n.text_block = placed_text;
            // Glyph quads include the SDF atlas padding used by outlines and shadows.
            var glyph_lines = placed_text.cursor(engine);
            const rich = engine.richGlyphs(block.id);
            for (engine.glyphs(block.id), 0..) |glyph, index| {
                var ink = paint.Ink.fromRect(placed_text.glyphRect(glyph, glyph_lines.offset(index, .glyph_end)));
                if (rich.len != 0 and rich[index].slant != 0) {
                    const attrs = rich[index];
                    const shear_top = attrs.slant * (attrs.baseline - glyph.dst.y);
                    const shear_bottom = attrs.slant * (attrs.baseline - glyph.dst.y - glyph.dst.h);
                    ink.left += @min(shear_top, shear_bottom);
                    ink.right += @max(shear_top, shear_bottom);
                }
                n.own_ink.include(ink);
            }
            var link_lines = placed_text.cursor(engine);
            for (engine.linkCells(block.id), 0..) |cell, index| {
                const x = placed_text.x + link_lines.offset(index, .link_end);
                n.own_ink.include(.{
                    .left = x + cell.left,
                    .top = placed_text.y + cell.top,
                    .right = x + cell.right,
                    .bottom = placed_text.y + cell.bottom,
                });
            }
        }
    }
    n.text_dirty = false;
}
