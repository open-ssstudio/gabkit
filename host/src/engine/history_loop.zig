//! The Loop's side of the rewind history (D1, docs/dev-loop.md "Rewind"): what it logs, rewind and replay through the
//! Loop's own hooks, branching, `history verify|diff|save`, the restart carry, and the agent actions, console commands
//! and toolbar hooks. `history.zig` holds the storage and the formats.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const gk_world = @import("gk_world");
const history = @import("history.zig");
const live_mod = @import("live.zig");
const world_agent = @import("world_agent.zig");
const Agent = host.agent.Agent;
const Writer = std.Io.Writer;
const Time = @import("../dev_time.zig").Time;
const Json = host.agent.protocol.Json;
const bookmarks = host.devtools.bookmarks;

pub const Stop = union(enum) {
    /// After the record that makes this tick.
    tick: u64,
    /// At this log position.
    pos: u64,
};

pub const Result = struct {
    /// Ticks replayed.
    replayed: u64 = 0,
    /// Images or carried hashes compared.
    checked: u32 = 0,
    diverged: bool = false,
    /// Why replay stopped before its target.
    stopped: ?[]const u8 = null,
    ns: u64 = 0,
};

pub const Rewound = struct { tick: u64, image_tick: u64, replayed: u64, ns: u64 };

pub const Verified = struct { checked: u32 = 0, mismatch: bool = false, stopped: ?[]const u8 = null };

pub const Error = error{ NoHistory, OutOfWindow, Held } || std.mem.Allocator.Error;

fn now() u64 {
    return sdl.SDL_GetTicksNS();
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

pub fn Ops(comptime Loop: type) type {
    return struct {
        const World = Loop.World;

        /// The run's clock from an image: its tick and seed (a snapshot load changes the seed).
        fn setClock(self: *Loop, tick: u64, seed: u64) void {
            self.core.tick_count = tick;
            self.app.ticks = tick;
            self.core.seed = seed;
            self.app.seed = seed;
            self.hist.seed = seed;
        }

        /// An image into the live World with its clock.
        fn put(self: *Loop, s: anytype) !void {
            try gk_world.memory.copyWhole(self.app.gpa, self.core.world, s.world);
            setClock(self, s.tick, s.seed);
        }

        /// The game's mixer, when it opened one.
        fn mixer(self: *Loop) ?*host.audio.Mixer {
            const state = self.app.get(@import("defaults.zig").audio) orelse return null;
            return state.mixer;
        }

        /// A rewind leaves every playing voice in a future that is gone.
        fn stopAudio(self: *Loop) void {
            if (mixer(self)) |m| _ = m.stopAll();
        }

        /// The dev gains while a replay runs muted, put back after.
        const Muted = struct {
            const max_buses = 64;
            m: ?*host.audio.Mixer = null,
            /// The first voice handle the replay could start.
            first: u64 = 0,
            master: u32 = 0,
            buses: [max_buses]u32 = undefined,
            n: usize = 0,
        };

        /// Replay runs the game's ticks again: the sounds they start are muted, then stopped when it ends.
        fn mute(self: *Loop) Muted {
            const m = mixer(self) orelse return .{};
            if (comptime @TypeOf(m.core.master.dev_gain) == void) return .{};
            var saved: Muted = .{ .m = m, .first = m.next_handle, .master = m.core.master.dev_gain.load(.monotonic) };
            saved.n = @min(m.core.buses.len, Muted.max_buses);
            const silent: u32 = @bitCast(@as(f32, 0));
            m.core.master.dev_gain.store(silent, .monotonic);
            for (m.core.buses[0..saved.n], saved.buses[0..saved.n]) |*bus, *bits| {
                bits.* = bus.dev_gain.load(.monotonic);
                bus.dev_gain.store(silent, .monotonic);
            }
            return saved;
        }

        fn unmute(saved: *const Muted) void {
            const m = saved.m orelse return;
            if (comptime @TypeOf(m.core.master.dev_gain) == void) return;
            // Only what the replay started: the game's music and loops from before it play on.
            if (m.next_handle != saved.first) _ = m.stopFrom(@fromBackingInt(saved.first));
            m.core.master.dev_gain.store(saved.master, .monotonic);
            for (m.core.buses[0..saved.n], saved.buses[0..saved.n]) |*bus, bits| bus.dev_gain.store(bits, .monotonic);
        }

        /// The clock the toolbar and live control share.
        fn timeOf(self: *Loop) ?*Time {
            const hc = self.app.host orelse return null;
            if (comptime host.devtools.enabled) if (hc.dev) |dev| return dev.timeFor(hc);
            return hc.agent.liveTime();
        }

        fn pause(self: *Loop) void {
            if (timeOf(self)) |time| {
                time.setPaused(true);
                time.step_left = 0;
            } else self.hist.pause_pending = true;
        }

        pub fn log(self: *Loop, comptime fmt: []const u8, args: anytype) void {
            var buf: [320]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
            live_mod.log("{s}", .{line});
            if (comptime host.devtools.enabled) if (self.app.host) |hc| if (hc.dev) |dev| dev.logAs(.info, .engine, line);
        }

        /// Recording is on: the live run, not a replay, not in history, no failure held.
        pub fn recording(self: *const Loop) bool {
            const h = &self.hist;
            return h.on and !h.in_history and !h.replaying and self.app.failure == null;
        }

        /// Starts the history on the World as it is now (after `start` and any restore).
        pub fn start(self: *Loop, cfg: host.app.HistoryConfig, seconds: u16) !void {
            if (seconds == 0 or self.hist.on) return;
            try self.hist.start(self.app.gpa, self.core.world, self.core.tick_count, self.core.seed, self.core.hz, seconds, cfg.max_bytes, cfg.log_bytes);
        }

        pub fn deinit(self: *Loop) void {
            if (self.hist.on) self.hist.deinit();
        }

        // Logging.

        pub fn onTick(self: *Loop) void {
            if (!recording(self)) return;
            self.hist.seed = self.core.seed;
            self.hist.recordTick(self.core.world, self.core.tick_count);
        }

        pub fn onFrame(self: *Loop, alpha: f32, dt: f32) void {
            if (!recording(self)) return;
            self.hist.seed = self.core.seed;
            var buf: [8]u8 = undefined;
            self.hist.record(.frame, history.encodeFrame(&buf, alpha, dt), self.core.world, self.core.tick_count);
        }

        /// An event the game took; one too large for a record is a cut.
        pub fn onEvent(self: *Loop, ev: host.app.Event) void {
            if (!recording(self)) return;
            const h = &self.hist;
            h.seed = self.core.seed;
            if (history.encodeEvent(&h.encode_buf, ev)) |payload|
                h.record(.event, payload, self.core.world, self.core.tick_count)
            else
                h.cut(self.core.world, self.core.tick_count);
        }

        /// A World edit that succeeded (`world.set`, `spawn`, `despawn`, the console and the World panel). In history
        /// it branches first: the edit starts a new future at the cursor. A refused edit changes nothing.
        pub fn onEdit(self: *Loop, op: history.EditOp, path: []const u8, value: []const u8) void {
            const h = &self.hist;
            if (!h.on or h.replaying) return;
            // The edit is in the World already: the new future starts with its record, and only then the `restored`
            // hook and its cut, so a replay applies the edit once.
            const from_history = h.in_history;
            if (from_history) _ = branchRaw(self);
            if (recording(self)) {
                h.seed = self.core.seed;
                if (history.encodeEdit(&h.encode_buf, op, path, value)) |payload|
                    h.record(.edit, payload, self.core.world, self.core.tick_count)
                else
                    h.cut(self.core.world, self.core.tick_count);
            }
            if (from_history) _ = wentLive(self);
            // Inside a dev-tools command (a console `set`): the logged edit is not an unlogged write, but what the
            // command writes after it is.
            if (h.dev_hash != null) h.dev_hash = gk_world.snapshot.hash(self.core.world);
        }

        /// A change the log cannot replay (a snapshot load, resume after a held failure, a game command or a settings
        /// change from the dev tools): a cut record and an image now. In history it branches first.
        pub fn cut(self: *Loop) void {
            const h = &self.hist;
            if (!h.on or h.replaying) return;
            if (h.in_history and branchCut(self).cut) return;
            if (h.restored_pending and self.app.failure == null) {
                h.restored_pending = false;
                _ = self.notifyRestored();
            }
            cutNow(self);
        }

        /// A cut at the head: the World changed outside the log (the game's `restored` hook), so the log restarts from an image.
        pub fn cutNow(self: *Loop) void {
            self.hist.seed = self.core.seed;
            self.hist.cut(self.core.world, self.core.tick_count);
        }

        /// Puts the World back to what the log says it is at the cursor: the newest image at or before it, replayed to
        /// it. Undoes a change made to the World in history, and rebuilds the World before a tick that failed in replay.
        fn restoreCursor(self: *Loop) !?[]const u8 {
            const h = &self.hist;
            const target = h.cursor;
            const i = h.imageAtOrBeforePos(target) orelse return "no image at or before the cursor";
            const s = h.slot(i);
            try put(self, s);
            h.cursor = s.pos;
            h.cursor_tick = s.tick;
            h.in_history = true;
            const r = try replayRaw(self, .{ .pos = target }, false, false);
            return r.stopped;
        }

        /// In history the window metrics and foreground state the game missed, delivered (and logged) live.
        pub fn deliverHeld(self: *Loop) void {
            const h = &self.hist;
            std.debug.assert(!h.in_history);
            for ([_]*?host.app.Event{ &h.held_resize, &h.held_focus }) |held| if (held.*) |ev| {
                held.* = null;
                self.eventOnce(ev) catch |err| log(self, "history: a held {t} event failed in the game ({s})", .{ ev, @errorName(err) });
            };
        }

        /// In history: the latest window size and foreground state the game did not get.
        pub fn holdEvent(self: *Loop, ev: host.app.Event) void {
            switch (ev) {
                .resized => self.hist.held_resize = ev,
                .background, .foreground => self.hist.held_focus = ev,
                else => {},
            }
        }

        /// Drops the future after the cursor and goes live (Q5). Returns the tick it branched at.
        pub fn branch(self: *Loop) u64 {
            return branchCut(self).at;
        }

        /// `branch`, and whether it already cut the log: the game's `restored` hook ran (the World is live again, with
        /// what the hook changed), so the caller needs no cut of its own.
        pub fn branchCut(self: *Loop) struct { at: u64, cut: bool } {
            const at = branchRaw(self);
            return .{ .at = at, .cut = wentLive(self) };
        }

        /// The branch itself, without the going-live hook.
        fn branchRaw(self: *Loop) u64 {
            const h = &self.hist;
            const at = h.cursor_tick;
            const dropped = h.log.end - h.cursor;
            h.branch();
            log(self, "history: branched at tick {d}; the future after it is dropped ({d} log bytes)", .{ at, dropped });
            return at;
        }

        /// The World is live again after a stay in history (a branch, or a replay that reached the head): the game's
        /// `restored` hook runs, since the real fingers and window moved on meanwhile. What it changed is not in the
        /// log, so a cut follows, but only when it changed something: a Back and Live toggle must not push the
        /// window's images out. While a failure is held the World is half done, so the hook waits for the resume
        /// (`cut`). True when it cut.
        pub fn wentLive(self: *Loop) bool {
            if (self.app.failure != null) {
                self.hist.restored_pending = true;
                return false;
            }
            if (!runRestored(self)) return false;
            cutNow(self);
            return true;
        }

        /// Runs the hook; true when the World is not what it was.
        pub fn runRestored(self: *Loop) bool {
            const before = gk_world.snapshot.hash(self.core.world);
            if (!self.notifyRestored()) return false;
            return gk_world.snapshot.hash(self.core.world) != before;
        }

        /// Each frame and tick: a pending pause, and Play (or `gk-ctl resume`) in history branches.
        pub fn sync(self: *Loop) void {
            const h = &self.hist;
            if (!h.on) return;
            if (!h.in_history) deliverHeld(self);
            const time = timeOf(self) orelse return;
            if (h.pause_pending) {
                h.pause_pending = false;
                time.setPaused(true);
            }
            h.no_cut = false;
            if (h.in_history and !time.paused) _ = branch(self);
        }

        /// The Loop's tick while in history: one tick from the log; past the head, a live tick.
        pub fn stepTick(self: *Loop) !void {
            const target = self.core.tick_count + 1;
            _ = try replay(self, .{ .tick = target }, false, false);
            if (!self.hist.in_history and self.core.tick_count < target and self.app.failure == null) try self.tickOnce();
        }

        // Replay.

        /// Replays a logged World edit; false when it does not apply (the World is not what it was when it was made).
        fn applyEdit(self: *Loop, payload: []const u8) bool {
            const e = history.decodeEdit(payload) orelse return false;
            var d: gk_world.path.Diag = .{};
            var out_buf: [512]u8 = undefined;
            var out: Writer = .fixed(&out_buf);
            var fba: std.heap.FixedBufferAllocator = .init(self.hist.edit_mem);
            const world = self.core.world;
            const r = switch (e.op) {
                .set => gk_world.path.set(world, e.path, e.value, &d),
                .spawn => gk_world.path.spawn(world, e.path, e.value, fba.allocator(), &out, &d),
                .despawn => gk_world.path.despawn(world, e.path, &d),
                _ => return false,
            };
            r catch |err| {
                log(self, "history: the logged edit of {s} did not apply ({s}: {s})", .{ e.path, @errorName(err), d.text() });
                return false;
            };
            return true;
        }

        /// The first carried hash after `tick`: a replay starts comparing there.
        fn firstHashAfter(hashes: anytype, tick: u64) usize {
            var lo: usize = 0;
            var hi: usize = hashes.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (hashes[mid].tick <= tick) lo = mid + 1 else hi = mid;
            }
            return lo;
        }

        /// Runs the log from the cursor until `stop`. `check` compares the World with each image passed (same build)
        /// or each carried hash (changed code). Ends in history while records are left. A replay that starts in history
        /// and reaches the head makes the World live: the game's `restored` hook runs (`wentLive`). Every way to the
        /// head (`replay-to`, a step across it, a rewind to it) comes through here.
        pub fn replay(self: *Loop, stop: Stop, check: bool, stop_on_diverge: bool) !Result {
            const was_in_history = self.hist.in_history;
            const r = try replayRaw(self, stop, check, stop_on_diverge);
            if (was_in_history and !self.hist.in_history) _ = wentLive(self);
            return r;
        }

        /// `replay` without the going-live hook: verify, the undo of a World change in history and the rebuild before a
        /// failed tick put the World back to what it was, they do not make it live.
        fn replayRaw(self: *Loop, stop: Stop, check: bool, stop_on_diverge: bool) !Result {
            const h = &self.hist;
            var res: Result = .{};
            const t0 = now();
            const zone = host.profiler.zone("engine.replay");
            defer zone.end();
            h.replaying = true;
            const was_past = self.app.past;
            self.app.past = true;
            defer h.replaying = false;
            defer self.app.past = was_past;
            const muted = mute(self);
            defer unmute(&muted);
            host.haptics.setReplay(true);
            defer host.haptics.setReplay(false);
            var last_ok = self.core.tick_count;
            if (h.carried) |*c| c.next = firstHashAfter(c.hashes, self.core.tick_count);
            while (h.cursor < h.log.end) {
                switch (stop) {
                    .tick => |t| if (self.core.tick_count >= t) break,
                    .pos => |p| if (h.cursor >= p) break,
                }
                const rec = h.log.at(h.cursor, &h.scratch) orelse {
                    res.stopped = "a damaged log record";
                    break;
                };
                switch (rec.kind) {
                    .tick => {
                        const before = self.core.tick_count;
                        try self.tickOnce();
                        if (self.core.tick_count == before) {
                            res.stopped = "a tick hook failed; the failure is held";
                            break;
                        }
                        res.replayed += 1;
                    },
                    .frame => {
                        const f = history.decodeFrame(rec.payload) orelse {
                            res.stopped = "a damaged frame record";
                            break;
                        };
                        var ctx = self.core.context();
                        ctx.alpha = f.alpha;
                        ctx.frame_dt = f.dt;
                        try self.frameHooks(&ctx);
                    },
                    .event => {
                        const ev = history.decodeEvent(rec.payload, &h.events) orelse {
                            res.stopped = "a damaged event record";
                            break;
                        };
                        try self.deliver(ev);
                    },
                    .edit => if (!applyEdit(self, rec.payload)) {
                        res.stopped = "a logged edit did not apply";
                        break;
                    },
                    .cut => {
                        const i = h.imageAt(rec.next) orelse {
                            res.stopped = "a cut (a snapshot load, or resume after a held failure) whose image is not here";
                            break;
                        };
                        try put(self, h.slot(i));
                    },
                    _ => {
                        res.stopped = "an unknown log record";
                        break;
                    },
                }
                h.cursor = rec.next;
                h.cursor_tick = self.core.tick_count;
                if (self.app.failure != null) {
                    res.stopped = "a hook failed; the failure is held";
                    break;
                }
                if (rec.kind != .tick) continue;
                // Past the newest image (a replay after a restart runs the carried log): images as the live run takes
                // them, into slots that already exist, so the next rewind starts near its target.
                var took = false;
                if (h.newest()) |n| if (h.cursor > n.pos and self.core.tick_count >= n.tick + h.interval) {
                    h.seed = self.core.seed;
                    h.take(self.core.world, self.core.tick_count, h.cursor, false);
                    took = true;
                };
                if (!check) continue;
                if (h.carried) |*c| {
                    if (c.skip != null or c.diverged) continue;
                    const tick = self.core.tick_count;
                    while (c.next < c.hashes.len and c.hashes[c.next].tick < tick) c.next += 1;
                    if (c.next == c.hashes.len or c.hashes[c.next].tick != tick) continue;
                    const want = c.hashes[c.next].hash;
                    c.next += 1;
                    res.checked += 1;
                    if (gk_world.snapshot.hash(self.core.world) == want) {
                        last_ok = tick;
                        continue;
                    }
                    // Changed code: the first difference is reported, later ones follow from it.
                    c.diverged = true;
                    h.div = .{ .from = last_ok, .to = tick, .carried = true };
                    res.diverged = true;
                    log(self, "history: the new code changes the run between tick {d} and {d}", .{ last_ok, tick });
                    if (stop_on_diverge) break;
                } else if (if (took) null else h.imageAt(h.cursor)) |i| {
                    // (An image this pass just took is the World now: nothing to compare.)
                    const s = h.slot(i);
                    if (s.cut) continue;
                    res.checked += 1;
                    if (gk_world.snapshot.hash(self.core.world) == h.imageHash(i)) {
                        last_ok = s.tick;
                        continue;
                    }
                    // Same build: replay must be exact, so a difference stops it. The recorded image is put back.
                    h.div = .{ .from = last_ok, .to = s.tick };
                    h.div.n = gk_world.diff(s.world, self.core.world, &.{}, &h.div.paths).len;
                    try put(self, s);
                    res.diverged = true;
                    logDivergence(self, "replay is not deterministic");
                    break;
                }
            }
            h.in_history = h.cursor < h.log.end;
            res.ns = now() - t0;
            return res;
        }

        fn logDivergence(self: *Loop, comptime what: []const u8) void {
            const d = &self.hist.div;
            var buf: [256]u8 = undefined;
            var w: Writer = .fixed(&buf);
            for (d.list()[0..@min(d.n, 4)]) |*p| w.print(" {s} {s} vs {s};", .{ p.path.slice(), p.a.slice(), p.b.slice() }) catch break;
            log(self, "history: " ++ what ++ " between tick {d} and {d}:{s}", .{ d.from, d.to, w.buffered() });
        }

        /// `rewind T`: the newest image at or before T into the live World, then the log to T. Paused in history.
        pub fn rewind(self: *Loop, tick: u64) Error!Rewound {
            const h = &self.hist;
            if (!h.on) return error.NoHistory;
            if (tick < h.from() or tick > h.head_tick) return error.OutOfWindow;
            const t0 = now();
            const i = h.imageAtOrBefore(tick) orelse return error.OutOfWindow;
            const s = h.slot(i);
            const image_tick = s.tick;
            try put(self, s);
            // The failure lies in the future the rewind leaves.
            if (self.app.failure != null) self.app.resumeRun();
            stopAudio(self);
            // A new pass over the carried log reports its first difference again.
            if (h.carried) |*c| c.diverged = false;
            h.cursor = s.pos;
            h.cursor_tick = s.tick;
            h.in_history = true;
            const r = replay(self, .{ .tick = tick }, false, false) catch |err| {
                log(self, "history: replay failed ({s})", .{@errorName(err)});
                return error.Held;
            };
            pause(self);
            return .{ .tick = self.core.tick_count, .image_tick = image_tick, .replayed = r.replayed, .ns = now() - t0 };
        }

        /// `replay-to T|head` (null: the head). In the same build without `check` it jumps to the newest image first.
        pub fn replayTo(self: *Loop, target: ?u64, check: bool, stop_on_diverge: bool) Error!Result {
            const h = &self.hist;
            if (!h.on) return error.NoHistory;
            if (target) |t| if (t > h.head_tick or t < h.cursor_tick) return error.OutOfWindow;
            if (self.app.failure != null) return error.Held;
            const t0 = now();
            if (!check and h.carried == null) {
                const at = if (target) |t| h.imageAtOrBefore(t) else if (h.count != 0) h.count - 1 else null;
                if (at) |i| if (h.slot(i).pos > h.cursor) {
                    const s = h.slot(i);
                    try put(self, s);
                    h.cursor = s.pos;
                    h.cursor_tick = s.tick;
                };
            }
            var r = replay(self, if (target) |t| .{ .tick = t } else .{ .pos = h.log.end }, check, stop_on_diverge) catch |err| {
                log(self, "history: replay failed ({s})", .{@errorName(err)});
                return error.Held;
            };
            pause(self);
            r.ns = now() - t0;
            return r;
        }

        /// The toolbar's Back: one tick, or (Shift) to the image before the cursor.
        pub fn back(self: *Loop, image: bool) void {
            const h = &self.hist;
            if (!h.on or h.cursor_tick == 0) return;
            const target = if (image) blk: {
                const i = h.imageAtOrBefore(h.cursor_tick - 1) orelse return;
                break :blk h.slot(i).tick;
            } else h.cursor_tick - 1;
            if (target < h.from()) return;
            _ = rewind(self, target) catch |err| log(self, "history: back failed ({s})", .{@errorName(err)});
        }

        /// The toolbar's Live: replay to the head, paused. Play then runs live without a branch.
        pub fn live(self: *Loop) void {
            if (!self.hist.on) return;
            _ = replayTo(self, null, false, false) catch |err| log(self, "history: live failed ({s})", .{@errorName(err)});
        }

        pub fn status(self: *Loop, buf: []u8) []const u8 {
            const h = &self.hist;
            if (!h.on) return "";
            return std.fmt.bufPrint(buf, "hist {d} s | {d} / {d}{s}", .{ (h.head_tick -| h.from()) / @max(1, h.hz), h.cursor_tick, h.head_tick, if (h.in_history) " | IN HISTORY" else "" }) catch "";
        }

        /// `history verify`: replays each image interval in [from, to] and compares the World with the next image.
        /// The live World, tick and cursor are put back after.
        pub fn verify(self: *Loop, from: u64, to: u64) Error!Verified {
            const h = &self.hist;
            if (!h.on) return error.NoHistory;
            if (self.app.failure != null) return error.Held;
            const gpa = self.app.gpa;
            const saved = try gpa.create(World);
            defer gpa.destroy(saved);
            saved.* = .{};
            defer gk_world.memory.releaseRuntime(gpa, saved);
            try gk_world.memory.copy(gpa, saved, self.core.world);
            const tick = self.core.tick_count;
            const seed = self.core.seed;
            const cursor = h.cursor;
            const cursor_tick = h.cursor_tick;
            const in_history = h.in_history;
            // On any way out the live World, clock and cursor are put back.
            defer {
                if (self.app.failure != null) self.app.resumeRun();
                gk_world.memory.copyWhole(gpa, self.core.world, saved) catch
                    log(self, "history verify: no memory to put the World back; it is the World at tick {d}", .{self.core.tick_count});
                setClock(self, tick, seed);
                h.cursor = cursor;
                h.cursor_tick = cursor_tick;
                h.in_history = in_history;
                pause(self);
            }
            var out: Verified = .{};
            var i: usize = 0;
            while (i + 1 < h.count) : (i += 1) {
                const a = h.slot(i);
                const b = h.slot(i + 1);
                if (a.tick < from or b.tick > to or b.cut) continue;
                try put(self, a);
                h.cursor = a.pos;
                h.cursor_tick = a.tick;
                const r = replayRaw(self, .{ .pos = b.pos }, false, false) catch |err| {
                    out.stopped = @errorName(err);
                    break;
                };
                if (r.stopped) |why| {
                    out.stopped = why;
                    break;
                }
                out.checked += 1;
                if (gk_world.snapshot.hash(self.core.world) != h.imageHash(i + 1)) {
                    out.mismatch = true;
                    h.div = .{ .from = a.tick, .to = b.tick };
                    h.div.n = gk_world.diff(b.world, self.core.world, &.{}, &h.div.paths).len;
                    logDivergence(self, "history verify: not deterministic");
                    break;
                }
            }
            return out;
        }

        /// `history diff T`: the paths that differ between the image at T and the World now.
        pub fn diffAt(self: *Loop, tick: u64) error{ NoHistory, NotFound }![]const gk_world.Difference {
            const h = &self.hist;
            if (!h.on) return error.NoHistory;
            const i = h.imageAtOrBefore(tick) orelse return error.NotFound;
            const s = h.slot(i);
            if (s.tick != tick) return error.NotFound;
            h.div = .{ .from = tick, .to = self.core.tick_count };
            h.div.n = gk_world.diff(s.world, self.core.world, &.{}, &h.div.paths).len;
            return h.div.list();
        }

        /// The log bytes in `[a, b)` appended to `w`.
        fn writeLog(h: anytype, w: *Writer, a: u64, b: u64) !void {
            var buf: [4096]u8 = undefined;
            var pos = a;
            while (pos < b) {
                const n: usize = @intCast(@min(buf.len, b - pos));
                h.log.read(pos, buf[0..n]);
                try w.writeAll(buf[0..n]);
                pos += n;
            }
        }

        fn header(h: anytype, from: u64, cursor_offset: u64, in_history: bool) history.Header {
            return .{ .hz = h.hz, .interval = h.interval, .from = from, .head = h.head_tick, .cursor_tick = h.cursor_tick, .cursor_offset = cursor_offset, .in_history = in_history };
        }

        /// The `gk.history` entry a live restart carries (decision 6): the log from the cursor to the head, the head
        /// tick, the cut images after the cursor (replay restores them at their cut records), and the hash of each other
        /// image after the cursor. Null when there is no future to carry.
        pub fn restartState(self: *Loop, gpa: std.mem.Allocator) !?[]u8 {
            const h = &self.hist;
            if (!h.on or !h.in_history) return null;
            var out: Writer.Allocating = .init(gpa);
            errdefer out.deinit();
            const w = &out.writer;
            var hdr = header(h, h.cursor_tick, 0, true);
            hdr.restart = true;
            try history.writeHeader(w, hdr);
            var cuts: u32 = 0;
            for (0..h.count) |i| {
                const s = h.slot(i);
                if (s.pos > h.cursor and s.cut) cuts += 1;
            }
            try w.writeInt(u32, cuts, .little);
            for (0..h.count) |i| {
                const s = h.slot(i);
                if (s.pos <= h.cursor or !s.cut) continue;
                const image = try gk_world.snapshot.writeAlloc(gpa, s.world, .{ .gabkit_build = self.core.gabkit_build, .game_build = self.core.game_build });
                defer gpa.free(image);
                try history.writeImageRow(w, s.tick, s.pos - h.cursor, true, self.core.game_build, s.seed, image);
            }
            var n: u32 = 0;
            for (0..h.count) |i| {
                const s = h.slot(i);
                if (s.pos > h.cursor and !s.cut) n += 1;
            }
            try w.writeInt(u32, n, .little);
            for (0..h.count) |i| {
                const s = h.slot(i);
                if (s.pos <= h.cursor or s.cut) continue;
                try w.writeInt(u64, s.tick, .little);
                // Images hashed already (by a replay check) are free; the rest cost one hash each.
                try w.writeInt(u64, h.imageHash(i), .little);
            }
            try w.writeInt(u32, @intCast(h.log.end - h.cursor), .little);
            try writeLog(h, w, h.cursor, h.log.end);
            return try out.toOwnedSlice();
        }

        pub const Rebuilt = union(enum) { off, rebuilt, stopped: []const u8 };

        /// A tick failure is held at a restart: the World before that tick, which the restart image holds.
        ///   - In history (the tick failed in a replay, before the cursor passed its record): the World at the cursor,
        ///     rebuilt from the log. The run stays in history and the restart carries the log from the cursor, the
        ///     failed tick included, so the fixed build replays it.
        ///   - Live (the failed tick wrote no record): the newest image replayed to the log's end; the next build runs
        ///     live.
        pub fn rebuildBeforeFailure(self: *Loop) Rebuilt {
            const h = &self.hist;
            if (!h.on or h.count == 0) return .off;
            self.app.resumeRun();
            if (h.in_history) {
                const why = restoreCursor(self) catch |err| return .{ .stopped = @errorName(err) };
                if (self.app.failure != null) self.app.resumeRun();
                return if (why) |w| .{ .stopped = w } else .rebuilt;
            }
            const s = h.newest().?;
            put(self, s) catch return .{ .stopped = "no memory to copy the newest image" };
            h.cursor = s.pos;
            h.cursor_tick = s.tick;
            h.in_history = true;
            const r = replayRaw(self, .{ .pos = h.log.end }, false, false) catch |err| return .{ .stopped = @errorName(err) };
            if (h.in_history) h.branch();
            if (self.app.failure != null) self.app.resumeRun();
            return if (r.stopped) |why| .{ .stopped = why } else .rebuilt;
        }

        /// The repro file (decision 4): the oldest image as the World, and every image and the whole log in
        /// `gk.history`, opened by `--gk-restore` paused in history at the oldest image.
        pub fn reproAlloc(self: *Loop, gpa: std.mem.Allocator) ![]u8 {
            const h = &self.hist;
            if (!h.on or h.count == 0) return error.NoHistory;
            var out: Writer.Allocating = .init(gpa);
            defer out.deinit();
            const w = &out.writer;
            const oldest = h.slot(0);
            var hdr = header(h, oldest.tick, 0, true);
            hdr.cursor_tick = oldest.tick;
            try history.writeHeader(w, hdr);
            try w.writeInt(u32, @intCast(h.count), .little);
            for (0..h.count) |i| {
                const s = h.slot(i);
                const image = try gk_world.snapshot.writeAlloc(gpa, s.world, .{ .gabkit_build = self.core.gabkit_build, .game_build = self.core.game_build });
                defer gpa.free(image);
                try history.writeImageRow(w, s.tick, s.pos - h.log.start, s.cut, self.core.game_build, s.seed, image);
            }
            try w.writeInt(u32, 0, .little);
            try w.writeInt(u32, @intCast(h.log.end - h.log.start), .little);
            try writeLog(h, w, h.log.start, h.log.end);
            var view = self.core;
            view.world = oldest.world;
            view.tick_count = oldest.tick;
            view.seed = oldest.seed;
            const states = [_]gk_world.snapshot.State{.{ .name = history.state_name, .bytes = out.written() }};
            return view.writeSnapshotAllocWith(gpa, &states);
        }

        fn reportEmpty(r: *const gk_world.RestoreReport) bool {
            var converted = r.converted.iterate();
            while (converted.next()) |p| if (p.len != 0) return false;
            return r.reset.count == 0 and r.added.count == 0 and r.dropped.count == 0 and r.renamed.count == 0;
        }

        /// Why `loadImage` refused a file. Nothing was changed for any of these.
        pub const LoadError = error{ NoHistory, NotAnImage, OtherLayout, BadHistory, LogTooLarge } || gk_world.snapshot.RestoreError || std.mem.Allocator.Error;

        /// Whether the first bytes of an image belong to this World: its layout signature and game build against the running
        /// game's (the dev tools' bookmark list asks before it offers a file).
        pub fn inspectPrefix(self: *const Loop, prefix: []const u8) bookmarks.Compat {
            const p = gk_world.snapshot.peek(prefix) catch |err| return if (err == error.Truncated) .unchecked else .unreadable;
            if (!std.mem.eql(u8, p.type_text, gk_world.registry.signature(World))) return .other_layout;
            return if (p.game_build == self.core.game_build) .ok else .other_build;
        }

        /// Opens a repro file (or any World image) in the running game, all or nothing: the World, tick and seed become the
        /// image's, and the history starts again from it, paused in history at the oldest image with the file's log ready to
        /// replay. A file written by another World layout is refused (`OtherLayout`), as is any file that does not decode;
        /// the checks run before the World is touched. A plain World image with no history entry restores as `snapshot load`
        /// does, a cut. The game's `restored` hook runs when the run goes live (Play), as after any rewind. Returns the tick.
        pub fn loadImage(self: *Loop, image: []const u8) LoadError!u64 {
            const h = &self.hist;
            if (!h.on) return error.NoHistory;
            const info = gk_world.snapshot.inspect(image) catch return error.NotAnImage;
            if (!std.mem.eql(u8, info.type_text, gk_world.registry.signature(World))) return error.OtherLayout;
            const carried = info.state(history.state_name);
            if (carried) |bytes| {
                const d = history.decode(bytes) orelse return error.BadHistory;
                if (history.invalid(&d) != null) return error.BadHistory;
                if (d.log.len > h.log.buf.len) return error.LogTooLarge;
                const app = info.state("gk.app") orelse return error.NotAnImage;
                if (app.len != 16 or std.mem.readInt(u64, app[0..8], .little) != d.header.cursor_tick) return error.BadHistory;
            }
            var report: gk_world.RestoreReport = .{};
            if (carried == null) {
                try self.restoreWith(image, &report, .{});
                stopAudio(self);
                return self.core.tick_count;
            }
            // The new history is built beside the old one, on a copy of the image's World: what can run out of memory happens
            // before anything the run holds is replaced, so a failure leaves the run as it was.
            const gpa = self.app.gpa;
            const scratch = try gpa.create(World);
            defer gpa.destroy(scratch);
            scratch.* = .{};
            defer gk_world.memory.releaseRuntime(gpa, scratch);
            try gk_world.memory.startLike(gpa, scratch, self.core.world);
            _ = try gk_world.snapshot.restoreWith(gpa, image, scratch, &report, .{});
            const app = info.state("gk.app").?;
            // On the heap: a History is far too big for a small thread stack (Android's is 1 MiB).
            const next = try gpa.create(@TypeOf(h.*));
            defer gpa.destroy(next);
            next.* = .{};
            const max_bytes = history.History(World).slotBytes(scratch) * h.slots.len;
            try next.start(gpa, scratch, std.mem.readInt(u64, app[0..8], .little), std.mem.readInt(u64, app[8..16], .little), self.core.hz, h.seconds, max_bytes, h.log.buf.len);
            errdefer next.deinit();
            try self.core.restoreWith(image, &report, .{});
            setClock(self, self.core.tick_count, self.core.seed);
            if (self.app.failure != null) self.app.resumeRun();
            stopAudio(self);
            h.deinit();
            // The new history's storage now belongs to `h`; a byte copy moves it without a second copy on the stack.
            @memcpy(std.mem.asBytes(h), std.mem.asBytes(next));
            next.* = .{};
            load(self, image, &report);
            return self.core.tick_count;
        }

        /// Opens a bookmark file in place (`loadImage`), then replays it to the log position `offset` (a bookmark's sidecar or a
        /// mark's manifest records it; the head when null). The position is the one `hookSave` returned, which a tick number is
        /// not: a tick is a record followed by its frame, event and edit records, and the moment is after some of them. Saved in
        /// history the game comes back in history, paused at the cursor (Play branches). Saved live, or with no position, the replay
        /// reaches the head: the run is live, the game's `restored` hook has run, and the game is paused. A file that is refused
        /// (`loadImage`'s errors) changes nothing. Once it loaded, nothing is an error: a replay that stops early (a tick hook of
        /// a changed game fails, a record is damaged) leaves the game at the file's World as far as it got, and the reason is
        /// `Opened.warning`.
        pub fn loadFile(self: *Loop, file: []const u8, offset: ?u64) anyerror!bookmarks.Opened {
            const gpa = self.app.gpa;
            const io = std.Io.Threaded.global_single_threaded.io();
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file, gpa, .limited(1 << 30));
            defer gpa.free(bytes);
            _ = try loadImage(self, bytes);
            const h = &self.hist;
            // A plain World image, or a history that did not carry, is already where the file says.
            if (!h.in_history) return .{ .tick = self.core.tick_count };
            const at = @min(offset orelse h.log.end, h.log.end);
            var warning: ?[]const u8 = null;
            if (h.imageAtOrBeforePos(at)) |i| {
                const s = h.slot(i);
                if (put(self, s)) {
                    h.cursor = s.pos;
                    h.cursor_tick = s.tick;
                    if (replay(self, .{ .pos = at }, false, false)) |r| warning = r.stopped else |err| warning = @errorName(err);
                } else |err| warning = @errorName(err);
            } else warning = "no image at or before the saved position";
            pause(self);
            if (warning) |why| log(self, "history: the bookmark loaded, but the replay to its saved moment stopped at tick {d}: {s}", .{ self.core.tick_count, why });
            return .{ .tick = self.core.tick_count, .warning = warning };
        }

        /// Takes the `gk.history` entry of the image the run was restored from (a live restart or a repro file), with
        /// the restore's report. The history was started on the restored World.
        pub fn load(self: *Loop, image: []const u8, report: *const gk_world.RestoreReport) void {
            const h = &self.hist;
            if (!h.on) return;
            const info = gk_world.snapshot.inspect(image) catch return;
            const bytes = info.state(history.state_name) orelse return;
            const d = history.decode(bytes) orelse return log(self, "history: the carried history is damaged; starting a new one", .{});
            if (history.invalid(&d)) |why| return log(self, "history: the carried history is damaged ({s}); starting a new one", .{why});
            if (d.log.len > h.log.buf.len) return log(self, "history: the carried log ({d} bytes) does not fit the log ring; starting a new one", .{d.log.len});
            if (d.header.cursor_tick != self.core.tick_count) return log(self, "history: the carried history is not at the restored tick; starting a new one", .{});
            std.debug.assert(h.count == 1 and h.log.end == 0);
            @memcpy(h.log.buf[0..d.log.len], d.log);
            h.log.start = 0;
            h.log.end = d.log.len;
            h.cursor = d.header.cursor_offset;
            h.slot(0).pos = h.cursor;
            h.cursor_tick = d.header.cursor_tick;
            h.head_tick = d.header.head;
            // A repro's images, in log order; the one at the cursor is the restored World already.
            var it: usize = 0;
            var rep: gk_world.RestoreReport = .{};
            var images: u32 = 0;
            while (d.image(&it)) |row| {
                if (row.offset == h.cursor) continue;
                if (h.count == h.slots.len) break;
                const s = &h.slots[(h.oldest + h.count) % h.slots.len];
                _ = gk_world.snapshot.restoreWith(h.gpa, row.bytes, s.world, &rep, .{ .on_field_error = .default }) catch continue;
                s.tick = row.tick;
                s.pos = row.offset;
                s.cut = row.cut;
                s.seed = row.seed;
                s.hash = null;
                h.count += 1;
                images += 1;
            }
            h.last_image_tick = h.newest().?.tick;
            // Changed code (a restart, or a repro from another build): the future is checked by hashes.
            if (d.header.restart or info.game_build != self.core.game_build) {
                const TickHash = history.History(World).TickHash;
                const hashes = h.gpa.alloc(TickHash, d.hash_count) catch blk: {
                    log(self, "history: no memory for the carried hashes; the carried log replays unchecked", .{});
                    break :blk @as([]TickHash, &.{});
                };
                for (hashes, 0..) |*th, i| {
                    const x = d.hash(i);
                    th.* = .{ .tick = x.tick, .hash = x.hash };
                }
                const skip: ?[]const u8 = if (!reportEmpty(report))
                    "a type changed in the restart; the hash check is skipped"
                else if (!d.header.restart)
                    "a repro from another build carries no hashes; the check is skipped"
                else
                    null;
                h.carried = .{ .from_build = info.game_build, .hashes = hashes, .skip = skip, .reset = report.reset.count, .added = report.added.count, .dropped = report.dropped.count };
            }
            h.in_history = d.header.in_history and h.cursor < h.log.end;
            if (h.in_history) h.pause_pending = true;
            const skipped: []const u8 = if (h.carried) |c| (c.skip orelse "") else "";
            log(self, "history: carried {d} log bytes to tick {d}, {d} images, {d} hashes{s}{s}; {s}", .{ d.log.len, h.head_tick, images, d.hash_count, if (skipped.len != 0) "; " else "", skipped, if (h.in_history) "paused in history at the cursor; replay-to head runs the old inputs" else "live" });
        }

        // The agent actions.

        const arg_bytes = 4096;

        const spec_history: Agent.Spec = .{
            .description = "The rewind history: its window (from, head), the cursor, whether the run is in history, the image ring and the log.",
            .args = &.{.{ .name = "hashes", .type = "bool", .doc = "Also the World hash of each image (computed on first need, then cached)." }},
            .example = "{}",
        };
        const spec_rewind: Agent.Spec = .{
            .description = "Rewind the World to a tick in the history window: the newest image at or before it, then the log replayed to it. Paused in history; resume branches.",
            .args = &.{.{ .name = "tick", .type = "i64", .required = true, .doc = "An absolute tick, or -N for N ticks before the cursor." }},
            .example = "{\"tick\":-60}",
        };
        const spec_replay: Agent.Spec = .{
            .description = "Replay the log from the cursor to a tick or to the head, paused. After a live restart this runs the old inputs on the new code.",
            .args = &.{
                .{ .name = "tick", .type = "json", .required = true, .doc = "A tick, or \"head\"." },
                .{ .name = "check", .type = "bool", .doc = "Compare the World at each image (same build) or carried hash (changed code). Default: on after a restart, off otherwise." },
                .{ .name = "stop_on_diverge", .type = "bool", .doc = "Changed code: stop at the first difference instead of warning and going on." },
            },
            .example = "{\"tick\":\"head\"}",
        };
        const spec_verify: Agent.Spec = .{
            .description = "Replay every image interval of the window and compare the World with the next image: a mismatch means the game is not deterministic.",
            .args = &.{
                .{ .name = "from", .type = "u64", .doc = "The first tick (default: the window's start)." },
                .{ .name = "to", .type = "u64", .doc = "The last tick (default: the head)." },
            },
            .example = "{}",
        };
        const spec_diff: Agent.Spec = .{
            .description = "The paths that differ between the World now and the image at a tick (at most 32).",
            .args = &.{.{ .name = "tick", .type = "u64", .required = true, .doc = "An image tick (gk-ctl history lists the window)." }},
            .example = "{\"tick\":120}",
        };
        const spec_save: Agent.Spec = .{
            .description = "Write the history as a repro file, OUT/world/NAME.gkimg: every image and the log. --gk-restore opens it paused at the oldest image.",
            .args = &.{.{ .name = "name", .type = "string", .required = true, .doc = "Letters, digits, - _ and ." }},
            .example = "{\"name\":\"boss-desync\"}",
        };

        pub fn register(self: *Loop, a: *Agent) !void {
            if (!a.on and !a.listening()) return;
            try a.registerAction("engine.history", self, spec_history, actHistory);
            try a.registerAction("engine.rewind", self, spec_rewind, actRewind);
            try a.registerAction("engine.replay", self, spec_replay, actReplay);
            try a.registerAction("engine.history.verify", self, spec_verify, actVerify);
            try a.registerAction("engine.history.diff", self, spec_diff, actDiff);
            try a.registerAction("engine.history.save", self, spec_save, actSave);
        }

        /// The agent hook, the toolbar and the console commands, once history is on.
        pub fn attach(self: *Loop, hc: *host.app.Context) !void {
            hc.agent.history = .{ .userdata = self, .in_history = hookInHistory, .branch = hookBranch };
            self.app.history_query = .{ .userdata = self, .write = writeQuery };
            try attachDevtools(self);
        }

        /// Gives the dev tools their view of the history: the Back and Live buttons, the status line, the cut after a game
        /// command and the `rewind` and `replay` console commands. `attach` calls it; a headless test calls it to run a
        /// game command with history on.
        pub fn attachDevtools(self: *Loop) !void {
            if (comptime host.devtools.enabled) if (self.app.get(@import("defaults.zig").devtools)) |state| if (state.initialised) {
                const dev = &state.dev;
                const world: [*]const u8 = @ptrCast(self.core.world);
                dev.history = .{ .userdata = self, .back = hookBack, .live = hookLive, .status = hookStatus, .before = hookBefore, .written = hookWritten, .world = world[0..@sizeOf(World)], .in_history = hookHeld, .save = hookSave, .inspect = hookInspect, .load = hookLoad };
                try dev.commands.add(.{ .name = "rewind", .doc = "Rewind to tick T (or -N ticks), paused in history; Play branches", .example = "rewind -60", .args = &.{.{ .name = "tick", .type = "i64" }}, .context = self, .invoke = cmdRewind });
                try dev.commands.add(.{ .name = "replay", .doc = "Replay the history to tick T, or to the head with no argument", .example = "replay", .args = &.{.{ .name = "tick", .type = "u64" }}, .context = self, .invoke = cmdReplay });
            };
        }

        fn writeQuery(userdata: *anyopaque, w: *Writer) anyerror!void {
            const h = &loopOf(userdata).hist;
            try w.print("{{\"on\":{},\"from\":{d},\"head\":{d},\"cursor\":{d},\"in_history\":{}}}", .{ h.on, h.from(), h.head_tick, h.cursor_tick, h.in_history });
        }

        fn loopOf(userdata: ?*anyopaque) *Loop {
            return @ptrCast(@alignCast(userdata));
        }

        fn hookInHistory(userdata: ?*anyopaque) bool {
            return loopOf(userdata).hist.in_history;
        }

        fn hookBranch(userdata: ?*anyopaque) u64 {
            return branch(loopOf(userdata));
        }

        fn hookBack(userdata: *anyopaque, image: bool) void {
            back(loopOf(userdata), image);
        }

        fn hookLive(userdata: *anyopaque) void {
            live(loopOf(userdata));
        }

        fn hookStatus(userdata: *anyopaque, buf: []u8) []const u8 {
            return status(loopOf(userdata), buf);
        }

        /// Before a dev-tools game command: the World's hash, so a command that wrote nothing is not a cut.
        pub fn hookBefore(userdata: *anyopaque) void {
            const self = loopOf(userdata);
            self.hist.no_cut = false;
            self.hist.dev_hash = gk_world.snapshot.hash(self.core.world);
        }

        /// A play-test mark's state: the history as a repro file at `file`, like `history save`. Returns the tick the game is at: the
        /// cursor, which is the head while live.
        fn hookSave(userdata: *anyopaque, file: []const u8) anyerror!bookmarks.Saved {
            const self = loopOf(userdata);
            const gpa = self.app.gpa;
            const bytes = try reproAlloc(self, gpa);
            defer gpa.free(bytes);
            const io = std.Io.Threaded.global_single_threaded.io();
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = bytes });
            return .{ .tick = self.hist.cursor_tick, .offset = self.hist.cursor - self.hist.log.start };
        }

        fn hookInspect(userdata: *anyopaque, prefix: []const u8) bookmarks.Compat {
            return inspectPrefix(loopOf(userdata), prefix);
        }

        /// A bookmark's jump (`loadFile`).
        fn hookLoad(userdata: *anyopaque, file: []const u8, offset: ?u64) anyerror!bookmarks.Opened {
            return loadFile(loopOf(userdata), file, offset);
        }

        fn hookHeld(userdata: *anyopaque) bool {
            return loopOf(userdata).hist.in_history;
        }

        /// The dev tools may have written the World outside the log: after a game command (`compare`: only when its hash
        /// changed since `hookBefore`), or a tunable that points into the World. Live, that is a cut. In history it is
        /// undone, never a branch: the World is put back to the cursor's and the future is kept (loading the overrides
        /// file after a restart must not drop the carried log). A logged edit or a history command is neither.
        pub fn hookWritten(userdata: *anyopaque, compare: bool) void {
            const self = loopOf(userdata);
            const h = &self.hist;
            const before = h.dev_hash;
            h.dev_hash = null;
            if (h.no_cut) {
                h.no_cut = false;
                return;
            }
            if (!h.on or h.replaying) return;
            if (compare) if (before) |b| if (gk_world.snapshot.hash(self.core.world) == b) return;
            if (!h.in_history) return cut(self);
            const stopped = restoreCursor(self) catch |err| return log(self, "history: the dev tools changed the World in history and putting it back failed ({s})", .{@errorName(err)});
            if (stopped) |why| return log(self, "history: the dev tools changed the World in history; putting it back stopped ({s})", .{why});
            log(self, "history: in history the World is the past; the dev tools' change to it was undone. Play (or gk-ctl resume) branches, then change it", .{});
        }

        fn relative(self: *Loop, t: i64) ?u64 {
            if (t >= 0) return @intCast(t);
            const back_by: u64 = @abs(t);
            return if (back_by > self.hist.cursor_tick) null else self.hist.cursor_tick - back_by;
        }

        fn cmdRewind(userdata: ?*anyopaque, args: []const u8) anyerror!void {
            const self = loopOf(userdata);
            self.hist.no_cut = true;
            const t = try std.fmt.parseInt(i64, std.mem.trim(u8, args, " \t"), 10);
            const r = try rewind(self, relative(self, t) orelse return error.OutOfWindow);
            log(self, "history: at tick {d} (image {d}, {d} ticks replayed, {d:.1} ms)", .{ r.tick, r.image_tick, r.replayed, ms(r.ns) });
        }

        fn cmdReplay(userdata: ?*anyopaque, args: []const u8) anyerror!void {
            const self = loopOf(userdata);
            self.hist.no_cut = true;
            const text = std.mem.trim(u8, args, " \t");
            const target: ?u64 = if (text.len == 0 or std.mem.eql(u8, text, "head")) null else try std.fmt.parseInt(u64, text, 10);
            const r = try replayTo(self, target, self.hist.carried != null, false);
            log(self, "history: at tick {d} ({d} ticks replayed, {d} checked{s}, {d:.1} ms)", .{ self.core.tick_count, r.replayed, r.checked, if (r.diverged) ", DIVERGED" else "", ms(r.ns) });
        }

        fn refuseError(w: *Writer, err: anyerror) anyerror!void {
            return switch (err) {
                error.NoHistory => world_agent.refuse(w, "wrong_state", "history is off", "History is on under zig build dev or --gk-listen; --gk-history SECONDS turns it on anywhere."),
                error.OutOfWindow => world_agent.refuse(w, "wrong_state", "the tick is outside the history window", "gk-ctl history shows from, cursor and head."),
                error.Held => world_agent.refuse(w, "wrong_state", "a hook failure is held", "gk-ctl rewind clears it; or fix and resume."),
                error.NotFound => world_agent.refuse(w, "not_found", "no image at that tick", "Images are one a second; gk-ctl history --hashes lists them."),
                else => world_agent.refuse(w, "rejected", @errorName(err), "See the game's log."),
            };
        }

        fn writeDivergence(self: *Loop, w: *Writer) !void {
            const d = &self.hist.div;
            try w.print("{{\"from\":{d},\"to\":{d},\"by\":\"{s}\",\"paths\":[", .{ d.from, d.to, if (d.carried) "hash" else "image" });
            for (d.list(), 0..) |*p, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{{\"path\":{f},\"old\":{f},\"new\":{f}}}", .{ Json{ .s = p.path.slice() }, Json{ .s = p.a.slice() }, Json{ .s = p.b.slice() } });
            }
            try w.writeAll("]}");
        }

        fn actHistory(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            const self = loopOf(userdata);
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try world_agent.parseArgs(struct { hashes: bool = false }, &scratch, args, w)) orelse return;
            const h = &self.hist;
            if (!h.on) return refuseError(w, error.NoHistory);
            try w.print("{{\"ok\":true,\"from\":{d},\"head\":{d},\"cursor\":{d},\"in_history\":{},\"interval\":{d},\"images\":{d},\"bytes\":{d},\"log_bytes\":{d},\"dropped\":{d},\"cuts\":{d}", .{ h.from(), h.head_tick, h.cursor_tick, h.in_history, h.interval, h.count, h.imageBytes(), h.log.used(), h.dropped, h.cuts });
            if (h.carried) |c| try w.print(",\"carried\":{{\"from_build\":{d},\"hashes\":{d},\"check\":{},\"diverged\":{},\"reset\":{d},\"added\":{d},\"dropped\":{d}}}", .{ c.from_build, c.hashes.len, c.skip == null, c.diverged, c.reset, c.added, c.dropped });
            try w.writeAll(",\"image_ticks\":[");
            for (0..h.count) |i| {
                const s = h.slot(i);
                if (i != 0) try w.writeByte(',');
                if (req.hashes)
                    try w.print("{{\"tick\":{d},\"cut\":{},\"hash\":\"{x:0>16}\"}}", .{ s.tick, s.cut, h.imageHash(i) })
                else
                    try w.print("{d}", .{s.tick});
            }
            try w.writeAll("]}");
        }

        fn actRewind(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            const self = loopOf(userdata);
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try world_agent.parseArgs(struct { tick: ?i64 = null }, &scratch, args, w)) orelse return;
            const t = req.tick orelse return world_agent.refuse(w, "invalid_arg", "rewind needs a tick", "Send {\"tick\":-60} or an absolute tick.");
            const tick = relative(self, t) orelse return refuseError(w, error.OutOfWindow);
            const r = rewind(self, tick) catch |err| return refuseError(w, err);
            try w.print("{{\"ok\":true,\"tick\":{d},\"image_tick\":{d},\"replayed\":{d},\"ms\":{d:.3},\"in_history\":{}}}", .{ r.tick, r.image_tick, r.replayed, ms(r.ns), self.hist.in_history });
        }

        fn actReplay(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            const self = loopOf(userdata);
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try world_agent.parseArgs(struct { tick: ?std.json.Value = null, check: ?bool = null, stop_on_diverge: bool = false }, &scratch, args, w)) orelse return;
            const target: ?u64 = if (req.tick) |v| switch (v) {
                .integer => |i| if (i < 0) return world_agent.refuse(w, "invalid_arg", "tick must be a tick or \"head\"", "Send {\"tick\":\"head\"}.") else @intCast(i),
                .string => |s| if (std.mem.eql(u8, s, "head")) null else return world_agent.refuse(w, "invalid_arg", "tick must be a tick or \"head\"", "Send {\"tick\":\"head\"}."),
                else => return world_agent.refuse(w, "invalid_arg", "tick must be a tick or \"head\"", "Send {\"tick\":\"head\"}."),
            } else null;
            const check = req.check orelse (self.hist.carried != null);
            const r = replayTo(self, target, check, req.stop_on_diverge) catch |err| return refuseError(w, err);
            try w.print("{{\"ok\":true,\"tick\":{d},\"replayed\":{d},\"ms\":{d:.3},\"checked\":{d},\"in_history\":{}", .{ self.core.tick_count, r.replayed, ms(r.ns), r.checked, self.hist.in_history });
            if (self.hist.carried) |c| if (check) if (c.skip) |why| try w.print(",\"check_skipped\":{f}", .{Json{ .s = why }});
            if (r.stopped) |why| try w.print(",\"stopped\":{f}", .{Json{ .s = why }});
            try w.writeAll(",\"diverged\":");
            if (r.diverged) try writeDivergence(self, w) else try w.writeAll("null");
            try w.writeByte('}');
        }

        fn actVerify(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            const self = loopOf(userdata);
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try world_agent.parseArgs(struct { from: u64 = 0, to: u64 = std.math.maxInt(u64) }, &scratch, args, w)) orelse return;
            const r = verify(self, req.from, req.to) catch |err| return refuseError(w, err);
            // `ok` is the call's; the verdict is `deterministic` (an `"ok":false` reply needs an error code).
            try w.print("{{\"ok\":true,\"deterministic\":{},\"checked\":{d}", .{ !r.mismatch and r.stopped == null, r.checked });
            if (r.stopped) |why| try w.print(",\"stopped\":{f}", .{Json{ .s = why }});
            try w.writeAll(",\"mismatch\":");
            if (r.mismatch) try writeDivergence(self, w) else try w.writeAll("null");
            try w.writeByte('}');
        }

        fn actDiff(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            const self = loopOf(userdata);
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try world_agent.parseArgs(struct { tick: ?u64 = null }, &scratch, args, w)) orelse return;
            const tick = req.tick orelse return world_agent.refuse(w, "invalid_arg", "diff needs a tick", "Send {\"tick\":120}.");
            const paths = diffAt(self, tick) catch |err| return refuseError(w, err);
            try w.print("{{\"ok\":true,\"tick\":{d},\"now\":{d},\"paths\":[", .{ tick, self.core.tick_count });
            for (paths, 0..) |*p, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{{\"path\":{f},\"then\":{f},\"now\":{f}}}", .{ Json{ .s = p.path.slice() }, Json{ .s = p.a.slice() }, Json{ .s = p.b.slice() } });
            }
            try w.writeAll("]}");
        }

        fn actSave(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
            const self = loopOf(userdata);
            var scratch: [arg_bytes]u8 = undefined;
            const req = (try world_agent.parseArgs(struct { name: []const u8 = "" }, &scratch, args, w)) orelse return;
            if (!world_agent.validName(req.name)) return world_agent.refuse(w, "invalid_arg", "the name must be letters, digits, - _ and . (at most 96 bytes)", "Use a short name such as boss-desync.");
            if (!self.hist.on) return refuseError(w, error.NoHistory);
            const hc = self.app.host orelse return world_agent.refuse(w, "unsupported", "this run has no host context to name a directory", "Run the game under the host.");
            var path_buf: [640]u8 = undefined;
            const dir = std.fmt.bufPrint(&path_buf, "{s}/world", .{hc.agent.captureDir()}) catch return world_agent.refuse(w, "invalid_arg", "the path is too long", "Pass a shorter --gk-out.");
            var file_buf: [768]u8 = undefined;
            const file = std.fmt.bufPrint(&file_buf, "{s}/{s}.gkimg", .{ dir, req.name }) catch return world_agent.refuse(w, "invalid_arg", "the path is too long", "Use a shorter name.");
            const gpa = self.app.gpa;
            const bytes = reproAlloc(self, gpa) catch |err| return refuseError(w, err);
            defer gpa.free(bytes);
            const io = std.Io.Threaded.global_single_threaded.io();
            std.Io.Dir.cwd().createDirPath(io, dir) catch |err| return world_agent.refuse(w, "io_failed", @errorName(err), "Check that the capture directory is writable.");
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = bytes }) catch |err| return world_agent.refuse(w, "io_failed", @errorName(err), "Check that the capture directory is writable.");
            // A bookmark's position file belongs to the image it was saved with, not to this one.
            var side_buf: [800]u8 = undefined;
            if (std.fmt.bufPrint(&side_buf, "{s}/{s}" ++ bookmarks.sidecar_suffix, .{ dir, req.name })) |side| std.Io.Dir.cwd().deleteFile(io, side) catch {} else |_| {}
            const h = &self.hist;
            try w.print("{{\"ok\":true,\"path\":{f},\"bytes\":{d},\"images\":{d},\"from\":{d},\"head\":{d}}}", .{ Json{ .s = file }, bytes.len, h.count, h.from(), h.head_tick });
        }
    };
}
