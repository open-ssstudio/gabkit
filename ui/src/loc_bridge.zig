//! Connects a GabKit `loc` catalog to the UI's `Localize` hook without either package importing the other.
//!
//! `Catalog` is duck-typed: any type with `find(name) ?Id`, `entryCount()`, `markupOf(id)`, `textByName(name)` and
//! `Id` (GabKit's `loc.Catalog` is one). The bridge parses each entry's GKRT markup once, at `init`/`retarget`, with the
//! game's own `rich.Names`, and retains the encoded wire. `lookupRich` then hands the tree a retained slice, so a frame
//! never parses or allocates. An entry whose markup fails to parse against the names has no wire and the tree
//! uses the source baked into the screen.

const std = @import("std");
const text_api = @import("gk_ui_text_api");
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;

pub fn LocBridge(comptime Catalog: type) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        catalog: *Catalog,
        names: text_api.rich.Names,
        /// One slot per entry id; null where the markup does not parse.
        wires: []?[]const u8 = &.{},
        storage: std.heap.ArenaAllocator,
        /// Entries whose markup failed against `names`, for diagnostics.
        rejected: u32 = 0,

        pub fn init(gpa: Allocator, catalog: *Catalog, names: text_api.rich.Names) Allocator.Error!Self {
            var self: Self = .{ .gpa = gpa, .catalog = catalog, .names = names, .storage = .init(gpa) };
            errdefer self.storage.deinit();
            try self.parseAll();
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.storage.deinit();
            self.* = undefined;
        }

        /// Point the bridge at another locale's catalog (same schema). Call `Screen.setLocale` with `localize()`
        /// afterwards so open screens re-resolve their text. Wires of the previous catalog are released.
        pub fn retarget(self: *Self, catalog: *Catalog) Allocator.Error!void {
            self.catalog = catalog;
            _ = self.storage.reset(.free_all);
            self.wires = &.{};
            try self.parseAll();
        }

        /// The hook for `Screen.setLocale`. The returned value points at `self`, which must not move.
        pub fn localize(self: *Self) tree.Localize {
            return .{ .ptr = self, .lookup = lookup, .lookupRich = lookupRich };
        }

        fn parseAll(self: *Self) Allocator.Error!void {
            const count = self.catalog.entryCount();
            const a = self.storage.allocator();
            const wires = try a.alloc(?[]const u8, count);
            self.rejected = 0;
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            for (wires, 0..) |*slot, i| {
                _ = scratch.reset(.retain_capacity);
                slot.* = null;
                const markup = self.catalog.markupOf(@intCast(i));
                const wire = encode(scratch.allocator(), markup, self.names) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Rejected => {
                        self.rejected += 1;
                        continue;
                    },
                };
                slot.* = try a.dupe(u8, wire);
            }
            self.wires = wires;
        }

        fn encode(arena: Allocator, markup: []const u8, names: text_api.rich.Names) error{ OutOfMemory, Rejected }![]const u8 {
            const compare = text_api.rich_compare;
            var issues: std.ArrayList(compare.Issue) = .empty;
            const checked = compare.checkMarkup(arena, markup, names, .source, &issues) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Rejected,
            };
            for (issues.items) |issue| if (!issue.isWarning()) return error.Rejected;
            const parsed = checked.parsed orelse return error.Rejected;
            return compare.encodeAlone(arena, parsed) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Rejected,
            };
        }

        fn lookup(ptr: *anyopaque, key: []const u8) []const u8 {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.catalog.textByName(key);
        }

        fn lookupRich(ptr: *anyopaque, key: []const u8) ?[]const u8 {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const id = self.catalog.find(key) orelse return null;
            return self.wires[id];
        }
    };
}
