//! gk_ui_fx: UI particle effects (docs/ui-stack.md, "UI particles"). A node with `.particles = .{ .effect = "coin_burst" }`
//! plays a `gk_particles` effect at its place in the paint order. This module owns the simulation; the cached command
//! list only says where in the paint order a node's particles go (`draw.Command.particles`), and the host draws the
//! instances `batches` returns for that node.
//!
//! One `gk_particles.System` per particle node, sized at `bind` from the effect's `max_particles` (and its
//! sub-emitters'), so a burst, a play or a step never allocates. Particles live in node-local space: canvas pixels from
//! the centre of the node's rectangle. The effect's `space` makes no difference (the node's frame already moves with the
//! node, its scroll offset and its ancestors' paint pose). Effects are the same `.zon` files gameplay uses.
//!
//! Fly-to-target (`fly`) is a separate fixed pool: sprites on a quadratic bezier from a source node to a target node,
//! each flight a pure function of its age, so the same seed gives the same paths whatever the step size. Arrivals are
//! queued as events (`takeArrivals`) for the game to tick a counter and punch it.
const std = @import("std");
const ui = @import("gk_ui");
const particles = @import("gk_particles");
const anim = @import("gk_anim");
const motion = @import("gk_motion");
const Rng = @import("gk_rng").Rng;

const Allocator = std.mem.Allocator;
const Tree = ui.tree.Tree;
const Id = ui.tree.Id;
const Paint = ui.emit.Paint;
const Effect = particles.Effect;
const deg_to_rad: f32 = std.math.pi / 180.0;

/// Built-in text effects on the `gk_ui.text_fx` hook: wave, shake, typewriter, rainbow.
pub const text = @import("text_defaults.zig");

pub const Instance = particles.Instance;
pub const Ease = motion.Ease;

/// A named effect. The registry borrows `effect`, which must outlive the `Fx`.
pub const Entry = struct { id: []const u8, effect: *const Effect };

pub const Options = struct {
    effects: []const Entry,
    /// For `texture.clip` names.
    sprites: ?anim.SpriteSet = null,
    /// Seeds the stream that picks the seed of every node without one.
    seed: u64 = 0,
    /// Simultaneous bursts one node can hold (and one more emitter for `play`).
    bursts_per_node: u32 = 8,
    /// Flights alive at once, over every node.
    max_flights: u32 = 256,
    /// `fly` calls with flights still in the air.
    max_requests: u32 = 32,
    /// Queued arrival events. Landed flights wait, undrawn, while it is full; none is lost.
    max_arrivals: u32 = 64,
    /// Emitters one node's `System` holds. Default: the main emitter, the burst slots, and (for an effect with
    /// sub-emitters) one per particle birth or death the effect's own cap allows, at most `emitter_cap`.
    max_emitters_per_node: ?u32 = null,
    /// Cap on one node's particle pool, whatever its effect and sub-emitters could hold. A node that would need more
    /// drops the overflow, counted in that node's `System` `stats.dropped`. Raise it for a node with a heavy effect.
    max_particles_per_node: u32 = 4096,
};

/// Upper bound of the computed emitter pool of one node (`Options.max_emitters_per_node` overrides it).
pub const emitter_cap: u32 = 1024;

/// Seconds of one tick. A node with `realtime` steps with `real`, otherwise with `game` (so a paused game, `game = 0`,
/// still animates the real-time nodes).
pub const Dt = struct { real: f32, game: f32 };

/// Instances of one node for this frame, in node-local pixels. A node can have two: its simulation, then its flights.
pub const Batch = struct { node: u32, instances: []const Instance };

pub const Arrival = struct {
    /// The node `fly` started from, and the one it flew to.
    source: Id,
    target: Id,
    tag: u32,
    /// Flights landed in this event: `FlyOptions.group`, or fewer for the last of a `fly`.
    count: u32,
    /// When the last of them landed, in seconds on the `Fx` clock (the sum of the `dt`s given to `step`, real or game
    /// by the source node's `realtime`): exact, independent of the step size. Subtract the clock at the `fly` call for
    /// the time in the air.
    time: f64,
};

pub const FlyOptions = struct {
    target: Id,
    count: u32,
    /// Seconds in the air, per flight.
    duration: f32 = 0.7,
    /// Seconds between the starts of consecutive flights.
    stagger: f32 = 0.04,
    /// Largest sideways pull, in canvas pixels, of the bezier's control point (random sign and size per flight).
    spread: f32 = 90,
    /// Start somewhere inside the source node's rectangle instead of at its centre.
    from_area: bool = false,
    /// Eases the position along the path.
    ease: Ease = .in_quad,
    /// The sprite's size multiplier at arrival (the effect's `over_lifetime.size` multiplies on top).
    end_scale: f32 = 1,
    /// Degrees per second of extra spin.
    spin: f32 = 0,
    /// Echoed in the `Arrival`.
    tag: u32 = 0,
    /// One `Arrival` per this many flights (1: one per flight).
    group: u32 = 1,
    /// Default: drawn from the node's stream.
    seed: ?u64 = null,
    /// The particle node whose batch draws the flights: they take its scissor, soft masks and paint pose. Default: the
    /// nearest ancestor of both source and target that is a particle node, else the source itself. A host node may
    /// be empty (an overlay with an `.effect` that never plays); a host that is hidden or gone draws nothing, but the
    /// flights still land and arrive on time.
    layer: ?Id = null,
};

pub const Error = error{ UnknownNode, NotParticleNode, Capacity, Layout };

pub const Stats = struct {
    flights_started: u64 = 0,
    flights_landed: u64 = 0,
    bursts: u64 = 0,
    /// Particle nodes whose effect id the registry lacks, at the last `bind`.
    unknown_effects: u32 = 0,
};

const NodeFx = struct {
    id: Id,
    index: u32,
    base: *const Effect,
    emit: ui.schema.ParticleEmit,
    autoplay: bool,
    realtime: bool,
    system: particles.System,
    /// `[0]` is what `play` runs; `[1 + k]` is burst slot `k`. All carry the node's emission shape.
    copies: []Effect,
    bursts: []particles.Burst,
    /// The emitter of each burst slot; a slot is free once its emitter and particles are gone.
    handles: []particles.Handle,
    main: particles.Handle = .none,
    visible: bool = false,
    /// Set by a `step` that found the node hidden or gone; bursts and plays are dropped meanwhile.
    hidden: bool = false,
    /// Paint map and rectangle centre of the last `step`: where flights hosted here are placed.
    map: Paint = .{},
    center: [2]f32 = .{ 0, 0 },
    fly_count: u32 = 0,
    fly_at: u32 = 0,
    rng: Rng,
    window: []Instance = &.{},
    live: u32 = 0,
    size: [2]f32 = .{ -1, -1 },
    /// Bookkeeping of `bind`: carried over from the previous list, and created by this call.
    keep: bool = false,
    fresh: bool = false,

    fn deinit(n: *NodeFx, gpa: Allocator) void {
        n.system.deinit();
        gpa.free(n.copies);
        gpa.free(n.bursts);
        gpa.free(n.handles);
        n.* = undefined;
    }
};

const Request = struct {
    alive: bool = false,
    source: Id = 0,
    target: Id = 0,
    /// Null once a registry swap dropped the effect: the flights then land undrawn.
    effect: ?*const Effect = null,
    /// The effect's index in the registry at `fly` time; `setEffects` follows it by name, so a registry edited in place
    /// keeps its flights.
    effect_ix: u32 = 0,
    /// The hosting particle node, and its index in `Fx.nodes` for the current frame.
    host: Id = 0,
    host_ix: ?u32 = null,
    /// The clock of the request's time domain when it was made.
    start: f64 = 0,
    opt: FlyOptions = undefined,
    realtime: bool = true,
    group: u32 = 1,
    count: u32 = 0,
    /// Flights landed and counted so far, and those counted toward the current group.
    done: u32 = 0,
    in_group: u32 = 0,
    seq: u32 = 0,
    /// Where the target was last seen, for a target that went away.
    last_target: [2]f32 = .{ 0, 0 },
};

const Flight = struct {
    request: u32,
    /// Negative while it waits for its stagger.
    age: f32,
    land_time: f32,
    start: [2]f32,
    /// Control point: along the start-to-target line, and across it, in canvas pixels.
    ctrl: [2]f32,
    seq: u32,
    landed: bool = false,
};

pub const Fx = struct {
    gpa: Allocator,
    o: Options,
    nodes: std.ArrayList(NodeFx) = .empty,
    arena: []Instance = &.{},
    batch_list: []Batch = &.{},
    batch_len: usize = 0,
    flights: []Flight,
    flight_len: usize = 0,
    requests: []Request,
    arrivals: []Arrival,
    arrival_head: usize = 0,
    arrival_len: usize = 0,
    /// Scratch of `stepFlights`: the flights landing in one step.
    landing: []u32,
    rng: Rng,
    stats: Stats = .{},
    /// Sum of the real and game `dt`s given to `step`: the time base of `Arrival.time`.
    clock_real: f64 = 0,
    clock_game: f64 = 0,
    request_seq: u32 = 0,
    /// The tree `bind` last saw; `step` and `fly` assert it is the one they are given.
    bound: ?*const Tree = null,
    /// A `bind` could not reserve its buffers: nothing steps or draws until a later one succeeds.
    inert: bool = false,

    pub fn init(gpa: Allocator, o: Options) Allocator.Error!Fx {
        const flights = try gpa.alloc(Flight, o.max_flights);
        errdefer gpa.free(flights);
        const requests = try gpa.alloc(Request, o.max_requests);
        errdefer gpa.free(requests);
        @memset(requests, .{});
        const arrivals = try gpa.alloc(Arrival, o.max_arrivals);
        errdefer gpa.free(arrivals);
        const landing = try gpa.alloc(u32, o.max_flights);
        return .{ .gpa = gpa, .o = o, .flights = flights, .requests = requests, .arrivals = arrivals, .landing = landing, .rng = Rng.init(o.seed) };
    }

    pub fn deinit(fx: *Fx) void {
        for (fx.nodes.items) |*n| n.deinit(fx.gpa);
        fx.nodes.deinit(fx.gpa);
        fx.gpa.free(fx.arena);
        fx.gpa.free(fx.batch_list);
        fx.gpa.free(fx.flights);
        fx.gpa.free(fx.requests);
        fx.gpa.free(fx.arrivals);
        fx.gpa.free(fx.landing);
        fx.* = undefined;
    }

    /// Finds the tree's particle nodes and reserves everything they need. Call it after the tree is built and again
    /// after `addItem` or `removeItem` changed which particle nodes exist: nodes already bound keep their state. A node
    /// whose effect the registry lacks is skipped and counted in `stats.unknown_effects`.
    pub fn bind(fx: *Fx, rt: *const Tree) Allocator.Error!void {
        var next: std.ArrayList(NodeFx) = .empty;
        errdefer {
            for (next.items) |*n| if (n.fresh) n.deinit(fx.gpa);
            next.deinit(fx.gpa);
        }
        for (fx.nodes.items) |*n| n.keep = false;
        fx.stats.unknown_effects = 0;
        for (rt.nodes, 0..) |n, i| {
            const spec = n.p.particles orelse continue;
            if (i >= rt.static_count and n.item_root == null) continue;
            const id = rt.publicId(@intCast(i));
            const base = fx.lookup(spec.effect) orelse {
                fx.stats.unknown_effects += 1;
                continue;
            };
            try next.ensureUnusedCapacity(fx.gpa, 1);
            if (fx.find(id)) |old| {
                if (old.base == base and old.emit == spec.emit and old.autoplay == spec.play and old.realtime == spec.realtime) {
                    old.keep = true;
                    old.index = @intCast(i);
                    next.appendAssumeCapacity(old.*);
                    continue;
                }
            }
            var made = try fx.makeNode(id, @intCast(i), base, spec);
            made.fresh = true;
            next.appendAssumeCapacity(made);
        }
        // Past the last failure point: what was not carried over (removed, or its spec changed) goes.
        for (fx.nodes.items) |*n| if (!n.keep) n.deinit(fx.gpa);
        fx.nodes.deinit(fx.gpa);
        fx.nodes = next;
        next = .empty; // committed: the errdefer above must not free it
        for (fx.nodes.items) |*n| n.fresh = false;
        fx.bound = rt;
        fx.batch_len = 0;
        fx.layoutArena() catch |err| {
            // The nodes are bound; only the shared buffers failed to grow. Nothing steps or draws until a later bind succeeds.
            for (fx.nodes.items) |*n| n.window = &.{};
            fx.inert = true;
            return err;
        };
        fx.inert = false;
    }

    /// Swaps the effect registry and rebinds. Flights in the air keep their path and land on time (they follow their
    /// effect by registry index and id, so a registry edited in place and passed again keeps them); ones whose effect id
    /// the new registry lacks fly undrawn. Call it in the same frame a `particles.Watcher.update` returned true, before
    /// `Watcher.collect` and before any other `Fx` call. Nodes whose effect changed restart with the new definition (their running
    /// particles vanish). When it returns, nothing refers to a definition of the old registry any more, so the caller may
    /// free it, as a `particles.Watcher` that just replaced its generation does; on an allocation failure the `Fx`
    /// is emptied (no nodes) for the same reason.
    pub fn setEffects(fx: *Fx, rt: *const Tree, effects: []const Entry) Allocator.Error!void {
        for (fx.requests) |*r| {
            if (!r.alive) continue;
            if (r.effect == null) continue;
            // By index into the registry as it was: still valid when the caller edited the same slice in place.
            const name = if (r.effect_ix < fx.o.effects.len) fx.o.effects[r.effect_ix].id else null;
            r.effect = if (name) |id| for (effects) |e| {
                if (std.mem.eql(u8, e.id, id)) break e.effect;
            } else null else null;
            if (r.effect) |e| r.effect_ix = for (effects, 0..) |x, k| {
                if (x.effect == e) break @intCast(k);
            } else 0;
        }
        fx.o.effects = effects;
        fx.bind(rt) catch |err| {
            for (fx.nodes.items) |*n| n.deinit(fx.gpa);
            fx.nodes.clearRetainingCapacity();
            fx.batch_len = 0;
            return err;
        };
    }

    fn lookup(fx: *const Fx, id: []const u8) ?*const Effect {
        for (fx.o.effects) |e| if (std.mem.eql(u8, e.id, id)) return e.effect;
        return null;
    }

    fn find(fx: *Fx, id: Id) ?*NodeFx {
        for (fx.nodes.items) |*n| if (n.id == id) return n;
        return null;
    }

    fn makeNode(fx: *Fx, id: Id, index: u32, base: *const Effect, spec: ui.schema.Particles) Allocator.Error!NodeFx {
        const subs = subCount(base, 0);
        const slots = @max(fx.o.bursts_per_node, 1);
        // Every particle birth or death of an effect with sub-emitters plays one more emitter, and each can hold its
        // own cap: the pools cover the effect's own cap times the sub-emitter entries (bounded), plus one burst's worth.
        const extra: u32 = if (subs == 0) 0 else @min(base.max_particles *| subs, emitter_cap);
        const emitters = fx.o.max_emitters_per_node orelse 1 + slots + extra;
        // The particle share follows the emitters actually reserved, and never exceeds the per-node cap.
        const sub_emitters = emitters -| (1 + slots);
        const want = budget(base, 0) +| base.max_particles +| sub_emitters *| maxSub(base, 0);
        const pool = @max(@min(want, fx.o.max_particles_per_node), 1);
        var system = try particles.System.init(fx.gpa, .{
            .max_particles = pool,
            .max_emitters = emitters,
            .seed = 0,
            .sprites = fx.o.sprites,
        });
        errdefer system.deinit();
        const copies = try fx.gpa.alloc(Effect, 1 + slots);
        errdefer fx.gpa.free(copies);
        const bursts = try fx.gpa.alloc(particles.Burst, slots);
        errdefer fx.gpa.free(bursts);
        const handles = try fx.gpa.alloc(particles.Handle, slots);
        errdefer fx.gpa.free(handles);
        @memset(handles, .none);
        copies[0] = shaped(base, spec.emit);
        for (bursts, 0..) |*b, k| {
            b.* = .{ .time = 0, .count = 1 };
            copies[1 + k] = copies[0];
            copies[1 + k].emission = .{ .rate = 0, .bursts = bursts[k..][0..1] };
            copies[1 + k].looping = false;
            copies[1 + k].start_delay = 0;
        }
        const seed: u64 = if (spec.seed != 0) spec.seed else fx.rng.next();
        return .{
            .id = id,
            .index = index,
            .base = base,
            .emit = spec.emit,
            .autoplay = spec.play,
            .realtime = spec.realtime,
            .system = system,
            .copies = copies,
            .bursts = bursts,
            .handles = handles,
            .rng = Rng.init(seed),
        };
    }

    fn shaped(base: *const Effect, emit: ui.schema.ParticleEmit) Effect {
        var e = base.*;
        switch (emit) {
            .effect => {},
            .area, .outline => e.shape = .{
                .kind = .rectangle,
                .size = .{ 0, 0 },
                .edge = emit == .outline,
                .angle = base.shape.angle,
                .spread = base.shape.spread,
                .random_direction = base.shape.random_direction,
            },
        }
        return e;
    }

    /// Particles an effect can hold: its own cap plus its sub-emitters' (each runs on its own budget share).
    fn budget(e: *const Effect, depth: u8) u32 {
        var total: u32 = e.max_particles;
        if (depth >= particles.max_sub_depth) return total;
        for (e.sub_emitters.on_birth) |*s| total +|= budget(&s.effect, depth + 1);
        for (e.sub_emitters.on_death) |*s| total +|= budget(&s.effect, depth + 1);
        return total;
    }

    /// The largest particle cap among an effect's sub-emitters, at any depth.
    fn maxSub(e: *const Effect, depth: u8) u32 {
        if (depth >= particles.max_sub_depth) return 0;
        var m: u32 = 0;
        for (e.sub_emitters.on_birth) |*s| m = @max(m, @max(s.effect.max_particles, maxSub(&s.effect, depth + 1)));
        for (e.sub_emitters.on_death) |*s| m = @max(m, @max(s.effect.max_particles, maxSub(&s.effect, depth + 1)));
        return m;
    }

    fn subCount(e: *const Effect, depth: u8) u32 {
        var n: u32 = 0;
        if (depth >= particles.max_sub_depth) return 0;
        for (e.sub_emitters.on_birth) |*s| n += 1 + subCount(&s.effect, depth + 1);
        for (e.sub_emitters.on_death) |*s| n += 1 + subCount(&s.effect, depth + 1);
        return n;
    }

    /// One instance arena: a window per node, then room for every flight at once.
    fn layoutArena(fx: *Fx) Allocator.Error!void {
        var total: usize = fx.o.max_flights;
        for (fx.nodes.items) |n| total += n.system.particles.capacity;
        if (fx.arena.len < total) {
            const arena = try fx.gpa.alloc(Instance, total);
            fx.gpa.free(fx.arena);
            fx.arena = arena;
        }
        const wanted = 2 * fx.nodes.items.len;
        if (fx.batch_list.len < wanted) {
            const list = try fx.gpa.alloc(Batch, wanted);
            fx.gpa.free(fx.batch_list);
            fx.batch_list = list;
        }
        var at: usize = 0;
        for (fx.nodes.items) |*n| {
            const cap = n.system.particles.capacity;
            n.window = fx.arena[at..][0..cap];
            n.live = 0;
            at += cap;
        }
        fx.batch_len = 0;
    }

    // Control -------------------------------------------------------------------------------------------------------

    /// Starts the node's effect (its own emission, as authored). A looping effect that already plays is left alone. A
    /// node hidden at its last `step` ignores it (a `.play = true` node restarts when shown; others wait for the next call).
    pub fn play(fx: *Fx, id: Id) Error!void {
        const n = fx.find(id) orelse return error.UnknownNode;
        if (n.hidden) return;
        fx.playNode(n);
    }

    fn playNode(fx: *Fx, n: *NodeFx) void {
        _ = fx;
        if (n.system.alive(n.main)) return;
        n.main = n.system.play(&n.copies[0], .{ 0, 0 }, .{ .seed = n.rng.next() });
    }

    /// Stops emitting. The particles in the air finish, or vanish with `clear`.
    pub fn stop(fx: *Fx, id: Id, clear: bool) Error!void {
        const n = fx.find(id) orelse return error.UnknownNode;
        n.system.stop(n.main, .{ .clear = clear });
        n.main = .none;
    }

    /// Emits `count` particles now, from the node's emission shape, on top of whatever else plays. Burst slots are a
    /// fixed pool (`Options.bursts_per_node`), each busy until its emitter and particles are gone; when all are busy
    /// the burst is dropped and false returned. A burst on a node hidden at its last `step` is dropped the same way (not
    /// queued); one before the first `step` is kept.
    pub fn burst(fx: *Fx, id: Id, count: u32) Error!bool {
        const n = fx.find(id) orelse return error.UnknownNode;
        if (n.hidden) return false;
        const slot = for (n.handles, 0..) |h, k| {
            if (!n.system.alive(h)) break k;
        } else return false;
        n.bursts[slot].count = @min(count, particles.max_burst_count);
        n.bursts[slot].count_max = 0;
        const handle = n.system.play(&n.copies[1 + slot], .{ 0, 0 }, .{ .seed = n.rng.next() });
        n.handles[slot] = handle;
        const started = n.system.alive(handle);
        if (started) fx.stats.bursts += 1;
        return started;
    }

    /// Whether anything of the node still lives: particles or an emitter.
    pub fn active(fx: *Fx, id: Id) bool {
        const n = fx.find(id) orelse return false;
        return n.system.count() != 0 or n.system.emitterCount() != 0;
    }

    /// Live particles of the node's simulation.
    pub fn liveCount(fx: *Fx, id: Id) usize {
        const n = fx.find(id) orelse return 0;
        return n.system.count();
    }

    // Fly to target -------------------------------------------------------------------------------------------------

    /// Sends `o.count` sprites of the node's effect (its `texture`, `size`, `color` and over-lifetime size and alpha)
    /// from the node to `o.target`. The tree is laid out for `view` first. All or nothing: `error.Capacity` when the pools
    /// cannot take the whole request. Flights draw in the batch of the `o.layer` node (default: see `FlyOptions.layer`).
    pub fn fly(fx: *Fx, rt: *Tree, view: Tree.View, source: Id, o: FlyOptions) Error!void {
        if (fx.inert or fx.bound == null) return error.Capacity;
        std.debug.assert(fx.bound == rt);
        _ = ui.layout.ensure(rt, view) catch return error.Layout;
        const n = fx.find(source) orelse return error.UnknownNode;
        const src_index = rt.slot(source) orelse return error.UnknownNode;
        const dst_index = rt.slot(o.target) orelse return error.UnknownNode;
        const host: Id = if (o.layer) |l| blk: {
            if (fx.find(l) == null) return error.NotParticleNode;
            break :blk l;
        } else fx.commonHost(rt, src_index, dst_index) orelse source;
        if (o.count == 0) return;
        if (fx.flight_len + o.count > fx.flights.len) return error.Capacity;
        const slot = for (fx.requests, 0..) |r, i| {
            if (!r.alive) break i;
        } else return error.Capacity;

        const src = rt.nodes[src_index].rect;
        const src_geo = ui.emit.paintGeometry(rt, src_index);
        const src_canvas = src_geo.map.canvasRect(src);
        const center: [2]f32 = .{ src_canvas.x + src_canvas.w / 2, src_canvas.y + src_canvas.h / 2 };
        const dst_canvas = ui.emit.paintGeometry(rt, dst_index).map.canvasRect(rt.nodes[dst_index].rect);
        var rng = Rng.init(o.seed orelse n.rng.next());
        const group = @max(o.group, 1);
        fx.request_seq +%= 1;
        fx.requests[slot] = .{
            .alive = true,
            .source = source,
            .target = o.target,
            .effect = n.base,
            .effect_ix = for (fx.o.effects, 0..) |e, k| {
                if (e.effect == n.base) break @intCast(k);
            } else 0,
            .host = host,
            .start = if (n.realtime) fx.clock_real else fx.clock_game,
            .opt = o,
            .realtime = n.realtime,
            .group = group,
            .count = o.count,
            .seq = fx.request_seq,
            .last_target = .{ dst_canvas.x + dst_canvas.w / 2, dst_canvas.y + dst_canvas.h / 2 },
        };
        for (0..o.count) |k| {
            const ux = rng.float01();
            const uy = rng.float01();
            const along = rng.float01();
            const across = rng.float01();
            var start = center;
            if (o.from_area) {
                start[0] += (ux - 0.5) * src_canvas.w;
                start[1] += (uy - 0.5) * src_canvas.h;
            }
            const delay = @as(f32, @floatFromInt(k)) * o.stagger;
            fx.flights[fx.flight_len] = .{
                .request = @intCast(slot),
                .age = -delay,
                .land_time = delay + o.duration,
                .start = start,
                .ctrl = .{ (along - 0.5) * o.spread, (across * 2 - 1) * o.spread },
                .seq = @intCast(k),
            };
            fx.flight_len += 1;
        }
        fx.stats.flights_started += o.count;
    }

    /// The nearest ancestor of both nodes that is a bound particle node.
    fn commonHost(fx: *Fx, rt: *const Tree, a: ui.tree.Index, b: ui.tree.Index) ?Id {
        var up = rt.nodes[a].parent;
        while (up) |i| : (up = rt.nodes[i].parent) {
            if (fx.find(rt.publicId(i)) == null) continue;
            var down = rt.nodes[b].parent;
            while (down) |j| : (down = rt.nodes[j].parent) {
                if (j == i) return rt.publicId(i);
            }
        }
        return null;
    }

    /// Moves up to `out.len` queued arrival events out, oldest first, and returns how many.
    pub fn takeArrivals(fx: *Fx, out: []Arrival) usize {
        const k = @min(out.len, fx.arrival_len);
        for (out[0..k], 0..) |*o, i| o.* = fx.arrivals[(fx.arrival_head + i) % fx.arrivals.len];
        fx.arrival_head = (fx.arrival_head + k) % @max(fx.arrivals.len, 1);
        fx.arrival_len -= k;
        return k;
    }

    // Step ----------------------------------------------------------------------------------------------------------

    /// Advances every node and flight and rebuilds `batches`. Lays the tree out for `view` first (the screen's
    /// `s.runtime` and `s.view`), so it may run before the first `collectPaint`, and never allocates. Nodes hidden by
    /// their own or an ancestor's `visible`, or gone from the tree, stop and clear; they restart (when `play` is
    /// authored) as soon as they are visible again. `rt` must be the tree `bind` last saw. Returns whether the layout
    /// ran again (the same flag as `layout.ensure`; true after a resize, so a caller can refresh what depends on it);
    /// `error.Layout` when the layout failed, in which case nothing advanced and `batches()` is empty. A bind that is
    /// missing or inert returns false and does nothing.
    pub fn step(fx: *Fx, rt: *Tree, view: Tree.View, dt: Dt) error{Layout}!bool {
        fx.batch_len = 0;
        // Nothing is bound (no bind yet, or the first one failed) or the last one left the Fx inert.
        if (fx.inert or fx.bound == null) return false;
        std.debug.assert(fx.bound == rt);
        const relaid = ui.layout.ensure(rt, view) catch return error.Layout;
        // Clip keys that burst a particle node start its effect here.
        for (rt.clips.takeBursts()) |id| fx.play(id) catch {};
        for (fx.nodes.items) |*n| {
            n.live = 0;
            const index = rt.slot(n.id) orelse {
                // Gone (a removed item whose slot may be recycled): never draw at the stale index.
                fx.hideNode(n);
                continue;
            };
            n.index = index;
            const geo = ui.emit.paintGeometry(rt, index);
            n.map = geo.map;
            if (!geo.visible) {
                fx.hideNode(n);
                continue;
            }
            n.hidden = false;
            if (!n.visible) {
                n.visible = true;
                if (n.autoplay) fx.playNode(n);
            }
            const rect = rt.nodes[index].rect;
            n.center = .{ rect.x + rect.w / 2, rect.y + rect.h / 2 };
            if (rect.w != n.size[0] or rect.h != n.size[1]) {
                n.size = .{ rect.w, rect.h };
                if (n.emit != .effect) for (n.copies) |*c| {
                    c.shape.size = .{ rect.w, rect.h };
                };
            }
            n.system.step(if (n.realtime) dt.real else dt.game);
            n.live = @intCast(n.system.emit(n.window));
        }
        fx.stepFlights(dt);
        fx.collect(rt);
        return relaid;
    }

    fn hideNode(fx: *Fx, n: *NodeFx) void {
        _ = fx;
        if (n.visible or n.system.count() != 0 or n.system.emitterCount() != 0) {
            n.system.clear();
            n.main = .none;
            @memset(n.handles, .none);
        }
        n.visible = false;
        n.hidden = true;
    }

    fn stepFlights(fx: *Fx, dt: Dt) void {
        fx.clock_real += dt.real;
        fx.clock_game += dt.game;
        var landing: usize = 0;
        for (fx.flights[0..fx.flight_len], 0..) |*f, i| {
            const req = &fx.requests[f.request];
            f.age += if (req.realtime) dt.real else dt.game;
            if (f.age >= req.opt.duration) {
                fx.landing[landing] = @intCast(i);
                landing += 1;
            }
        }
        if (landing == 0) return;
        // Landing order is by exact time, then request, then flight, so it does not depend on the step size.
        std.mem.sort(u32, fx.landing[0..landing], fx, landsBefore);
        var blocked = false;
        for (fx.landing[0..landing]) |i| {
            if (blocked) break;
            const f = &fx.flights[i];
            const req = &fx.requests[f.request];
            req.done += 1;
            req.in_group += 1;
            if (req.in_group == req.group or req.done == req.count) {
                if (fx.arrival_len == fx.arrivals.len) {
                    // Wait undrawn for room; later landings of this step wait behind it.
                    blocked = true;
                    req.done -= 1;
                    req.in_group -= 1;
                    break;
                }
                fx.arrivals[(fx.arrival_head + fx.arrival_len) % fx.arrivals.len] = .{
                    .source = req.source,
                    .target = req.target,
                    .tag = req.opt.tag,
                    .count = req.in_group,
                    .time = req.start + f.land_time,
                };
                fx.arrival_len += 1;
                req.in_group = 0;
            }
            f.landed = true;
            fx.stats.flights_landed += 1;
            if (req.done == req.count) req.alive = false;
        }
        var kept: usize = 0;
        for (0..fx.flight_len) |i| {
            if (fx.flights[i].landed) continue;
            fx.flights[kept] = fx.flights[i];
            kept += 1;
        }
        fx.flight_len = kept;
    }

    fn landsBefore(fx: *Fx, a: u32, b: u32) bool {
        const fa = &fx.flights[a];
        const fb = &fx.flights[b];
        const ra = &fx.requests[fa.request];
        const rb = &fx.requests[fb.request];
        var ta = ra.start + fa.land_time;
        var tb = rb.start + fb.land_time;
        // Real and game time are separate clocks: across them compare how long before the end of this step each landed.
        if (ra.realtime != rb.realtime) {
            ta -= if (ra.realtime) fx.clock_real else fx.clock_game;
            tb -= if (rb.realtime) fx.clock_real else fx.clock_game;
        }
        if (ta != tb) return ta < tb;
        if (ra.seq != rb.seq) return ra.seq < rb.seq;
        return fa.seq < fb.seq;
    }

    /// The per-node instance slices of the last `step`, ascending by node index (a node's simulation first, then the
    /// flights it hosts). `bind` and the next `step` invalidate them.
    pub fn batches(fx: *const Fx) []const Batch {
        return fx.batch_list[0..fx.batch_len];
    }

    fn collect(fx: *Fx, rt: *const Tree) void {
        if (fx.nodes.items.len == 0) return;
        for (fx.nodes.items) |*n| {
            n.fly_count = 0;
            n.fly_at = 0;
        }
        // Each request resolves its host and its target once.
        var in_air: usize = 0;
        for (fx.requests) |*req| {
            if (!req.alive) continue;
            req.host_ix = null;
            for (fx.nodes.items, 0..) |*n, k| {
                if (n.id == req.host) {
                    req.host_ix = @intCast(k);
                    break;
                }
            }
            if (rt.slot(req.target)) |ti| {
                const r = ui.emit.paintGeometry(rt, ti).map.canvasRect(rt.nodes[ti].rect);
                req.last_target = .{ r.x + r.w / 2, r.y + r.h / 2 };
            }
        }
        for (fx.flight_slice()) |f| {
            const req = &fx.requests[f.request];
            if (f.age < 0 or f.age >= req.opt.duration or req.effect == null) continue;
            const k = req.host_ix orelse continue;
            if (fx.nodes.items[k].hidden or !fx.nodes.items[k].visible) continue;
            fx.nodes.items[k].fly_count += 1;
            in_air += 1;
        }
        const out = fx.arena[fx.arena.len - fx.flights.len ..];
        var at: u32 = 0;
        for (fx.nodes.items) |*n| {
            n.fly_at = at;
            at += n.fly_count;
            n.fly_count = 0;
        }
        std.debug.assert(at == in_air and at <= out.len);
        for (fx.flight_slice()) |f| {
            const req = &fx.requests[f.request];
            if (f.age < 0 or f.age >= req.opt.duration or req.effect == null) continue;
            const n = &fx.nodes.items[req.host_ix orelse continue];
            if (n.hidden or !n.visible) continue;
            out[n.fly_at + n.fly_count] = fx.flightInstance(f, req, n.map, n.center);
            n.fly_count += 1;
        }
        for (fx.nodes.items) |*n| {
            if (n.live != 0) {
                fx.batch_list[fx.batch_len] = .{ .node = n.index, .instances = n.window[0..n.live] };
                fx.batch_len += 1;
            }
            if (n.fly_count != 0) {
                fx.batch_list[fx.batch_len] = .{ .node = n.index, .instances = out[n.fly_at..][0..n.fly_count] };
                fx.batch_len += 1;
            }
        }
    }

    fn flight_slice(fx: *const Fx) []const Flight {
        return fx.flights[0..fx.flight_len];
    }

    fn flightInstance(fx: *const Fx, f: Flight, req: *const Request, map: Paint, center: [2]f32) Instance {
        const e = req.effect.?;
        const t = std.math.clamp(f.age / req.opt.duration, 0, 1);
        const p = std.math.clamp(motion.evaluate(req.opt.ease, t), -1, 2);
        const a = f.start;
        const b = req.last_target;
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len = @sqrt(dx * dx + dy * dy);
        const ux: f32 = if (len > 1e-3) dx / len else 1;
        const uy: f32 = if (len > 1e-3) dy / len else 0;
        // Control point: the midpoint, pulled along the line and across it.
        const cx = (a[0] + b[0]) / 2 + ux * f.ctrl[0] - uy * f.ctrl[1];
        const cy = (a[1] + b[1]) / 2 + uy * f.ctrl[0] + ux * f.ctrl[1];
        const q = 1 - p;
        const x = q * q * a[0] + 2 * q * p * cx + p * p * b[0];
        const y = q * q * a[1] + 2 * q * p * cy + p * p * b[1];
        const local = toLocal(map, center, .{ x, y });

        var size = @max(e.size.sample(0, 0.5), 0) * (1 + (req.opt.end_scale - 1) * t);
        if (e.over_lifetime.size) |v| size *= v.sample(t, 0.5);
        var color = e.color.sample(0.5, 0.5);
        if (e.over_lifetime.color) |v| {
            const m = v.sample(t, 0.5);
            for (&color, m) |*c, k| c.* *= k;
        }
        if (e.over_lifetime.alpha) |v| color[3] *= v.sample(t, 0.5);
        const spin = req.opt.spin * f.age;
        return .{
            .x = local[0],
            .y = local[1],
            .size = size,
            .rotation = (e.rotation.sample(0, 0.5) + spin) * deg_to_rad,
            .color = color,
            .region = fx.flightRegion(e, f, t),
            .blend = e.renderer.blend,
            .layer = e.renderer.layer,
        };
    }

    fn flightRegion(fx: *const Fx, e: *const Effect, f: Flight, t: f32) u16 {
        const tx = e.texture;
        var clip: anim.Clip = undefined;
        const n: usize = if (tx.clip) |name| blk: {
            const set = fx.o.sprites orelse return Instance.no_region;
            const found = for (set.clip_names, 0..) |cn, i| {
                if (std.mem.eql(u8, set.nameText(cn), name)) break i;
            } else return Instance.no_region;
            clip = set.clips[found];
            break :blk clip.frame_count;
        } else tx.frames.len;
        if (n == 0) return Instance.no_region;
        const start: usize = if (tx.random_start) f.seq else 0;
        const index: usize = switch (tx.play) {
            .still => start % n,
            .over_lifetime => (@min(@as(usize, @intFromFloat(t * @as(f32, @floatFromInt(n)))), n - 1) + start) % n,
            .fps => blk: {
                const k = @as(usize, @intFromFloat(std.math.clamp(f.age * tx.fps, 0, 1e9))) + start;
                break :blk if (tx.loop) k % n else @min(k, n - 1);
            },
        };
        if (tx.clip != null) return fx.o.sprites.?.frames[clip.first_frame + index].region;
        return tx.frames[index];
    }
};

/// A canvas point as node-local pixels: the layout point the node's paint map sends there, from the rectangle's centre.
fn toLocal(map: Paint, center: [2]f32, canvas: [2]f32) [2]f32 {
    const px = @as(f64, canvas[0]) - map.dx;
    const py = @as(f64, canvas[1]) - map.dy;
    var lx: f64 = 0;
    var ly: f64 = 0;
    if (!map.rotated) {
        if (map.sx == 0 or map.sy == 0) return .{ 0, 0 };
        lx = px / map.sx;
        ly = py / map.sy;
    } else {
        const det = map.sx * map.sy - map.xy * map.yx;
        if (@abs(det) < 1e-12) return .{ 0, 0 };
        lx = (map.sy * px - map.xy * py) / det;
        ly = (map.sx * py - map.yx * px) / det;
    }
    return .{ @floatCast(lx - center[0]), @floatCast(ly - center[1]) };
}

test {
    _ = @import("tests.zig");
    _ = @import("text_tests.zig");
}
