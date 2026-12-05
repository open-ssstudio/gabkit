//! Build-time helper: `macho-pad-text IN OUT` copies a 64-bit Mach-O executable and rounds the `__TEXT` segment's size up to
//! 16 KiB. Zig's Mach-O linker ends `__TEXT` at its last byte, and an iPhone's kernel refuses such a binary at launch
//! ("Launchd job spawn failed", error 85); the simulator and macOS accept it (a Zig linker issue, drafted in
//! artifacts/zig-issue-macho-text.md). The bytes up to the next segment are already zero padding, so only the two size fields
//! change. The bundle step signs the result afterwards.
const std = @import("std");

const page = 16384;
const lc_segment_64 = 0x19;
const header_size = 32;
const segment_size = 72;

pub const Error = error{ NotMachO64, BadLoadCommand, NoTextSegment, NoRoomToPad };

/// What `pad` found, for the message of a failure.
pub const Diagnostic = struct {
    filesize: u64 = 0,
    new_filesize: u64 = 0,
    next_fileoff: u64 = 0,
    vmsize: u64 = 0,
    new_vmsize: u64 = 0,
    next_vmaddr: u64 = 0,
};

const Segment = struct { at: usize, name: []const u8, vmaddr: u64, vmsize: u64, fileoff: u64, filesize: u64 };

fn read64(bytes: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, bytes[at..][0..8], .little);
}

/// The next segment command at or after `at.*`, advancing `at`. Null at the end of the load commands.
fn nextSegment(bytes: []const u8, at: *usize, end: usize) Error!?Segment {
    while (at.* < end) {
        const start = at.*;
        if (end - start < 8) return error.BadLoadCommand;
        const cmd = std.mem.readInt(u32, bytes[start..][0..4], .little);
        const size = std.mem.readInt(u32, bytes[start + 4 ..][0..4], .little);
        if (size < 8 or size > end - start) return error.BadLoadCommand;
        at.* = start + size;
        if (cmd != lc_segment_64) continue;
        if (size < segment_size) return error.BadLoadCommand;
        return .{
            .at = start,
            .name = std.mem.sliceTo(bytes[start + 8 ..][0..16], 0),
            .vmaddr = read64(bytes, start + 24),
            .vmsize = read64(bytes, start + 32),
            .fileoff = read64(bytes, start + 40),
            .filesize = read64(bytes, start + 48),
        };
    }
    return null;
}

/// Rounds `__TEXT`'s `vmsize` and `filesize` in `bytes` (a whole Mach-O file) up to 16 KiB. A segment already aligned is left
/// alone. Fails with `NoRoomToPad` when the padded segment would run into the next one in the file or in memory.
pub fn pad(bytes: []u8, diagnostic: *Diagnostic) Error!void {
    if (bytes.len < header_size or std.mem.readInt(u32, bytes[0..4], .little) != 0xfeedfacf) return error.NotMachO64;
    const sizeofcmds = std.mem.readInt(u32, bytes[20..24], .little);
    if (sizeofcmds > bytes.len - header_size) return error.BadLoadCommand;
    const end = header_size + @as(usize, sizeofcmds);

    var at: usize = header_size;
    const text = while (try nextSegment(bytes, &at, end)) |segment| {
        if (std.mem.eql(u8, segment.name, "__TEXT")) break segment;
    } else return error.NoTextSegment;

    const new_filesize = std.mem.alignForward(u64, text.filesize, page);
    const new_vmsize = std.mem.alignForward(u64, text.vmsize, page);
    if (new_filesize == text.filesize and new_vmsize == text.vmsize) return;

    var next_fileoff: u64 = bytes.len;
    var next_vmaddr: u64 = std.math.maxInt(u64);
    at = header_size;
    while (try nextSegment(bytes, &at, end)) |segment| {
        if (segment.at == text.at) continue;
        if (segment.fileoff > text.fileoff) next_fileoff = @min(next_fileoff, segment.fileoff);
        if (segment.vmaddr > text.vmaddr) next_vmaddr = @min(next_vmaddr, segment.vmaddr);
    }
    diagnostic.* = .{
        .filesize = text.filesize,
        .new_filesize = new_filesize,
        .next_fileoff = next_fileoff,
        .vmsize = text.vmsize,
        .new_vmsize = new_vmsize,
        .next_vmaddr = next_vmaddr,
    };
    if (text.fileoff + new_filesize > next_fileoff or text.vmaddr + new_vmsize > next_vmaddr) return error.NoRoomToPad;
    std.mem.writeInt(u64, bytes[text.at + 32 ..][0..8], new_vmsize, .little);
    std.mem.writeInt(u64, bytes[text.at + 48 ..][0..8], new_filesize, .little);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) {
        std.debug.print("usage: macho-pad-text IN OUT\n", .{});
        return error.MissingArguments;
    }
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.readFileAlloc(io, args[1], a, .limited(1 << 30));
    var diagnostic: Diagnostic = .{};
    pad(file, &diagnostic) catch |failure| {
        switch (failure) {
            error.NoRoomToPad => std.debug.print(
                "{s}: __TEXT filesize {d} -> {d}, vmsize {d} -> {d}, next segment at file offset {d}, address {x}\n",
                .{ args[1], diagnostic.filesize, diagnostic.new_filesize, diagnostic.vmsize, diagnostic.new_vmsize, diagnostic.next_fileoff, diagnostic.next_vmaddr },
            ),
            else => std.debug.print("{s}: {s}\n", .{ args[1], @errorName(failure) }),
        }
        return failure;
    };
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = file, .flags = .{ .permissions = .executable_file } });
}

/// A small Mach-O: header, `__PAGEZERO`, `__TEXT` and `__LINKEDIT` (as Zig links them, with `__TEXT` unaligned).
fn synthetic(buf: []u8, text_size: u64, linkedit_fileoff: u64, linkedit_vmaddr: u64) void {
    @memset(buf, 0);
    std.mem.writeInt(u32, buf[0..4], 0xfeedfacf, .little);
    std.mem.writeInt(u32, buf[16..20], 3, .little);
    std.mem.writeInt(u32, buf[20..24], 3 * segment_size, .little);
    const segments = [_]struct { name: []const u8, vmaddr: u64, vmsize: u64, fileoff: u64, filesize: u64 }{
        .{ .name = "__PAGEZERO", .vmaddr = 0, .vmsize = 0x100000000, .fileoff = 0, .filesize = 0 },
        .{ .name = "__TEXT", .vmaddr = 0x100000000, .vmsize = text_size, .fileoff = 0, .filesize = text_size },
        .{ .name = "__LINKEDIT", .vmaddr = linkedit_vmaddr, .vmsize = page, .fileoff = linkedit_fileoff, .filesize = 100 },
    };
    for (segments, 0..) |s, i| {
        const at = header_size + i * segment_size;
        std.mem.writeInt(u32, buf[at..][0..4], lc_segment_64, .little);
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], segment_size, .little);
        @memcpy(buf[at + 8 ..][0..s.name.len], s.name);
        std.mem.writeInt(u64, buf[at + 24 ..][0..8], s.vmaddr, .little);
        std.mem.writeInt(u64, buf[at + 32 ..][0..8], s.vmsize, .little);
        std.mem.writeInt(u64, buf[at + 40 ..][0..8], s.fileoff, .little);
        std.mem.writeInt(u64, buf[at + 48 ..][0..8], s.filesize, .little);
    }
}

fn textSizes(buf: []const u8) [2]u64 {
    const at = header_size + segment_size;
    return .{ read64(buf, at + 32), read64(buf, at + 48) };
}

test "an unaligned __TEXT is rounded up to the page" {
    var buf: [40000]u8 = undefined;
    synthetic(&buf, 0x4098, 32768, 0x100008000);
    var diagnostic: Diagnostic = .{};
    try pad(&buf, &diagnostic);
    try std.testing.expectEqual([2]u64{ 0x8000, 0x8000 }, textSizes(&buf));
}

test "an aligned __TEXT is left alone" {
    var buf: [40000]u8 = undefined;
    synthetic(&buf, 0x8000, 32768, 0x100008000);
    var diagnostic: Diagnostic = .{};
    try pad(&buf, &diagnostic);
    try std.testing.expectEqual([2]u64{ 0x8000, 0x8000 }, textSizes(&buf));
}

test "padding that would run into the next segment is refused" {
    var buf: [40000]u8 = undefined;
    synthetic(&buf, 0x4098, 0x4100, 0x100004100);
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.NoRoomToPad, pad(&buf, &diagnostic));
    try std.testing.expectEqual(@as(u64, 0x4100), diagnostic.next_fileoff);
    try std.testing.expectEqual([2]u64{ 0x4098, 0x4098 }, textSizes(&buf));
    // Room in the file but not in memory.
    synthetic(&buf, 0x4098, 32768, 0x100004100);
    try std.testing.expectError(error.NoRoomToPad, pad(&buf, &diagnostic));
}

test "a file that is not a 64-bit Mach-O is refused" {
    var diagnostic: Diagnostic = .{};
    var text = "not a Mach-O file at all, but longer than the header".*;
    try std.testing.expectError(error.NotMachO64, pad(&text, &diagnostic));
    var short = [_]u8{ 0xcf, 0xfa, 0xed, 0xfe };
    try std.testing.expectError(error.NotMachO64, pad(&short, &diagnostic));
}

test "a broken load command is an error, not a panic" {
    var buf: [40000]u8 = undefined;
    var diagnostic: Diagnostic = .{};
    synthetic(&buf, 0x4098, 32768, 0x100008000);
    std.mem.writeInt(u32, buf[header_size + 4 ..][0..4], 0, .little);
    try std.testing.expectError(error.BadLoadCommand, pad(&buf, &diagnostic));
    synthetic(&buf, 0x4098, 32768, 0x100008000);
    std.mem.writeInt(u32, buf[header_size + 4 ..][0..4], 40, .little);
    try std.testing.expectError(error.BadLoadCommand, pad(&buf, &diagnostic));
    synthetic(&buf, 0x4098, 32768, 0x100008000);
    std.mem.writeInt(u32, buf[20..24], 0xffff0000, .little);
    try std.testing.expectError(error.BadLoadCommand, pad(&buf, &diagnostic));
    synthetic(&buf, 0x4098, 32768, 0x100008000);
    std.mem.writeInt(u32, buf[header_size + 4 ..][0..4], 0x10000, .little);
    try std.testing.expectError(error.BadLoadCommand, pad(&buf, &diagnostic));
}

test "a file without __TEXT is refused" {
    var buf: [40000]u8 = undefined;
    var diagnostic: Diagnostic = .{};
    synthetic(&buf, 0x4098, 32768, 0x100008000);
    @memcpy(buf[header_size + segment_size + 8 ..][0..6], "__TEXX");
    try std.testing.expectError(error.NoTextSegment, pad(&buf, &diagnostic));
}
