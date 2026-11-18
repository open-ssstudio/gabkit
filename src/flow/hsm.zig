//! Tick-driven hierarchical state machine. States are a dense comptime enum (values 0..n-1) arranged in a tree by
//! a comptime parent table; the first child listed under a parent is its default. Replaces GabCore's
//! AsyncHierarchyStateMachine: everything is synchronous, and work that needs I/O is modelled as an explicit
//! state that polls a ticket on `update`.
//!
//! Semantics:
//! - `enter` walks root to leaf along the active chain (defaults where a state has no active child).
//!   Order per state: `.entering`, then the active child's enter, then `.entered`.
//! - `exit` is the mirror: the active child exits first, then `.exit` for the state itself.
//! - A trigger is looked up on the active chain from the root downwards (root first). The first state with a
//!   matching transition wins: its parent exits the current child and enters the target, so every exit runs
//!   leaf to branch and every enter branch to leaf. A transition on the root itself is consumed and does nothing.
//!   `sendFrom(state, ...)` searches that state's active subtree first, then escalates to the root's chain.
//!   A trigger nobody consumes is `error.NotFound`.
//! - A transition whose target is already the active child does nothing, or emits `.reenter` when the
//!   transition is declared with `.reenter = true`.
//! - Triggers sent from inside a hook are queued and run, in order, after the call that is dispatching has
//!   finished (run-to-completion), so a hook never observes a half-changed machine. This differs from GabCore,
//!   where such a send re-entered immediately.
//! - Everything the machine does is reported through one `Hook` as `Event`s; `Recorder` collects them in a list.

const std = @import("std");

pub fn Def(comptime State: type, comptime Trigger: type) type {
    return struct {
        pub const Parent = struct { state: State, parent: State };
        pub const Transition = struct { from: State, trigger: Trigger, to: State, reenter: bool = false };

        /// Every non-root state with its parent. Listing order decides the default child of each parent.
        parents: []const Parent,
        transitions: []const Transition = &.{},
    };
}

pub const Phase = enum { entering, entered, exit, reenter, update, reset };

pub fn Event(comptime State: type) type {
    return struct { phase: Phase, state: State };
}

pub fn Hook(comptime State: type) type {
    return struct {
        ctx: ?*anyopaque = null,
        call: *const fn (ctx: ?*anyopaque, ev: Event(State)) void,
    };
}

/// Hook that appends every event to a list. An allocation failure sets `lost` instead of failing the machine.
pub fn Recorder(comptime State: type) type {
    return struct {
        gpa: std.mem.Allocator,
        events: std.ArrayList(Event(State)) = .empty,
        lost: bool = false,

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *Self) void {
            self.events.deinit(self.gpa);
        }

        pub fn hook(self: *Self) Hook(State) {
            return .{ .ctx = self, .call = record };
        }

        fn record(ctx: ?*anyopaque, ev: Event(State)) void {
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            self.events.append(self.gpa, ev) catch {
                self.lost = true;
            };
        }
    };
}

pub fn Machine(comptime State: type, comptime Trigger: type, comptime def: Def(State, Trigger), comptime queue_capacity: usize) type {
    const fields = @typeInfo(State).@"enum".field_values;
    const n = fields.len;
    comptime {
        for (fields, 0..) |v, i| if (v != i) @compileError("hsm: State must be a dense enum with values 0..n-1");
        if (@typeInfo(State).@"enum".mode != .exhaustive) @compileError("hsm: State must be exhaustive");
    }

    const Tables = struct {
        parent: [n]?State,
        default_child: [n]?State,
        root: State,
    };

    const tables: Tables = comptime blk: {
        var parent: [n]?State = @splat(null);
        var default_child: [n]?State = @splat(null);
        for (def.parents) |p| {
            if (parent[@backingInt(p.state)] != null) @compileError("hsm: state '" ++ @tagName(p.state) ++ "' has two parents");
            if (p.state == p.parent) @compileError("hsm: state '" ++ @tagName(p.state) ++ "' is its own parent");
            parent[@backingInt(p.state)] = p.parent;
            if (default_child[@backingInt(p.parent)] == null) default_child[@backingInt(p.parent)] = p.state;
        }
        var root: ?State = null;
        for (0..n) |i| {
            const s: State = @fromBackingInt(@intCast(i));
            if (parent[i] == null) {
                if (root != null) @compileError("hsm: more than one root: '" ++ @tagName(root.?) ++ "' and '" ++ @tagName(s) ++ "'");
                root = s;
            }
        }
        const r = root orelse @compileError("hsm: no root state (parent cycle)");
        // every state must reach the root
        for (0..n) |i| {
            var s: State = @fromBackingInt(@intCast(i));
            var steps: usize = 0;
            while (parent[@backingInt(s)]) |p| : (steps += 1) {
                if (steps > n) @compileError("hsm: parent cycle through '" ++ @tagName(s) ++ "'");
                s = p;
            }
            if (s != r) @compileError("hsm: parent cycle through '" ++ @tagName(s) ++ "'");
        }
        for (def.transitions, 0..) |t, i| {
            if (parent[@backingInt(t.from)] == null) @compileError("hsm: transition from the root '" ++ @tagName(t.from) ++ "'");
            if (parent[@backingInt(t.from)].? != parent[@backingInt(t.to)]) {
                @compileError("hsm: transition '" ++ @tagName(t.from) ++ "' -> '" ++ @tagName(t.to) ++ "' must stay between siblings");
            }
            for (def.transitions[0..i]) |u| {
                if (u.from == t.from and std.meta.eql(u.trigger, t.trigger)) {
                    @compileError("hsm: state '" ++ @tagName(t.from) ++ "' has two transitions for one trigger");
                }
            }
        }
        break :blk .{ .parent = parent, .default_child = default_child, .root = r };
    };

    return struct {
        current: [n]?State = @splat(null),
        running: bool = false,
        hook: ?Hook(State),
        queue: [queue_capacity]Queued = undefined,
        queued: usize = 0,
        dispatching: bool = false,

        const Self = @This();

        pub const root: State = tables.root;
        pub const Ev = Event(State);
        const Queued = struct { from: ?State, trigger: Trigger };

        pub fn init(hook: ?Hook(State)) Self {
            return .{ .hook = hook };
        }

        pub fn parentOf(s: State) ?State {
            return tables.parent[@backingInt(s)];
        }

        pub fn defaultChild(s: State) ?State {
            return tables.default_child[@backingInt(s)];
        }

        /// The active child of `s`, null when `s` is a leaf or not entered.
        pub fn activeChild(self: *const Self, s: State) ?State {
            return self.current[@backingInt(s)];
        }

        /// True when `s` is on the active chain (and the machine is running).
        pub fn isActive(self: *const Self, s: State) bool {
            if (!self.running) return false;
            var node: ?State = root;
            while (node) |x| : (node = self.current[@backingInt(x)]) if (x == s) return true;
            return false;
        }

        /// The deepest active state; null when not running.
        pub fn leaf(self: *const Self) ?State {
            if (!self.running) return null;
            var x = root;
            while (self.current[@backingInt(x)]) |c| x = c;
            return x;
        }

        fn emit(self: *const Self, phase: Phase, s: State) void {
            if (self.hook) |h| h.call(h.ctx, .{ .phase = phase, .state = s });
        }

        fn enterState(self: *Self, s: State) void {
            const i = @backingInt(s);
            if (self.current[i] == null) self.current[i] = tables.default_child[i];
            self.emit(.entering, s);
            if (self.current[i]) |c| self.enterState(c);
            self.emit(.entered, s);
        }

        fn exitState(self: *Self, s: State) void {
            const i = @backingInt(s);
            if (self.current[i]) |c| {
                self.exitState(c);
                self.current[i] = null;
            }
            self.emit(.exit, s);
        }

        /// Enter the machine from the root. `error.AlreadyExists` when already running.
        pub fn enter(self: *Self) error{ AlreadyExists, NotFound, CapacityExceeded, InvalidArgument }!void {
            if (self.running) return error.AlreadyExists;
            self.running = true;
            self.dispatching = true;
            defer self.dispatching = false;
            errdefer self.queued = 0;
            self.enterState(root);
            try self.drain();
        }

        /// Exit every active state, leaf first. Triggers queued by exit hooks are dropped.
        pub fn exit(self: *Self) void {
            if (!self.running) return;
            self.dispatching = true;
            self.exitState(root);
            self.dispatching = false;
            self.queued = 0;
            self.running = false;
        }

        /// Report `.update` for the active chain, root to leaf.
        pub fn update(self: *Self) error{ NotFound, CapacityExceeded, InvalidArgument }!void {
            if (!self.running) return;
            self.dispatching = true;
            defer self.dispatching = false;
            errdefer self.queued = 0;
            var node: ?State = root;
            while (node) |s| : (node = self.current[@backingInt(s)]) self.emit(.update, s);
            try self.drain();
        }

        /// Return every state to its default child and report `.reset`, children before parents. Only valid
        /// while stopped.
        pub fn reset(self: *Self) error{InvalidArgument}!void {
            if (self.running) return error.InvalidArgument;
            self.current = tables.default_child;
            self.resetState(root);
        }

        fn resetState(self: *Self, s: State) void {
            for (def.parents) |p| if (p.parent == s) self.resetState(p.state);
            self.emit(.reset, s);
        }

        pub const SendError = error{ InvalidArgument, NotFound, CapacityExceeded };

        /// Send `trigger` along the active chain from the root.
        pub fn send(self: *Self, trigger: Trigger) SendError!void {
            return self.submit(.{ .from = null, .trigger = trigger });
        }

        /// Send `trigger` to the active subtree of `from` first, then to the root's chain.
        pub fn sendFrom(self: *Self, from: State, trigger: Trigger) SendError!void {
            return self.submit(.{ .from = from, .trigger = trigger });
        }

        fn submit(self: *Self, q: Queued) SendError!void {
            if (!self.running) return error.InvalidArgument;
            if (self.dispatching) {
                if (self.queued == queue_capacity) return error.CapacityExceeded;
                self.queue[self.queued] = q;
                self.queued += 1;
                return;
            }
            self.dispatching = true;
            defer self.dispatching = false;
            errdefer self.queued = 0;
            try self.process(q);
            try self.drain();
        }

        // Runs queued triggers FIFO; processing may append more.
        fn drain(self: *Self) SendError!void {
            var i: usize = 0;
            while (i < self.queued) : (i += 1) try self.process(self.queue[i]);
            self.queued = 0;
        }

        fn findTransition(s: State, trigger: Trigger) ?Def(State, Trigger).Transition {
            for (def.transitions) |t| {
                if (t.from == s and std.meta.eql(t.trigger, trigger)) return t;
            }
            return null;
        }

        fn walk(self: *Self, start: State, trigger: Trigger) bool {
            var node: ?State = start;
            while (node) |s| : (node = self.current[@backingInt(s)]) {
                if (findTransition(s, trigger)) |t| {
                    if (tables.parent[@backingInt(s)]) |p| self.change(p, t.to, t.reenter);
                    return true;
                }
            }
            return false;
        }

        fn process(self: *Self, q: Queued) SendError!void {
            if (!self.running) return error.InvalidArgument;
            if (q.from) |f| if (self.walk(f, q.trigger)) return;
            if (self.walk(root, q.trigger)) return;
            return error.NotFound;
        }

        fn change(self: *Self, parent: State, to: State, reenter: bool) void {
            const pi = @backingInt(parent);
            if (self.current[pi]) |cur| {
                if (cur == to) {
                    if (reenter) self.emit(.reenter, to);
                    return;
                }
                self.exitState(cur);
            }
            self.current[pi] = to;
            self.enterState(to);
        }
    };
}

const testing = std.testing;

// GabCore golden: root{A, B}, A -1-> B.
const AB = enum { root, a, b };
const ABMachine = Machine(AB, u8, .{
    .parents = &.{ .{ .state = .a, .parent = .root }, .{ .state = .b, .parent = .root } },
    .transitions = &.{.{ .from = .a, .trigger = 1, .to = .b }},
}, 4);

fn names(comptime S: type, evs: []const Event(S), out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    for (evs, 0..) |e, i| {
        if (i > 0) try out.append(gpa, ' ');
        try out.print(gpa, "{s}.{s}", .{ @tagName(e.state), @tagName(e.phase) });
    }
}

fn expectLog(comptime S: type, rec: anytype, expected: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try names(S, rec.events.items, &buf, testing.allocator);
    try testing.expectEqualStrings(expected, buf.items);
}

test "golden mode 0: enter, update, transition, update, exit, reset" {
    var rec = Recorder(AB).init(testing.allocator);
    defer rec.deinit();
    var m = ABMachine.init(rec.hook());

    try m.enter();
    try testing.expectEqual(@as(?AB, .a), m.leaf());
    try m.update();
    try m.send(1);
    try testing.expectEqual(@as(?AB, .b), m.leaf());
    try m.update();
    m.exit();
    try m.reset();
    try expectLog(AB, &rec, "root.entering a.entering a.entered root.entered " ++
        "root.update a.update " ++
        "a.exit b.entering b.entered " ++
        "root.update b.update " ++
        "b.exit root.exit " ++
        "a.reset b.reset root.reset");
    // exited and reset: restarts at the default child
    try testing.expectError(error.InvalidArgument, m.send(1));
    try m.enter();
    try testing.expectEqual(@as(?AB, .a), m.leaf());
}

test "trigger sent from a hook is queued and runs after the dispatch (golden mode 2 shape)" {
    const Ctx = struct {
        m: *ABMachine,
        sent: bool = false,
        fn hook(ctx: ?*anyopaque, ev: Event(AB)) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (ev.phase == .entered and ev.state == .a and !self.sent) {
                self.sent = true;
                self.m.send(1) catch unreachable;
            }
        }
    };
    var m = ABMachine.init(null);
    var ctx: Ctx = .{ .m = &m };
    m.hook = .{ .ctx = &ctx, .call = Ctx.hook };
    try m.enter();
    try testing.expectEqual(@as(?AB, .b), m.leaf());
}

test "unconsumed trigger and not running" {
    var m = ABMachine.init(null);
    try testing.expectError(error.InvalidArgument, m.send(1));
    try m.enter();
    try testing.expectError(error.NotFound, m.send(9));
    try testing.expectError(error.AlreadyExists, m.enter());
    try m.send(1);
    try testing.expectError(error.NotFound, m.send(1)); // b has no transition for 1
}

// Golden mode 5: a self transition with reenter re-enters without exit.
test "self transition emits reenter only when declared" {
    const S = enum { root, s };
    const M = Machine(S, u8, .{
        .parents = &.{.{ .state = .s, .parent = .root }},
        .transitions = &.{.{ .from = .s, .trigger = 8, .to = .s, .reenter = true }},
    }, 2);
    var rec = Recorder(S).init(testing.allocator);
    defer rec.deinit();
    var m = M.init(rec.hook());
    try m.enter();
    try m.send(8);
    m.exit();
    try expectLog(S, &rec, "root.entering s.entering s.entered root.entered s.reenter s.exit root.exit");

    const M2 = Machine(S, u8, .{
        .parents = &.{.{ .state = .s, .parent = .root }},
        .transitions = &.{.{ .from = .s, .trigger = 8, .to = .s }},
    }, 2);
    var rec2 = Recorder(S).init(testing.allocator);
    defer rec2.deinit();
    var m2 = M2.init(rec2.hook());
    try m2.enter();
    try m2.send(8);
    try expectLog(S, &rec2, "root.entering s.entering s.entered root.entered");
}

const Game = enum { root, menu, play, pause, combat, loot, over };
const Trig = enum { start, die, pause_, resume_, win, quit };
const GameMachine = Machine(Game, Trig, .{
    .parents = &.{
        .{ .state = .menu, .parent = .root },
        .{ .state = .play, .parent = .root },
        .{ .state = .over, .parent = .root },
        .{ .state = .combat, .parent = .play },
        .{ .state = .loot, .parent = .play },
        .{ .state = .pause, .parent = .play },
    },
    .transitions = &.{
        .{ .from = .menu, .trigger = .start, .to = .play },
        .{ .from = .play, .trigger = .die, .to = .over },
        .{ .from = .combat, .trigger = .win, .to = .loot },
        .{ .from = .combat, .trigger = .pause_, .to = .pause },
        .{ .from = .pause, .trigger = .resume_, .to = .combat },
    },
}, 4);

test "nested states: defaults, escalation to a parent transition, leaf-first exits" {
    var rec = Recorder(Game).init(testing.allocator);
    defer rec.deinit();
    var m = GameMachine.init(rec.hook());
    try m.enter();
    try testing.expectEqual(@as(?Game, .menu), m.leaf());
    try m.send(.start);
    try testing.expectEqual(@as(?Game, .combat), m.leaf());
    try testing.expect(m.isActive(.play) and m.isActive(.combat) and !m.isActive(.menu));
    try testing.expectEqual(@as(?Game, .combat), m.activeChild(.play));

    rec.events.clearRetainingCapacity();
    try m.send(.win);
    try testing.expectEqual(@as(?Game, .loot), m.leaf());
    try expectLog(Game, &rec, "combat.exit loot.entering loot.entered");

    // `die` lives on play, which is an ancestor of the active leaf: it escalates upwards.
    rec.events.clearRetainingCapacity();
    try m.send(.die);
    try testing.expectEqual(@as(?Game, .over), m.leaf());
    try expectLog(Game, &rec, "loot.exit play.exit over.entering over.entered");

    // re-entering a branch restarts at its default child
    var m2 = GameMachine.init(null);
    try m2.enter();
    try m2.send(.start);
    try m2.send(.pause_);
    try testing.expectEqual(@as(?Game, .pause), m2.leaf());
    try m2.send(.resume_);
    try testing.expectEqual(@as(?Game, .combat), m2.leaf());
}

test "sendFrom searches the subtree first, then the root chain" {
    var m = GameMachine.init(null);
    try m.enter();
    try m.send(.start);
    try m.sendFrom(.combat, .pause_);
    try testing.expectEqual(@as(?Game, .pause), m.leaf());
    // `die` is not on pause's subtree; it escalates to the root chain.
    try m.sendFrom(.pause, .die);
    try testing.expectEqual(@as(?Game, .over), m.leaf());
    try testing.expectError(error.NotFound, m.sendFrom(.over, .quit));
}

test "queue overflow is reported" {
    const S = enum { root, a };
    const M = Machine(S, u8, .{ .parents = &.{.{ .state = .a, .parent = .root }} }, 1);
    const Ctx = struct {
        m: *M,
        err: ?anyerror = null,
        fn hook(ctx: ?*anyopaque, ev: Event(S)) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (ev.phase != .entered or ev.state != .a) return;
            self.m.send(1) catch |e| {
                self.err = e;
                return;
            };
            self.m.send(2) catch |e| {
                self.err = e;
            };
        }
    };
    var m = M.init(null);
    var ctx: Ctx = .{ .m = &m };
    m.hook = .{ .ctx = &ctx, .call = Ctx.hook };
    // trigger 1 is queued, trigger 2 overflows; the queued one then finds no transition
    try testing.expectError(error.NotFound, m.enter());
    try testing.expectEqual(@as(?anyerror, error.CapacityExceeded), ctx.err);
}
