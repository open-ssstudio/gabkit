//! The engine's rewind history (D1, docs/dev-loop.md "Rewind"): a fixed ring of World images, one a second, and a
//! fixed input log ring of everything that changed the World between them (events, ticks, frames, edits, cuts). The
//! Loop rewinds by copying an image back into the live World and replaying the log; this file holds the storage, the
//! record encoding and the `gk.history` state entry (docs/formats/history.md). Compiled out where the live restart is.
//!
//! No allocation once history has started (GKIT-D101): the log ring and every image slot are allocated at `start`. An
//! image copy reallocates a slot's container only when the live World's runtime capacity changed (rare). A full log
//! drops the oldest image; a full ring reuses the oldest slot.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const gk_world = @import("gk_world");
const Event = host.app.Event;

pub const enabled = @import("live.zig").enabled;
pub const state_name = "gk.history";
pub const format_version: u32 = 1;
/// An event whose text passes this is not logged: it is a cut (the World after it is taken as an image).
pub const max_event_text = 4096;
/// The largest record payload (u16 length).
pub const max_payload = std.math.maxInt(u16);
/// The largest log ring (the formats hold log offsets as u32).
pub const max_log_bytes: usize = std.math.maxInt(u32);

pub const Kind = enum(u8) { tick = 1, frame = 2, event = 3, edit = 4, cut = 5, _ };
pub const EditOp = enum(u8) { set = 1, spawn = 2, despawn = 3, _ };

pub fn hasPayload(kind: Kind) bool {
    return switch (kind) {
        .frame, .event, .edit => true,
        else => false,
    };
}

/// The byte ring of log records, at absolute positions: the bytes of `[start, end)` are live, at `pos % buf.len`.
pub const Log = struct {
    buf: []u8 = &.{},
    start: u64 = 0,
    end: u64 = 0,

    pub fn used(l: *const Log) u64 {
        return l.end - l.start;
    }

    pub fn room(l: *const Log) u64 {
        return l.buf.len - l.used();
    }

    fn put(l: *Log, pos: u64, bytes: []const u8) void {
        const i: usize = @intCast(pos % l.buf.len);
        const first = @min(bytes.len, l.buf.len - i);
        @memcpy(l.buf[i..][0..first], bytes[0..first]);
        @memcpy(l.buf[0 .. bytes.len - first], bytes[first..]);
    }

    pub fn read(l: *const Log, pos: u64, out: []u8) void {
        std.debug.assert(pos >= l.start and pos + out.len <= l.end);
        const i: usize = @intCast(pos % l.buf.len);
        const first = @min(out.len, l.buf.len - i);
        @memcpy(out[0..first], l.buf[i..][0..first]);
        @memcpy(out[first..], l.buf[0 .. out.len - first]);
    }

    /// Appends one record; the caller made room.
    pub fn append(l: *Log, kind: Kind, payload: []const u8) void {
        std.debug.assert(payload.len <= max_payload);
        std.debug.assert(recordBytes(kind, payload.len) <= l.room());
        l.put(l.end, &.{@intFromEnum(kind)});
        l.end += 1;
        if (!hasPayload(kind)) return;
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(payload.len), .little);
        l.put(l.end, &len);
        l.end += 2;
        l.put(l.end, payload);
        l.end += payload.len;
    }

    /// The record at `pos`: its kind, its payload copied into `scratch`, and the position after it. Null past the end
    /// or on a damaged record.
    pub fn at(l: *const Log, pos: u64, scratch: *[max_payload]u8) ?Record {
        if (pos >= l.end) return null;
        var k: [1]u8 = undefined;
        l.read(pos, &k);
        const kind: Kind = @enumFromInt(k[0]);
        if (!hasPayload(kind)) return .{ .kind = kind, .payload = &.{}, .next = pos + 1 };
        if (pos + 3 > l.end) return null;
        var len: [2]u8 = undefined;
        l.read(pos + 1, &len);
        const n = std.mem.readInt(u16, &len, .little);
        if (pos + 3 + n > l.end) return null;
        l.read(pos + 3, scratch[0..n]);
        return .{ .kind = kind, .payload = scratch[0..n], .next = pos + 3 + n };
    }
};

pub fn recordBytes(kind: Kind, payload: usize) u64 {
    return if (hasPayload(kind)) 3 + payload else 1;
}

pub const Record = struct { kind: Kind, payload: []const u8, next: u64 };

// Records.

pub fn encodeFrame(buf: *[8]u8, alpha: f32, dt: f32) []const u8 {
    std.mem.writeInt(u32, buf[0..4], @bitCast(alpha), .little);
    std.mem.writeInt(u32, buf[4..8], @bitCast(dt), .little);
    return buf;
}

pub fn decodeFrame(payload: []const u8) ?struct { alpha: f32, dt: f32 } {
    if (payload.len != 8) return null;
    return .{ .alpha = @bitCast(std.mem.readInt(u32, payload[0..4], .little)), .dt = @bitCast(std.mem.readInt(u32, payload[4..8], .little)) };
}

/// `op`, then the path and the value text (JSON for a spawn, the `world.set` text for a set), each a u16 length and bytes.
pub fn encodeEdit(buf: []u8, op: EditOp, path: []const u8, value: []const u8) ?[]const u8 {
    const n = 5 + path.len + value.len;
    if (n > buf.len or n > max_payload) return null;
    buf[0] = @intFromEnum(op);
    std.mem.writeInt(u16, buf[1..3], @intCast(path.len), .little);
    @memcpy(buf[3..][0..path.len], path);
    std.mem.writeInt(u16, buf[3 + path.len ..][0..2], @intCast(value.len), .little);
    @memcpy(buf[5 + path.len ..][0..value.len], value);
    return buf[0..n];
}

pub const Edit = struct { op: EditOp, path: []const u8, value: []const u8 };

pub fn decodeEdit(payload: []const u8) ?Edit {
    if (payload.len < 5) return null;
    const n = std.mem.readInt(u16, payload[1..3], .little);
    if (5 + @as(usize, n) > payload.len) return null;
    const v = std.mem.readInt(u16, payload[3 + n ..][0..2], .little);
    if (5 + @as(usize, n) + v != payload.len) return null;
    return .{ .op = @enumFromInt(payload[0]), .path = payload[3..][0..n], .value = payload[5 + n ..][0..v] };
}

/// An `Event` field by field in declaration order: the union tag as a u8, numbers, bools and enums as their bytes,
/// optionals as a presence byte, text as a u16 length and bytes, `.sdl` as the 128-byte `SDL_Event` then the text of a
/// text, editing or drop event. Null when it does not fit (text over `max_event_text`): the caller logs a cut.
pub fn encodeEvent(buf: []u8, ev: Event) ?[]const u8 {
    var w: Writer = .{ .buf = buf };
    encodeValue(Event, ev, &w);
    if (w.overflow) return null;
    return buf[0..w.pos];
}

/// Where a decoded event's text and `SDL_Event` live; valid until the next decode.
pub const EventStore = struct {
    sdl_event: sdl.SDL_Event = undefined,
    text: [max_event_text + 1]u8 = undefined,
};

pub fn decodeEvent(payload: []const u8, store: *EventStore) ?Event {
    var r: Reader = .{ .data = payload, .store = store };
    const ev = decodeValue(Event, &r) orelse return null;
    if (r.pos != payload.len) return null;
    return ev;
}

const Writer = struct {
    buf: []u8,
    pos: usize = 0,
    overflow: bool = false,

    fn bytes(w: *Writer, b: []const u8) void {
        if (w.overflow or w.pos + b.len > w.buf.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.pos..][0..b.len], b);
        w.pos += b.len;
    }

    fn text(w: *Writer, t: []const u8) void {
        if (t.len > max_event_text) {
            w.overflow = true;
            return;
        }
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(t.len), .little);
        w.bytes(&len);
        w.bytes(t);
    }
};

const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    store: *EventStore,

    fn bytes(r: *Reader, n: usize) ?[]const u8 {
        if (r.pos + n > r.data.len) return null;
        defer r.pos += n;
        return r.data[r.pos..][0..n];
    }

    fn text(r: *Reader) ?[]const u8 {
        const len = std.mem.readInt(u16, (r.bytes(2) orelse return null)[0..2], .little);
        if (len > max_event_text) return null;
        return r.bytes(len);
    }
};

fn sdlText(e: *const sdl.SDL_Event) ?[*c]const u8 {
    return switch (e.type) {
        sdl.SDL_EVENT_TEXT_INPUT => e.text.text,
        sdl.SDL_EVENT_TEXT_EDITING => e.edit.text,
        sdl.SDL_EVENT_DROP_FILE, sdl.SDL_EVENT_DROP_TEXT, sdl.SDL_EVENT_DROP_BEGIN, sdl.SDL_EVENT_DROP_COMPLETE, sdl.SDL_EVENT_DROP_POSITION => e.drop.data,
        else => null,
    };
}

fn encodeValue(comptime T: type, v: T, w: *Writer) void {
    if (T == *const sdl.SDL_Event) {
        w.bytes(std.mem.asBytes(v));
        const t: []const u8 = if (sdlText(v)) |p| (if (p != null) std.mem.span(p) else "") else "";
        w.text(t);
        return;
    }
    if (T == []const u8) return w.text(v);
    switch (@typeInfo(T)) {
        .void => {},
        .bool, .int, .float, .@"enum" => w.bytes(std.mem.asBytes(&v)),
        .array => for (v) |item| encodeValue(@TypeOf(item), item, w),
        .optional => |o| if (v) |payload| {
            w.bytes(&.{1});
            encodeValue(o.child, payload, w);
        } else w.bytes(&.{0}),
        .@"struct" => |s| inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
            if (!attr.@"comptime") encodeValue(FT, @field(v, name), w);
        },
        .@"union" => switch (v) {
            inline else => |payload, tag| {
                w.bytes(&.{@intFromEnum(tag)});
                encodeValue(@TypeOf(payload), payload, w);
            },
        },
        else => @compileError("history: cannot log a value of type " ++ @typeName(T)),
    }
}

fn decodeValue(comptime T: type, r: *Reader) ?T {
    if (T == *const sdl.SDL_Event) {
        const raw = r.bytes(@sizeOf(sdl.SDL_Event)) orelse return null;
        const e = &r.store.sdl_event;
        @memcpy(std.mem.asBytes(e), raw);
        const t = r.text() orelse return null;
        @memcpy(r.store.text[0..t.len], t);
        r.store.text[t.len] = 0;
        const p: [*c]const u8 = &r.store.text;
        switch (e.type) {
            sdl.SDL_EVENT_TEXT_INPUT => e.text.text = p,
            sdl.SDL_EVENT_TEXT_EDITING => e.edit.text = p,
            sdl.SDL_EVENT_TEXT_EDITING_CANDIDATES => {
                e.edit_candidates.candidates = null;
                e.edit_candidates.num_candidates = 0;
            },
            sdl.SDL_EVENT_CLIPBOARD_UPDATE => {
                e.clipboard.mime_types = null;
                e.clipboard.num_mime_types = 0;
            },
            sdl.SDL_EVENT_DROP_FILE, sdl.SDL_EVENT_DROP_TEXT, sdl.SDL_EVENT_DROP_BEGIN, sdl.SDL_EVENT_DROP_COMPLETE, sdl.SDL_EVENT_DROP_POSITION => {
                e.drop.data = if (t.len == 0) null else p;
                e.drop.source = null;
            },
            // A logged pointer means nothing in this process (a repro file is untrusted input).
            else => if (e.type >= sdl.SDL_EVENT_USER) {
                e.user.data1 = null;
                e.user.data2 = null;
            },
        }
        return e;
    }
    if (T == []const u8) return r.text();
    switch (@typeInfo(T)) {
        .void => return {},
        .bool => {
            const b = r.bytes(1) orelse return null;
            return b[0] != 0;
        },
        .int, .float => {
            const b = r.bytes(@sizeOf(T)) orelse return null;
            return std.mem.bytesToValue(T, b);
        },
        .@"enum" => |e| {
            const b = r.bytes(@sizeOf(T)) orelse return null;
            const raw = std.mem.bytesToValue(e.tag_type, b);
            return std.enums.fromInt(T, raw);
        },
        .array => |a| {
            var out: T = undefined;
            for (&out) |*item| item.* = decodeValue(a.child, r) orelse return null;
            return out;
        },
        .optional => |o| {
            const b = r.bytes(1) orelse return null;
            if (b[0] == 0) return @as(T, null);
            return decodeValue(o.child, r) orelse return null;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (!attr.@"comptime") @field(out, name) = decodeValue(FT, r) orelse return null;
            }
            return out;
        },
        .@"union" => |u| {
            const b = r.bytes(1) orelse return null;
            const Tag = u.tag_type.?;
            const tag = std.enums.fromInt(Tag, b[0]) orelse return null;
            switch (tag) {
                inline else => |t| {
                    const P = @FieldType(T, @tagName(t));
                    const payload = decodeValue(P, r) orelse return null;
                    return @unionInit(T, @tagName(t), payload);
                },
            }
        },
        else => @compileError("history: cannot replay a value of type " ++ @typeName(T)),
    }
}

/// Where a replay or `history verify` found the run differs: the interval, and the paths when an image was there to
/// diff (same build). A carried hash (changed code) gives the interval only.
pub const Divergence = struct {
    from: u64 = 0,
    to: u64 = 0,
    carried: bool = false,
    n: usize = 0,
    paths: [gk_world.max_differences]gk_world.Difference = undefined,

    pub fn list(d: *const Divergence) []const gk_world.Difference {
        return d.paths[0..d.n];
    }
};

/// The ring of World images and the log between them, for one World type.
pub fn History(comptime World: type) type {
    return struct {
        const Self = @This();

        pub const Slot = struct {
            world: *World,
            tick: u64 = 0,
            /// The log position the image was taken at (right after the record that led to it).
            pos: u64 = 0,
            /// Taken out of turn at a cut: replay that reaches the cut record restores it.
            cut: bool = false,
            /// The run's seed then (a snapshot load changes it).
            seed: u64 = 0,
            /// The World hash, computed on first need (`imageHash`: a replay check, `verify`, `history --hashes`, the
            /// restart carry) and cached; null again when the slot is overwritten. Never on the capture path.
            hash: ?u64 = null,
        };

        pub const TickHash = struct { tick: u64, hash: u64 };

        /// What a live restart carried over (decision 6): the hashes of the old run's images after the cursor.
        pub const Carried = struct {
            from_build: u64 = 0,
            /// Hashes of the future image ticks, in order; compared when the migration report is empty.
            hashes: []TickHash = &.{},
            /// Why the hash check is skipped (a type changed in the restore, or a repro from another build carries
            /// no hashes); null: it runs.
            skip: ?[]const u8 = null,
            /// A difference was found: later ones follow from it, so the check stops until the next rewind.
            diverged: bool = false,
            reset: u32 = 0,
            added: u32 = 0,
            dropped: u32 = 0,
            /// The index of the next hash to compare.
            next: usize = 0,
        };

        gpa: std.mem.Allocator = undefined,
        on: bool = false,
        hz: u32 = 0,
        /// Ticks between two images (one a second).
        interval: u32 = 0,
        seconds: u16 = 0,
        log: Log = .{},
        slots: []Slot = &.{},
        /// The oldest slot and how many slots hold an image, in log order.
        oldest: usize = 0,
        count: usize = 0,
        /// The replay position: after the record that made `cursor_tick`. Equal to `log.end` when live.
        cursor: u64 = 0,
        cursor_tick: u64 = 0,
        in_history: bool = false,
        /// The tick at `log.end`.
        head_tick: u64 = 0,
        last_image_tick: u64 = 0,
        /// The run's seed, kept current by the Loop: images record it.
        seed: u64 = 0,
        /// Images dropped to make room in the log (not the ring's normal rotation).
        dropped: u64 = 0,
        cuts: u64 = 0,
        failed_copies: u64 = 0,
        /// Image hashes computed (`imageHash`): the capture path computes none.
        hashed: u64 = 0,
        carried: ?Carried = null,
        /// The Loop is replaying: nothing is logged.
        replaying: bool = false,
        /// Pause at the first frame (a restart or repro that opens in history).
        pause_pending: bool = false,
        /// A history command (rewind, replay) ran inside a dev-tools command: its "the World was written" is no cut.
        no_cut: bool = false,
        /// A replay went live while a failure was held: the game's `restored` hook waits for the resume (`Ops.cut`).
        restored_pending: bool = false,
        /// The latest `resized` and `background`/`foreground` seen in history (the game did not get them): delivered,
        /// and logged, once the run is live again.
        held_resize: ?Event = null,
        held_focus: ?Event = null,
        /// The World's hash before a dev-tools game command (`hookBefore`).
        dev_hash: ?u64 = null,
        /// The last divergence found, for the reply and the console.
        div: Divergence = .{},
        scratch: [max_payload]u8 = undefined,
        encode_buf: [max_payload]u8 = undefined,
        events: EventStore = .{},
        /// The parse scratch of a replayed spawn (its JSON row is up to `max_payload`), allocated at `start`.
        edit_mem: []u8 = &.{},

        /// Bytes one image slot takes for `world`: the World value plus its containers' storage.
        pub fn slotBytes(world: *const World) usize {
            var entries: [gk_world.memory.containerCount(World)]gk_world.memory.Entry = undefined;
            var n: usize = @sizeOf(World);
            for (gk_world.memory.report(world, &entries)) |e| n += e.bytes + e.meta_bytes;
            return n;
        }

        /// Allocates the log and the image slots (each started like `live`) and takes the first image at `tick`. The
        /// depth is `seconds + 1` images, fewer when `max_bytes` cannot hold them, at least 2.
        pub fn start(h: *Self, gpa: std.mem.Allocator, live: *const World, tick: u64, seed: u64, hz: u32, seconds: u16, max_bytes: usize, log_bytes: usize) !void {
            std.debug.assert(!h.on and seconds != 0 and hz != 0);
            h.* = .{ .gpa = gpa, .hz = hz, .interval = hz, .seconds = seconds, .seed = seed };
            const per = @max(1, slotBytes(live));
            const depth: usize = @max(2, @min(@as(usize, seconds) + 1, max_bytes / per));
            // The carry and repro formats hold log offsets and lengths as u32.
            h.log.buf = try gpa.alloc(u8, std.math.clamp(log_bytes, 4096, max_log_bytes));
            errdefer gpa.free(h.log.buf);
            h.edit_mem = try gpa.alloc(u8, 4 * @as(usize, max_payload));
            errdefer gpa.free(h.edit_mem);
            h.slots = try gpa.alloc(Slot, depth);
            var made: usize = 0;
            errdefer h.freeSlots(made);
            for (h.slots) |*s| {
                const w = try gpa.create(World);
                w.* = .{};
                s.* = .{ .world = w };
                made += 1;
                try gk_world.memory.startLike(gpa, w, live);
            }
            h.on = true;
            h.head_tick = tick;
            h.cursor_tick = tick;
            h.take(live, tick, h.log.end, false);
        }

        fn freeSlots(h: *Self, n: usize) void {
            for (h.slots[0..n]) |s| {
                gk_world.memory.releaseRuntime(h.gpa, s.world);
                h.gpa.destroy(s.world);
            }
            h.gpa.free(h.slots);
            h.slots = &.{};
        }

        pub fn deinit(h: *Self) void {
            if (h.slots.len != 0) h.freeSlots(h.slots.len);
            if (h.log.buf.len != 0) h.gpa.free(h.log.buf);
            if (h.edit_mem.len != 0) h.gpa.free(h.edit_mem);
            h.dropCarried();
            h.* = .{};
        }

        pub fn slot(h: *const Self, i: usize) *Slot {
            std.debug.assert(i < h.count);
            return &h.slots[(h.oldest + i) % h.slots.len];
        }

        /// Image `i`'s World hash, computed once and cached in its slot.
        pub fn imageHash(h: *Self, i: usize) u64 {
            const s = h.slot(i);
            if (s.hash) |x| return x;
            const x = gk_world.snapshot.hash(s.world);
            s.hash = x;
            h.hashed += 1;
            return x;
        }

        pub fn newest(h: *const Self) ?*Slot {
            return if (h.count == 0) null else h.slot(h.count - 1);
        }

        /// The oldest tick a rewind reaches.
        pub fn from(h: *const Self) u64 {
            return if (h.count == 0) h.head_tick else h.slot(0).tick;
        }

        /// Drops the oldest image; `forced` when the log needed its room (counted in `dropped`).
        fn dropOldest(h: *Self, forced: bool) void {
            std.debug.assert(h.count != 0);
            h.oldest = (h.oldest + 1) % h.slots.len;
            h.count -= 1;
            if (forced) h.dropped += 1;
            h.log.start = if (h.count != 0) h.slot(0).pos else h.log.end;
        }

        pub fn dropCarried(h: *Self) void {
            if (h.carried) |c| h.gpa.free(c.hashes);
            h.carried = null;
        }

        /// An image of `live` at `tick`, at log position `pos` (the log end, or the cursor of a replay past the newest
        /// image), with its hash. A full ring reuses the oldest slot.
        pub fn take(h: *Self, live: *const World, tick: u64, pos: u64, is_cut: bool) void {
            std.debug.assert(h.count == 0 or pos >= h.newest().?.pos);
            if (h.count == h.slots.len) h.dropOldest(false);
            const s = &h.slots[(h.oldest + h.count) % h.slots.len];
            // Reallocates only where a runtime capacity changed; a failure leaves the slot out (and the window shorter).
            gk_world.memory.copy(h.gpa, s.world, live) catch {
                h.failed_copies += 1;
                return;
            };
            s.tick = tick;
            s.pos = pos;
            s.cut = is_cut;
            s.seed = h.seed;
            s.hash = null;
            if (h.count == 0) h.log.start = pos;
            h.count += 1;
            h.last_image_tick = tick;
        }

        /// Logs one record made by the live run (never while in history); `live` is the World after it. Makes room
        /// by dropping the oldest images; with none left, the log restarts at this record's end with an image.
        pub fn record(h: *Self, kind: Kind, payload: []const u8, live: *const World, tick: u64) void {
            std.debug.assert(h.on and !h.in_history);
            const need = recordBytes(kind, payload.len);
            if (need > h.log.buf.len) return h.cut(live, tick);
            while (h.log.room() < need and h.count != 0) h.dropOldest(true);
            if (h.log.room() < need) h.log.start = h.log.end;
            h.log.append(kind, payload);
            h.cursor = h.log.end;
            h.head_tick = tick;
            h.cursor_tick = tick;
            if (h.count == 0) h.take(live, tick, h.log.end, false);
        }

        /// A tick completed: its record, then an image when one is due.
        pub fn recordTick(h: *Self, live: *const World, tick: u64) void {
            h.record(.tick, &.{}, live, tick);
            if (tick -% h.last_image_tick >= h.interval) h.take(live, tick, h.log.end, false);
        }

        /// A change replay cannot re-run: a `cut` record and an image of the World after it. A cut to an earlier tick
        /// (a snapshot load) drops every image before it, so the ring's ticks stay in order and the window starts at
        /// the cut. The carried hashes describe another timeline from here on, so they go too.
        pub fn cut(h: *Self, live: *const World, tick: u64) void {
            std.debug.assert(!h.in_history);
            while (h.log.room() < 1 and h.count != 0) h.dropOldest(true);
            if (h.log.room() < 1) h.log.start = h.log.end;
            h.log.append(.cut, &.{});
            h.cursor = h.log.end;
            // A load to an earlier tick: the images and log before it were another timeline. The cut image becomes the
            // oldest, so the window starts there and its ticks stay in order.
            if (h.newest()) |n| if (tick < n.tick) {
                h.dropped += h.count;
                h.count = 0;
                h.log.start = h.log.end;
            };
            h.head_tick = tick;
            h.cursor_tick = tick;
            h.cuts += 1;
            h.dropCarried();
            h.take(live, tick, h.log.end, true);
        }

        /// The newest image at or before `tick` (the latest log position among equal ticks).
        pub fn imageAtOrBefore(h: *const Self, tick: u64) ?usize {
            var i = h.count;
            while (i > 0) {
                i -= 1;
                if (h.slot(i).tick <= tick) return i;
            }
            return null;
        }

        /// The newest image at or before log position `pos`.
        pub fn imageAtOrBeforePos(h: *const Self, pos: u64) ?usize {
            var i = h.count;
            while (i > 0) {
                i -= 1;
                if (h.slot(i).pos <= pos) return i;
            }
            return null;
        }

        /// The image taken at log position `pos`, if any.
        pub fn imageAt(h: *const Self, pos: u64) ?usize {
            var i = h.count;
            while (i > 0) {
                i -= 1;
                const s = h.slot(i);
                if (s.pos == pos) return i;
                if (s.pos < pos) return null;
            }
            return null;
        }

        /// Branch at the cursor: the log after it and the images after it are dropped (Q5), and the run is live.
        pub fn branch(h: *Self) void {
            h.log.end = h.cursor;
            while (h.count != 0 and h.newest().?.pos > h.cursor) h.count -= 1;
            h.head_tick = h.cursor_tick;
            h.last_image_tick = if (h.newest()) |s| s.tick else h.cursor_tick;
            h.in_history = false;
            h.dropCarried();
        }

        /// The log bytes and image bytes held, for `engine.history`.
        pub fn imageBytes(h: *const Self) usize {
            var n: usize = 0;
            for (0..h.count) |i| n += slotBytes(h.slot(i).world);
            return n;
        }
    };
}

// The `gk.history` state entry (docs/formats/history.md).

pub const Header = struct {
    hz: u32,
    interval: u32,
    from: u64,
    head: u64,
    cursor_tick: u64,
    /// The cursor's offset in the log part.
    cursor_offset: u64,
    in_history: bool,
    /// A live restart's carry (flag bit 1): its images are the cut images after the cursor, and the future is checked
    /// by its hashes. Otherwise a repro file (every image, no hashes).
    restart: bool = false,
};

pub const header_bytes = 4 + 4 + 4 + 8 + 8 + 8 + 8 + 1;

pub const Image = struct { tick: u64, offset: u64, cut: bool, game_build: u64, seed: u64, bytes: []const u8 };

/// An image row's fixed part: tick, offset, flags, game build, seed, length.
const row_bytes = 8 + 8 + 1 + 8 + 8 + 4;
pub const Hash = struct { tick: u64, hash: u64 };

/// A decoded `gk.history` entry; slices borrow the entry's bytes.
pub const Decoded = struct {
    header: Header,
    images: []const u8,
    image_count: u32,
    hashes: []const u8,
    hash_count: u32,
    log: []const u8,

    pub fn image(d: *const Decoded, it: *usize) ?Image {
        if (it.* >= d.images.len) return null;
        const r = d.images[it.*..];
        if (r.len < row_bytes) return null;
        const len = std.mem.readInt(u32, r[33..37], .little);
        if (r.len < row_bytes + len) return null;
        it.* += row_bytes + len;
        return .{
            .tick = std.mem.readInt(u64, r[0..8], .little),
            .offset = std.mem.readInt(u64, r[8..16], .little),
            .cut = r[16] & 1 != 0,
            .game_build = std.mem.readInt(u64, r[17..25], .little),
            .seed = std.mem.readInt(u64, r[25..33], .little),
            .bytes = r[row_bytes..][0..len],
        };
    }

    pub fn hash(d: *const Decoded, i: usize) Hash {
        const r = d.hashes[i * 16 ..][0..16];
        return .{ .tick = std.mem.readInt(u64, r[0..8], .little), .hash = std.mem.readInt(u64, r[8..16], .little) };
    }
};

/// Writes a `gk.history` entry into `out` (an `std.Io.Writer`): header, images (`image_count`, already encoded as
/// `Image` rows by `writeImage`), hashes, then the log.
pub fn writeHeader(w: *std.Io.Writer, h: Header) !void {
    try w.writeInt(u32, format_version, .little);
    try w.writeInt(u32, h.hz, .little);
    try w.writeInt(u32, h.interval, .little);
    try w.writeInt(u64, h.from, .little);
    try w.writeInt(u64, h.head, .little);
    try w.writeInt(u64, h.cursor_tick, .little);
    try w.writeInt(u64, h.cursor_offset, .little);
    try w.writeByte(@as(u8, @intFromBool(h.in_history)) | @as(u8, @intFromBool(h.restart)) << 1);
}

pub fn writeImageRow(w: *std.Io.Writer, tick: u64, offset: u64, cut: bool, game_build: u64, seed: u64, image: []const u8) !void {
    try w.writeInt(u64, tick, .little);
    try w.writeInt(u64, offset, .little);
    try w.writeByte(@intFromBool(cut));
    try w.writeInt(u64, game_build, .little);
    try w.writeInt(u64, seed, .little);
    try w.writeInt(u32, @intCast(image.len), .little);
    try w.writeAll(image);
}

pub fn decode(bytes: []const u8) ?Decoded {
    if (bytes.len < header_bytes + 4) return null;
    if (std.mem.readInt(u32, bytes[0..4], .little) != format_version) return null;
    var d: Decoded = .{
        .header = .{
            .hz = std.mem.readInt(u32, bytes[4..8], .little),
            .interval = std.mem.readInt(u32, bytes[8..12], .little),
            .from = std.mem.readInt(u64, bytes[12..20], .little),
            .head = std.mem.readInt(u64, bytes[20..28], .little),
            .cursor_tick = std.mem.readInt(u64, bytes[28..36], .little),
            .cursor_offset = std.mem.readInt(u64, bytes[36..44], .little),
            .in_history = bytes[44] & 1 != 0,
            .restart = bytes[44] & 2 != 0,
        },
        .images = &.{},
        .image_count = 0,
        .hashes = &.{},
        .hash_count = 0,
        .log = &.{},
    };
    var at: usize = header_bytes;
    d.image_count = std.mem.readInt(u32, bytes[at..][0..4], .little);
    at += 4;
    const images_start = at;
    for (0..d.image_count) |_| {
        if (bytes.len < at + row_bytes) return null;
        const len = std.mem.readInt(u32, bytes[at + 33 ..][0..4], .little);
        if (bytes.len < at + row_bytes + len) return null;
        at += row_bytes + len;
    }
    d.images = bytes[images_start..at];
    if (bytes.len < at + 4) return null;
    d.hash_count = std.mem.readInt(u32, bytes[at..][0..4], .little);
    at += 4;
    if (bytes.len < at + @as(usize, d.hash_count) * 16) return null;
    d.hashes = bytes[at..][0 .. @as(usize, d.hash_count) * 16];
    at += d.hashes.len;
    if (bytes.len < at + 4) return null;
    const log_len = std.mem.readInt(u32, bytes[at..][0..4], .little);
    at += 4;
    if (bytes.len != at + log_len) return null;
    d.log = bytes[at..];
    if (d.header.cursor_offset > d.log.len) return null;
    return d;
}

/// Why a decoded entry cannot be taken (its fields come from a file): an offset past the log, images or hashes out of
/// order or outside the cursor-to-head range. Null when it is consistent.
pub fn invalid(d: *const Decoded) ?[]const u8 {
    const hd = d.header;
    if (hd.head < hd.cursor_tick) return "the head is before the cursor";
    var it: usize = 0;
    var prev_tick = hd.cursor_tick;
    var prev_offset = hd.cursor_offset;
    var n: u32 = 0;
    while (d.image(&it)) |row| : (n += 1) {
        if (row.offset > d.log.len) return "an image's log offset is past the log";
        if (row.offset < prev_offset or row.tick < prev_tick) return "the images are out of order";
        if (row.tick > hd.head) return "an image is after the head";
        if (hd.restart and !row.cut) return "a restart carries only cut images";
        // A repro's first image is the World the file holds, at the cursor; a load takes it as that.
        if (!hd.restart and n == 0 and (row.offset != hd.cursor_offset or row.tick != hd.cursor_tick)) return "the first image is not at the cursor";
        prev_tick = row.tick;
        prev_offset = row.offset;
    }
    if (n != d.image_count) return "an image row is damaged";
    var last: ?u64 = null;
    for (0..d.hash_count) |i| {
        const t = d.hash(i).tick;
        if (t <= hd.cursor_tick or t > hd.head) return "a hash is outside the cursor-to-head range";
        if (last) |l| if (t <= l) return "the hashes are out of order";
        last = t;
    }
    return null;
}

test "history: records round trip through the ring, across the wrap" {
    var buf: [64]u8 = undefined;
    var l: Log = .{ .buf = &buf, .start = 50, .end = 50 };
    var scratch: [max_payload]u8 = undefined;
    var fb: [8]u8 = undefined;
    l.append(.tick, &.{});
    l.append(.frame, encodeFrame(&fb, 0.25, 0.016));
    l.append(.cut, &.{});
    var pos: u64 = 50;
    var r = l.at(pos, &scratch).?;
    try std.testing.expectEqual(Kind.tick, r.kind);
    pos = r.next;
    r = l.at(pos, &scratch).?;
    try std.testing.expectEqual(Kind.frame, r.kind);
    const f = decodeFrame(r.payload).?;
    try std.testing.expectEqual(@as(f32, 0.25), f.alpha);
    try std.testing.expectEqual(@as(f32, 0.016), f.dt);
    pos = r.next;
    try std.testing.expectEqual(Kind.cut, l.at(pos, &scratch).?.kind);
    try std.testing.expect(l.at(l.end, &scratch) == null);
}

test "history: events round trip field by field, text inline, and long text does not fit" {
    var buf: [8192]u8 = undefined;
    var store: EventStore = .{};
    const cases = [_]Event{
        .{ .text = "héllo" },
        .{ .editing = .{ .text = "ab", .start = 1, .length = 2 } },
        .{ .pointer_down = .{ .x = 3, .y = 4 } },
        .{ .wheel = .{ .position = .{ .x = 1, .y = 2 }, .dx = 0.5, .dy = -1, .flipped = true } },
        .{ .key = .{ .key = .left, .shift = true, .ctrl = false, .alt = false, .repeat = false } },
        .{ .resized = .{ .pixels = .{ 10, 20 }, .window = .{ 5, 10 }, .pixel_density = 2, .display_scale = 1, .safe = .{ 1, 2, 3, 4 }, .screen_dpi = 160 } },
        .back,
        .{ .finger = .{ .id = 7, .phase = .move, .pos = .{ .x = 5, .y = 6 }, .pressure = 0.25, .device = .touch, .captured = true } },
    };
    for (cases) |ev| {
        const bytes = encodeEvent(&buf, ev).?;
        const back = decodeEvent(bytes, &store).?;
        try std.testing.expectEqual(std.meta.activeTag(ev), std.meta.activeTag(back));
        var again: [8192]u8 = undefined;
        try std.testing.expectEqualSlices(u8, bytes, encodeEvent(&again, back).?);
    }
    // `.finger` is appended after `.sdl`: the tags of the older events, which logs on disk hold, did not move.
    const finger_bytes = encodeEvent(&buf, cases[cases.len - 1]).?;
    try std.testing.expectEqual(@as(u8, @intFromEnum(std.meta.Tag(Event).sdl)) + 1, finger_bytes[0]);
    try std.testing.expectEqual(std.meta.Tag(Event).finger, @as(std.meta.Tag(Event), @enumFromInt(finger_bytes[0])));
    const finger_back = decodeEvent(finger_bytes, &store).?.finger;
    try std.testing.expectEqual(@as(u8, 7), finger_back.id);
    try std.testing.expectEqual(@as(f32, 0.25), finger_back.pressure);
    try std.testing.expect(finger_back.captured and finger_back.phase == .move and finger_back.device == .touch);
    var raw: sdl.SDL_Event = std.mem.zeroes(sdl.SDL_Event);
    raw.type = sdl.SDL_EVENT_TEXT_INPUT;
    raw.text.text = "zé";
    const bytes = encodeEvent(&buf, .{ .sdl = &raw }).?;
    const back = decodeEvent(bytes, &store).?;
    try std.testing.expectEqualStrings("zé", std.mem.span(back.sdl.text.text));
    // A user event's pointers belong to the run that pushed it: replay gets none.
    raw = std.mem.zeroes(sdl.SDL_Event);
    raw.type = sdl.SDL_EVENT_USER + 3;
    raw.user.data1 = @ptrFromInt(0x1000);
    raw.user.data2 = @ptrFromInt(0x2000);
    const user = decodeEvent(encodeEvent(&buf, .{ .sdl = &raw }).?, &store).?;
    try std.testing.expectEqual(raw.type, user.sdl.type);
    try std.testing.expect(user.sdl.user.data1 == null and user.sdl.user.data2 == null);
    const long: [max_event_text + 1]u8 = @splat('a');
    try std.testing.expect(encodeEvent(&buf, .{ .text = &long }) == null);
}

test "history: the gk.history entry round trips" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try writeHeader(w, .{ .hz = 60, .interval = 60, .from = 10, .head = 70, .cursor_tick = 40, .cursor_offset = 3, .in_history = true });
    try w.writeInt(u32, 1, .little);
    try writeImageRow(w, 10, 0, true, 7, 0x5eed, "IMG");
    try w.writeInt(u32, 1, .little);
    try w.writeInt(u64, 70, .little);
    try w.writeInt(u64, 0xabc, .little);
    try w.writeInt(u32, 4, .little);
    try w.writeAll(&.{ 1, 1, 1, 1 });
    const d = decode(out.written()).?;
    try std.testing.expectEqual(@as(u64, 40), d.header.cursor_tick);
    try std.testing.expect(d.header.in_history);
    var it: usize = 0;
    const img = d.image(&it).?;
    try std.testing.expectEqualStrings("IMG", img.bytes);
    try std.testing.expect(img.cut);
    try std.testing.expectEqual(@as(u64, 0x5eed), img.seed);
    try std.testing.expect(d.image(&it) == null);
    try std.testing.expectEqual(@as(u64, 0xabc), d.hash(0).hash);
    try std.testing.expectEqual(@as(usize, 4), d.log.len);
    try std.testing.expect(decode(out.written()[0 .. out.written().len - 1]) == null);
}
