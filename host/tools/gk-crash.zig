//! Decodes a crash report of a hardened release build (docs/host.md "Hardened builds"). A hardened binary has no symbols, no
//! line tables and no error names, so its report holds raw addresses and `E<code>` errors. This tool reads the report and the
//! unstripped binary of the same build (`zig-out/symbols/<name>`) and prints the report again with each stack address and each
//! warning or error log line resolved to a function, file and line, and each `E<code>` to its error name. The two are matched by
//! GNU build ID; a mismatch is refused. ELF binaries only (Linux and Android).
//!
//!     gk-crash REPORT UNSTRIPPED_BINARY      REPORT may be `-` for standard input
const std = @import("std");
const Io = std.Io;
const Dwarf = std.debug.Dwarf;

const usage = "usage: gk-crash REPORT UNSTRIPPED_BINARY\n";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 3) {
        std.debug.print("{s}", .{usage});
        std.process.exit(1);
    }
    const io = init.io;
    const cwd = Io.Dir.cwd();
    var stdin_buffer: [1024]u8 = undefined;
    var stdin = Io.File.stdin().reader(io, &stdin_buffer);
    const report = if (std.mem.eql(u8, argv[1], "-"))
        try stdin.interface.allocRemaining(arena, .limited(1 << 20))
    else
        try cwd.readFileAlloc(io, argv[1], arena, .limited(1 << 20));
    var out_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buffer);
    decode(arena, io, report, argv[2], &stdout.interface) catch |failure| {
        stdout.interface.flush() catch {};
        std.debug.print("gk-crash: {s}\n", .{@errorName(failure)});
        std.process.exit(2);
    };
    try stdout.interface.flush();
}

pub const Error = error{ BuildIdMismatch, NoBuildId, NoDebugInfo, BadReport } || std.mem.Allocator.Error || Io.Writer.Error || std.debug.ElfFile.LoadError || Io.File.OpenError || Dwarf.OpenError;

/// Writes the decoded `report` to `out`. `binary_path` is the unstripped binary of the build that wrote it.
pub fn decode(arena: std.mem.Allocator, io: Io, report: []const u8, binary_path: []const u8, out: *Io.Writer) !void {
    const file = try Io.Dir.cwd().openFile(io, binary_path, .{});
    defer file.close(io);
    var elf_file = try std.debug.ElfFile.load(arena, io, file, null, &.none);
    const dwarf = &(elf_file.dwarf orelse return error.NoDebugInfo);
    try dwarf.open(arena, .little);
    const binary_id = try buildId(elf_file.mapped_file);

    const header_id = headerField(report, "build-id: ") orelse return error.BadReport;
    var id_hex: [64]u8 = undefined;
    if (!std.mem.eql(u8, header_id, std.fmt.bufPrint(&id_hex, "{x}", .{binary_id}) catch return error.BadReport)) return error.BuildIdMismatch;
    const base = parseHex(headerField(report, "load-base: ") orelse "0x0") orelse return error.BadReport;
    const signal = std.mem.eql(u8, headerField(report, "kind: ") orelse "", "signal");

    var errors = try errorNames(arena, dwarf);
    var symbols: Symbolizer = .{ .arena = arena, .dwarf = dwarf };

    var section: enum { header, modules, stack, logs, other } = .header;
    var first_frame = true;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |text| {
        if (text.len == 0 and lines.peek() == null) break;
        if (std.mem.eql(u8, text, "modules:")) section = .modules else if (std.mem.eql(u8, text, "stack:")) section = .stack else if (std.mem.eql(u8, text, "logs:")) section = .logs else if (text.len != 0 and text[text.len - 1] == ':' and std.ascii.isAlphabetic(text[0])) section = .other;
        try writeDecoded(out, text, &errors);
        switch (section) {
            .stack => if (stackAddress(text)) |frame| {
                if (frame.module_zero) try symbols.write(out, frame.address -% base -% @as(u64, if (signal and first_frame) 0 else 1));
                first_frame = false;
            },
            .logs => if (logAddress(text)) |address| try symbols.write(out, address -% base -% 1),
            else => {},
        }
        try out.writeAll("\n");
    }
}

fn headerField(report: []const u8, key: []const u8) ?[]const u8 {
    const modules = std.mem.indexOf(u8, report, "\nmodules:\n") orelse report.len;
    const at = std.mem.indexOf(u8, report[0..modules], key) orelse return null;
    if (at != 0 and report[at - 1] != '\n') return null;
    const rest = report[at + key.len ..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
}

fn parseHex(text: []const u8) ?u64 {
    const digits = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
    return std.fmt.parseInt(u64, digits, 16) catch null;
}

const Frame = struct { address: u64, module_zero: bool };

/// `0xADDRESS INDEX` of a `stack:` row.
fn stackAddress(text: []const u8) ?Frame {
    var parts = std.mem.splitScalar(u8, text, ' ');
    const address = parseHex(parts.next() orelse return null) orelse return null;
    const index = parts.next() orelse return null;
    return .{ .address = address, .module_zero = (parseHex(index) orelse return null) == 0 };
}

/// The call address of a hardened `W 0xADDRESS ...` or `E 0xADDRESS ...` log line.
fn logAddress(text: []const u8) ?u64 {
    if (text.len < 5 or (text[0] != 'W' and text[0] != 'E') or !std.mem.startsWith(u8, text[1..], " 0x")) return null;
    const rest = text[2..];
    return parseHex(rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len]);
}

/// Writes `text`, with each `E<code>` token followed by its error name.
fn writeDecoded(out: *Io.Writer, text: []const u8, errors: *const ErrorNames) !void {
    var i: usize = 0;
    var copied: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != 'E' or (i != 0 and std.ascii.isAlphanumeric(text[i - 1]))) continue;
        var end = i + 1;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end == i + 1 or (end < text.len and std.ascii.isAlphanumeric(text[end]))) continue;
        const code = std.fmt.parseInt(u16, text[i + 1 .. end], 10) catch continue;
        const name = errors.get(code) orelse continue;
        try out.writeAll(text[copied..end]);
        try out.print(" (error.{s})", .{name});
        copied = end;
        i = end - 1;
    }
    try out.writeAll(text[copied..]);
}

const Symbolizer = struct {
    arena: std.mem.Allocator,
    dwarf: *Dwarf,

    /// `  <function> (<file>:<line>)` for the address `vaddr` of the binary, or a note that it is unknown.
    fn write(self: *Symbolizer, out: *Io.Writer, vaddr: u64) !void {
        var symbols: std.ArrayList(std.debug.Symbol) = .empty;
        self.dwarf.getSymbols(self.arena, self.arena, .little, vaddr, false, &symbols) catch {
            try out.writeAll("  (no line info)");
            return;
        };
        for (symbols.items) |symbol| {
            try out.print("  {s}", .{symbol.name orelse "?"});
            if (symbol.source_location) |loc| try out.print(" ({s}:{d})", .{ loc.file_name, loc.line });
        }
    }
};

fn buildId(binary: []const u8) ![]const u8 {
    var reader = Io.Reader.fixed(binary);
    const header = std.elf.Header.read(&reader) catch return error.NoBuildId;
    var segments = header.iterateProgramHeadersBuffer(binary);
    while (segments.next() catch return error.NoBuildId) |segment| {
        if (segment.type != .NOTE) continue;
        const bytes = binary[@intCast(segment.offset)..][0..@intCast(segment.filesz)];
        var notes = Io.Reader.fixed(bytes);
        while (notes.seek < bytes.len) {
            const note = notes.takeStruct(std.elf.Elf64_Nhdr, header.endian) catch return error.NoBuildId;
            const name = notes.take(std.mem.alignForward(usize, note.n_namesz, 4)) catch return error.NoBuildId;
            const desc = notes.take(std.mem.alignForward(usize, note.n_descsz, 4)) catch return error.NoBuildId;
            if (note.n_type == std.elf.NT_GNU_BUILD_ID and std.mem.eql(u8, name[0..note.n_namesz], "GNU\x00")) return desc[0..note.n_descsz];
        }
    }
    return error.NoBuildId;
}

// ---- error names: the `anyerror` enumeration of the binary's DWARF --------------------------------------------------------

const ErrorNames = std.AutoHashMapUnmanaged(u16, []const u8);

/// Zig describes the program's whole error set to the debugger as the enumeration `anyerror` whose enumerators are named
/// `error.<Name>` and valued with the error code `@intFromError` returns. This reads just that type from `.debug_info`.
fn errorNames(arena: std.mem.Allocator, dwarf: *const Dwarf) !ErrorNames {
    var names: ErrorNames = .empty;
    const info = dwarf.section(.debug_info) orelse return names;
    const abbrev = dwarf.section(.debug_abbrev) orelse return names;
    const strings = dwarf.section(.debug_str) orelse &.{};
    var unit_offset: usize = 0;
    while (unit_offset + 11 <= info.len) {
        var r = Io.Reader.fixed(info[unit_offset..]);
        var offset_size: usize = 4;
        var unit_length: u64 = try r.takeInt(u32, .little);
        if (unit_length == 0xffff_ffff) {
            offset_size = 8;
            unit_length = try r.takeInt(u64, .little);
        }
        const unit_end = unit_offset + r.seek + unit_length;
        if (unit_end > info.len) break;
        const version = try r.takeInt(u16, .little);
        if (version >= 5) {
            _ = try r.takeByte(); // unit type
            _ = try r.takeByte(); // address size
        }
        const abbrev_offset: usize = @intCast(if (offset_size == 4) try r.takeInt(u32, .little) else try r.takeInt(u64, .little));
        if (version < 5) _ = try r.takeByte();
        const address_size: usize = if (version >= 5) 8 else 8;
        defer unit_offset = unit_end;

        const table = try readAbbrevs(arena, abbrev[abbrev_offset..]);
        var depth: usize = 0;
        var anyerror_depth: ?usize = null;
        const body = info[unit_offset + r.seek .. unit_end];
        var d = Io.Reader.fixed(body);
        while (d.seek < body.len) {
            const code = try d.takeLeb128(u64);
            if (code == 0) {
                if (depth == 0) break;
                depth -= 1;
                if (anyerror_depth) |at| if (depth <= at) {
                    anyerror_depth = null;
                    if (names.count() != 0) return names;
                };
                continue;
            }
            const entry = table.get(code) orelse return error.BadReport;
            var name: ?[]const u8 = null;
            var value: ?u64 = null;
            for (entry.attrs) |attr| {
                const v = try readForm(&d, attr.form, attr.implicit, offset_size, address_size, strings);
                if (attr.id == 0x03) name = v.text; // DW_AT_name
                if (attr.id == 0x1c) value = v.number; // DW_AT_const_value
            }
            if (entry.tag == 0x04 and name != null and std.mem.eql(u8, name.?, "anyerror")) anyerror_depth = depth;
            if (entry.tag == 0x28 and anyerror_depth != null and name != null and value != null) {
                const prefix = "error.";
                if (std.mem.startsWith(u8, name.?, prefix) and value.? < 0x10000)
                    try names.put(arena, @intCast(value.?), name.?[prefix.len..]);
            }
            if (entry.children) depth += 1;
        }
    }
    return names;
}

const Attr = struct { id: u64, form: u64, implicit: i64 };
const AbbrevEntry = struct { tag: u64, children: bool, attrs: []const Attr };
const AbbrevTable = std.AutoHashMapUnmanaged(u64, AbbrevEntry);

fn readAbbrevs(arena: std.mem.Allocator, bytes: []const u8) !AbbrevTable {
    var table: AbbrevTable = .empty;
    var r = Io.Reader.fixed(bytes);
    while (r.seek < bytes.len) {
        const code = try r.takeLeb128(u64);
        if (code == 0) break;
        const tag = try r.takeLeb128(u64);
        const children = (try r.takeByte()) != 0;
        var attrs: std.ArrayList(Attr) = .empty;
        while (true) {
            const id = try r.takeLeb128(u64);
            const form = try r.takeLeb128(u64);
            if (id == 0 and form == 0) break;
            const implicit: i64 = if (form == 0x21) try r.takeLeb128(i64) else 0;
            try attrs.append(arena, .{ .id = id, .form = form, .implicit = implicit });
        }
        try table.put(arena, code, .{ .tag = tag, .children = children, .attrs = attrs.items });
    }
    return table;
}

const Value = struct { text: ?[]const u8 = null, number: ?u64 = null };

/// One attribute value of a DIE: a string or a number when the form is one of those, and skipped otherwise.
fn readForm(r: *Io.Reader, form: u64, implicit: i64, offset_size: usize, address_size: usize, strings: []const u8) !Value {
    const skip = struct {
        fn by(reader: *Io.Reader, n: usize) !Value {
            _ = try reader.take(n);
            return .{};
        }
    }.by;
    switch (form) {
        0x01 => return skip(r, address_size), // addr
        0x03 => return skip(r, try r.takeInt(u16, .little)), // block2
        0x04 => return skip(r, try r.takeInt(u32, .little)), // block4
        0x05 => return .{ .number = try r.takeInt(u16, .little) }, // data2
        0x06 => return .{ .number = try r.takeInt(u32, .little) }, // data4
        0x07 => return .{ .number = try r.takeInt(u64, .little) }, // data8
        0x08 => { // string
            const text = try r.takeSentinel(0);
            return .{ .text = text };
        },
        0x09, 0x18 => return skip(r, @intCast(try r.takeLeb128(u64))), // block, exprloc
        0x0a => return skip(r, try r.takeByte()), // block1
        0x0b => return .{ .number = try r.takeByte() }, // data1
        0x0c => return skip(r, 1), // flag
        0x0d => return .{ .number = @bitCast(try r.takeLeb128(i64)) }, // sdata
        0x0e, 0x1f => { // strp, line_strp
            const at: usize = @intCast(if (offset_size == 4) try r.takeInt(u32, .little) else try r.takeInt(u64, .little));
            if (form == 0x1f or at >= strings.len) return .{};
            return .{ .text = std.mem.sliceTo(strings[at..], 0) };
        },
        0x0f => return .{ .number = try r.takeLeb128(u64) }, // udata
        0x10, 0x17, 0x1d => return skip(r, offset_size), // ref_addr, sec_offset, strp_sup
        0x11 => return skip(r, 1),
        0x12 => return skip(r, 2),
        0x13 => return skip(r, 4),
        0x14 => return skip(r, 8),
        0x15, 0x1a, 0x1b, 0x22, 0x23 => { // ref_udata, strx, addrx, loclistx, rnglistx
            _ = try r.takeLeb128(u64);
            return .{};
        },
        0x16 => { // indirect
            const real = try r.takeLeb128(u64);
            return readForm(r, real, 0, offset_size, address_size, strings);
        },
        0x19 => return .{}, // flag_present
        0x1c => return skip(r, 4), // ref_sup4
        0x1e => return skip(r, 16), // data16
        0x20, 0x24 => return skip(r, 8), // ref_sig8, ref_sup8
        0x21 => return .{ .number = @bitCast(implicit) }, // implicit_const
        0x25, 0x29 => return skip(r, 1),
        0x26, 0x2a => return skip(r, 2),
        0x27, 0x2b => return skip(r, 3),
        0x28, 0x2c => return skip(r, 4),
        else => return error.BadReport,
    }
}

test "E codes in a report line are named, other text is untouched" {
    var names: ErrorNames = .empty;
    defer names.deinit(std.testing.allocator);
    try names.put(std.testing.allocator, 12, "FixtureOne");
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeDecoded(&w, "message: callback E12 and EE12 and E13 and E 0x12", &names);
    try std.testing.expectEqualStrings("message: callback E12 (error.FixtureOne) and EE12 and E13 and E 0x12", w.buffered());
}

test "log address of a hardened line" {
    try std.testing.expectEqual(@as(?u64, 0x1f40), logAddress("W 0x1f40 3 E12"));
    try std.testing.expectEqual(@as(?u64, null), logAddress("gk: hello"));
    try std.testing.expectEqual(@as(?u64, null), logAddress("E12 failed"));
}
