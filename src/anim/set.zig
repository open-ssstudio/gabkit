const std = @import("std");
const builtin = @import("builtin");

pub const Alpha = enum(u32) { premultiplied, straight };
pub const Loop = enum(u32) { loop, once, ping_pong };

// Wire fields use integers for discriminants so the validator can safely read any bit pattern.
pub const Page = extern struct { width: u16, height: u16, alpha: u32 };
pub const Region = extern struct {
    page: u16,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    trim_x: u16,
    trim_y: u16,
    source_w: u16,
    source_h: u16,
    reserved: u16 = 0,
    pivot_x: f32,
    pivot_y: f32,
};
pub const Clip = extern struct {
    first_frame: u32,
    total_ms: u32,
    loop_mode: u32,
    cycle_events: u32,
    id: u16,
    frame_count: u16,
};
pub const Frame = extern struct {
    duration_ms: u32,
    first_event: u32,
    event_count: u16,
    region: u16,
};
pub const Event = extern struct { frame: u16, id: u16 };
pub const Name = extern struct { offset: u32, len: u32 };
pub const Header = extern struct {
    pub const signature = "GKSS";
    pub const current_version = 1;

    magic: [4]u8 = signature.*,
    version: u16 = current_version,
    header_size: u16 = @sizeOf(Header),
    total_size: u32,
    pages: u32,
    regions: u32,
    clips: u32,
    frames: u32,
    events: u32,
    event_names: u32,
    strings: u32,
};

comptime {
    if (@sizeOf(Header) != 40 or @sizeOf(Page) != 8 or @sizeOf(Region) != 28 or
        @sizeOf(Clip) != 20 or @sizeOf(Frame) != 12 or @sizeOf(Event) != 4 or @sizeOf(Name) != 8)
        @compileError("GKSS layout changed");
}

pub const SpriteSet = struct {
    pages: []const Page,
    regions: []const Region,
    clips: []const Clip,
    frames: []const Frame,
    events: []const Event,
    clip_names: []const Name,
    event_names: []const Name,
    strings: []const u8,

    pub const LoadError = error{ InvalidBlob, VersionMismatch, UnsupportedEndian };

    /// The immutable bytes must remain alive for the lifetime of the view.
    pub fn load(bytes: []const u8) LoadError!SpriteSet {
        if (builtin.target.cpu.arch.endian() != .little) return error.UnsupportedEndian;
        if (@intFromPtr(bytes.ptr) % 4 != 0 or bytes.len < @sizeOf(Header)) return error.InvalidBlob;
        const header = std.mem.bytesAsValue(Header, bytes[0..@sizeOf(Header)]);
        if (!std.mem.eql(u8, &header.magic, Header.signature)) return error.InvalidBlob;
        if (header.version != Header.current_version) return error.VersionMismatch;
        if (header.header_size != @sizeOf(Header) or header.total_size != bytes.len) return error.InvalidBlob;
        const id_limit = std.math.maxInt(u16) + 1;
        if (header.pages == 0 or header.pages > id_limit or header.regions == 0 or header.regions > id_limit or
            header.clips == 0 or header.clips > id_limit or header.event_names > id_limit) return error.InvalidBlob;

        var tail = bytes[@sizeOf(Header)..];
        const set: SpriteSet = .{
            .pages = try take(Page, &tail, header.pages),
            .regions = try take(Region, &tail, header.regions),
            .clips = try take(Clip, &tail, header.clips),
            .frames = try take(Frame, &tail, header.frames),
            .events = try take(Event, &tail, header.events),
            .clip_names = try take(Name, &tail, header.clips),
            .event_names = try take(Name, &tail, header.event_names),
            .strings = tail,
        };
        if (set.strings.len != header.strings) return error.InvalidBlob;
        for (set.pages) |page| {
            if (page.width == 0 or page.height == 0 or page.alpha > @backingInt(Alpha.straight)) return error.InvalidBlob;
        }
        for (set.regions) |region| {
            if (region.page >= set.pages.len or region.w == 0 or region.h == 0 or region.reserved != 0 or
                !std.math.isFinite(region.pivot_x) or !std.math.isFinite(region.pivot_y)) return error.InvalidBlob;
            const page = set.pages[region.page];
            if (@as(u32, region.x) + region.w > page.width or @as(u32, region.y) + region.h > page.height or
                @as(u32, region.trim_x) + region.w > region.source_w or
                @as(u32, region.trim_y) + region.h > region.source_h) return error.InvalidBlob;
        }
        var next_frame: usize = 0;
        var next_event: usize = 0;
        for (set.clips, 0..) |clip, id| {
            if (clip.id != id or clip.loop_mode > @backingInt(Loop.ping_pong) or clip.frame_count == 0 or
                clip.first_frame != next_frame or clip.frame_count > set.frames.len - next_frame) return error.InvalidBlob;
            var total: u64 = 0;
            var cycle_events: u64 = 0;
            for (set.frames[next_frame..][0..clip.frame_count], 0..) |frame, index| {
                if (frame.duration_ms == 0 or frame.region >= set.regions.len or frame.first_event != next_event or
                    frame.event_count > set.events.len - next_event) return error.InvalidBlob;
                for (set.events[next_event..][0..frame.event_count]) |event| {
                    if (event.frame != index or event.id >= set.event_names.len) return error.InvalidBlob;
                }
                total += frame.duration_ms;
                cycle_events += frame.event_count;
                if (clip.loop_mode == @backingInt(Loop.ping_pong) and index != 0 and index + 1 < clip.frame_count)
                    cycle_events += frame.event_count;
                next_event += frame.event_count;
            }
            if (total != clip.total_ms or cycle_events != clip.cycle_events) return error.InvalidBlob;
            next_frame += clip.frame_count;
        }
        if (next_frame != set.frames.len or next_event != set.events.len) return error.InvalidBlob;
        var next_name: usize = 0;
        for ([_][]const Name{ set.clip_names, set.event_names }) |names| {
            for (names) |name| {
                if (name.offset != next_name or name.len == 0 or name.len > set.strings.len - next_name or
                    !std.unicode.utf8ValidateSlice(set.strings[next_name..][0..name.len])) return error.InvalidBlob;
                next_name += name.len;
            }
        }
        if (next_name != set.strings.len) return error.InvalidBlob;
        return set;
    }

    fn take(comptime T: type, tail: *[]const u8, count: u32) LoadError![]const T {
        if (count > tail.len / @sizeOf(T)) return error.InvalidBlob;
        const len = @as(usize, count) * @sizeOf(T);
        const rows = std.mem.bytesAsSlice(T, @as([]align(@alignOf(T)) const u8, @alignCast(tail.*[0..len])));
        tail.* = tail.*[len..];
        return rows;
    }

    pub fn nameText(set: SpriteSet, name: Name) []const u8 {
        return set.strings[name.offset..][0..name.len];
    }

    pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
    pub const Quad = struct { page: u16, src: Rect, dst: Rect };
    pub const Placement = struct {
        x: f32,
        y: f32,
        /// Nonnegative magnification. Use flip_x for mirroring.
        scale: f32 = 1,
        flip_x: bool = false,
    };

    /// Index must belong to this set. Flipping encodes reversed UVs as a negative source width.
    pub fn quad(set: SpriteSet, index: u16, at: Placement) Quad {
        const r = set.regions[index];
        const w: f32 = @floatFromInt(r.w);
        const h: f32 = @floatFromInt(r.h);
        const x: f32 = @floatFromInt(r.x);
        const left = @as(f32, @floatFromInt(r.trim_x)) - r.pivot_x;
        return .{
            .page = r.page,
            .src = .{ .x = if (at.flip_x) x + w else x, .y = @floatFromInt(r.y), .w = if (at.flip_x) -w else w, .h = h },
            .dst = .{
                .x = at.x + (if (at.flip_x) -left - w else left) * at.scale,
                .y = at.y + (@as(f32, @floatFromInt(r.trim_y)) - r.pivot_y) * at.scale,
                .w = w * at.scale,
                .h = h * at.scale,
            },
        };
    }
};
