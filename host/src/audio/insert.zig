//! The public hook of the mixer's bus inserts (docs/host.md "Bus inserts"): DSP that processes one bus's submix before it is
//! summed into the master. A game or module writes an insert against this file; the built-in ones (`defaults/lowpass.zig`,
//! `defaults/duck.zig`) import nothing else, which `zig build test-audio` enforces.
//!
//! An insert is `{ ctx, vtable }`. The mixer calls `vtable.process(ctx, frames, info)` on the SDL audio thread, once per
//! 1,024-frame chunk (never per sample), over the bus's interleaved-stereo f32 submix. `process` runs on the audio
//! callback: no allocation, no lock, no syscall, no blocking. The game thread never touches an insert's audio state; it
//! changes parameters through `Shared` (an atomic per field) and asks for `reset` through `Mixer.resetInsert`.
//!
//! The usual shape is a module `M` with a `Settings` struct, a `State` struct and `process`/`reset` functions, wrapped by
//! `Bound(M)`, which owns the state and the shared settings and builds the `Insert` (`vtableOf` checks the declarations at
//! compile time). A hand-written `VTable` over any `ctx` works too.
const std = @import("std");

pub const Frame = [2]f32;

/// The sidechain input of an insert that was added with a key bus (`Mixer.InsertOptions.key_bus`).
pub const Key = struct {
    /// The key bus's submix of this chunk before any insert ran on it and before its bus gain (same length as `frames`
    /// given to `process`). Valid only during `process`.
    frames: []const Frame,
    /// The key bus's fader (linear, at the end of the chunk): `frames` times `gain` is what the bus contributes.
    gain: f32,
    /// `max |sample| * gain` over `frames`, computed once per chunk for every insert that keys on the bus.
    peak: f32,
};

pub const Info = struct {
    /// Output sample rate in Hz (the mixer always runs at 48,000).
    sample_rate: f32,
    /// The bus the insert sits on.
    bus: usize,
    /// The key bus's signal, or null when the insert was added without one.
    key: ?Key = null,
};

pub const VTable = struct {
    /// Processes `frames` in place. Runs on the audio thread. It must leave finite samples (a NaN or infinity is zeroed
    /// and counted by `Mixer.insertFaults`, but the rest of the chunk's work is lost).
    process: *const fn (ctx: *anyopaque, frames: []Frame, info: *const Info) void,
    /// Clears the insert's audio state (filter memory, envelopes, delay lines). Runs on the audio thread, in the first
    /// render after `Mixer.resetInsert`. Optional.
    reset: ?*const fn (ctx: *anyopaque) void = null,
    /// `typeTag` of the module's settings type (0 for a hand-written table). For diagnostics.
    tag: usize = 0,
};

/// Both `ctx` and `vtable` are borrowed by the mixer until `Mixer.insertRemoved` says the audio thread has let go: `ctx` must
/// not move or be freed, and `vtable` must outlive the insert (a `const` in static storage, as `vtableOf` returns).
pub const Insert = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
};

/// A tag for a settings type, as `gpu/hook.zig`'s.
pub fn typeTag(comptime T: type) usize {
    return @truncate(std.hash.Wyhash.hash(0, @typeName(T)));
}

fn bitsOf(comptime F: type) type {
    return switch (@typeInfo(F)) {
        .float => if (F == f32) u32 else @compileError("`Shared` holds f32 floats only, not " ++ @typeName(F)),
        .bool => u1,
        .int => @Int(.unsigned, @bitSizeOf(F)),
        .@"enum" => |e| if (@bitSizeOf(e.tag_type) <= 32) @Int(.unsigned, @bitSizeOf(e.tag_type)) else @compileError("`Shared` enum fields need a tag of at most 32 bits"),
        else => @compileError("`Shared` fields are f32, bool, integers or enums of at most 32 bits, not " ++ @typeName(F)),
    };
}

fn encode(comptime F: type, value: F) u32 {
    const U = bitsOf(F);
    return switch (@typeInfo(F)) {
        .@"enum" => @as(U, @bitCast(@backingInt(value))),
        else => @as(U, @bitCast(value)),
    };
}

fn decode(comptime F: type, bits: u32) F {
    const U = bitsOf(F);
    const narrow: U = @truncate(bits);
    return switch (@typeInfo(F)) {
        .@"enum" => @fromBackingInt(@intCast(@as(@typeInfo(F).@"enum".tag_type, @bitCast(narrow)))),
        else => @bitCast(narrow),
    };
}

/// The settings of an insert as lock-free shared parameters: one atomic 32-bit cell per field of `T`. The game thread
/// stores (`set`, `store`), the audio thread loads a whole `T` per chunk (`load`). Each field is individually atomic
/// (relaxed): a `load` that races two `set` calls may see one new and one old field, which is harmless for independent
/// parameters. A field type is `f32`, `bool`, an integer or an enum of at most 32 bits.
pub fn Shared(comptime T: type) type {
    const info = @typeInfo(T).@"struct";
    const count = info.field_names.len;
    return struct {
        const Self = @This();
        pub const Field = std.meta.FieldEnum(T);

        cells: [count]std.atomic.Value(u32),

        pub fn init(value: T) Self {
            var self: Self = undefined;
            inline for (info.field_names, info.field_types, 0..) |name, F, i| self.cells[i] = .init(encode(F, @field(value, name)));
            return self;
        }

        /// Game thread (any thread): changes one parameter.
        pub fn set(self: *Self, comptime field: Field, value: @FieldType(T, @tagName(field))) void {
            self.cells[@backingInt(field)].store(encode(@FieldType(T, @tagName(field)), value), .monotonic);
        }

        /// Game thread (any thread): changes every parameter (field by field).
        pub fn store(self: *Self, value: T) void {
            inline for (info.field_names, info.field_types, 0..) |name, F, i| self.cells[i].store(encode(F, @field(value, name)), .monotonic);
        }

        /// Any thread: the current parameters.
        pub fn load(self: *const Self) T {
            var out: T = undefined;
            inline for (info.field_names, info.field_types, 0..) |name, F, i| @field(out, name) = decode(F, self.cells[i].load(.monotonic));
            return out;
        }
    };
}

/// Checks that `M` is an insert module and returns nothing; a violation is a compile error that names the missing piece.
/// An insert module declares:
/// - `pub const Settings = struct { ... }`: the typed parameters (`Shared` field types), every field with a default;
/// - `pub const State = struct { ... }`: the audio thread's memory, every field with a default (an insert starts silent);
/// - `pub fn process(state: *State, settings: Settings, frames: []Frame, info: *const Info) void`;
/// - optionally `pub fn reset(state: *State) void`.
pub fn checkModule(comptime M: type) void {
    if (!@hasDecl(M, "Settings") or @TypeOf(M.Settings) != type) @compileError(@typeName(M) ++ " declares no `pub const Settings = struct`");
    if (!@hasDecl(M, "State") or @TypeOf(M.State) != type) @compileError(@typeName(M) ++ " declares no `pub const State = struct`");
    if (@typeInfo(M.Settings) != .@"struct") @compileError(@typeName(M) ++ ".Settings must be a struct");
    if (@typeInfo(M.State) != .@"struct") @compileError(@typeName(M) ++ ".State must be a struct");
    if (!@hasDecl(M, "process")) @compileError(@typeName(M) ++ " declares no `pub fn process(state: *State, settings: Settings, frames: []Frame, info: *const Info) void`");
    const Expect = fn (*M.State, M.Settings, []Frame, *const Info) void;
    if (@TypeOf(M.process) != Expect) @compileError(@typeName(M) ++ ".process must be `" ++ @typeName(Expect) ++ "`, it is `" ++ @typeName(@TypeOf(M.process)) ++ "`");
    if (@hasDecl(M, "reset") and @TypeOf(M.reset) != fn (*M.State) void)
        @compileError(@typeName(M) ++ ".reset must be `fn (*State) void`");
    _ = M.Settings{};
    _ = M.State{};
}

/// The vtable of `Bound(M)`, after `checkModule`.
pub fn vtableOf(comptime M: type) *const VTable {
    checkModule(M);
    const B = Bound(M);
    const table = comptime VTable{
        .process = B.processThunk,
        .reset = if (@hasDecl(M, "reset")) B.resetThunk else null,
        .tag = typeTag(M.Settings),
    };
    return &table;
}

/// One instance of an insert module: its shared settings and its audio state. It must not move or be freed while the
/// mixer holds it (until `Mixer.insertRemoved`).
pub fn Bound(comptime M: type) type {
    return struct {
        const Self = @This();
        pub const Settings = M.Settings;

        shared: Shared(M.Settings),
        state: M.State = .{},

        pub fn init(settings: M.Settings) Self {
            return .{ .shared = .init(settings) };
        }

        /// Game thread: changes one parameter, e.g. `lowpass.set(.cutoff_hz, 800)`.
        pub fn set(self: *Self, comptime field: Shared(M.Settings).Field, value: @FieldType(M.Settings, @tagName(field))) void {
            self.shared.set(field, value);
        }

        pub fn setAll(self: *Self, settings: M.Settings) void {
            self.shared.store(settings);
        }

        pub fn current(self: *const Self) M.Settings {
            return self.shared.load();
        }

        /// The record to hand `Mixer.addInsert`.
        pub fn insert(self: *Self) Insert {
            return .{ .ctx = self, .vtable = vtableOf(M) };
        }

        fn processThunk(ctx: *anyopaque, frames: []Frame, info: *const Info) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            M.process(&self.state, self.shared.load(), frames, info);
        }

        fn resetThunk(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            M.reset(&self.state);
        }
    };
}

/// Zeroes every non-finite sample of `frames` and returns whether any was. The mixer runs it after each insert.
pub fn sanitize(frames: []Frame) bool {
    var bad = false;
    for (frames) |*frame| {
        inline for (0..2) |ch| {
            if (!(@abs(frame[ch]) <= std.math.floatMax(f32))) {
                frame[ch] = 0;
                bad = true;
            }
        }
    }
    return bad;
}

test "Shared round-trips floats, bools, integers and enums, and sets one field at a time" {
    const Mode = enum(u8) { a, b, c };
    const S = struct { x: f32 = 1.5, on: bool = true, n: u32 = 7, k: i16 = -3, mode: Mode = .b };
    var shared: Shared(S) = .init(.{});
    try std.testing.expectEqual(S{}, shared.load());
    shared.set(.x, -2.25);
    shared.set(.k, -300);
    shared.set(.mode, .c);
    shared.set(.on, false);
    try std.testing.expectEqual(S{ .x = -2.25, .on = false, .n = 7, .k = -300, .mode = .c }, shared.load());
    shared.store(.{ .n = 9 });
    try std.testing.expectEqual(S{ .n = 9 }, shared.load());
}

test "sanitize zeroes NaN and infinities only" {
    var frames = [_]Frame{ .{ 0.5, std.math.nan(f32) }, .{ std.math.inf(f32), -std.math.inf(f32) }, .{ -0.25, 1e30 } };
    try std.testing.expect(sanitize(&frames));
    try std.testing.expectEqual(Frame{ 0.5, 0 }, frames[0]);
    try std.testing.expectEqual(Frame{ 0, 0 }, frames[1]);
    try std.testing.expectEqual(Frame{ -0.25, 1e30 }, frames[2]);
    try std.testing.expect(!sanitize(&frames));
}

test "vtableOf adapts a module and its shared settings" {
    const Gain = struct {
        pub const Settings = struct { gain: f32 = 0.5 };
        pub const State = struct { calls: u32 = 0 };
        pub fn process(state: *State, settings: Settings, frames: []Frame, _: *const Info) void {
            state.calls += 1;
            for (frames) |*f| {
                f[0] *= settings.gain;
                f[1] *= settings.gain;
            }
        }
        pub fn reset(state: *State) void {
            state.calls = 0;
        }
    };
    var bound = Bound(Gain).init(.{});
    const ins = bound.insert();
    var frames = [_]Frame{ .{ 1, -1 }, .{ 0.5, 0.5 } };
    const info: Info = .{ .sample_rate = 48_000, .bus = 0 };
    ins.vtable.process(ins.ctx, &frames, &info);
    try std.testing.expectEqual(Frame{ 0.5, -0.5 }, frames[0]);
    bound.set(.gain, 2);
    ins.vtable.process(ins.ctx, &frames, &info);
    try std.testing.expectEqual(Frame{ 1, -1 }, frames[0]);
    try std.testing.expectEqual(@as(u32, 2), bound.state.calls);
    ins.vtable.reset.?(ins.ctx);
    try std.testing.expectEqual(@as(u32, 0), bound.state.calls);
    try std.testing.expectEqual(typeTag(Gain.Settings), ins.vtable.tag);
}
