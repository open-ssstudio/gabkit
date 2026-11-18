//! Stat store: per-entity stat rows with five modifier kinds, generational entity and modifier handles, dirty
//! recompute, request modifiers, synergy providers, snapshots, bundles and a versioned binary persistence format.
//!
//! Formula, per (entity, stat):
//!
//!     final = ((base + sum(base_add)) * (1 + sum(base_mul)) + sum(final_add)) * prod(final_mul)
//!
//! `base_mul` is an additive delta on 1, as in GabCore (two `+0.5` give x2.0, a `-1` zeroes the stat); the sum
//! runs from 1 in insertion order (`1 + v1 + v2`), like GabCore's accumulator. `final_mul` is a product of
//! factors.
//!
//! A live `set` modifier overrides the whole formula: highest `priority` wins, and among equal priorities the
//! earliest added one (GabCore's rule). `get` adds the synergy layer on top. Modifiers live in per-(entity,
//! stat) lists in insertion order and the formula is always evaluated from the live list, so removing a
//! modifier (a `final_mul` of 0 included) can never leave an accumulator behind. This is the one place the
//! results differ from GabCore: it keeps 0 after removing a x0 `final_mul`.
//!
//! Enums: `Stat` is an enum with contiguous tags `0..n-1`, at most 64 of them (one `u64` dirty mask per entity).
//! `Lifetime` is an enum with contiguous tags `0..m-1`, at most 256; tag 0 is "permanent" and the only lifetime
//! that is persisted.
//!
//! Cost model: reads and writes are O(1) plus the modifiers on that one stat; `removeBySource`, `sweep` and
//! entity destruction scan all live modifiers. Everything is deterministic: ascending slot order, insertion order
//! for sums and products, strict `f32`.
//!
//! Persistence (`serializeEntity`, `deserializeIntoEntity`), version 1, little-endian:
//!
//!     offset  size  field
//!      0       4    magic "GKST"
//!      4       2    format version (u16, = 1)
//!      6       2    reserved (u16, = 0)
//!      8       1    base_count (u8): number of non-zero base values
//!      9       5*n  base_count entries: stat index (u8), f32 bits (u32)
//!      ..      4    mod_count (u32)
//!      ..     14*m  mod_count entries: stat index (u8), kind (u8), priority (i32), f32 bits (u32), source (u32)
//!
//! Only permanent-lifetime modifiers are written, grouped by ascending stat index, in insertion order within a
//! stat. Stat indices are the enum tag values, so the `Stat` enum must stay append-only. On load an entry with an
//! unknown stat index or kind is skipped; loading applies on top of the entity (call it on a fresh entity).

const std = @import("std");
const Allocator = std.mem.Allocator;
const gk_collections = @import("gk_collections");
const gk_hash = @import("gk_hash");
const Handle = gk_collections.Handle;
const HandlePool = gk_collections.HandlePool;

pub const ModifierKind = enum(u8) { base_add, base_mul, final_add, final_mul, set };

/// Identity of whatever granted a modifier (a perk, an item), for removal by source. 0 is "no source".
pub const Source = enum(u32) {
    none = 0,
    _,

    /// FNV-1a of `key`; `none` for the empty key. Prefer baked ids where a collision would matter.
    pub fn fromKey(key: []const u8) Source {
        if (key.len == 0) return .none;
        const h = gk_hash.fnv32(key);
        return @enumFromInt(if (h == 0) 1 else h);
    }
};

/// Plain-data modifier description, used by bundles. `stat` and `lifetime` are enum tag values.
pub const ModifierTemplate = extern struct {
    stat: u8,
    kind: ModifierKind,
    lifetime: u8 = 0,
    _pad: u8 = 0,
    priority: i32 = 0,
    value: f32,
};

/// A template plus its source: what a snapshot stores per live modifier.
pub const ModifierRecord = extern struct {
    stat: u8,
    kind: ModifierKind,
    lifetime: u8,
    _pad: u8 = 0,
    priority: i32,
    value: f32,
    source: Source,
};

/// A set of modifiers granted together (a perk, an item) under one source.
pub const Bundle = struct {
    source: Source,
    templates: []const ModifierTemplate,
};

pub const ModifierOptions = struct {
    lifetime: u8 = 0,
    source: Source = .none,
    priority: i32 = 0,
};

pub fn StatStore(comptime Stat: type, comptime Lifetime: type) type {
    const stat_count = comptime contiguousCount(Stat, 64);
    const lifetime_count = comptime contiguousCount(Lifetime, 256);

    return struct {
        const Self = @This();
        const none_index = std.math.maxInt(u32);

        pub const stats_len = stat_count;
        pub const lifetimes_len = lifetime_count;
        pub const permanent: Lifetime = @enumFromInt(0);

        pub const Entity = Handle;
        pub const ModifierId = Handle;

        pub const Operation = enum(u8) { set_base, add_modifier };

        pub const Request = struct {
            entity: Entity,
            stat: Stat,
            op: Operation,
            value: f32,
            // add_modifier only:
            kind: ModifierKind = .base_add,
            lifetime: Lifetime = permanent,
            priority: i32 = 0,
            source: Source = .none,

            pub fn setBase(entity: Entity, stat: Stat, value: f32) Request {
                return .{ .entity = entity, .stat = stat, .op = .set_base, .value = value };
            }

            pub fn addModifier(entity: Entity, stat: Stat, kind: ModifierKind, value: f32, opts: struct {
                lifetime: Lifetime = permanent,
                source: Source = .none,
                priority: i32 = 0,
            }) Request {
                return .{
                    .entity = entity,
                    .stat = stat,
                    .op = .add_modifier,
                    .value = value,
                    .kind = kind,
                    .lifetime = opts.lifetime,
                    .priority = opts.priority,
                    .source = opts.source,
                };
            }
        };

        pub const Change = struct {
            entity: Entity,
            stat: Stat,
            old_value: f32,
            new_value: f32,
            applied: bool,

            pub fn delta(c: Change) f32 {
                return c.new_value - c.old_value;
            }
        };

        /// Runs before a request is applied, in ascending `priority` (registration order within equal
        /// priority). `modifyFn` returns the request to apply, or null to cancel it.
        pub const RequestModifier = struct {
            ctx: ?*anyopaque = null,
            priority: i32 = 0,
            modifyFn: *const fn (ctx: ?*anyopaque, req: Request) ?Request,
        };

        /// Adds a value on top of a stat's final value. `stats == null` means every stat. A provider may call
        /// `getFinal`/`getBase` on any entity; it sees the previous recompute's synergy through `get`.
        pub const SynergyProvider = struct {
            ctx: ?*anyopaque = null,
            stats: ?[]const Stat = null,
            contributionFn: *const fn (ctx: ?*anyopaque, entity: Entity, stat: Stat) f32,
        };

        /// Copy of one entity's base values and live modifiers. Owns `modifiers`.
        pub const Snapshot = struct {
            base: [stat_count]f32,
            modifiers: []ModifierRecord,

            pub fn deinit(s: *Snapshot, gpa: Allocator) void {
                gpa.free(s.modifiers);
                s.* = undefined;
            }
        };

        const Mod = struct {
            entity: u32,
            stat: u8,
            kind: ModifierKind,
            lifetime: u8,
            priority: i32,
            value: f32,
            source: Source,
            prev: u32,
            next: u32,
        };

        gpa: Allocator,
        entities: HandlePool(void) = .empty,
        mods: HandlePool(Mod) = .empty,
        // Rows are indexed `entity_index * stat_count + stat`.
        base: std.ArrayList(f32) = .empty,
        final: std.ArrayList(f32) = .empty,
        synergy: std.ArrayList(f32) = .empty,
        synergy_next: std.ArrayList(f32) = .empty,
        head: std.ArrayList(u32) = .empty,
        tail: std.ArrayList(u32) = .empty,
        dirty: std.ArrayList(u64) = .empty, // per entity index
        request_modifiers: std.ArrayList(RequestModifier) = .empty,
        synergy_providers: std.ArrayList(SynergyProvider) = .empty,
        synergy_dirty: bool = false,

        pub fn init(gpa: Allocator) Self {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *Self) void {
            const gpa = self.gpa;
            self.entities.deinit(gpa);
            self.mods.deinit(gpa);
            self.base.deinit(gpa);
            self.final.deinit(gpa);
            self.synergy.deinit(gpa);
            self.synergy_next.deinit(gpa);
            self.head.deinit(gpa);
            self.tail.deinit(gpa);
            self.dirty.deinit(gpa);
            self.request_modifiers.deinit(gpa);
            self.synergy_providers.deinit(gpa);
        }

        // ---- entities -------------------------------------------------------------------------------------

        pub fn createEntity(self: *Self) !Entity {
            const h = try self.entities.acquire(self.gpa, {});
            errdefer self.entities.release(h) catch unreachable;
            try self.growRows(self.entities.slotCount());
            self.resetRow(h.index);
            self.synergy_dirty = true;
            return h;
        }

        /// Removes the entity and all of its modifiers.
        pub fn destroyEntity(self: *Self, e: Entity) error{StaleHandle}!void {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            for (0..stat_count) |s| {
                var cur = self.head.items[rowIndex(e.index, s)];
                while (cur != none_index) {
                    const next = self.mods.ptrAt(cur).?.next;
                    self.freeModifier(cur);
                    cur = next;
                }
            }
            self.resetRow(e.index);
            self.entities.release(e) catch unreachable;
            self.synergy_dirty = true;
        }

        pub fn isValid(self: *const Self, e: Entity) bool {
            return self.entities.isValid(e);
        }

        pub fn aliveCount(self: *const Self) u32 {
            return self.entities.count();
        }

        pub fn modifierCount(self: *const Self) u32 {
            return self.mods.count();
        }

        // ---- reads and base writes ------------------------------------------------------------------------

        pub fn getBase(self: *const Self, e: Entity, stat: Stat) error{StaleHandle}!f32 {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            return self.base.items[rowIndex(e.index, statIndex(stat))];
        }

        pub fn setBase(self: *Self, e: Entity, stat: Stat, value: f32) error{StaleHandle}!void {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            const s = statIndex(stat);
            self.base.items[rowIndex(e.index, s)] = value;
            self.markDirty(e.index, s);
        }

        /// Formula value of the stat, with pending changes applied first, plus the synergy layer.
        pub fn get(self: *Self, e: Entity, stat: Stat) error{StaleHandle}!f32 {
            const f = try self.getFinal(e, stat);
            return f + self.synergy.items[rowIndex(e.index, statIndex(stat))];
        }

        /// Formula value without synergy.
        pub fn getFinal(self: *Self, e: Entity, stat: Stat) error{StaleHandle}!f32 {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            self.flushIndex(e.index);
            return self.final.items[rowIndex(e.index, statIndex(stat))];
        }

        pub fn flushEntity(self: *Self, e: Entity) error{StaleHandle}!void {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            self.flushIndex(e.index);
        }

        /// Flushes every dirty entity, then refreshes the synergy layer if anything changed.
        pub fn recompute(self: *Self) void {
            var it = self.entities.iterator();
            while (it.next()) |en| self.flushIndex(en.handle.index);
            self.recomputeSynergy();
        }

        // ---- modifiers ------------------------------------------------------------------------------------

        pub fn addModifier(self: *Self, e: Entity, stat: Stat, kind: ModifierKind, value: f32, opts: struct {
            lifetime: Lifetime = permanent,
            source: Source = .none,
            priority: i32 = 0,
        }) !ModifierId {
            return self.addRaw(e, statIndex(stat), kind, lifetimeIndex(opts.lifetime), value, opts.priority, opts.source);
        }

        fn addRaw(self: *Self, e: Entity, stat: u8, kind: ModifierKind, lifetime: u8, value: f32, priority: i32, source: Source) !ModifierId {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            const h = try self.mods.acquire(self.gpa, .{
                .entity = e.index,
                .stat = stat,
                .kind = kind,
                .lifetime = lifetime,
                .priority = priority,
                .value = value,
                .source = source,
                .prev = none_index,
                .next = none_index,
            });
            const row = rowIndex(e.index, stat);
            const old_tail = self.tail.items[row];
            self.mods.ptrAt(h.index).?.prev = old_tail;
            if (old_tail == none_index) self.head.items[row] = h.index else self.mods.ptrAt(old_tail).?.next = h.index;
            self.tail.items[row] = h.index;
            self.markDirty(e.index, stat);
            return h;
        }

        pub fn removeModifier(self: *Self, id: ModifierId) error{StaleHandle}!void {
            if (!self.mods.isValid(id)) return error.StaleHandle;
            self.freeModifier(id.index);
        }

        /// Removes every modifier granted by `source`; returns how many. `.none` removes nothing.
        pub fn removeBySource(self: *Self, source: Source) u32 {
            if (source == .none) return 0;
            var n: u32 = 0;
            var it = self.mods.iterator();
            while (it.next()) |m| {
                if (m.ptr.source != source) continue;
                self.freeModifier(m.handle.index);
                n += 1;
            }
            return n;
        }

        /// Removes every modifier with `lifetime` on every entity (tag 0 included: the caller decides).
        pub fn sweep(self: *Self, lifetime: Lifetime) u32 {
            const l = lifetimeIndex(lifetime);
            var n: u32 = 0;
            var it = self.mods.iterator();
            while (it.next()) |m| {
                if (m.ptr.lifetime != l) continue;
                self.freeModifier(m.handle.index);
                n += 1;
            }
            return n;
        }

        /// Like `sweep`, restricted to one entity.
        pub fn sweepEntity(self: *Self, e: Entity, lifetime: Lifetime) error{StaleHandle}!u32 {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            const l = lifetimeIndex(lifetime);
            var n: u32 = 0;
            var it = self.mods.iterator();
            while (it.next()) |m| {
                if (m.ptr.entity != e.index or m.ptr.lifetime != l) continue;
                self.freeModifier(m.handle.index);
                n += 1;
            }
            return n;
        }

        pub fn isModifiedBy(self: *Self, e: Entity, source: Source) bool {
            if (!self.entities.isValid(e) or source == .none) return false;
            var it = self.mods.iterator();
            while (it.next()) |m| {
                if (m.ptr.entity == e.index and m.ptr.source == source) return true;
            }
            return false;
        }

        // ---- bundles --------------------------------------------------------------------------------------

        /// Adds every template under `bundle.source`. Templates are validated first, so an invalid bundle adds
        /// nothing (`error.InvalidArgument`). Returns the number added.
        pub fn applyBundle(self: *Self, e: Entity, bundle: Bundle) !u32 {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            for (bundle.templates) |t| try validate(t.stat, t.kind, t.lifetime);
            for (bundle.templates) |t| {
                _ = try self.addRaw(e, t.stat, t.kind, t.lifetime, t.value, t.priority, bundle.source);
            }
            return @intCast(bundle.templates.len);
        }

        pub fn removeBundle(self: *Self, bundle: Bundle) u32 {
            return self.removeBySource(bundle.source);
        }

        fn validate(stat: u8, kind: ModifierKind, lifetime: u8) error{InvalidArgument}!void {
            if (stat >= stat_count or lifetime >= lifetime_count) return error.InvalidArgument;
            _ = kind; // an exhaustive enum: out-of-range values are the caller's undefined behaviour
        }

        // ---- request pipeline -----------------------------------------------------------------------------

        /// Registers a request modifier; a modifier with the same `ctx` and `modifyFn` is ignored.
        pub fn registerRequestModifier(self: *Self, m: RequestModifier) Allocator.Error!void {
            for (self.request_modifiers.items) |x| {
                if (x.ctx == m.ctx and x.modifyFn == m.modifyFn) return;
            }
            var at = self.request_modifiers.items.len;
            while (at > 0 and self.request_modifiers.items[at - 1].priority > m.priority) at -= 1;
            try self.request_modifiers.insert(self.gpa, at, m);
        }

        pub fn unregisterRequestModifier(self: *Self, ctx: ?*anyopaque, modifyFn: *const fn (?*anyopaque, Request) ?Request) bool {
            for (self.request_modifiers.items, 0..) |x, i| {
                if (x.ctx == ctx and x.modifyFn == modifyFn) {
                    _ = self.request_modifiers.orderedRemove(i);
                    return true;
                }
            }
            return false;
        }

        /// Runs the request through the registered modifiers, then applies it. A canceled request returns
        /// `applied = false` with the current value on both sides. The returned `new_value` includes the current
        /// synergy layer.
        pub fn update(self: *Self, request: Request) !Change {
            var req = request;
            for (self.request_modifiers.items) |m| {
                req = m.modifyFn(m.ctx, req) orelse {
                    const cur = try self.get(request.entity, request.stat);
                    return .{ .entity = request.entity, .stat = request.stat, .old_value = cur, .new_value = cur, .applied = false };
                };
            }
            const old = try self.get(req.entity, req.stat);
            switch (req.op) {
                .set_base => try self.setBase(req.entity, req.stat, req.value),
                .add_modifier => _ = try self.addModifier(req.entity, req.stat, req.kind, req.value, .{
                    .lifetime = req.lifetime,
                    .source = req.source,
                    .priority = req.priority,
                }),
            }
            return .{ .entity = req.entity, .stat = req.stat, .old_value = old, .new_value = try self.get(req.entity, req.stat), .applied = true };
        }

        // ---- synergy --------------------------------------------------------------------------------------

        /// Registers a provider; one with the same `ctx` and `contributionFn` is ignored.
        pub fn registerSynergyProvider(self: *Self, p: SynergyProvider) Allocator.Error!void {
            for (self.synergy_providers.items) |x| {
                if (x.ctx == p.ctx and x.contributionFn == p.contributionFn) return;
            }
            try self.synergy_providers.append(self.gpa, p);
            self.synergy_dirty = true;
        }

        pub fn unregisterSynergyProvider(self: *Self, ctx: ?*anyopaque, contributionFn: *const fn (?*anyopaque, Entity, Stat) f32) bool {
            for (self.synergy_providers.items, 0..) |x, i| {
                if (x.ctx == ctx and x.contributionFn == contributionFn) {
                    _ = self.synergy_providers.orderedRemove(i);
                    self.synergy_dirty = true;
                    return true;
                }
            }
            return false;
        }

        /// For providers whose inputs changed outside this store.
        pub fn markSynergyDirty(self: *Self) void {
            self.synergy_dirty = true;
        }

        fn recomputeSynergy(self: *Self) void {
            if (!self.synergy_dirty) return;
            self.synergy_dirty = false;
            @memset(self.synergy_next.items, 0);
            for (self.synergy_providers.items) |p| {
                var it = self.entities.iterator();
                while (it.next()) |en| {
                    const e = en.handle;
                    if (p.stats) |list| {
                        for (list) |stat| {
                            self.synergy_next.items[rowIndex(e.index, statIndex(stat))] += p.contributionFn(p.ctx, e, stat);
                        }
                    } else {
                        inline for (0..stat_count) |s| {
                            const stat: Stat = @enumFromInt(s);
                            self.synergy_next.items[rowIndex(e.index, s)] += p.contributionFn(p.ctx, e, stat);
                        }
                    }
                }
            }
            std.mem.swap(std.ArrayList(f32), &self.synergy, &self.synergy_next);
        }

        // ---- snapshots ------------------------------------------------------------------------------------

        /// Copies the entity's base values and live modifiers (all lifetimes, insertion order per stat).
        pub fn snapshotEntity(self: *Self, gpa: Allocator, e: Entity) !Snapshot {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            var n: usize = 0;
            for (0..stat_count) |s| n += self.listLen(e.index, s);
            const records = try gpa.alloc(ModifierRecord, n);
            var snap: Snapshot = .{ .base = undefined, .modifiers = records };
            var at: usize = 0;
            for (0..stat_count) |s| {
                snap.base[s] = self.base.items[rowIndex(e.index, s)];
                var cur = self.head.items[rowIndex(e.index, s)];
                while (cur != none_index) {
                    const m = self.mods.ptrAt(cur).?;
                    records[at] = .{ .stat = m.stat, .kind = m.kind, .lifetime = m.lifetime, .priority = m.priority, .value = m.value, .source = m.source };
                    at += 1;
                    cur = m.next;
                }
            }
            return snap;
        }

        /// Replaces the entity's base values and modifiers with the snapshot's. Works across stores of the same
        /// type, which is how a preview store is built. Records are validated first; invalid ones fail with
        /// `error.InvalidArgument` before anything changes.
        pub fn restoreSnapshot(self: *Self, e: Entity, snap: Snapshot) !void {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            for (snap.modifiers) |r| try validate(r.stat, r.kind, r.lifetime);
            self.removeAllOn(e.index);
            for (0..stat_count) |s| {
                self.base.items[rowIndex(e.index, s)] = snap.base[s];
                self.markDirty(e.index, @intCast(s));
            }
            for (snap.modifiers) |r| {
                _ = try self.addRaw(e, r.stat, r.kind, r.lifetime, r.value, r.priority, r.source);
            }
        }

        // ---- persistence ----------------------------------------------------------------------------------

        pub const persistence_version: u16 = 1;
        const magic = "GKST";

        pub fn serializeEntity(self: *Self, e: Entity, w: *std.Io.Writer) !void {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            try w.writeAll(magic);
            try w.writeInt(u16, persistence_version, .little);
            try w.writeInt(u16, 0, .little);

            var base_count: u8 = 0;
            for (0..stat_count) |s| {
                if (self.base.items[rowIndex(e.index, s)] != 0) base_count += 1;
            }
            try w.writeInt(u8, base_count, .little);
            for (0..stat_count) |s| {
                const v = self.base.items[rowIndex(e.index, s)];
                if (v == 0) continue;
                try w.writeInt(u8, @intCast(s), .little);
                try w.writeInt(u32, @bitCast(v), .little);
            }

            var mod_count: u32 = 0;
            for (0..stat_count) |s| mod_count += self.permanentCount(e.index, s);
            try w.writeInt(u32, mod_count, .little);
            for (0..stat_count) |s| {
                var cur = self.head.items[rowIndex(e.index, s)];
                while (cur != none_index) {
                    const m = self.mods.ptrAt(cur).?;
                    if (m.lifetime == 0) {
                        try w.writeInt(u8, m.stat, .little);
                        try w.writeInt(u8, @intFromEnum(m.kind), .little);
                        try w.writeInt(i32, m.priority, .little);
                        try w.writeInt(u32, @bitCast(m.value), .little);
                        try w.writeInt(u32, @intFromEnum(m.source), .little);
                    }
                    cur = m.next;
                }
            }
        }

        pub fn serializeEntityAlloc(self: *Self, gpa: Allocator, e: Entity) ![]u8 {
            var aw: std.Io.Writer.Allocating = .init(gpa);
            errdefer aw.deinit();
            self.serializeEntity(e, &aw.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => |other| return other,
            };
            return aw.toOwnedSlice();
        }

        /// `error.CorruptData` for a bad magic or a truncated or oversized buffer, `error.VersionMismatch` for
        /// another format version. The buffer is fully checked before the entity is touched.
        pub fn deserializeIntoEntity(self: *Self, e: Entity, bytes: []const u8) !void {
            if (!self.entities.isValid(e)) return error.StaleHandle;
            const header = 4 + 2 + 2 + 1;
            if (bytes.len < header or !std.mem.eql(u8, bytes[0..4], magic)) return error.CorruptData;
            if (std.mem.readInt(u16, bytes[4..6], .little) != persistence_version) return error.VersionMismatch;
            const base_count = bytes[8];
            const base_end = header + @as(usize, base_count) * 5;
            if (bytes.len < base_end + 4) return error.CorruptData;
            const mod_count = std.mem.readInt(u32, bytes[base_end..][0..4], .little);
            const mods_start = base_end + 4;
            if ((bytes.len - mods_start) / 14 != mod_count or (bytes.len - mods_start) % 14 != 0) return error.CorruptData;

            var i: usize = header;
            while (i < base_end) : (i += 5) {
                const s = bytes[i];
                if (s >= stat_count) continue;
                const v: f32 = @bitCast(std.mem.readInt(u32, bytes[i + 1 ..][0..4], .little));
                self.base.items[rowIndex(e.index, s)] = v;
                self.markDirty(e.index, s);
            }
            i = mods_start;
            while (i < bytes.len) : (i += 14) {
                const stat = bytes[i];
                const kind_raw = bytes[i + 1];
                if (stat >= stat_count or kind_raw > @intFromEnum(ModifierKind.set)) continue;
                const priority = std.mem.readInt(i32, bytes[i + 2 ..][0..4], .little);
                const value: f32 = @bitCast(std.mem.readInt(u32, bytes[i + 6 ..][0..4], .little));
                const source: Source = @enumFromInt(std.mem.readInt(u32, bytes[i + 10 ..][0..4], .little));
                _ = try self.addRaw(e, stat, @enumFromInt(kind_raw), 0, value, priority, source);
            }
        }

        // ---- internals ------------------------------------------------------------------------------------

        fn statIndex(stat: Stat) u8 {
            return @intCast(@intFromEnum(stat));
        }

        fn lifetimeIndex(l: Lifetime) u8 {
            return @intCast(@intFromEnum(l));
        }

        fn rowIndex(entity_index: u32, stat: usize) usize {
            return @as(usize, entity_index) * stat_count + stat;
        }

        fn markDirty(self: *Self, entity_index: u32, stat: u8) void {
            self.dirty.items[entity_index] |= @as(u64, 1) << @as(u6, @intCast(stat));
            self.synergy_dirty = true;
        }

        fn growRows(self: *Self, entities: u32) Allocator.Error!void {
            const old = self.dirty.items.len;
            if (entities <= old) return;
            const gpa = self.gpa;
            const cells = @as(usize, entities) * stat_count;
            const old_cells = old * stat_count;
            try self.base.resize(gpa, cells);
            try self.final.resize(gpa, cells);
            try self.synergy.resize(gpa, cells);
            try self.synergy_next.resize(gpa, cells);
            try self.head.resize(gpa, cells);
            try self.tail.resize(gpa, cells);
            try self.dirty.resize(gpa, entities);
            @memset(self.base.items[old_cells..], 0);
            @memset(self.final.items[old_cells..], 0);
            @memset(self.synergy.items[old_cells..], 0);
            @memset(self.synergy_next.items[old_cells..], 0);
            @memset(self.head.items[old_cells..], none_index);
            @memset(self.tail.items[old_cells..], none_index);
            @memset(self.dirty.items[old..], 0);
        }

        fn resetRow(self: *Self, entity_index: u32) void {
            const start = rowIndex(entity_index, 0);
            @memset(self.base.items[start..][0..stat_count], 0);
            @memset(self.final.items[start..][0..stat_count], 0);
            @memset(self.synergy.items[start..][0..stat_count], 0);
            @memset(self.synergy_next.items[start..][0..stat_count], 0);
            @memset(self.head.items[start..][0..stat_count], none_index);
            @memset(self.tail.items[start..][0..stat_count], none_index);
            self.dirty.items[entity_index] = 0;
        }

        fn removeAllOn(self: *Self, entity_index: u32) void {
            for (0..stat_count) |s| {
                var cur = self.head.items[rowIndex(entity_index, s)];
                while (cur != none_index) {
                    const next = self.mods.ptrAt(cur).?.next;
                    self.freeModifier(cur);
                    cur = next;
                }
            }
        }

        fn freeModifier(self: *Self, index: u32) void {
            const m = self.mods.ptrAt(index).?;
            const row = rowIndex(m.entity, m.stat);
            if (m.prev == none_index) self.head.items[row] = m.next else self.mods.ptrAt(m.prev).?.next = m.next;
            if (m.next == none_index) self.tail.items[row] = m.prev else self.mods.ptrAt(m.next).?.prev = m.prev;
            self.markDirty(m.entity, m.stat);
            self.mods.release(self.mods.handleAt(index).?) catch unreachable;
        }

        fn listLen(self: *Self, entity_index: u32, stat: usize) usize {
            var n: usize = 0;
            var cur = self.head.items[rowIndex(entity_index, stat)];
            while (cur != none_index) : (cur = self.mods.ptrAt(cur).?.next) n += 1;
            return n;
        }

        fn permanentCount(self: *Self, entity_index: u32, stat: usize) u32 {
            var n: u32 = 0;
            var cur = self.head.items[rowIndex(entity_index, stat)];
            while (cur != none_index) {
                const m = self.mods.ptrAt(cur).?;
                if (m.lifetime == 0) n += 1;
                cur = m.next;
            }
            return n;
        }

        fn flushIndex(self: *Self, entity_index: u32) void {
            var mask = self.dirty.items[entity_index];
            if (mask == 0) return;
            while (mask != 0) {
                const bit: usize = @ctz(mask);
                mask &= mask - 1;
                self.computeStat(entity_index, bit);
            }
            self.dirty.items[entity_index] = 0;
        }

        fn computeStat(self: *Self, entity_index: u32, stat: usize) void {
            const row = rowIndex(entity_index, stat);
            var base_add: f32 = 0;
            var base_mul: f32 = 1; // 1 + sum of deltas
            var final_add: f32 = 0;
            var final_mul: f32 = 1;
            var set_value: f32 = 0;
            var set_priority: i32 = 0;
            var has_set = false;
            var cur = self.head.items[row];
            while (cur != none_index) {
                const m = self.mods.ptrAt(cur).?;
                switch (m.kind) {
                    .base_add => base_add += m.value,
                    .base_mul => base_mul += m.value,
                    .final_add => final_add += m.value,
                    .final_mul => final_mul *= m.value,
                    .set => if (!has_set or m.priority > set_priority) {
                        has_set = true;
                        set_value = m.value;
                        set_priority = m.priority;
                    },
                }
                cur = m.next;
            }
            self.final.items[row] = if (has_set)
                set_value
            else
                ((self.base.items[row] + base_add) * base_mul + final_add) * final_mul;
        }
    };
}

/// Number of tags of an enum whose tag values are exactly `0..n-1`, at most `max`.
fn contiguousCount(comptime E: type, comptime max: usize) usize {
    const values = switch (@typeInfo(E)) {
        .@"enum" => |e| e.field_values,
        else => @compileError(@typeName(E) ++ " must be an enum"),
    };
    if (values.len == 0 or values.len > max) @compileError(@typeName(E) ++ " must have 1.." ++ std.fmt.comptimePrint("{d}", .{max}) ++ " values");
    for (values, 0..) |v, i| {
        if (v != i) @compileError(@typeName(E) ++ " tag values must be contiguous from 0");
    }
    return values.len;
}

// ---- tests ----------------------------------------------------------------------------------------------------

const testing = std.testing;

const TS = enum(u8) { attack, health, speed };
const TL = enum(u8) { permanent, turn, battle };
const Store = StatStore(TS, TL);

fn newStore() Store {
    return Store.init(testing.allocator);
}

test "formula: all kinds, repeated reads" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    _ = try s.addModifier(e, .attack, .base_add, 5, .{});
    _ = try s.addModifier(e, .attack, .base_mul, 0.5, .{});
    _ = try s.addModifier(e, .attack, .base_mul, 2, .{});
    _ = try s.addModifier(e, .attack, .final_add, 6, .{});
    _ = try s.addModifier(e, .attack, .final_mul, 0.25, .{});
    // ((10 + 5) * (1 + 0.5 + 2) + 6) * 0.25
    try testing.expectEqual(@as(f32, 14.625), try s.get(e, .attack));
    try testing.expectEqual(@as(f32, 14.625), try s.get(e, .attack));
    try testing.expectEqual(@as(f32, 0), try s.get(e, .health));
}

test "set overrides: highest priority, then earliest" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    _ = try s.addModifier(e, .attack, .base_add, 500, .{});
    _ = try s.addModifier(e, .attack, .final_mul, 100, .{});
    const a = try s.addModifier(e, .attack, .set, 21, .{ .priority = 4 });
    const b = try s.addModifier(e, .attack, .set, 32, .{ .priority = 4 });
    const c = try s.addModifier(e, .attack, .set, 43, .{ .priority = 5 });
    try testing.expectEqual(@as(f32, 43), try s.get(e, .attack));
    try s.removeModifier(c);
    try testing.expectEqual(@as(f32, 21), try s.get(e, .attack)); // tie on 4: earliest wins
    try s.removeModifier(a);
    try testing.expectEqual(@as(f32, 32), try s.get(e, .attack));
    try s.removeModifier(b);
    try testing.expectEqual(@as(f32, 510 * 100), try s.get(e, .attack)); // formula again
}

test "removing a zero final_mul restores the product" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    _ = try s.addModifier(e, .attack, .final_mul, 2, .{});
    const zero = try s.addModifier(e, .attack, .final_mul, 0, .{});
    try testing.expectEqual(@as(f32, 0), try s.get(e, .attack));
    try s.removeModifier(zero);
    try testing.expectEqual(@as(f32, 20), try s.get(e, .attack));
}

test "stale handles and slot reuse" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try testing.expect(e.generation != 0);
    const m1 = try s.addModifier(e, .attack, .base_add, 1, .{});
    try s.removeModifier(m1);
    try testing.expectError(error.StaleHandle, s.removeModifier(m1));
    const m2 = try s.addModifier(e, .health, .base_add, 2, .{});
    try testing.expectEqual(m1.index, m2.index);
    try testing.expect(m2.generation != m1.generation);
    try testing.expectError(error.StaleHandle, s.removeModifier(m1));
    try testing.expect(s.mods.isValid(m2));

    try s.destroyEntity(e);
    try testing.expectEqual(@as(u32, 0), s.modifierCount());
    try testing.expectError(error.StaleHandle, s.get(e, .attack));
    try testing.expectError(error.StaleHandle, s.setBase(e, .attack, 1));
    try testing.expectError(error.StaleHandle, s.addModifier(e, .attack, .set, 1, .{}));
    try testing.expectError(error.StaleHandle, s.destroyEntity(e));
    const n = try s.createEntity();
    try testing.expectEqual(e.index, n.index);
    try testing.expect(n.generation != e.generation);
    try testing.expectEqual(@as(f32, 0), try s.get(n, .health)); // row is clean
    try testing.expectEqual(@as(u32, 1), s.aliveCount());
}

test "removal by source, lifetime and entity" {
    var s = newStore();
    defer s.deinit();
    const turn = Source.fromKey("turn");
    const battle = Source.fromKey("battle");
    try testing.expect(turn != battle and turn != .none);
    try testing.expectEqual(Source.none, Source.fromKey(""));

    const e = try s.createEntity();
    const other = try s.createEntity();
    _ = try s.addModifier(e, .health, .base_add, 2, .{ .lifetime = .turn, .source = turn });
    _ = try s.addModifier(other, .health, .base_add, 3, .{ .lifetime = .turn, .source = turn });
    _ = try s.addModifier(e, .attack, .base_add, 4, .{ .lifetime = .battle, .source = battle });
    _ = try s.addModifier(e, .attack, .base_add, 8, .{});

    try testing.expect(s.isModifiedBy(e, turn));
    try testing.expectEqual(@as(u32, 1), try s.sweepEntity(e, .turn)); // only e's
    try testing.expectEqual(@as(f32, 3), try s.get(other, .health));
    try testing.expectEqual(@as(f32, 0), try s.get(e, .health));
    try testing.expectEqual(@as(u32, 1), s.removeBySource(turn)); // other's remaining one
    try testing.expectEqual(@as(u32, 0), s.removeBySource(.none));
    try testing.expectEqual(@as(f32, 12), try s.get(e, .attack));
    try testing.expectEqual(@as(u32, 1), s.sweep(.battle));
    try testing.expectEqual(@as(f32, 8), try s.get(e, .attack));
    try testing.expect(!s.isModifiedBy(e, battle));
    try testing.expectEqual(@as(u32, 0), s.sweep(.turn));
}

test "bundles" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    const b: Bundle = .{ .source = Source.fromKey("sword"), .templates = &.{
        .{ .stat = 0, .kind = .base_add, .value = 5 },
        .{ .stat = 0, .kind = .final_mul, .value = 2, .lifetime = 2 },
        .{ .stat = 2, .kind = .base_add, .value = 1 },
    } };
    try testing.expectEqual(@as(u32, 3), try s.applyBundle(e, b));
    try testing.expectEqual(@as(f32, 30), try s.get(e, .attack));
    try testing.expectEqual(@as(f32, 1), try s.get(e, .speed));
    try testing.expectEqual(@as(u32, 3), s.removeBundle(b));
    try testing.expectEqual(@as(f32, 10), try s.get(e, .attack));

    const bad: Bundle = .{ .source = Source.fromKey("bad"), .templates = &.{
        .{ .stat = 0, .kind = .base_add, .value = 5 },
        .{ .stat = 3, .kind = .base_add, .value = 5 },
    } };
    try testing.expectError(error.InvalidArgument, s.applyBundle(e, bad));
    try testing.expectEqual(@as(u32, 0), s.modifierCount()); // nothing added
}

const Transform = struct {
    factor: f32,
    cancel: bool = false,
    fn modify(ctx: ?*anyopaque, req: Store.Request) ?Store.Request {
        const self: *Transform = @ptrCast(@alignCast(ctx.?));
        if (self.cancel) return null;
        var r = req;
        r.value *= self.factor;
        return r;
    }
};

test "request pipeline: order by priority, dedupe, cancel" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);

    var t1: Transform = .{ .factor = 1 };
    var t2: Transform = .{ .factor = 2 };
    var cancel: Transform = .{ .factor = 0, .cancel = true };
    try s.registerRequestModifier(.{ .ctx = &t2, .priority = 2, .modifyFn = Transform.modify });
    try s.registerRequestModifier(.{ .ctx = &t1, .priority = 1, .modifyFn = Transform.modify });
    try s.registerRequestModifier(.{ .ctx = &t1, .priority = 1, .modifyFn = Transform.modify }); // ignored
    try testing.expectEqual(@as(usize, 2), s.request_modifiers.items.len);
    try testing.expectEqual(@as(?*anyopaque, &t1), s.request_modifiers.items[0].ctx);

    var c = try s.update(Store.Request.setBase(e, .attack, 7));
    try testing.expect(c.applied);
    try testing.expectEqual(@as(f32, 10), c.old_value);
    try testing.expectEqual(@as(f32, 14), c.new_value);
    try testing.expectEqual(@as(f32, 14), try s.getBase(e, .attack));

    try s.registerRequestModifier(.{ .ctx = &cancel, .priority = 3, .modifyFn = Transform.modify });
    c = try s.update(Store.Request.setBase(e, .attack, 3));
    try testing.expect(!c.applied);
    try testing.expectEqual(@as(f32, 14), c.new_value);
    try testing.expect(s.unregisterRequestModifier(&cancel, Transform.modify));
    try testing.expect(!s.unregisterRequestModifier(&cancel, Transform.modify));

    c = try s.update(Store.Request.addModifier(e, .attack, .final_add, 1, .{ .lifetime = .turn }));
    try testing.expectEqual(@as(f32, 2), c.delta()); // 1 * 1 * 2
    try testing.expectError(error.StaleHandle, s.update(Store.Request.setBase(.{ .index = 9, .generation = 1 }, .attack, 1)));
}

const Aura = struct {
    store: *Store,
    fn contribution(ctx: ?*anyopaque, e: Store.Entity, stat: TS) f32 {
        const self: *Aura = @ptrCast(@alignCast(ctx.?));
        if (stat != .attack) return 0;
        // +10% of the entity's own formula value, read without synergy.
        return (self.store.getFinal(e, .attack) catch 0) * 0.1;
    }
};

test "synergy providers" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    try s.setBase(e, .health, 5);
    var aura: Aura = .{ .store = &s };
    try s.registerSynergyProvider(.{ .ctx = &aura, .stats = &.{.attack}, .contributionFn = Aura.contribution });
    try testing.expectEqual(@as(f32, 10), try s.get(e, .attack)); // not yet recomputed
    s.recompute();
    try testing.expectEqual(@as(f32, 11), try s.get(e, .attack));
    try testing.expectEqual(@as(f32, 10), try s.getFinal(e, .attack));
    try testing.expectEqual(@as(f32, 5), try s.get(e, .health));
    try s.setBase(e, .attack, 20);
    s.recompute();
    try testing.expectEqual(@as(f32, 22), try s.get(e, .attack));
    try testing.expect(s.unregisterSynergyProvider(&aura, Aura.contribution));
    s.recompute();
    try testing.expectEqual(@as(f32, 20), try s.get(e, .attack));

    // A provider with no stat list covers every stat.
    try s.registerSynergyProvider(.{ .ctx = &aura, .contributionFn = Aura.contribution });
    s.recompute();
    try testing.expectEqual(@as(f32, 22), try s.get(e, .attack));
}

test "snapshot is isolated and restorable into another store" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    _ = try s.addModifier(e, .attack, .base_add, 5, .{ .source = Source.fromKey("a") });
    _ = try s.addModifier(e, .health, .final_add, 2, .{ .lifetime = .battle });

    var snap = try s.snapshotEntity(testing.allocator, e);
    defer snap.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), snap.modifiers.len);

    var preview = newStore();
    defer preview.deinit();
    const pe = try preview.createEntity();
    try preview.restoreSnapshot(pe, snap);
    try preview.setBase(pe, .attack, 100);
    try testing.expectEqual(@as(f32, 105), try preview.get(pe, .attack));
    try testing.expectEqual(@as(f32, 2), try preview.get(pe, .health));
    try testing.expectEqual(@as(f32, 15), try s.get(e, .attack));

    // Restoring replaces what was there.
    _ = try preview.addModifier(pe, .speed, .set, 9, .{});
    try preview.restoreSnapshot(pe, snap);
    try testing.expectEqual(@as(f32, 0), try preview.get(pe, .speed));
    try testing.expectEqual(@as(f32, 15), try preview.get(pe, .attack));
    try testing.expectEqual(@as(u32, 2), preview.modifierCount());
}

test "persistence round trip, unknown entries, errors" {
    var s = newStore();
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 16);
    _ = try s.addModifier(e, .attack, .final_add, 2.5, .{ .priority = 3, .source = Source.fromKey("x") });
    _ = try s.addModifier(e, .speed, .set, 7, .{ .lifetime = .turn }); // not persisted
    _ = try s.addModifier(e, .attack, .base_mul, 0.5, .{});

    const bytes = try s.serializeEntityAlloc(testing.allocator, e);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, "GKST", bytes[0..4]);
    try testing.expectEqual(@as(usize, 9 + 5 + 4 + 2 * 14), bytes.len);

    const t = try s.createEntity();
    try s.deserializeIntoEntity(t, bytes);
    try testing.expectEqual(@as(f32, 16), try s.getBase(t, .attack));
    try testing.expectEqual(try s.get(e, .attack), try s.get(t, .attack)); // (16 * 1.5 + 2.5)
    try testing.expectEqual(@as(f32, 26.5), try s.get(t, .attack));
    try testing.expectEqual(@as(f32, 0), try s.get(t, .speed));
    try testing.expect(s.isModifiedBy(t, Source.fromKey("x")));
    const again = try s.serializeEntityAlloc(testing.allocator, t);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);

    // Unknown stat index / kind are skipped.
    var patched = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(patched);
    patched[9] = 63; // first base entry's stat index
    patched[9 + 5 + 4] = 40; // first modifier's stat index
    const u = try s.createEntity();
    try s.deserializeIntoEntity(u, patched);
    try testing.expectEqual(@as(f32, 0), try s.getBase(u, .attack));
    try testing.expectEqual(@as(u32, 1), blk: {
        var n: u32 = 0;
        var it = s.mods.iterator();
        while (it.next()) |m| {
            if (m.ptr.entity == u.index) n += 1;
        }
        break :blk n;
    });

    var bad = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(bad);
    bad[4] = 2;
    try testing.expectError(error.VersionMismatch, s.deserializeIntoEntity(u, bad));
    bad[4] = 1;
    bad[0] = 'X';
    try testing.expectError(error.CorruptData, s.deserializeIntoEntity(u, bad));
    try testing.expectError(error.CorruptData, s.deserializeIntoEntity(u, bytes[0 .. bytes.len - 1]));
    try testing.expectError(error.CorruptData, s.deserializeIntoEntity(u, bytes[0..3]));
    try testing.expectError(error.StaleHandle, s.deserializeIntoEntity(.{ .index = 50, .generation = 1 }, bytes));
}

test "growth keeps rows and a randomized trace matches a brute-force reference" {
    var s = newStore();
    defer s.deinit();

    const Ref = struct { entity: usize, stat: usize, kind: ModifierKind, value: f32, priority: i32, id: Store.ModifierId };
    var refs: std.ArrayList(Ref) = .empty;
    defer refs.deinit(testing.allocator);
    var handles: std.ArrayList(Store.Entity) = .empty;
    defer handles.deinit(testing.allocator);
    var bases: [24][3]f32 = @splat(@splat(0));

    var rng = std.Random.DefaultPrng.init(937);
    const r = rng.random();
    for (0..24) |_| try handles.append(testing.allocator, try s.createEntity());

    for (0..600) |_| {
        const ent = r.uintLessThan(usize, 24);
        const stat = r.uintLessThan(usize, 3);
        switch (r.uintLessThan(u8, 5)) {
            0 => {
                const v: f32 = @floatFromInt(r.intRangeAtMost(i32, -20, 20));
                bases[ent][stat] = v;
                try s.setBase(handles.items[ent], @enumFromInt(stat), v);
            },
            1, 2 => {
                const kind: ModifierKind = @enumFromInt(r.uintLessThan(u8, 5));
                const value: f32 = switch (kind) {
                    .final_mul => @floatFromInt(r.intRangeAtMost(i32, 0, 3)),
                    else => @floatFromInt(r.intRangeAtMost(i32, -9, 9)),
                };
                const pri = r.intRangeAtMost(i32, 0, 2);
                const id = try s.addModifier(handles.items[ent], @enumFromInt(stat), kind, value, .{ .priority = pri });
                try refs.append(testing.allocator, .{ .entity = ent, .stat = stat, .kind = kind, .value = value, .priority = pri, .id = id });
            },
            3 => if (refs.items.len > 0) {
                const i = r.uintLessThan(usize, refs.items.len);
                try s.removeModifier(refs.items[i].id);
                _ = refs.orderedRemove(i);
            },
            else => {},
        }
        // Verify one random (entity, stat) against the reference formula.
        const ce = r.uintLessThan(usize, 24);
        const cs = r.uintLessThan(usize, 3);
        var ba: f32 = 0;
        var bm: f32 = 1;
        var fa: f32 = 0;
        var fm: f32 = 1;
        var set: ?Ref = null;
        for (refs.items) |m| {
            if (m.entity != ce or m.stat != cs) continue;
            switch (m.kind) {
                .base_add => ba += m.value,
                .base_mul => bm += m.value,
                .final_add => fa += m.value,
                .final_mul => fm *= m.value,
                .set => if (set == null or m.priority > set.?.priority) {
                    set = m;
                },
            }
        }
        const expected: f32 = if (set) |m| m.value else ((bases[ce][cs] + ba) * bm + fa) * fm;
        try testing.expectEqual(expected, try s.get(handles.items[ce], @enumFromInt(cs)));
    }
}
