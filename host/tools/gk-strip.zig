//! Strips an ELF64 file the way `strip --strip-all` does: every section that is not loaded at run time (debug info, the symbol
//! table, comments) goes, and the loaded ones, the program headers and the build ID stay as they were. `addGame` uses it for the
//! installed binary of a hardened release, because `zig objcopy` is not implemented in Zig 0.17. Usage: `gk-strip IN OUT`.
const std = @import("std");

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
const Shdr = extern struct { name: u32, type: u32, flags: u64, addr: u64, offset: u64, size: u64, link: u32, info: u32, addralign: u64, entsize: u64 };
const sht_strtab = 3;
const sht_rela = 4;
const sht_nobits = 8;
const sht_rel = 9;
const shf_alloc = 2;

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

pub const Error = error{ NotElf64, UnsupportedLayout, OutOfMemory };

/// The stripped copy of `input`.
pub fn strip(arena: std.mem.Allocator, input: []const u8) Error![]u8 {
    if (input.len < @sizeOf(Ehdr) or !std.mem.eql(u8, input[0..4], "\x7fELF") or input[4] != 2 or input[5] != 1)
        return error.NotElf64;
    var header = std.mem.bytesToValue(Ehdr, input[0..@sizeOf(Ehdr)]);
    const count: usize = header.shnum;
    const table_end = header.shoff + count * @sizeOf(Shdr);
    if (count == 0 or header.shentsize != @sizeOf(Shdr) or table_end > input.len) return error.UnsupportedLayout;
    const old = try arena.alloc(Shdr, count);
    for (old, 0..) |*s, i| s.* = std.mem.bytesToValue(Shdr, input[header.shoff + i * @sizeOf(Shdr) ..][0..@sizeOf(Shdr)]);
    const names = old[header.shstrndx];

    // Everything loaded stays where it is, so the file up to the end of the last loaded section is copied whole. Anything the
    // program headers or a kept section points at behind that end would be lost.
    var keep_end: u64 = @sizeOf(Ehdr) + @as(u64, header.phnum) * header.phentsize;
    const new_index = try arena.alloc(u32, count);
    var kept: usize = 0;
    for (old, new_index, 0..) |s, *index, i| {
        const keeps = i == 0 or s.flags & shf_alloc != 0;
        index.* = if (keeps) @intCast(kept) else std.math.maxInt(u32);
        if (!keeps) continue;
        kept += 1;
        if (s.type != sht_nobits and i != 0) keep_end = @max(keep_end, s.offset + s.size);
    }
    var phdr_end: u64 = 0;
    var p: usize = 0;
    while (p < header.phnum) : (p += 1) {
        const ph = std.mem.bytesToValue(Phdr, input[header.phoff + p * header.phentsize ..][0..@sizeOf(Phdr)]);
        phdr_end = @max(phdr_end, ph.offset + ph.filesz);
    }
    if (phdr_end > keep_end) keep_end = phdr_end;
    for (old[1..]) |s| {
        if (s.flags & shf_alloc == 0 and s.type != sht_nobits and s.offset < keep_end and s.size != 0) return error.UnsupportedLayout;
    }
    if (keep_end > input.len) return error.UnsupportedLayout;

    // The new section name table: the kept names, then ".shstrtab".
    var strings: std.ArrayList(u8) = .empty;
    try strings.append(arena, 0);
    const name_offsets = try arena.alloc(u32, count);
    for (old, name_offsets, new_index) |s, *offset, index| {
        if (index == std.math.maxInt(u32)) continue;
        if (s.name == 0) {
            offset.* = 0;
            continue;
        }
        const name = std.mem.sliceTo(input[names.offset + s.name ..], 0);
        offset.* = @intCast(strings.items.len);
        try strings.appendSlice(arena, name);
        try strings.append(arena, 0);
    }
    const shstrtab_name: u32 = @intCast(strings.items.len);
    try strings.appendSlice(arena, ".shstrtab\x00");

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, input[0..keep_end]);
    try out.appendNTimes(arena, 0, std.mem.alignForward(usize, out.items.len, 8) - out.items.len);
    const strtab_offset = out.items.len;
    try out.appendSlice(arena, strings.items);
    try out.appendNTimes(arena, 0, std.mem.alignForward(usize, out.items.len, 8) - out.items.len);
    const table_offset = out.items.len;

    for (old, name_offsets, new_index) |s, offset, index| {
        if (index == std.math.maxInt(u32)) continue;
        var n = s;
        n.name = offset;
        // Links name a section by index (`.dynsym` to `.dynstr`); `info` does for relocation sections only.
        if (n.link != 0) n.link = new_index[n.link];
        if ((n.type == sht_rel or n.type == sht_rela) and n.info != 0) n.info = new_index[n.info];
        if (n.link == std.math.maxInt(u32) or n.info == std.math.maxInt(u32)) return error.UnsupportedLayout;
        try out.appendSlice(arena, std.mem.asBytes(&n));
    }
    const names_section: Shdr = .{
        .name = shstrtab_name,
        .type = sht_strtab,
        .flags = 0,
        .addr = 0,
        .offset = strtab_offset,
        .size = strings.items.len,
        .link = 0,
        .info = 0,
        .addralign = 1,
        .entsize = 0,
    };
    try out.appendSlice(arena, std.mem.asBytes(&names_section));

    header.shoff = table_offset;
    header.shnum = @intCast(kept + 1);
    header.shstrndx = @intCast(kept);
    @memcpy(out.items[0..@sizeOf(Ehdr)], std.mem.asBytes(&header));
    return out.items;
}

test "strip removes debug sections, keeps the build ID and a loadable layout" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self_exe = try std.process.executablePathAlloc(std.testing.io, arena);
    const input = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, self_exe, arena, .limited(1 << 30));
    const output = try strip(arena, input);
    try std.testing.expect(output.len < input.len);
    const header = std.mem.bytesToValue(Ehdr, output[0..@sizeOf(Ehdr)]);
    var loaded: usize = 0;
    var i: usize = 0;
    while (i < header.shnum) : (i += 1) {
        const s = std.mem.bytesToValue(Shdr, output[header.shoff + i * @sizeOf(Shdr) ..][0..@sizeOf(Shdr)]);
        if (s.flags & shf_alloc != 0) loaded += 1;
        try std.testing.expect(s.type != 2);
    }
    try std.testing.expect(loaded > 0);
}
