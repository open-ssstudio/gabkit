const std = @import("std");

const Case = struct {
    mode: []const u8,
    term: std.process.Child.Term,
    kind: []const u8,
    message: []const u8,
};

const cases = [_]Case{
    .{ .mode = "panic", .term = .{ .signal = .ABRT }, .kind = "panic", .message = "fixture panic\\x0astack:" },
    .{ .mode = "segfault", .term = .{ .signal = .ABRT }, .kind = "signal", .message = "SIGSEGV" },
    .{ .mode = "abort", .term = .{ .signal = .ABRT }, .kind = "signal", .message = "SIGABRT" },
    .{ .mode = "trap", .term = .{ .signal = .TRAP }, .kind = "signal", .message = "SIGTRAP" },
    .{ .mode = "recover", .term = .{ .exited = 0 }, .kind = "signal", .message = "SIGABRT" },
    .{ .mode = "callback", .term = .{ .exited = 1 }, .kind = "callback", .message = "InvalidAppConfig" },
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const image_path = args[1];
    const dir = std.Io.Dir.cwd();
    const binary = try dir.readFileAlloc(io, image_path, a, .limited(128 << 20));
    var reader = std.Io.Reader.fixed(binary);
    const elf = try std.elf.Header.read(&reader);
    const id = try buildId(elf, binary);
    const fixture_path = args[3];
    const fixture = try dir.readFileAlloc(io, fixture_path, a, .limited(16 << 20));
    var fixture_reader = std.Io.Reader.fixed(fixture);
    const fixture_id = try buildId(try std.elf.Header.read(&fixture_reader), fixture);

    try dir.createDirPath(io, args[2]);
    const scratch = try std.fmt.allocPrint(a, "{s}/crash-{d}", .{ args[2], std.os.linux.getpid() });
    try dir.createDir(io, scratch, .default_dir);
    defer dir.deleteTree(io, scratch) catch {};
    try init.environ_map.put("XDG_DATA_HOME", scratch);
    try init.environ_map.put("SDL_LOGGING", "*=info");
    if (std.c.setrlimit(.CORE, &.{ .cur = 0, .max = 0 }) != 0) return error.DisableCoreDumps;
    // A hang guard, not a speed check: a debug child spends over a second of CPU printing its stack trace, which a loaded
    // machine stretches many times over, so the bound is far above that.
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } };

    for (cases) |case| {
        const failed = try std.process.run(a, io, .{
            .argv = &.{ image_path, case.mode, fixture_path },
            .environ_map = init.environ_map,
            .timeout = timeout,
        });
        if (!std.meta.eql(failed.term, case.term)) {
            std.debug.print("{s}: expected {any}, got {any}\n{s}", .{ case.mode, case.term, failed.term, failed.stderr });
            return error.UnexpectedChildStatus;
        }
        if (std.mem.eql(u8, case.mode, "segfault") and std.mem.indexOf(u8, failed.stderr, "Segmentation fault at address 0x1234") == null)
            return error.PreviousHandlerDidNotRun;
        // crash.forward (the Firebase panic forward) runs for panics and callback failures, never in a signal handler.
        const forwarded = std.mem.indexOf(u8, failed.stderr, "gk forward: ") != null;
        if (forwarded != !std.mem.eql(u8, case.kind, "signal")) {
            std.debug.print("{s}: crash.forward {s}\n{s}", .{ case.mode, if (forwarded) "ran in a signal handler" else "did not run", failed.stderr });
            return error.ForwardMismatch;
        }
        if (std.mem.eql(u8, case.mode, "panic") and std.mem.indexOf(u8, failed.stderr, "gk forward: panic lines=16 last=fixture log 19 ring=same message=fixture panic") == null) {
            std.debug.print("panic: crash.forward missed the message or the log ring\n{s}", .{failed.stderr});
            return error.ForwardMissedLog;
        }

        const pending = try std.process.run(a, io, .{
            .argv = &.{ image_path, "pending" },
            .environ_map = init.environ_map,
            .timeout = timeout,
        });
        if (!pending.term.success()) {
            std.debug.print("{s}: pending failed\n{s}", .{ case.mode, pending.stderr });
            return error.PendingFailed;
        }
        const report = pending.stdout;
        verifyReport(case, report, id, elf, binary, fixture_id) catch |err| {
            std.debug.print("{s}: report verification failed\n{s}", .{ case.mode, report });
            return err;
        };
        if (std.mem.eql(u8, case.kind, "signal")) try std.Io.File.stdout().writeStreamingAll(io, report);
    }
    try std.Io.File.stdout().writeStreamingAll(io, "Crash reports verified for panic, SIGSEGV, SIGABRT, SIGTRAP and callback failure, including returning handlers and report rotation.\n");
}

fn buildId(elf: std.elf.Header, binary: []const u8) ![]const u8 {
    var segments = elf.iterateProgramHeadersBuffer(binary);
    while (try segments.next()) |segment| {
        if (segment.type != .NOTE) continue;
        const bytes = binary[@intCast(segment.offset)..][0..@intCast(segment.filesz)];
        var notes = std.Io.Reader.fixed(bytes);
        while (notes.seek < bytes.len) {
            const note = try notes.takeStruct(std.elf.Elf64_Nhdr, elf.endian);
            const name = try notes.take(std.mem.alignForward(usize, note.n_namesz, 4));
            const desc = try notes.take(std.mem.alignForward(usize, note.n_descsz, 4));
            if (note.n_type == std.elf.NT_GNU_BUILD_ID and std.mem.eql(u8, name[0..note.n_namesz], "GNU\x00"))
                return desc[0..note.n_descsz];
        }
    }
    return error.MissingBuildId;
}

fn verifyReport(case: Case, report: []const u8, id: []const u8, elf: std.elf.Header, binary: []const u8, fixture_id: []const u8) !void {
    const modules_start = std.mem.indexOf(u8, report, "\nmodules:\n") orelse return error.MissingModules;
    const stack_start = std.mem.indexOf(u8, report, "\nstack:\n") orelse return error.MissingStack;
    const logs_start = std.mem.indexOf(u8, report, "\nlogs:\n") orelse return error.MissingLogs;
    const header = report[0..modules_start];
    try std.testing.expect(std.mem.startsWith(u8, header, "GabKit crash report v2\n"));
    try std.testing.expectEqualStrings("linux", try field(header, "os: "));
    try std.testing.expectEqualStrings("1.2.3", try field(header, "app-version: "));
    try std.testing.expectEqualStrings(case.kind, try field(header, "kind: "));
    try std.testing.expectEqualStrings(case.message, try field(header, "message: "));
    const id_string = try field(header, "build-id: ");
    var decoded: [64]u8 = undefined;
    try std.testing.expectEqualSlices(u8, id, try std.fmt.hexToBytes(&decoded, id_string));
    const base = try hex(try field(header, "load-base: "));

    const segfault = std.mem.eql(u8, case.mode, "segfault");
    if (segfault) try std.testing.expectEqual(0x1234, try hex(try field(header, "fault-address: ")));
    var main_index: ?usize = null;
    var libc_index: ?usize = null;
    var fixture_index: ?usize = null;
    var emitted: std.StaticBitSet(512) = .empty;
    var modules = std.mem.splitScalar(u8, report[modules_start + "\nmodules:\n".len .. stack_start], '\n');
    while (modules.next()) |line| {
        if (std.mem.eql(u8, line, "(module table truncated)")) break;
        var columns = std.mem.splitScalar(u8, line, ' ');
        const index = try hex(columns.next().?);
        const lo = try hex(columns.next() orelse return error.BadModule);
        const hi = try hex(columns.next() orelse return error.BadModule);
        const module_base = try hex(columns.next() orelse return error.BadModule);
        const module_id = columns.next() orelse return error.BadModule;
        const name = columns.rest();
        try std.testing.expect(lo < hi and name.len != 0);
        try std.testing.expect(index < emitted.capacity() and !emitted.isSet(index));
        emitted.set(index);
        if (module_base == base and std.mem.eql(u8, module_id, id_string)) main_index = index;
        const basename = std.fs.path.basename(name);
        if (std.mem.eql(u8, basename, "libcrash-fixture.so")) {
            try std.testing.expectEqualSlices(u8, fixture_id, try std.fmt.hexToBytes(&decoded, module_id));
            fixture_index = index;
        }
        if (std.mem.startsWith(u8, basename, "libc.") or std.mem.startsWith(u8, basename, "ld-musl-"))
            libc_index = index;
    }

    var stack = std.mem.splitScalar(u8, report[stack_start + "\nstack:\n".len .. logs_start], '\n');
    var has_main_frame = false;
    var frame_count: usize = 0;
    const abort = std.mem.eql(u8, case.message, "SIGABRT");
    const trap = std.mem.eql(u8, case.mode, "trap");
    const main_module = main_index orelse return error.MissingMainImage;
    var unreferenced = emitted;
    unreferenced.unset(main_module);
    while (stack.next()) |frame| : (frame_count += 1) {
        var columns = std.mem.splitScalar(u8, frame, ' ');
        const addr = try hex(columns.next().?);
        const tag = columns.next() orelse return error.MissingFrameModule;
        if (abort and frame_count == 0)
            try std.testing.expectEqual(libc_index orelse main_module, try hex(tag));
        if (trap and frame_count == 0)
            try std.testing.expectEqual(fixture_index orelse return error.MissingLateModule, try hex(tag));
        if (std.mem.eql(u8, tag, "?")) continue;
        const index = try hex(tag);
        try std.testing.expect(index < emitted.capacity() and emitted.isSet(index));
        unreferenced.unset(index);
        if (index == main_module and addr >= base and try inExecutableSegment(elf, binary, addr - base)) has_main_frame = true;
    }
    try std.testing.expectEqual(0, unreferenced.count());
    if (abort or trap) {
        try std.testing.expect(frame_count > 0);
    } else try std.testing.expect(has_main_frame);
    if (segfault) try std.testing.expect(frame_count >= 2);
    if (!std.mem.eql(u8, case.mode, "callback")) {
        var logs = std.mem.splitScalar(u8, report[logs_start + "\nlogs:\n".len ..], '\n');
        for (4..20) |i| {
            var line: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&line, "fixture log {d}", .{i}), logs.next() orelse return error.MissingLog);
        }
        try std.testing.expectEqualStrings("", logs.rest());
    }
}

fn field(header: []const u8, prefix: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
    return error.MissingField;
}

fn hex(text: []const u8) !usize {
    return std.fmt.parseInt(usize, text, 0);
}

fn inExecutableSegment(elf: std.elf.Header, binary: []const u8, addr: usize) !bool {
    var segments = elf.iterateProgramHeadersBuffer(binary);
    while (try segments.next()) |segment| {
        if (segment.type == .LOAD and segment.flags.X and addr >= segment.vaddr and addr - segment.vaddr < segment.memsz)
            return true;
    }
    return false;
}
