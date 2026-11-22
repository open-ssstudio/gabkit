//! Connects a GabKit `loc` catalog to the UI's `Localize` hook without either package importing the other.
//!
//! `Catalog` is duck-typed: any type with `find(name) ?u32`, `entryCount()`, `name(id)`, `markupOf(id)`, `noteUse(id)` and
//! `textByName(name)` (GabKit's `loc.Catalog` is one). The bridge parses each entry's GKRT markup once per language
//! switch, with the game's own `rich.Names`, and retains the encoded wire. `lookupRich` then hands the tree a retained
//! slice, so a frame never parses or allocates. An entry whose markup the names reject has no wire and the tree uses
//! the source baked into the screen.
//!
//! Lifetime is safe by construction. The bridge owns the set of screens it localizes: a screen is localized only
//! through `attach`, and every language switch (`switchTo`) first builds the complete new state, then re-localizes
//! every attached screen (which drops the screen's cached wires), and only then frees the old state. A switch that
//! runs out of memory leaves the old language fully working. The bridge value can move; the state screens point at
//! lives behind one heap pointer (`Core`). Like the catalog, a bridge is used by one thread at a time.
//!
//! Rules for callers: `attach` is the only way to localize a screen with this bridge; never call `Screen.setLocale`
//! with a bridge's lookup or copy `runtime.localize` to another tree, because a switch would not reach it and would
//! free what it uses. A screen must be detached (or the bridge deinit'd) before `Screen.deinit`; in Zig that means
//! `defer screen.deinit()` first and `defer bridge.deinit()` after it. `Screen.localizer` records the attachment and
//! `Screen.deinit` asserts it is null in safe builds.

const std = @import("std");
const text_api = @import("gk_ui_text_api");
const tree = @import("tree.zig");
const host = @import("host.zig");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.gk_loc_bridge);

pub fn LocBridge(comptime Catalog: type) type {
    return struct {
        const Self = @This();
        const dev = std.debug.runtime_safety;

        /// Everything a screen's `Localize` points at. One allocation per language switch, owned by its own arena.
        const State = struct {
            arena: std.heap.ArenaAllocator,
            catalog: *Catalog,
            names: text_api.rich.Names,
            /// Copied: `Screen.setLocale` keeps the tag until the next locale change.
            language: []const u8,
            rtl: bool,
            /// One slot per entry id; null where the markup does not parse against `names`.
            wires: []const ?[]const u8,
            rejected: u32,
            /// The last 16 `rich_key` names that are not in the catalog, so each is logged once (dev builds).
            unknown: [16]u64 = @splat(0),
            unknown_next: u8 = 0,

            fn localize(s: *State) tree.Localize {
                return .{ .ptr = s, .lookup = lookup, .lookupRich = lookupRich };
            }

            fn lookup(ptr: *anyopaque, key: []const u8) []const u8 {
                const s: *State = @ptrCast(@alignCast(ptr));
                return s.catalog.textByName(key);
            }

            fn lookupRich(ptr: *anyopaque, key: []const u8) ?[]const u8 {
                const s: *State = @ptrCast(@alignCast(ptr));
                const id = s.catalog.find(key) orelse {
                    if (dev) s.noteUnknown(key);
                    return null;
                };
                s.catalog.noteUse(id);
                return s.wires[id];
            }

            fn noteUnknown(s: *State, key: []const u8) void {
                const h = std.hash.Wyhash.hash(0, key) | 1;
                for (s.unknown) |k| if (k == h) return;
                s.unknown[s.unknown_next] = h;
                s.unknown_next = (s.unknown_next + 1) % @as(u8, s.unknown.len);
                log.warn("rich_key '{s}' is not in the catalog; using the screen's baked source", .{key});
            }
        };

        /// Everything the bridge owns, behind one heap pointer: the bridge value may move, and screens record this
        /// pointer as their `localizer`.
        const Core = struct {
            gpa: Allocator,
            state: *State,
            /// The screens this bridge localizes. Grows at `attach`, never during a frame or a switch.
            screens: std.ArrayList(*host.Screen) = .empty,
        };

        core: *Core,

        /// Parse `catalog` against `names` and make it the current language. `names` and the catalog must outlive the
        /// bridge (or the next `switchTo`). No screen is localized until `attach`.
        pub fn init(gpa: Allocator, catalog: *Catalog, tag: []const u8, rtl: bool, names: text_api.rich.Names) Allocator.Error!Self {
            const core = try gpa.create(Core);
            errdefer gpa.destroy(core);
            core.* = .{ .gpa = gpa, .state = try build(gpa, catalog, tag, rtl, names) };
            return .{ .core = core };
        }

        /// Resets every attached screen to no locale, then frees everything. Do this before the screens are deinit'd:
        /// `defer` the screens first and the bridge after them, so the bridge goes first.
        pub fn deinit(self: *Self) void {
            const core = self.core;
            for (core.screens.items) |screen| {
                screen.setLocale("", false, null);
                screen.localizer = null;
            }
            core.screens.deinit(core.gpa);
            freeState(core.state);
            core.gpa.destroy(core);
            self.* = undefined;
        }

        /// Localize `screen` with the current language and remember it, so later switches reach it. This is the only
        /// way to localize a screen with this bridge; do not copy `runtime.localize` to another tree. Attaching an
        /// attached screen applies the language again. The screen must stay alive and in place until `detach`, and
        /// `attach` fails an assertion for a screen attached to a different bridge.
        pub fn attach(self: *Self, screen: *host.Screen) Allocator.Error!void {
            const core = self.core;
            std.debug.assert(screen.localizer == null or screen.localizer == @as(?*anyopaque, core));
            if (screen.localizer == null) {
                try core.screens.append(core.gpa, screen);
                screen.localizer = core;
            }
            self.apply(screen);
        }

        /// Stop localizing `screen` and reset it to no locale (its text shows keys and baked sources). Call before
        /// `screen.deinit()`. Detaching a screen that is not attached to this bridge does nothing. Allocates nothing.
        pub fn detach(self: *Self, screen: *host.Screen) void {
            const core = self.core;
            for (core.screens.items, 0..) |s, i| if (s == screen) {
                _ = core.screens.swapRemove(i);
                screen.setLocale("", false, null);
                screen.localizer = null;
                return;
            };
        }

        /// Switch every attached screen to `catalog` (a catalog of the same bake, so ids and the schema match).
        /// The new language is parsed first into its own storage; on `error.OutOfMemory` nothing has changed and the
        /// current language keeps working. Afterwards the old storage is freed: no screen still refers to it.
        pub fn switchTo(self: *Self, catalog: *Catalog, tag: []const u8, rtl: bool) Allocator.Error!void {
            const core = self.core;
            const next = try build(core.gpa, catalog, tag, rtl, core.state.names);
            const old = core.state;
            core.state = next;
            for (core.screens.items) |screen| self.apply(screen);
            freeState(old);
        }

        /// Entries of the current language whose markup the names rejected (they use the screen's baked source).
        pub fn rejected(self: *const Self) u32 {
            return self.core.state.rejected;
        }

        pub fn language(self: *const Self) []const u8 {
            return self.core.state.language;
        }

        fn apply(self: *Self, screen: *host.Screen) void {
            // The lookup pointer differs per state, so `Screen.setLocale` always refreshes the screen's text.
            const state = self.core.state;
            screen.setLocale(state.language, state.rtl, state.localize());
        }

        fn freeState(state: *State) void {
            var arena = state.arena;
            arena.deinit();
        }

        fn build(gpa: Allocator, catalog: *Catalog, tag: []const u8, rtl: bool, names: text_api.rich.Names) Allocator.Error!*State {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const state = try a.create(State);
            const count = catalog.entryCount();
            const wires = try a.alloc(?[]const u8, count);
            var rejected_count: u32 = 0;
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            for (wires, 0..) |*slot, i| {
                _ = scratch.reset(.retain_capacity);
                slot.* = null;
                const id: u32 = @intCast(i);
                switch (try encode(scratch.allocator(), catalog.markupOf(id), names)) {
                    .wire => |wire| slot.* = try a.dupe(u8, wire),
                    .rejected => |why| {
                        rejected_count += 1;
                        if (dev) log.warn("entry '{s}' is rejected by the rich-text names ({s} at byte {d}); its screens use the baked source", .{
                            catalog.name(id), why.reason, why.offset,
                        });
                    },
                }
            }
            state.* = .{
                .arena = undefined,
                .catalog = catalog,
                .names = names,
                .language = try a.dupe(u8, tag),
                .rtl = rtl,
                .wires = wires,
                .rejected = rejected_count,
            };
            state.arena = arena;
            return state;
        }

        const Encoded = union(enum) {
            wire: []const u8,
            rejected: struct { reason: []const u8, offset: usize },
        };

        fn encode(arena: Allocator, markup: []const u8, names: text_api.rich.Names) Allocator.Error!Encoded {
            const compare = text_api.rich_compare;
            var issues: std.ArrayList(compare.Issue) = .empty;
            const checked = compare.checkMarkup(arena, markup, names, .source, &issues) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .rejected = .{ .reason = @errorName(err), .offset = 0 } },
            };
            for (issues.items) |issue| if (!issue.isWarning()) return .{ .rejected = .{
                .reason = switch (issue.problem) {
                    .markup => |reason| @tagName(reason),
                    else => @tagName(issue.problem),
                },
                .offset = issue.offset,
            } };
            const parsed = checked.parsed orelse return .{ .rejected = .{ .reason = "unparsable", .offset = 0 } };
            const wire = compare.encodeAlone(arena, parsed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .rejected = .{ .reason = @errorName(err), .offset = 0 } },
            };
            return .{ .wire = wire };
        }
    };
}
