//! Strips an ELF64 file the way `strip --strip-all` does: it keeps the file up to the end of the last segment the loader maps,
//! and drops the rest (debug info, the symbol table, comments) and the section header table. The program headers, the build ID
//! note and the unwind tables are in segments, so they stay. `addGame` uses it for the installed binary of a hardened release,
//! because `zig objcopy` is not implemented in Zig 0.17. Usage: `gk-strip IN OUT`.
const std = @import("std");
const builtin = @import("builtin");

// ELF64, little endian: the fields this tool reads, in the order of the specification.
const Ehdr = extern struct {
    ident: [16]u8,
    type: u16,
    machine: u16,
    version: u32,
    entry: u64,
    phoff: u64,
    shoff: u64,
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,
};
const Phdr = extern struct { type: u32, flags: u32, offset: u64, vaddr: u64, paddr: u64, filesz: u64, memsz: u64, @"align": u64 };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 3) {
        std.debug.print("usage: gk-strip IN OUT\n", .{});
        std.process.exit(1);
    }
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.readFileAlloc(io, argv[1], arena, .limited(1 << 30));
    const output = strip(arena, input) catch |failure| {
        std.debug.print("gk-strip: {s}: {s}\n", .{ argv[1], @errorName(failure) });
        std.process.exit(2);
    };
    try cwd.writeFile(io, .{ .sub_path = argv[2], .data = output, .flags = .{ .permissions = .executable_file } });
}

/// The stripped copy of `input`.
pub fn strip(arena: std.mem.Allocator, input: []const u8) error{ NotElf64, UnsupportedLayout, OutOfMemory }![]u8 {
    if (input.len < @sizeOf(Ehdr) or !std.mem.eql(u8, input[0..4], "\x7fELF") or input[4] != 2 or input[5] != 1)
        return error.NotElf64;
    var header = std.mem.bytesToValue(Ehdr, input[0..@sizeOf(Ehdr)]);
    if (header.phentsize != @sizeOf(Phdr) or header.phoff + @as(u64, header.phnum) * @sizeOf(Phdr) > input.len) return error.UnsupportedLayout;
    var keep_end: u64 = header.phoff + @as(u64, header.phnum) * @sizeOf(Phdr);
    for (0..header.phnum) |i| {
        const ph = std.mem.bytesToValue(Phdr, input[header.phoff + i * @sizeOf(Phdr) ..][0..@sizeOf(Phdr)]);
        keep_end = @max(keep_end, ph.offset + ph.filesz);
    }
    if (keep_end > input.len) return error.UnsupportedLayout;
    const out = try arena.dupe(u8, input[0..keep_end]);
    header.shoff = 0;
    header.shnum = 0;
    header.shstrndx = 0;
    @memcpy(out[0..@sizeOf(Ehdr)], std.mem.asBytes(&header));
    return out;
}

test "strip keeps every loaded segment and the build ID, and drops the section headers and what follows the last segment" {
    // The test strips its own executable, which is an ELF file on Linux only.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self_exe = try std.process.executablePathAlloc(std.testing.io, arena);
    const input = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, self_exe, arena, .limited(1 << 30));
    const output = try strip(arena, input);
    try std.testing.expect(output.len < input.len);
    const header = std.mem.bytesToValue(Ehdr, output[0..@sizeOf(Ehdr)]);
    try std.testing.expectEqual(@as(u16, 0), header.shnum);
    try std.testing.expectEqual(@as(u64, 0), header.shoff);
    for (0..header.phnum) |i| {
        const ph = std.mem.bytesToValue(Phdr, output[header.phoff + i * @sizeOf(Phdr) ..][0..@sizeOf(Phdr)]);
        const end = ph.offset + ph.filesz;
        try std.testing.expect(end <= output.len);
        // The ELF header changed (no section headers); everything the loader maps is as it was.
        const from = @max(ph.offset, @sizeOf(Ehdr));
        if (end > from) try std.testing.expectEqualSlices(u8, input[from..end], output[from..end]);
    }
}
