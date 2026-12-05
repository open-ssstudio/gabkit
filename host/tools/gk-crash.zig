//! Decodes a crash report of a hardened release build (docs/host.md "Hardened builds"). A hardened binary has no symbols, no
//! line tables and no error names, so its report holds raw addresses and `E<code>` errors. This tool reads the report and the
//! unstripped binary of the same build (`zig-out/symbols/<name>`) and prints the report again with each stack address and each
//! warning or error log line resolved to a function, file and line, and each `E<code>` to its error name. The two are matched by
//! GNU build ID; a mismatch is refused. ELF binaries only (Linux and Android), whose code Zig builds with DWARF 4. A line that was inlined into its
//! caller decodes to the chain of calls, innermost first: `log.line (log.zig:61) <- run (game.zig:91)`.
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
        // `logs:` is the last section, and a log line may end in a colon.
        if (section != .logs) {
            if (std.mem.eql(u8, text, "modules:")) section = .modules else if (std.mem.eql(u8, text, "stack:")) section = .stack else if (std.mem.eql(u8, text, "logs:")) section = .logs else if (text.len != 0 and text[text.len - 1] == ':' and std.ascii.isAlphabetic(text[0])) section = .other;
        }
        try writeDecoded(out, text, &errors);
        switch (section) {
            .stack => if (stackAddress(text)) |frame| {
                if (frame.module_zero) try symbols.write(out, frame.address -% base -% @as(u64, if (signal and first_frame) 0 else 1));
                first_frame = false;
            } else if (text.len != 0 and !std.mem.eql(u8, text, "stack:")) {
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
    /// The names of the subprogram DIEs of the unit last walked, by their offset in `.debug_info`.
    names: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    names_unit: ?u64 = null,
    table: AbbrevTable = .empty,

    /// `  <function> (<file>:<line>)` for the address `vaddr` of the binary, followed by `<- <caller> (<file>:<line>)` for each
    /// call that was inlined there, or a note that the address is unknown.
    fn write(self: *Symbolizer, out: *Io.Writer, vaddr: u64) !void {
        const unit = self.dwarf.findCompileUnit(.little, vaddr) catch {
            try out.writeAll("  (no line info)");
            return;
        };
        const row = self.dwarf.getLineNumberInfo(self.arena, self.arena, .little, unit, vaddr) catch null;
        const scopes = self.scopeChain(unit, vaddr) catch &.{};
        if (scopes.len == 0) {
            try out.print("  {s}", .{self.dwarf.getSymbolName(vaddr) orelse "?"});
        } else {
            try out.print("  {s}", .{self.nameOf(unit, scopes[scopes.len - 1])});
        }
        if (row) |loc| try out.print(" ({s}:{d})", .{ loc.file_name, loc.line });
        var i = scopes.len;
        while (i > 1) : (i -= 1) {
            try out.print("  <- {s}", .{self.nameOf(unit, scopes[i - 2])});
            if (self.fileName(unit, scopes[i - 1].call_file)) |file| try out.print(" ({s}:{d})", .{ file, scopes[i - 1].call_line });
        }
    }

    fn nameOf(self: *Symbolizer, unit: *const Dwarf.CompileUnit, scope: Die) []const u8 {
        if (scope.name) |name| return name;
        if (scope.origin) |origin| if (self.names.get(unit.offset + origin)) |name| return name;
        return "?";
    }

    fn fileName(self: *Symbolizer, unit: *Dwarf.CompileUnit, index: u64) ?[]const u8 {
        self.dwarf.populateSrcLocCache(self.arena, .little, unit) catch return null;
        const cache = &unit.src_loc_cache.?;
        const at = std.math.sub(u64, index, @intFromBool(cache.version < 5)) catch return null;
        if (at >= cache.files.len) return null;
        const file = cache.files[@intCast(at)];
        if (file.dir_index >= cache.directories.len) return null;
        return std.fs.path.join(self.arena, &.{ cache.directories[file.dir_index].path, file.path }) catch null;
    }

    /// The subprogram DIE that holds `vaddr` and, below it, each inlined call that holds it, outermost first.
    fn scopeChain(self: *Symbolizer, unit: *const Dwarf.CompileUnit, vaddr: u64) ![]const Die {
        const info = self.dwarf.section(.debug_info) orelse return &.{};
        const strings = self.dwarf.section(.debug_str) orelse &.{};
        const header = try readUnitHeader(info, @intCast(unit.offset));
        if (self.table.count() == 0 or self.names_unit != unit.offset) self.table = try readAbbrevs(self.arena, (self.dwarf.section(.debug_abbrev) orelse return &.{})[header.abbrev_offset..]);
        const collect_names = self.names_unit != unit.offset;
        if (collect_names) self.names = .empty;
        self.names_unit = unit.offset;

        var best: []const Die = &.{};
        var current: std.ArrayList(Die) = .empty;
        var open: std.ArrayList(bool) = .empty;
        var unit_base: u64 = 0;
        const body = info[header.body_start..header.end];
        var d = Io.Reader.fixed(body);
        while (d.seek < body.len) {
            const position = header.body_start + d.seek;
            const code = try d.takeLeb128(u64);
            if (code == 0) {
                const hit = open.pop() orelse break;
                if (hit) _ = current.pop();
                continue;
            }
            const entry = self.table.get(code) orelse return error.BadDebugInfo;
            const die = try readDie(&d, entry, header, strings);
            if (die.tag == 0x11) unit_base = die.low_pc orelse 0;
            if (collect_names and die.tag == 0x2e) if (die.name) |name| try self.names.put(self.arena, position, name);
            const hit = (die.tag == 0x2e or die.tag == 0x1d) and self.holds(die, unit_base, vaddr);
            if (hit) {
                try current.append(self.arena, die);
                best = try self.arena.dupe(Die, current.items);
                if (!entry.children) _ = current.pop();
            }
            if (entry.children) try open.append(self.arena, hit);
        }
        return best;
    }

    /// Whether the code of `die` (its `low_pc` and `high_pc`, or its `.debug_ranges` list) includes `vaddr`.
    fn holds(self: *Symbolizer, die: Die, unit_base: u64, vaddr: u64) bool {
        if (die.low_pc) |low| if (die.high_pc) |high| return vaddr >= low and vaddr < (if (die.high_is_offset) low + high else high);
        const ranges = self.dwarf.section(.debug_ranges) orelse return false;
        const offset = die.ranges orelse return false;
        if (offset >= ranges.len) return false;
        var r = Io.Reader.fixed(ranges[@intCast(offset)..]);
        var base = unit_base;
        while (true) {
            const start = r.takeInt(u64, .little) catch return false;
            const end = r.takeInt(u64, .little) catch return false;
            if (start == 0 and end == 0) return false;
            if (start == std.math.maxInt(u64)) {
                base = end;
            } else if (vaddr >= base + start and vaddr < base + end) return true;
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

// ---- DWARF: error names and inlined calls ---------------------------------------------------------------------------------

const ErrorNames = std.AutoHashMapUnmanaged(u16, []const u8);

const UnitHeader = struct { offset_size: usize, address_size: usize, abbrev_offset: usize, body_start: usize, end: usize };

fn readUnitHeader(info: []const u8, unit_offset: usize) !UnitHeader {
    var r = Io.Reader.fixed(info[unit_offset..]);
    var offset_size: usize = 4;
    var unit_length: u64 = try r.takeInt(u32, .little);
    if (unit_length == 0xffff_ffff) {
        offset_size = 8;
        unit_length = try r.takeInt(u64, .little);
    }
    const end = unit_offset + r.seek + unit_length;
    if (end > info.len) return error.BadDebugInfo;
    const version = try r.takeInt(u16, .little);
    var address_size: u8 = 8;
    if (version >= 5) {
        _ = try r.takeByte(); // unit type
        address_size = try r.takeByte();
    }
    const abbrev_offset: usize = @intCast(if (offset_size == 4) try r.takeInt(u32, .little) else try r.takeInt(u64, .little));
    if (version < 5) address_size = try r.takeByte();
    return .{ .offset_size = offset_size, .address_size = address_size, .abbrev_offset = abbrev_offset, .body_start = unit_offset + r.seek, .end = end };
}

/// The attributes of a DIE that this tool uses.
const Die = struct {
    tag: u64,
    name: ?[]const u8 = null,
    value: ?u64 = null,
    low_pc: ?u64 = null,
    high_pc: ?u64 = null,
    high_is_offset: bool = false,
    ranges: ?u64 = null,
    call_file: u64 = 0,
    call_line: u64 = 0,
    origin: ?u64 = null,
};

fn readDie(d: *Io.Reader, entry: AbbrevEntry, header: UnitHeader, strings: []const u8) !Die {
    var die: Die = .{ .tag = entry.tag };
    for (entry.attrs) |attr| {
        const v = try readForm(d, attr.form, attr.implicit, header.offset_size, header.address_size, strings);
        switch (attr.id) {
            0x03 => die.name = v.text,
            0x11 => die.low_pc = v.number,
            0x12 => {
                die.high_pc = v.number;
                die.high_is_offset = attr.form != 0x01;
            },
            0x1c => die.value = v.number,
            0x31 => die.origin = v.number,
            0x55 => die.ranges = v.number,
            0x58 => die.call_file = v.number orelse 0,
            0x59 => die.call_line = v.number orelse 0,
            else => {},
        }
    }
    return die;
}

/// Zig describes the program's whole error set to the debugger as the enumeration `anyerror` whose enumerators are named
/// `error.<Name>` and valued with the error code `@intFromError` returns. This reads just that type from `.debug_info`.
fn errorNames(arena: std.mem.Allocator, dwarf: *const Dwarf) !ErrorNames {
    var names: ErrorNames = .empty;
    const info = dwarf.section(.debug_info) orelse return names;
    const abbrev = dwarf.section(.debug_abbrev) orelse return names;
    const strings = dwarf.section(.debug_str) orelse &.{};
    var unit_offset: usize = 0;
    while (unit_offset + 11 <= info.len) {
        const header = try readUnitHeader(info, unit_offset);
        defer unit_offset = header.end;
        const table = try readAbbrevs(arena, abbrev[header.abbrev_offset..]);
        var depth: usize = 0;
        var anyerror_depth: ?usize = null;
        var d = Io.Reader.fixed(info[header.body_start..header.end]);
        while (d.seek < header.end - header.body_start) {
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
            const entry = table.get(code) orelse return error.BadDebugInfo;
            const die = try readDie(&d, entry, header, strings);
            if (entry.tag == 0x04 and die.name != null and std.mem.eql(u8, die.name.?, "anyerror")) anyerror_depth = depth;
            if (entry.tag == 0x28 and anyerror_depth != null and die.name != null and die.value != null) {
                const prefix = "error.";
                if (std.mem.startsWith(u8, die.name.?, prefix) and die.value.? < 0x10000)
                    try names.put(arena, @intCast(die.value.?), die.name.?[prefix.len..]);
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

fn readSized(r: *Io.Reader, size: usize) !u64 {
    return switch (size) {
        1 => try r.takeByte(),
        2 => try r.takeInt(u16, .little),
        4 => try r.takeInt(u32, .little),
        8 => try r.takeInt(u64, .little),
        else => error.BadDebugInfo,
    };
}

/// One attribute value of a DIE: a string or a number when the form is one of those, and skipped otherwise.
fn readForm(r: *Io.Reader, form: u64, implicit: i64, offset_size: usize, address_size: usize, strings: []const u8) !Value {
    const skip = struct {
        fn by(reader: *Io.Reader, n: usize) !Value {
            _ = try reader.take(n);
            return .{};
        }
    }.by;
    switch (form) {
        0x01 => return .{ .number = try readSized(r, address_size) }, // addr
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
        0x10, 0x17 => return .{ .number = try readSized(r, offset_size) }, // ref_addr, sec_offset
        0x1d => return skip(r, offset_size), // strp_sup
        0x11 => return .{ .number = try readSized(r, 1) }, // ref1
        0x12 => return .{ .number = try readSized(r, 2) }, // ref2
        0x13 => return .{ .number = try readSized(r, 4) }, // ref4
        0x14 => return .{ .number = try readSized(r, 8) }, // ref8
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
        else => return error.BadDebugInfo,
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
