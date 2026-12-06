//! The touch pad: finger ownership and control state for sticks and buttons. Plain data (a World field), no allocation,
//! no clock: the game feeds `Event.finger`, samples once per tick and draws from `visual`.

const std = @import("std");
const Vec2 = @import("gk_numeric").Vec2;
const input = @import("gk_ui_policy").input;
const layout_mod = @import("layout.zig");

const Layout = layout_mod.Layout;
const Viewport = layout_mod.Viewport;
const Rect = layout_mod.Rect;

/// The longest flick window a stick keeps.
pub const max_flick_ticks = 8;

/// Rects the game can add at run time (`setRuntimeExclusions`).
pub const max_runtime_exclusions = 8;

pub const OwnerKind = enum(u8) {
    /// No contact in this slot.
    none,
    /// Taken at down by UI (`captured`), an exclusion or a held button: the pad never uses it.
    ignored,
    /// Landed on no control: the game may use it.
    free,
    stick,
    button,
};

pub const Owner = struct {
    kind: OwnerKind = .none,
    index: u8 = 0,
};

pub const StickSample = struct {
    /// -1..1 per axis, y down; length 0 inside the dead zone, 1 at the radius.
    value: Vec2 = .{},
    /// A finger holds the stick.
    active: bool = false,
    /// Unit direction of a fast release, once.
    flick: ?Vec2 = null,
};

pub const ButtonSample = struct {
    held: bool = false,
    /// Edges since the previous sample.
    presses: u16 = 0,
    releases: u16 = 0,
    denied: u16 = 0,
    /// Aim buttons: the finger's offset from the centre, length 0..1, while held.
    aim: Vec2 = .{},
    /// Aim buttons: `aim` at the release, once. A cancel gives none.
    aim_released: ?Vec2 = null,
};

pub const StickVisual = struct {
    base: Vec2 = .{},
    knob: Vec2 = .{},
    /// Drawable pixels.
    radius: f32 = 0,
    pressed: bool = false,
    enabled: bool = true,
};

pub const ButtonVisual = struct {
    center: Vec2 = .{},
    /// Drawable pixels.
    radius: f32 = 0,
    pressed: bool = false,
    enabled: bool = true,
    charges: u16 = 0,
    cooldown: f32 = 0,
    /// Aim buttons: `aim` and the finger's drawn point (the centre when not aiming).
    aim: Vec2 = .{},
    knob: Vec2 = .{},
};

pub fn Pad(comptime n_sticks: usize, comptime n_buttons: usize) type {
    comptime std.debug.assert(n_sticks <= 256 and n_buttons <= 256);
    return struct {
        const Self = @This();

        pub const Sample = struct {
            sticks: [n_sticks]StickSample = @splat(.{}),
            buttons: [n_buttons]ButtonSample = @splat(.{}),
        };

        pub const Visual = struct {
            sticks: [n_sticks]StickVisual = @splat(.{}),
            buttons: [n_buttons]ButtonVisual = @splat(.{}),
            /// A real touch has gone down: a game may hide the pad on a desktop until then.
            touch_seen: bool = false,
        };

        const StickState = struct {
            enabled: bool = true,
            finger: ?u8 = null,
            /// Drawable pixels.
            origin: Vec2 = .{},
            /// Where the touch went down; a flick that ends before the first sample starts here.
            down: Vec2 = .{},
            pos: Vec2 = .{},
            ring: [max_flick_ticks]Vec2 = @splat(.{}),
            ring_head: u8 = 0,
            ring_len: u8 = 0,
            flick_pending: bool = false,
            flick_from: Vec2 = .{},
            flick_to: Vec2 = .{},
            flick_n: u8 = 0,
        };

        const ButtonState = struct {
            enabled: bool = true,
            finger: ?u8 = null,
            /// The touch counted (not denied): `held` and its release edge.
            armed: bool = false,
            pos: Vec2 = .{},
            presses: u16 = 0,
            releases: u16 = 0,
            denied: u16 = 0,
            aim_released: ?Vec2 = null,
            charges: u16 = 0,
            cooldown: f32 = 0,
        };

        viewport: Viewport = .{},
        owners: [input.max_fingers]Owner = @splat(.{}),
        sticks: [n_sticks]StickState = @splat(.{}),
        buttons: [n_buttons]ButtonState = @splat(.{}),
        runtime_exclusions: [max_runtime_exclusions]Rect = @splat(.{}),
        runtime_exclusion_count: u8 = 0,
        touch_seen: bool = false,

        /// Call on `.resized` (and once at start). Any change of the viewport (size, safe insets or unit) cancels every
        /// held control, since their pixel positions and radii no longer mean the same. A new drawable size also clears
        /// the runtime exclusions: the game sets them again on `.resized`.
        pub fn setViewport(self: *Self, viewport: Viewport) void {
            if (!std.meta.eql(viewport, self.viewport)) self.releaseAll();
            if (viewport.size_px[0] != self.viewport.size_px[0] or viewport.size_px[1] != self.viewport.size_px[1]) self.runtime_exclusion_count = 0;
            self.viewport = viewport;
        }

        /// Call when the World was put back from an image (the game's `restored` hook, docs/engine.md). The image holds
        /// the fingers and the viewport of its moment, not of now. This does `releaseAll`, then takes `viewport`, the
        /// current frame's (`host.metrics`): a held button counts one release (so presses and releases pair; an
        /// `on_release` button has not pressed yet, so it gets a release with no press, as for a cancel), a stick reads
        /// zero, and there is no `on_release` press, no `aim_released` and no flick. Button edges that built up before
        /// the image was taken stay, since the rules in the same image have not read them yet. The runtime exclusions go
        /// too when the size differs from the image's.
        pub fn restored(self: *Self, viewport: Viewport) void {
            self.releaseAll();
            self.setViewport(viewport);
        }

        /// Cancels every held control (no `on_release` press, sticks to zero, no flick) and forgets every finger: their
        /// later moves and ups are stray and ignored. For a pause or a lost focus.
        pub fn releaseAll(self: *Self) void {
            for (&self.sticks) |*s| cancelStick(s);
            for (&self.buttons) |*b| cancelButton(b);
            self.owners = @splat(.{});
        }

        pub fn setStickEnabled(self: *Self, i: usize, on: bool) void {
            std.debug.assert(i < n_sticks);
            const s = &self.sticks[i];
            if (!on) self.disown(s.finger, .ignored);
            if (!on) cancelStick(s);
            s.enabled = on;
        }

        pub fn setButtonEnabled(self: *Self, i: usize, on: bool) void {
            std.debug.assert(i < n_buttons);
            const b = &self.buttons[i];
            if (!on) self.disown(b.finger, .ignored);
            if (!on) cancelButton(b);
            b.enabled = on;
        }

        /// Mirrors the rules' charges for display and for `gate_on_empty`; the pad never changes them. `cooldown` is
        /// the fraction still to wait, 0..1.
        pub fn setCharges(self: *Self, i: usize, charges: u16, cooldown: f32) void {
            std.debug.assert(i < n_buttons);
            self.buttons[i].charges = charges;
            self.buttons[i].cooldown = std.math.clamp(cooldown, 0, 1);
        }

        /// Extra pixel rectangles where a down is ignored (a pause button the UI drew), replacing the previous set.
        pub fn setRuntimeExclusions(self: *Self, rects: []const Rect) error{TooManyRects}!void {
            if (rects.len > max_runtime_exclusions) return error.TooManyRects;
            @memcpy(self.runtime_exclusions[0..rects.len], rects);
            self.runtime_exclusion_count = @intCast(rects.len);
        }

        /// One contact change, from `Event.finger`. Moves and ups of a finger the pad does not know (after a
        /// `releaseAll` or a viewport change) are ignored; a down on a slot still held resets it first.
        pub fn feed(self: *Self, layout: *const Layout, f: input.Finger) void {
            std.debug.assert(f.id < input.max_fingers);
            std.debug.assert(layout.sticks.len == n_sticks and layout.buttons.len == n_buttons);
            const p: Vec2 = .{ .x = f.pos.x, .y = f.pos.y };
            const owner = self.owners[f.id];
            switch (f.phase) {
                .down => {
                    if (f.device == .touch) self.touch_seen = true;
                    self.release(owner, .cancel, layout, p);
                    self.owners[f.id] = self.claim(layout, f.id, f.captured, p);
                },
                .move => switch (owner.kind) {
                    .stick => self.moveStick(layout, owner.index, p),
                    .button => if (n_buttons > 0) {
                        self.buttons[owner.index].pos = p;
                    },
                    else => {},
                },
                .up, .cancel => {
                    if (owner.kind == .none) return;
                    self.release(owner, if (f.phase == .up) .up else .cancel, layout, p);
                    self.owners[f.id] = .{};
                },
            }
        }

        /// Reads the controls once per tick and takes the edges that built up since the last sample; call it again in
        /// the same frame and only the held state repeats. `dt` is the tick's seconds (the flick speed's time base).
        pub fn sample(self: *Self, layout: *const Layout, dt: f32) Sample {
            std.debug.assert(layout.sticks.len == n_sticks and layout.buttons.len == n_buttons);
            var out: Sample = .{};
            const unit = self.viewport.unit_px;
            for (0..n_sticks) |i| {
                const def = layout.sticks[i];
                const s = &self.sticks[i];
                const o = &out.sticks[i];
                if (s.finger != null) {
                    o.active = true;
                    o.value = shape(s.pos.sub(s.origin), def.max_radius * unit, def.dead_zone);
                    pushRing(s, s.pos);
                }
                if (s.flick_pending) {
                    s.flick_pending = false;
                    if (dt > 0 and s.flick_n > 0) {
                        const speed = s.flick_from.dist(s.flick_to) / unit / (@as(f32, @floatFromInt(s.flick_n)) * dt);
                        if (speed >= def.flick_speed) {
                            const dir = s.flick_to.sub(s.flick_from).normalized();
                            if (dir.lenSq() > 0) o.flick = dir;
                        }
                    }
                }
            }
            for (0..n_buttons) |i| {
                const def = layout.buttons[i];
                const b = &self.buttons[i];
                const o = &out.buttons[i];
                o.held = b.finger != null and b.armed;
                o.presses = b.presses;
                o.releases = b.releases;
                o.denied = b.denied;
                o.aim_released = b.aim_released;
                b.presses = 0;
                b.releases = 0;
                b.denied = 0;
                b.aim_released = null;
                if (o.held and def.kind == .aim) o.aim = self.aimOf(def, b.pos);
            }
            return out;
        }

        /// What to draw, in drawable pixels. Idle sticks sit at their rest point.
        pub fn visual(self: *const Self, layout: *const Layout) Visual {
            std.debug.assert(layout.sticks.len == n_sticks and layout.buttons.len == n_buttons);
            var out: Visual = .{ .touch_seen = self.touch_seen };
            const unit = self.viewport.unit_px;
            for (0..n_sticks) |i| {
                const def = layout.sticks[i];
                const s = self.sticks[i];
                const radius = def.max_radius * unit;
                const rest = self.viewport.point(def.rest);
                out.sticks[i] = .{
                    .base = if (s.finger != null) s.origin else rest,
                    .knob = if (s.finger != null) s.origin.add(s.pos.sub(s.origin).clampLen(radius)) else rest,
                    .radius = radius,
                    .pressed = s.finger != null,
                    .enabled = s.enabled,
                };
            }
            for (0..n_buttons) |i| {
                const def = layout.buttons[i];
                const b = self.buttons[i];
                const center = self.viewport.point(def.at);
                const held = b.finger != null and b.armed;
                const aim: Vec2 = if (held and def.kind == .aim) self.aimOf(def, b.pos) else .{};
                out.buttons[i] = .{
                    .center = center,
                    .radius = def.radius * unit,
                    .pressed = held,
                    .enabled = b.enabled,
                    .charges = b.charges,
                    .cooldown = b.cooldown,
                    .aim = aim,
                    .knob = center.add(aim.scale(def.aim_radius * unit)),
                };
            }
            return out;
        }

        /// The stick zones and button areas in drawable pixels, for `host.gestures.setExclusion` (pass the slice
        /// as it is) so the system back gesture does not eat a stick or a button at the screen edge. Disabled
        /// controls are included: the set stays stable.
        pub fn controlRegions(self: *const Self, layout: *const Layout, out: []Rect) error{TooManyRects}![]Rect {
            std.debug.assert(layout.sticks.len == n_sticks and layout.buttons.len == n_buttons);
            var n: usize = 0;
            for (0..n_sticks) |i| {
                if (n == out.len) return error.TooManyRects;
                out[n] = self.viewport.rect(layout.sticks[i].zone);
                n += 1;
            }
            for (0..n_buttons) |i| {
                if (n == out.len) return error.TooManyRects;
                const def = layout.buttons[i];
                const c = self.viewport.point(def.at);
                const r = (def.radius + def.slop) * self.viewport.unit_px;
                out[n] = .{ .x = c.x - r, .y = c.y - r, .w = 2 * r, .h = 2 * r };
                n += 1;
            }
            return out[0..n];
        }

        // -- internals -------------------------------------------------------------------------------------------------

        fn claim(self: *Self, layout: *const Layout, id: u8, captured: bool, p: Vec2) Owner {
            if (captured) return .{ .kind = .ignored };
            if (self.excluded(layout, p)) return .{ .kind = .ignored };
            var blocked = false;
            for (0..n_buttons) |i| {
                const def = layout.buttons[i];
                const b = &self.buttons[i];
                const r = (def.radius + def.slop) * self.viewport.unit_px;
                if (b.enabled and self.viewport.point(def.at).sub(p).lenSq() <= r * r) {
                    if (b.finger != null) {
                        blocked = true;
                    } else {
                        self.pressButton(def, b, id, p);
                        return .{ .kind = .button, .index = @intCast(i) };
                    }
                }
            }
            if (blocked) return .{ .kind = .ignored };
            for (0..n_sticks) |i| {
                const def = layout.sticks[i];
                const s = &self.sticks[i];
                if (s.enabled and s.finger == null and self.viewport.rect(def.zone).contains(p)) {
                    s.finger = id;
                    s.origin = if (def.floating) p else self.viewport.point(def.rest);
                    s.pos = p;
                    s.ring_len = 0;
                    s.down = p;
                    followOrigin(s, def, self.viewport.unit_px);
                    return .{ .kind = .stick, .index = @intCast(i) };
                }
            }
            return .{ .kind = .free };
        }

        fn excluded(self: *const Self, layout: *const Layout, p: Vec2) bool {
            for (layout.exclusions) |e| if (self.viewport.rect(e).contains(p)) return true;
            for (self.runtime_exclusions[0..self.runtime_exclusion_count]) |r| if (r.contains(p)) return true;
            return false;
        }

        fn pressButton(_: *Self, def: layout_mod.ButtonDef, b: *ButtonState, id: u8, p: Vec2) void {
            b.finger = id;
            b.pos = p;
            if (def.gate_on_empty and b.charges == 0) {
                b.armed = false;
                b.denied +|= 1;
                return;
            }
            b.armed = true;
            if (def.kind == .hold or def.fire == .on_down) b.presses +|= 1;
        }

        const Ending = enum { up, cancel };

        fn release(self: *Self, owner: Owner, how: Ending, layout: *const Layout, p: Vec2) void {
            switch (owner.kind) {
                .stick => if (n_sticks > 0) {
                    const s = &self.sticks[owner.index];
                    if (how == .up) {
                        s.pos = p;
                        startFlick(layout.sticks[owner.index], s);
                        endStick(s);
                    } else cancelStick(s);
                },
                .button => if (n_buttons > 0) {
                    const def = layout.buttons[owner.index];
                    const b = &self.buttons[owner.index];
                    if (b.armed) {
                        b.releases +|= 1;
                        if (how == .up) {
                            if (def.kind != .hold and def.fire == .on_release) b.presses +|= 1;
                            if (def.kind == .aim) b.aim_released = self.aimOf(def, p);
                        }
                    }
                    b.finger = null;
                    b.armed = false;
                },
                else => {},
            }
        }

        fn startFlick(def: layout_mod.StickDef, s: *StickState) void {
            if (!(def.flick_speed > 0)) return;
            const n: u8 = @min(s.ring_len, std.math.clamp(def.flick_ticks, 1, max_flick_ticks));
            s.flick_pending = true;
            s.flick_n = @max(n, 1);
            s.flick_from = if (n == 0) s.down else s.ring[(s.ring_head + max_flick_ticks - n) % max_flick_ticks];
            s.flick_to = s.pos;
        }

        fn moveStick(self: *Self, layout: *const Layout, index: u8, p: Vec2) void {
            if (n_sticks == 0) return;
            const s = &self.sticks[index];
            s.pos = p;
            followOrigin(s, layout.sticks[index], self.viewport.unit_px);
        }

        fn aimOf(self: *const Self, def: layout_mod.ButtonDef, pos: Vec2) Vec2 {
            const unit = self.viewport.unit_px;
            return shape(pos.sub(self.viewport.point(def.at)), def.aim_radius * unit, def.aim_dead_zone);
        }

        /// A finger the pad was holding on a control that is now off: later events for it are not ours.
        fn disown(self: *Self, finger: ?u8, kind: OwnerKind) void {
            if (finger) |f| self.owners[f] = .{ .kind = kind };
        }

        fn endStick(s: *StickState) void {
            s.finger = null;
            s.ring_len = 0;
        }

        fn cancelStick(s: *StickState) void {
            endStick(s);
            s.flick_pending = false;
        }

        fn cancelButton(b: *ButtonState) void {
            if (b.finger != null and b.armed) b.releases +|= 1;
            b.finger = null;
            b.armed = false;
        }

        fn pushRing(s: *StickState, p: Vec2) void {
            s.ring[s.ring_head] = p;
            s.ring_head = (s.ring_head + 1) % max_flick_ticks;
            s.ring_len = @min(s.ring_len + 1, max_flick_ticks);
        }

        fn followOrigin(s: *StickState, def: layout_mod.StickDef, unit: f32) void {
            if (!def.follow) return;
            const r = def.max_radius * unit;
            if (!(r > 0)) return;
            const d = s.pos.sub(s.origin);
            const l = d.len();
            if (l > r) s.origin = s.origin.add(d.scale((l - r) / l));
        }
    };
}

/// `d` over `radius`, zero inside the dead zone and rescaled so the dead zone's edge is 0 and the radius 1.
fn shape(d: Vec2, radius: f32, dead_zone: f32) Vec2 {
    if (!(radius > 0)) return .{};
    const l = d.len();
    const len = l / radius;
    const dz = std.math.clamp(dead_zone, 0, 0.99);
    if (!(len > dz)) return .{};
    const k = @min(1, (len - dz) / (1 - dz));
    return d.scale(k / l);
}
