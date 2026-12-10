const std = @import("std");
const c = @import("text_native");
const text = @import("engine.zig");
const t = std.testing;

const test_font_root = "src/text/testdata";
const raw_fonts: []const text.FontFile = &.{ .{ .path = "NotoSans-test.ttf" }, .{ .path = "NotoSansJP-test.ttf" } };

fn fixture(a: std.mem.Allocator) !text.Engine {
    return text.Engine.init(a, t.io, .{
        .font_root = test_font_root,
        .default_fonts = raw_fonts,
    });
}

test "HarfBuzz reference glyph advances, ligatures and Vietnamese mark positioning" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const normal = try engine.addStyle(.{ .name = "Body", .size = 24, .fonts = raw_fonts });
    const plain = try engine.addStyle(.{ .name = "Plain", .size = 24, .fonts = raw_fonts, .features = &.{ "-liga", "-mark", "-mkmk" } });
    const api = engine.apiEngine();
    const ligature = try api.layout(&.{ .style = normal, .text = "office", .max_width = null });
    defer api.release(ligature.id);
    try t.expectEqual(@as(usize, 4), api.glyphs(ligature.id).len);
    const expected = [_]f32{ 605, 946, 480, 564 };
    for (engine.shaped.items, expected) |glyph, ref| try t.expectApproxEqAbs(ref / 1000, glyph.advance, 0.00001);
    const split = try api.layout(&.{ .style = plain, .text = "office", .max_width = null });
    defer api.release(split.id);
    try t.expectEqual(@as(usize, 6), api.glyphs(split.id).len);

    const decomposed = try api.layout(&.{ .style = normal, .lang = "vi", .text = "a\u{302}\u{301}", .max_width = null });
    defer api.release(decomposed.id);
    const composed = try api.layout(&.{ .style = normal, .lang = "vi", .text = "ấ", .max_width = null });
    defer api.release(composed.id);
    try t.expectEqual(composed.metrics, decomposed.metrics);
    const attached = try api.layout(&.{ .style = normal, .lang = "vi", .text = "x\u{302}\u{301}", .max_width = null });
    defer api.release(attached.id);
    // x has no precomposed Vietnamese equivalent, so both combining marks reach GPOS.
    const accent = engine.shaped.items[2];
    try t.expectEqual(@as(usize, 3), api.glyphs(attached.id).len);
    try t.expectApproxEqAbs(@as(f32, -0.268), engine.shaped.items[1].x_offset, 0.00001);
    try t.expectApproxEqAbs(@as(f32, 0.229), accent.y_offset, 0.00001);
    try t.expectEqual(@as(f32, 0), accent.advance);
    const detached = try api.layout(&.{ .style = plain, .lang = "vi", .text = "x\u{302}\u{301}", .max_width = null });
    defer api.release(detached.id);
    try t.expect(engine.shaped.items[2].y_offset < accent.y_offset);
}

test "CJK wraps without leading punctuation and truncation preserves graphemes" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "Body", .size = 20, .fonts = raw_fonts });
    const japanese = try engine.layout(&.{ .style = style, .text = "日本語。かな、山。", .max_width = 41, .lang = "ja" });
    defer engine.release(japanese.id);
    try t.expect(japanese.metrics.lines > 2);
    for (engine.lines.items) |line| {
        const first = engine.cps.items[engine.parts.items[line.start].start];
        try t.expect(first != '。' and first != '、');
        try t.expect(line.w <= 41);
    }
    const case = try engine.layout(&.{
        .style = style,
        .text = "x\u{302}\u{301}x\u{302}\u{301}x\u{302}\u{301} words\r\n次",
        .max_width = 32,
        .max_lines = 1,
    });
    defer engine.release(case.id);
    try t.expect(case.metrics.truncated);
    try t.expectEqual(@as(u32, 1), case.metrics.lines);
    try t.expect(case.metrics.w <= 32);
    const line = engine.lines.items[0];
    try t.expect(line.ellipsis != null);
    const prefix = line.shortened orelse return error.ExpectedPrefix;
    try t.expectEqual(@as(usize, 3), prefix.end - prefix.start);

    const ligature = try engine.layout(&.{ .style = style, .text = "office\nnext", .max_width = 38, .max_lines = 1 });
    defer engine.release(ligature.id);
    const letters = engine.lines.items[0].shortened orelse return error.ExpectedPrefix;
    try t.expectEqualSlices(u32, &.{ 'o', 'f' }, engine.cps.items[letters.start..letters.end]);
}

test "zoom-independent canvas measures, SDF reuse and device-size bitmap raster" {
    var engine = try text.Engine.init(t.allocator, t.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const sdf = try api.style("body");
    const bitmap = try api.style("body-bitmap");
    const imported = try api.style("gum:Default:52:o2:bold:italic");
    try t.expectEqual(@as(f32, 52), engine.styleSpec(imported).?.size);
    try t.expectEqual(@as(f32, 700), engine.styleSpec(imported).?.weight);
    try t.expectEqual(@as(f32, 2), engine.styleSpec(imported).?.effects.outline);
    try t.expect(engine.styleSpec(imported).?.italic);

    for ([_]text.api.StyleId{ sdf, bitmap }) |style| {
        var req: text.api.Request = .{ .style = style, .text = "Tiếng Việt 日本語。", .max_width = 130, .halign = .center };
        const first = try api.layout(&req);
        defer api.release(first.id);
        try t.expect(api.takeUploads().len > 0);
        const first_quad = api.glyphs(first.id)[0];
        for ([_]f32{ 2, 8.0 / 3.0, 3 }) |zoom| {
            req.scale = zoom;
            const next = try api.layout(&req);
            defer api.release(next.id);
            try t.expectEqual(first.metrics, next.metrics);
            const quad = api.glyphs(next.id)[0];
            if (style == sdf) {
                try t.expectEqual(first_quad, quad);
                try t.expectEqual(@as(usize, 0), api.takeUploads().len);
            } else {
                try t.expect(quad.src.h > first_quad.src.h);
                try t.expect(api.takeUploads().len > 0);
            }
        }
    }
    const regular = try api.layout(&.{ .style = sdf, .text = "Sample", .max_width = null });
    defer api.release(regular.id);
    try engine.setTextScale(1.25);
    const enlarged = try api.layout(&.{ .style = sdf, .text = "Sample", .max_width = null });
    defer api.release(enlarged.id);
    try t.expectApproxEqAbs(regular.metrics.w * 1.25, enlarged.metrics.w, 0.00001);
    try t.expectApproxEqAbs(regular.metrics.h * 1.25, enlarged.metrics.h, 0.00001);
}

test "neutral text starts from the interface edge and CRLF forms one break" {
    var engine = try text.Engine.init(t.allocator, t.io, .{ .interface_direction = .rtl });
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body");
    const number = try api.layout(&.{ .style = style, .text = "42\r\n100\u{2028}", .max_width = 200 });
    defer api.release(number.id);
    try t.expectEqual(@as(u32, 3), number.metrics.lines);
    try t.expect(api.glyphs(number.id)[0].dst.x > 150);
    try t.expectEqual(text.Direction.rtl, engine.lines.items[0].dir);
    const ltr = try api.layout(&.{ .style = style, .text = "42", .max_width = 200, .direction = .ltr });
    defer api.release(ltr.id);
    try t.expectEqual(text.Direction.ltr, ltr.direction.?);
    try t.expect(api.glyphs(ltr.id)[0].dst.x < 10);
    const word = try api.layout(&.{ .style = style, .text = "left", .max_width = 200, .direction = .rtl });
    defer api.release(word.id);
    try t.expectEqual(text.Direction.ltr, word.direction.?);
    try t.expect(api.glyphs(word.id)[0].dst.x < 10);
    const digits = [_][]const u8{ "4", "2" };
    for (digits, api.glyphs(number.id)[0..2]) |digit, actual| {
        const single = try api.layout(&.{ .style = style, .text = digit, .max_width = null });
        defer api.release(single.id);
        try t.expectEqual(api.glyphs(single.id)[0].src, actual.src);
    }
}

test "desktop provider covers a missing Japanese run" {
    var system = try text.SystemFonts.desktop(t.allocator, t.io, test_font_root);
    defer system.deinit();
    var engine = try text.Engine.init(t.allocator, t.io, .{ .fallback = system.provider() });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "Latin", .size = 20, .fonts = text.bundled_fonts[0..1] });
    const result = try engine.layout(&.{ .style = style, .text = "日本語。", .max_width = null, .lang = "ja" });
    defer engine.release(result.id);
    try t.expectEqual(@as(usize, 4), engine.glyphs(result.id).len);
    try t.expectEqual(@as(usize, 2), engine.fonts.blobs.items.len);
    try t.expectEqualStrings(test_font_root ++ "/" ++ raw_fonts[1].path, engine.fonts.blobs.items[1].path);
    for (engine.shaped.items) |glyph| {
        try t.expect(glyph.id != 0);
        try t.expectEqual(@as(f32, 1), glyph.advance);
    }
}

test "released layouts protect atlas pixels until the next takeUploads" {
    var engine = try text.Engine.init(t.allocator, t.io, .{
        .atlas = .{ .page_size = 64, .sdf_pages = 1, .bitmap_pages = 0 },
    });
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body");
    const a = try api.layout(&.{ .style = style, .text = "A", .max_width = null });
    const quad = api.glyphs(a.id)[0];
    const uploads = api.takeUploads();
    try t.expectEqual(@as(usize, 1), uploads.len);
    const fingerprint = std.hash.Wyhash.hash(0, uploads[0].pixels);
    try t.expectError(error.OutOfMemory, api.layout(&.{ .style = style, .text = "B", .max_width = null }));
    try t.expectEqual(quad, api.glyphs(a.id)[0]);
    try t.expectEqual(@as(usize, 0), engine.stats().evictions);
    api.release(a.id);
    try t.expectError(error.OutOfMemory, api.layout(&.{ .style = style, .text = "B", .max_width = null }));
    try t.expectEqual(@as(usize, 0), engine.stats().evictions);
    try t.expectEqual(fingerprint, std.hash.Wyhash.hash(0, uploads[0].pixels));
    try t.expectEqual(@as(usize, 0), api.takeUploads().len);
    const b = try api.layout(&.{ .style = style, .text = "B", .max_width = null });
    defer api.release(b.id);
    try t.expectEqual(fingerprint, std.hash.Wyhash.hash(0, uploads[0].pixels));
    try t.expectEqual(@as(usize, 4096), engine.stats().atlas_bytes);
    try t.expectEqual(@as(usize, 1), engine.stats().evictions);
    try t.expectEqual(@as(usize, 1), api.takeUploads().len);
    try t.expectEqual(@as(usize, 0), api.takeUploads().len);
}

test "system cmap misses survive different requests and emoji presentation skips the provider" {
    const CountingProvider = struct {
        calls: usize = 0,

        fn at(ptr: *const anyopaque, index: usize) ?@import("provider.zig").Candidate {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ptr)));
            self.calls += 1;
            return if (index < 185) .{ .file = .{ .path = test_font_root ++ "/" ++ raw_fonts[0].path }, .languages = "en" } else null;
        }
    };
    var provider: CountingProvider = .{};
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counting.allocator(), t.io, .{
        .fallback = .{ .ptr = &provider, .at = CountingProvider.at },
    });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "Latin", .size = 20, .fonts = text.bundled_fonts[0..1] });
    const plain = try engine.layout(&.{ .style = style, .text = "Hi", .max_width = null });
    const symbols: text.api.Request = .{ .style = style, .text = "Hi 😀😁😂", .max_width = null };
    const first = try engine.layout(&symbols);
    try t.expectEqual(@as(usize, 0), provider.calls);
    try t.expectEqual(@as(usize, 2), engine.glyphs(first.id).len);
    const mixed = try engine.layout(&.{ .style = style, .text = "©😀😁😂", .max_width = null });
    try t.expectEqual(@as(usize, 4), engine.shaped.items.len);
    try t.expect(engine.shaped.items[0].id != 0);
    for (engine.shaped.items[1..]) |glyph| try t.expectEqual(@as(u32, 0), glyph.id);
    try t.expectEqual(@as(usize, 0), provider.calls);
    engine.release(plain.id);
    engine.release(mixed.id);
    engine.release(first.id);
    _ = engine.takeUploads();

    const before_symbols = counting.allocated_bytes;
    for (0..3) |_| {
        const warm = try engine.layout(&symbols);
        engine.release(warm.id);
        try t.expectEqual(@as(usize, 0), engine.takeUploads().len);
    }
    try t.expectEqual(before_symbols, counting.allocated_bytes);
    try t.expectEqual(@as(usize, 0), provider.calls);
    try t.expectEqual(@as(usize, 1), engine.fonts.faces.items.len);

    const missing: text.api.Request = .{ .style = style, .text = "\u{10fffe}", .max_width = null };
    engine.release((try engine.layout(&missing)).id);
    _ = engine.takeUploads();
    const calls = provider.calls;
    try t.expectEqual(@as(usize, 186), calls);
    try t.expectEqual(@as(usize, 1), engine.fonts.faces.items.len);
    try t.expectEqual(@as(usize, 1), engine.fonts.blobs.items.len);
    const before_missing = counting.allocated_bytes;
    engine.release((try engine.layout(&missing)).id);
    try t.expectEqual(@as(usize, 0), engine.takeUploads().len);
    try t.expectEqual(calls, provider.calls);
    try t.expectEqual(before_missing, counting.allocated_bytes);

    try engine.fonts.coverage.ensureUnusedCapacity(counting.allocator(), 1);
    const before_retry = counting.allocations;
    const primary = try engine.fonts.first(engine.styleSpec(style).?);
    const french = c.hb_language_from_string("fr", 2);
    try t.expectEqual(primary, try engine.fonts.select(style, primary, &.{0x10fffe}, french));
    try t.expectEqual(calls * 2, provider.calls);
    // A different language misses the cluster cache. The system cmap miss still applies.
    try t.expectEqual(before_retry, counting.allocations);
    try t.expectEqual(@as(usize, 1), engine.fonts.blobs.items.len);

    _ = try engine.fonts.reserve(false);
    try t.expectEqual(primary, try engine.fonts.select(style, primary, &.{0x10fffd}, french));
    try t.expectEqual(@as(usize, 1), engine.fonts.blobs.items.len);
    try t.expectEqual(@as(usize, 1), engine.fonts.faces.items.len);
    const reserved = counting.allocated_bytes;
    try t.expectEqual(primary, try engine.fonts.select(style, primary, &.{0x10fffd}, c.hb_language_from_string("de", 2)));
    try t.expectEqual(reserved, counting.allocated_bytes);
}

test "each invalid UTF-8 byte is replaced, including truncated sequences" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    const malformed = try engine.layout(&.{ .style = style, .text = "\xff\xa9A\xe2\x82B\xf0\x9f\x92", .max_width = null });
    defer engine.release(malformed.id);
    try t.expectEqualSlices(u32, &.{ 0xfffd, 0xfffd, 'A', 0xfffd, 0xfffd, 'B', 0xfffd, 0xfffd, 0xfffd }, engine.cps.items);
    const repaired = try engine.layout(&.{ .style = style, .text = "��A��B���", .max_width = null });
    defer engine.release(repaired.id);
    try t.expectEqual(repaired.metrics, malformed.metrics);
    try t.expectEqualSlices(text.api.Glyph, engine.glyphs(repaired.id), engine.glyphs(malformed.id));
}

test "stale and duplicate layout releases cannot affect a reused slot" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const api = engine.apiEngine();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    const a = try api.layout(&.{ .style = style, .text = "A", .max_width = null });
    try t.expectEqual(@as(usize, 1), api.glyphs(a.id).len);
    api.release(a.id);
    api.release(a.id);
    try t.expectEqual(@as(usize, 0), api.glyphs(a.id).len);
    const empty = try api.layout(&.{ .style = style, .text = "", .max_width = null });
    try t.expectEqual(@as(usize, 1), engine.layouts.items.len);
    try t.expect(a.id != empty.id);
    try t.expectEqual(@as(usize, 0), api.glyphs(empty.id).len);
    api.release(empty.id);
    const b = try api.layout(&.{ .style = style, .text = "B", .max_width = null });
    defer api.release(b.id);
    try t.expectEqual(@as(usize, 1), engine.layouts.items.len);
    try t.expectEqual(@as(usize, 0), api.glyphs(a.id).len);
    api.release(a.id);
    api.release(empty.id);
    const bogus: text.api.LayoutId = @fromBackingInt(std.math.maxInt(u32));
    try t.expectEqual(@as(usize, 0), api.glyphs(bogus).len);
    api.release(bogus);
    try t.expectEqual(@as(usize, 1), api.glyphs(b.id).len);
}

test "atlas pressure leaves warm glyphs intact if pinned geometry makes placement impossible" {
    var engine = try text.Engine.init(t.allocator, t.io, .{ .atlas = .{
        .page_size = 64,
        .sdf_pages = 0,
        .bitmap_pages = 1,
    } });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "bitmap", .size = 20, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{ .max_text_bytes = 1, .max_glyphs = 1, .max_lines = 1, .layouts = 2, .atlas_entries = 2 });
    const pinned = try engine.layout(&.{ .style = style, .text = "W", .scale = 2.5, .max_width = null });
    const warm = try engine.layout(&.{ .style = style, .text = "i", .max_width = null });
    const warm_quad = engine.glyphs(warm.id)[0];
    engine.release(warm.id);
    _ = engine.takeUploads();
    const request: text.api.Request = .{ .style = style, .text = "M", .scale = 3, .max_width = null };
    try t.expectError(error.OutOfMemory, engine.layout(&request));
    try t.expectEqual(@as(usize, 0), engine.stats().evictions);
    const hit = try engine.layout(&.{ .style = style, .text = "i", .max_width = null });
    try t.expectEqual(warm_quad, engine.glyphs(hit.id)[0]);
    try t.expectEqual(@as(usize, 0), engine.takeUploads().len);
    engine.release(hit.id);
    engine.release(pinned.id);
    _ = engine.takeUploads();
    const fits = try engine.layout(&request);
    defer engine.release(fits.id);
    try t.expectEqual(@as(usize, 1), engine.glyphs(fits.id).len);
}

test "FreeType glyph failures keep their advance and are cached as empty" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    const req: text.api.Request = .{ .style = style, .text = "A", .max_width = null };
    const original = try engine.layout(&req);
    engine.release(original.id);
    _ = engine.takeUploads();
    // Give FreeType an invalid glyph ID while keeping HarfBuzz's advance.
    for (engine.words.entries) |*entry| {
        if (entry.valid and std.mem.eql(u32, entry.cps[0..entry.cp_count], &.{'A'})) entry.glyphs[0].id = std.math.maxInt(u32);
    }
    const missing = try engine.layout(&req);
    defer engine.release(missing.id);
    try t.expectEqual(original.metrics, missing.metrics);
    try t.expectEqual(@as(usize, 0), engine.glyphs(missing.id).len);
    const face = &engine.fonts.faces.items[0];
    try t.expect(face.raster_size != 0);
    face.raster_size = 0;
    const cached = try engine.layout(&req);
    defer engine.release(cached.id);
    try t.expectEqual(original.metrics, cached.metrics);
    try t.expectEqual(@as(usize, 0), engine.glyphs(cached.id).len);
    try t.expectEqual(@as(u32, 0), face.raster_size);
}

test "prewarm reports out-of-memory strings and still warms later strings" {
    var engine = try text.Engine.init(t.allocator, t.io, .{ .atlas = .{
        .page_size = 64,
        .sdf_pages = 0,
        .bitmap_pages = 1,
    } });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "large bitmap", .size = 75, .mode = .bitmap, .fonts = text.bundled_fonts });
    try t.expectEqual(@as(usize, 2), try engine.prewarmAt(style, &.{ "W", "i", "W", "i" }, .{}));
    try t.expectEqual(@as(usize, 1), engine.takeUploads().len);
    const result = try engine.layout(&.{ .style = style, .text = "i", .max_width = null });
    defer engine.release(result.id);
    try t.expectEqual(@as(usize, 1), engine.glyphs(result.id).len);
    try t.expectEqual(@as(usize, 0), engine.takeUploads().len);
}

test "trailing whitespace never contributes to line width with either wrap mode" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    for ([_]text.api.Wrap{ .none, .word }) |wrap| {
        const plain = try engine.layout(&.{ .style = style, .text = "abc\nx", .wrap = wrap, .max_width = 500 });
        defer engine.release(plain.id);
        const padded = try engine.layout(&.{ .style = style, .text = "abc \t\u{2003}\u{3000}\nx  ", .wrap = wrap, .max_width = 500 });
        defer engine.release(padded.id);
        try t.expectEqual(plain.metrics, padded.metrics);
        const whitespace = try engine.layout(&.{ .style = style, .text = " \t\u{3000}", .wrap = wrap, .max_width = 500 });
        defer engine.release(whitespace.id);
        try t.expectEqual(@as(f32, 0), whitespace.metrics.w);
        try t.expectEqual(@as(u32, 1), whitespace.metrics.lines);
    }
}

test "prewarm and a retained 200-string screen allocate zero Zig bytes per warm frame" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counting.allocator(), t.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body");
    var storage: [200][120]u8 = undefined;
    var strings: [200][]const u8 = undefined;
    for (&strings, &storage, 0..) |*string, *buffer, i| {
        string.* = try std.fmt.bufPrint(buffer, "Entry {d}: office Tiếng Việt 日本語。", .{i});
    }
    try engine.prewarm(style, &strings);
    try t.expect(api.takeUploads().len > 0);
    var frames: [strings.len]text.api.Layout = undefined;
    var frame_bytes: usize = 0;
    var warm_hits: usize = 0;
    for (0..10) |frame| {
        const previous = engine.stats();
        const before = counting.allocated_bytes;
        for (strings, &frames) |string, *result| {
            result.* = try api.layout(&.{ .style = style, .text = string, .max_width = 310 });
            try t.expect(api.glyphs(result.id).len > 10);
        }
        var i = frames.len;
        while (i > 0) {
            i -= 1;
            api.release(frames[i].id);
        }
        try t.expectEqual(@as(usize, 0), api.takeUploads().len);
        if (frame == 0) continue;
        frame_bytes += counting.allocated_bytes - before;
        const current = engine.stats();
        try t.expectEqual(previous.shaped_misses, current.shaped_misses);
        warm_hits += current.shaped_hits - previous.shaped_hits;
    }
    try t.expectEqual(@as(usize, 0), frame_bytes);
    try t.expect(warm_hits > 0);
    std.debug.print("text warm screen: {d} Zig bytes, {d}/{d} shaped-word hits over 9 frames, zero uploads\n", .{ frame_bytes, warm_hits, warm_hits });
}

const Conformance = struct {
    passed: usize = 0,
    total: usize = 0,
    mismatch_indices: std.hash.Wyhash = std.hash.Wyhash.init(0),
    rule_counts: [64]usize = @splat(0),
};

fn conformance(source: []const u8, grapheme: bool) !Conformance {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var result: Conformance = .{};
    var cps: std.ArrayList(u32) = .empty;
    defer cps.deinit(t.allocator);
    var expected: std.ArrayList(bool) = .empty;
    defer expected.deinit(t.allocator);
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(t.allocator);
    var line_number: u32 = 0;
    while (lines.next()) |raw| {
        line_number += 1;
        const comment = std.mem.indexOfScalar(u8, raw, '#') orelse raw.len;
        var tokens = std.mem.tokenizeAny(u8, raw[0..comment], " \t\r");
        const leading = tokens.next() orelse continue;
        try t.expectEqualStrings(if (grapheme) "÷" else "×", leading);
        cps.clearRetainingCapacity();
        expected.clearRetainingCapacity();
        while (tokens.next()) |codepoint| {
            try cps.append(t.allocator, try std.fmt.parseInt(u32, codepoint, 16));
            const mark = tokens.next() orelse return error.CorruptUnicodeTest;
            if (!std.mem.eql(u8, mark, "÷") and !std.mem.eql(u8, mark, "×")) return error.CorruptUnicodeTest;
            try expected.append(t.allocator, std.mem.eql(u8, mark, "÷"));
        }
        if (cps.items.len == 0) return error.CorruptUnicodeTest;
        try actual.resize(t.allocator, cps.items.len);
        if (grapheme) {
            c.set_graphemebreaks_utf32(cps.items.ptr, cps.items.len, null, actual.items.ptr);
        } else {
            c.set_linebreaks_utf32(cps.items.ptr, cps.items.len, null, actual.items.ptr);
        }
        result.total += 1;
        var matches = true;
        for (actual.items, expected.items, 0..) |got, want, n| {
            const allowed = if (grapheme) got == c.GRAPHEMEBREAK_BREAK else got == c.LINEBREAK_ALLOWBREAK or got == c.LINEBREAK_MUSTBREAK or
                (got == c.LINEBREAK_INDETERMINATE and n + 1 == cps.items.len);
            if (allowed == want) continue;
            matches = false;
            var details = std.mem.splitScalar(u8, raw[comment..], '[');
            _ = details.next();
            for (0..n + 1) |_| _ = details.next();
            if (details.next()) |rule| {
                const dot = std.mem.indexOfScalar(u8, rule, '.') orelse 0;
                const major = std.fmt.parseInt(usize, rule[0..dot], 10) catch 0;
                if (major < result.rule_counts.len) result.rule_counts[major] += 1;
            }
            var key: [8]u8 = undefined;
            std.mem.writeInt(u32, key[0..4], line_number, .little);
            std.mem.writeInt(u32, key[4..8], @intCast(n), .little);
            result.mismatch_indices.update(&key);
        }
        result.passed += @intFromBool(matches);
    }
    return result;
}

test "Unicode 18 line and grapheme break corpora" {
    inline for (.{ "LineBreakTest.txt", "GraphemeBreakTest.txt" }, 0..) |name, i| {
        var result = try conformance(@embedFile(name), i == 1);
        std.debug.print("{s}: {d}/{d} rows pass (fingerprint {x})\n", .{ name, result.passed, result.total, result.mismatch_indices.final() });
        for (result.rule_counts, 0..) |n, rule| {
            if (n != 0) std.debug.print("  rule {d}: {d} mismatched boundaries\n", .{ rule, n });
        }
        // These are libunibreak 8.0.1's complete mismatch sets on the prefetched Unicode 18 corpora.
        try t.expectEqual(([_]usize{ 19346, 853 })[i], result.total);
        try t.expectEqual(([_]usize{ 19174, 843 })[i], result.passed);
        try t.expectEqual(([_]u64{ 0xac595bbea7d21fc8, 0x8dd87159dcd23aea })[i], result.mismatch_indices.final());
    }
}

test "prewarming a capped layout includes the ellipsis and reshaped prefix" {
    var engine = try text.Engine.init(t.allocator, t.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body-bitmap");
    const value = "office\nquiet morning";
    try t.expectEqual(@as(usize, 0), try engine.prewarmAt(style, &.{value}, .{ .max_width = 55, .max_lines = 1, .scale = 2 }));
    try t.expect(api.takeUploads().len > 0);
    const layout = try api.layout(&.{ .style = style, .text = value, .max_width = 55, .max_lines = 1, .scale = 2 });
    defer api.release(layout.id);
    try t.expect(layout.metrics.truncated);
    try t.expect(engine.lines.items[0].ellipsis != null);
    try t.expectEqual(@as(usize, 0), api.takeUploads().len);
}

test "smallest atlas pages and oversized bitmaps return a recoverable budget error" {
    var engine = try text.Engine.init(t.allocator, t.io, .{
        .atlas = .{ .page_size = 8, .sdf_pages = 1, .bitmap_pages = 1 },
    });
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const sdf = try api.style("body");
    const bitmap = try api.style("body-bitmap");
    try t.expectError(error.OutOfMemory, api.layout(&.{ .style = sdf, .text = "A", .max_width = null }));
    try t.expectError(error.OutOfMemory, api.layout(&.{ .style = bitmap, .text = "A", .max_width = null, .scale = 1000 }));
    try t.expectEqual(@as(usize, 0), engine.stats().atlas_bytes);
}

test "fresh copyright layout and zero-output HarfBuzz runs" {
    var engine = try text.Engine.init(t.allocator, t.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const style = try engine.apiEngine().style("body");
    const copyright = try engine.layout(&.{ .style = style, .text = "©", .max_width = null });
    defer engine.release(copyright.id);
    try t.expectEqual(@as(usize, 1), engine.glyphs(copyright.id).len);
    try t.expect(engine.shaped.items[0].id != 0);

    const shape = @import("shape.zig");
    var cache = try shape.Cache.init(t.allocator, 1);
    defer cache.deinit();
    const face = &engine.fonts.faces.items[0];
    const props: shape.Properties = .{
        .face = 0,
        .script = c.HB_SCRIPT_COMMON,
        .dir = .ltr,
        .language = null,
        .size_class = 20 * 64,
        .features = &.{},
    };
    for (0..2) |_| {
        const run = try cache.get(face, props, &.{}, null);
        try t.expectEqual(@as(usize, 0), run.glyphs.len);
        try t.expectEqual(@as(f32, 0), run.width);
    }
    try t.expectEqual(@as(usize, 1), cache.hits);
}

const symbol_font: text.FontFile = .{ .path = "tools/text_demo_assets/symbols.ttf" };

test "style-chain text symbols and private-use glyphs render in monochrome" {
    var engine = try text.Engine.init(t.allocator, t.io, .{});
    defer engine.deinit();
    const chain = try engine.addStyle(.{
        .name = "chain",
        .size = 20,
        .fonts = &.{ text.bundled_fonts[0], symbol_font },
    });
    const symbols = "©™♥▶®‼↔✔\u{e0a0}";
    const result = try engine.layout(&.{ .style = chain, .text = symbols, .max_width = null });
    defer engine.release(result.id);
    try t.expectEqual(@as(usize, 9), engine.glyphs(result.id).len);
    try t.expectEqual(@as(usize, 9), engine.shaped.items.len);
    for (engine.shaped.items) |glyph| try t.expect(glyph.id != 0);
    try t.expect(engine.parts.items[engine.parts.items.len - 1].props.face != 0);

    const heart = try engine.layout(&.{ .style = chain, .text = "♥", .max_width = null });
    defer engine.release(heart.id);
    const emoji_presentation = try engine.layout(&.{ .style = chain, .text = "♥\u{fe0f}", .max_width = null });
    defer engine.release(emoji_presentation.id);
    try t.expectEqual(heart.metrics, emoji_presentation.metrics);
    try t.expectEqualSlices(text.api.Glyph, engine.glyphs(heart.id), engine.glyphs(emoji_presentation.id));

    const symbol_only = try engine.addStyle(.{ .name = "symbol only", .size = 20, .fonts = &.{symbol_font} });
    const missing = try engine.layout(&.{ .style = symbol_only, .text = "😀\u{fe0f}", .max_width = null });
    defer engine.release(missing.id);
    try t.expectEqual(@as(u32, 0), engine.shaped.items[0].id);
    try t.expectEqual(@as(usize, 1), engine.glyphs(missing.id).len);
}

test "late Thai and Korean families cover names in an English request" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const earlier_count = 185;
    const dummy_bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, symbol_font.path, t.allocator, .limited(32 << 10));
    defer t.allocator.free(dummy_bytes);
    for (0..earlier_count) |i| {
        var name: [32]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "earlier-{d}.ttf", .{i});
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = dummy_bytes });
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "zz-thai.ttf", .data = @embedFile("testdata/thai.ttf") });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "zzz-korean.otf", .data = @embedFile("testdata/korean.otf") });
    var desktop = try text.SystemFonts.desktop(t.allocator, t.io, path);
    defer desktop.deinit();
    var xml: std.ArrayList(u8) = .empty;
    defer xml.deinit(t.allocator);
    try xml.appendSlice(t.allocator, "<familyset>");
    for (0..earlier_count) |i| {
        var family: [64]u8 = undefined;
        try xml.appendSlice(t.allocator, try std.fmt.bufPrint(&family, "<family lang='en'><font>earlier-{d}.ttf</font></family>", .{i}));
        try xml.appendSlice(t.allocator, "<family lang='und-Thai'><font>earlier-0.ttf</font></family>" ++
            "<family lang='und-Kore'><font>earlier-0.ttf</font></family>");
    }
    try xml.appendSlice(t.allocator, "<family lang='und-Thai'><font>zz-thai.ttf</font></family>" ++
        "<family lang='und-Kore'><font>zzz-korean.otf</font></family></familyset>");
    var android = try text.SystemFonts.fromAndroidXml(t.allocator, path, xml.items);
    defer android.deinit();
    try t.expectEqual(@as(usize, earlier_count + 2), desktop.entries.len);
    try t.expectEqual(@as(usize, 3 * earlier_count + 2), android.entries.len);
    for ([_]*const text.SystemFonts{ &desktop, &android }) |system| {
        try t.expect(std.mem.endsWith(u8, system.entries[system.entries.len - 2].file.path, "zz-thai.ttf"));
        try t.expect(std.mem.endsWith(u8, system.entries[system.entries.len - 1].file.path, "zzz-korean.otf"));
        var engine = try text.Engine.init(t.allocator, t.io, .{ .fallback = system.provider() });
        defer engine.deinit();
        const style = try engine.addStyle(.{ .name = "Latin", .size = 20, .fonts = text.bundled_fonts[0..1] });
        const request: text.api.Request = .{ .style = style, .text = "Name: ภาษาไทย 김민수", .max_width = null, .lang = "en" };
        const layout = try engine.layout(&request);
        try t.expectEqual(@as(usize, 3), engine.fonts.faces.items.len);
        try t.expect(std.mem.endsWith(u8, engine.fonts.blobs.items[1].path, "zz-thai.ttf"));
        try t.expect(std.mem.endsWith(u8, engine.fonts.blobs.items[2].path, "zzz-korean.otf"));
        for (engine.shaped.items) |glyph| try t.expect(glyph.id != 0);
        engine.release(layout.id);
        _ = engine.takeUploads();
        const warm = try engine.layout(&request);
        engine.release(warm.id);
        try t.expectEqual(@as(usize, 0), engine.takeUploads().len);
    }
}

test "bitmap page warms a fitting set and evicts the oldest glyph under a cycle" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counting.allocator(), t.io, .{
        .word_cache_sets = 1,
        .atlas = .{ .page_size = 16, .sdf_pages = 0, .bitmap_pages = 1 },
    });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "tiny", .size = 6, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{ .max_text_bytes = 1, .max_glyphs = 1, .layouts = 1, .atlas_entries = 5 });
    const bytes = counting.allocated_bytes;
    const Key = @import("atlas.zig").Key;
    var keys: [6]Key = undefined;
    for ([_][]const u8{ "A", "B", "C", "D", "A", "E", "F", "B", "C", "D" }, 0..) |character, i| {
        const layout = try engine.layout(&.{ .style = style, .text = character, .max_width = null, .use_reserved_layout = true });
        const part = engine.parts.items[0];
        const key: Key = .{
            .face = part.props.face,
            .glyph = engine.shaped.items[0].id,
            .size = 6 * 64,
            .mode = @backingInt(text.api.GlyphMode.bitmap),
        };
        keys[character[0] - 'A'] = key;
        if (i >= 5) {
            const victim = "BCDAE"[i - 5];
            try t.expect(!engine.atlas.lookup.contains(keys[victim - 'A']));
        }
        try t.expectEqual(@max(i, 4) - 4, engine.stats().evictions);
        engine.release(layout.id);
        engine.flushReleases();
    }
    const warmed = engine.stats().evictions;
    for (0..3) |_| {
        for ([_][]const u8{ "F", "B", "C", "D" }) |character| {
            const layout = try engine.layout(&.{ .style = style, .text = character, .max_width = null, .use_reserved_layout = true });
            engine.release(layout.id);
        }
        engine.flushReleases();
        try t.expectEqual(warmed, engine.stats().evictions);
    }
    try t.expectEqual(bytes, counting.allocated_bytes);
}

test "layout generations wrap to one and the slot stays reusable" {
    var engine = try text.Engine.init(t.allocator, t.io, .{});
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 20, .fonts = text.bundled_fonts });
    const req: text.api.Request = .{ .style = style, .text = "A", .max_width = null };
    engine.release((try engine.layout(&req)).id);
    engine.layouts.items[0].generation = std.math.maxInt(u16) - 1;
    const before = try engine.layout(&req);
    engine.release(before.id);
    const last = try engine.layout(&req);
    engine.release(last.id);
    const wrapped = try engine.layout(&req);
    defer engine.release(wrapped.id);
    try t.expectEqual(@as(usize, 1), engine.layouts.items.len);
    try t.expectEqual(@as(u32, 1 << 16), @backingInt(wrapped.id));
    engine.release(before.id);
    engine.release(last.id);
    try t.expectEqual(@as(usize, 1), engine.glyphs(wrapped.id).len);
}

test "measure-only releases and prewarm can reclaim pages without taking uploads" {
    var engine = try text.Engine.init(t.allocator, t.io, .{
        .atlas = .{ .page_size = 64, .sdf_pages = 1, .bitmap_pages = 0 },
    });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 20, .fonts = text.bundled_fonts });
    const a_req: text.api.Request = .{ .style = style, .text = "A", .max_width = null };
    const b_req: text.api.Request = .{ .style = style, .text = "B", .max_width = null };
    const a = try engine.layout(&a_req);
    engine.flushReleases();
    try t.expectError(error.OutOfMemory, engine.layout(&b_req));
    engine.release(a.id);
    try t.expectError(error.OutOfMemory, engine.layout(&b_req));
    engine.flushReleases();
    engine.flushReleases();
    const b = try engine.layout(&b_req);
    engine.release(b.id);
    try t.expectEqual(@as(usize, 1), try engine.prewarmAt(style, &.{"A"}, .{}));
    engine.flushReleases();
    try t.expectEqual(@as(usize, 0), try engine.prewarmAt(style, &.{ "A", "B", "A" }, .{}));
    const last = try engine.layout(&a_req);
    defer engine.release(last.id);
    try t.expectEqual(@as(usize, 1), engine.takeUploads().len);
    try t.expectEqual(@as(usize, 0), engine.takeUploads().len);
}

test "negative chain cmap results survive style and language coverage misses" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try fixture(counting.allocator());
    defer engine.deinit();
    const chain: []const text.FontFile = &.{ text.bundled_fonts[0], raw_fonts[0], raw_fonts[1] };
    const sdf = try engine.addStyle(.{ .name = "SDF", .size = 20, .fonts = chain });
    const bitmap = try engine.addStyle(.{ .name = "Bitmap", .size = 16, .mode = .bitmap, .fonts = chain });
    const primary = try engine.fonts.first(engine.styleSpec(sdf).?);
    const japanese = c.hb_language_from_string("ja", 2);
    const english = c.hb_language_from_string("en", 2);
    const first = try engine.fonts.select(sdf, primary, &.{'日'}, japanese);
    try t.expect(first != primary);
    try t.expectEqual(@as(usize, 2), engine.fonts.faces.items.len);

    // Reopening the rejected variable face would allocate its axes.
    const allocations = counting.allocations;
    try t.expectEqual(first, try engine.fonts.select(bitmap, primary, &.{'日'}, english));
    try t.expectEqual(allocations, counting.allocations);
    try t.expectEqual(@as(usize, 2), engine.fonts.faces.items.len);
}

test "reserved font coverage retains existing keys and replaces entries without allocation" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try fixture(counting.allocator());
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "Body", .size = 16, .fonts = raw_fonts });
    const primary = try engine.fonts.first(engine.styleSpec(style).?);
    const lang = c.hb_language_from_string("ja", 2);
    const japanese = try engine.fonts.select(style, primary, &.{'日'}, lang);
    try t.expect(japanese != primary);
    _ = try engine.fonts.reserve(false);
    const bytes = counting.allocated_bytes;
    try t.expectEqual(japanese, try engine.fonts.select(style, primary, &.{'日'}, lang));
    for (0xF0000..0xF1100) |cp| {
        try t.expectEqual(primary, try engine.fonts.select(style, primary, &.{@intCast(cp)}, lang));
    }
    try t.expectEqual(japanese, try engine.fonts.select(style, primary, &.{'日'}, lang));
    try t.expectEqual(bytes, counting.allocated_bytes);
}

test "reserved atlas evicts unpinned LRU entries and grows when all entries are pinned" {
    var counts = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counts.allocator(), .failing, .{ .atlas = .{ .page_size = 256 } });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "bitmap", .size = 16, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{ .max_text_bytes = 2, .max_glyphs = 2, .max_lines = 1, .layouts = 2, .atlas_entries = 2 });
    try t.expectEqual(256 * 256, engine.stats().atlas_bytes);
    const allocations = counts.allocations;

    const ab = try engine.layout(&.{ .style = style, .text = "AB", .max_width = null, .use_reserved_layout = true });
    engine.release(ab.id);
    _ = engine.takeUploads();
    const a = try engine.layout(&.{ .style = style, .text = "A", .max_width = null, .use_reserved_layout = true });
    engine.release(a.id);
    _ = engine.takeUploads();
    const c_only = try engine.layout(&.{ .style = style, .text = "C", .max_width = null, .use_reserved_layout = true });
    engine.release(c_only.id);
    _ = engine.takeUploads();
    try t.expectEqual(2, engine.atlas.entries.items.len);
    try t.expectEqual(1, engine.stats().evictions);
    const a_again = try engine.layout(&.{ .style = style, .text = "A", .max_width = null, .use_reserved_layout = true });
    defer engine.release(a_again.id);
    try t.expectEqual(0, engine.takeUploads().len);
    try t.expectEqual(allocations, counts.allocations);
    try t.expectEqual(0, engine.stats().atlas_over_budget);

    const reserved_head = engine.reserve_classes.items[0].head;
    const cd = try engine.layout(&.{ .style = style, .text = "CD", .max_width = null });
    defer engine.release(cd.id);
    try t.expectEqual(reserved_head, engine.reserve_classes.items[0].head);
    try t.expectEqual(2, engine.glyphs(cd.id).len);
    try t.expectEqual(3, engine.atlas.lookup.count());
    try t.expectEqual(1, engine.stats().atlas_over_budget);
    try t.expectEqual(1, engine.stats().evictions);
}

test "ellipsized text at the reserve bound reuses the layout and shaping scratch" {
    var counts = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counts.allocator(), .failing, .{});
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 16, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{ .max_text_bytes = 96, .max_glyphs = 96, .max_lines = 1, .layouts = 1, .atlas_entries = 16 });
    try t.expectEqual(0, try engine.prewarmAt(style, &.{"ab abab abab abab abab"}, .{
        .max_width = 70,
        .max_lines = 1,
    }));
    _ = engine.takeUploads();
    const allocations = counts.allocations;
    const bytes = counts.allocated_bytes;
    var input: [96]u8 = undefined;
    for (&input, 0..) |*ch, i| ch.* = if (i % 6 == 5) ' ' else 'a' + @as(u8, @intCast(i % 2));

    text.native_alloc.start();
    const result = engine.layout(&.{ .style = style, .text = &input, .max_width = 70, .max_lines = 1, .use_reserved_layout = true });
    const native = text.native_alloc.stop();
    const layout = try result;
    defer engine.release(layout.id);
    try t.expect(layout.metrics.truncated);
    try t.expectEqual(1, engine.apiEngine().lines(layout.id).len);
    try t.expectEqual(0, native.calls);
    try t.expectEqual(allocations, counts.allocations);
    try t.expectEqual(bytes, counts.allocated_bytes);
}

test "reserved classes stay isolated when a class runs out of slots" {
    var engine = try text.Engine.init(t.allocator, .failing, .{ .atlas = .{ .page_size = 256 } });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 16, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{
        .classes = &.{
            .{ .max_text_bytes = 400, .max_glyphs = 400, .max_lines = 6, .layouts = 1 },
            .{ .max_text_bytes = 40, .max_glyphs = 40, .max_lines = 1, .layouts = 1 },
        },
        .atlas_entries = 16,
    });
    try engine.prewarm(style, &.{ "abc", &(@as([401]u8, @splat('a'))) });
    try t.expectEqual(0, engine.stats().reserve_misses);
    var req: text.api.Request = .{ .style = style, .text = "abc", .max_width = null, .reserve_layout = .{ .storage_bytes = 40 } };
    const small = try engine.layout(&req);
    try t.expect(engine.isReserved(small.id));
    const exhausted = try engine.layout(&req);
    defer engine.release(exhausted.id);
    try t.expect(!engine.isReserved(exhausted.id));
    try t.expectEqual(1, engine.stats().reserve_misses);

    req.reserve_layout = .{ .class = 0 };
    const large = try engine.layout(&req);
    try t.expect(engine.isReserved(large.id));

    engine.release(small.id);
    req.reserve_layout = .{ .storage_bytes = 40 };
    const reused = try engine.layout(&req);
    defer engine.release(reused.id);
    try t.expect(engine.isReserved(reused.id));
    try t.expect(!engine.isReserved(small.id));
    try t.expectEqual(1, engine.stats().reserve_misses);

    // Simulate a shaping pass that exceeds the shared scratch budget while the slot still fits.
    engine.shaped.deinit(engine.a);
    engine.shaped = .empty;
    req.reserve_layout = .{ .class = 0 };
    engine.release(large.id);
    const grew_scratch = try engine.layout(&req);
    defer engine.release(grew_scratch.id);
    try t.expect(engine.isReserved(grew_scratch.id));
    try t.expectEqual(2, engine.stats().reserve_misses);
}

test "reserve class selection uses each request's bytes, glyphs, lines and rich attributes" {
    var engine = try text.Engine.init(t.allocator, .failing, .{ .atlas = .{ .page_size = 256 } });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 16, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{
        .classes = &.{
            .{ .max_text_bytes = 40, .max_glyphs = 10, .max_lines = 1, .max_rich_styles = 0, .max_objects = 0, .layouts = 1 },
            .{ .max_text_bytes = 400, .max_glyphs = 400, .max_lines = 6, .max_rich_styles = 1, .max_objects = 1, .layouts = 1 },
        },
        .atlas_entries = 16,
    });
    const long: [200]u8 = @splat('a');
    const Case = struct {
        bytes: []const u8,
        hint: usize = 0,
        width: ?f32 = null,
        max_lines: u32 = 0,
        rich: ?text.api.Attributes = null,
        class: usize,
    };
    const cases: []const Case = &.{
        .{ .bytes = "abc", .class = 0 },
        .{ .bytes = &long, .class = 1 },
        .{ .bytes = long[0..60], .hint = 40, .class = 1 },
        .{ .bytes = long[0..20], .hint = 40, .class = 1 },
        .{ .bytes = "abc", .hint = 512, .class = 1 },
        .{ .bytes = "abc", .hint = 41, .class = 1 },
        .{ .bytes = "aa bb cc", .width = 25, .class = 1 },
        .{ .bytes = "aa bb cc", .width = 25, .max_lines = 1, .class = 0 },
        .{ .bytes = "abc", .rich = .{ .styles = &.{.{}}, .runs = &.{.{ .cp_start = 0, .cp_end = 3, .style_id = 0 }} }, .class = 1 },
        .{ .bytes = "\u{fffc}", .rich = .{ .objects = &.{.{ .cp = 0, .icon = .{ .id = 0 } }} }, .class = 1 },
    };
    for (cases) |case| {
        const expected = &engine.reserve_classes.items[case.class];
        try t.expect(expected.head != null);
        const layout = try engine.layout(&.{
            .style = style,
            .text = case.bytes,
            .max_width = case.width,
            .max_lines = case.max_lines,
            .rich = case.rich,
            .use_reserved_layout = true,
            .reserve_layout = if (case.hint != 0) .{ .storage_bytes = case.hint } else null,
        });
        try t.expect(engine.isReserved(layout.id));
        try t.expectEqual(null, expected.head);
        engine.release(layout.id);
        engine.flushReleases();
    }
    try t.expectEqual(0, engine.stats().reserve_misses);
    const invalid = try engine.layout(&.{ .style = style, .text = "abc", .max_width = null, .reserve_layout = .{ .class = 7 } });
    defer engine.release(invalid.id);
    try t.expect(!engine.isReserved(invalid.id));
    try t.expectEqual(1, engine.stats().reserve_misses);
}

test "a legacy slot can hold requests beyond its nominal bounds" {
    var engine = try text.Engine.init(t.allocator, .failing, .{});
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 16, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{ .max_text_bytes = 64, .max_glyphs = 64, .layouts = 1, .atlas_entries = 16 });
    const long: [70]u8 = @splat('a');
    try engine.prewarm(style, &.{&long});
    var req: text.api.Request = .{ .style = style, .text = &long, .max_width = null, .use_reserved_layout = true };
    const layout = try engine.layout(&req);
    try t.expect(engine.isReserved(layout.id));
    try t.expectEqual(long.len, engine.glyphs(layout.id).len);
    engine.release(layout.id);
    try t.expectEqual(0, engine.stats().reserve_misses);

    try engine.reserveText(.{ .max_rich_styles = 0, .max_objects = 0, .atlas_entries = 16 });
    req.text = "\u{fffc}";
    req.rich = .{
        .styles = &.{.{}},
        .objects = &.{.{ .cp = 0, .icon = .{ .id = 0 } }},
    };
    req.use_reserved_layout = false;
    engine.release((try engine.layout(&req)).id);
    engine.flushReleases();
    req.use_reserved_layout = true;
    const rich_layout = try engine.layout(&req);
    defer engine.release(rich_layout.id);
    try t.expect(engine.isReserved(rich_layout.id));
    try t.expectEqual(0, engine.stats().reserve_misses);
}

test "atlas-only reserves leave classes alone and mixed layout reserves are rejected" {
    var engine = try text.Engine.init(t.allocator, .failing, .{});
    defer engine.deinit();
    try engine.reserveText(.{ .atlas_entries = 16 });
    try t.expectEqual(0, engine.reserve_classes.items.len);
    const class: text.Engine.LayoutClass = .{ .max_text_bytes = 40, .max_glyphs = 40, .layouts = 1 };
    try t.expectError(error.InvalidReserve, engine.reserveText(.{
        .classes = &.{class},
        .max_rich_styles = 0,
        .atlas_entries = 16,
    }));
    try t.expectEqual(0, engine.reserve_classes.items.len);
    try engine.reserveText(.{ .classes = &.{class}, .atlas_entries = 16 });
    try engine.reserveText(.{ .atlas_entries = 32 });
    try t.expectEqual(1, engine.reserve_classes.items.len);
    try t.expectEqual(40, engine.reserve_classes.items[0].limits.max_text_bytes);
    try t.expectEqual(1, engine.reserve_classes.items[0].limits.layouts);
}

test "text reserve size classes reduce live memory for mixed label budgets" {
    const small: text.Engine.LayoutClass = .{ .max_text_bytes = 40, .max_glyphs = 40, .max_lines = 1, .layouts = 300 };
    const large: text.Engine.LayoutClass = .{ .max_text_bytes = 400, .max_glyphs = 400, .max_lines = 6, .layouts = 8 };
    const measure = struct {
        fn reserve(cap: text.Engine.TextCapacity) !usize {
            var counts = t.FailingAllocator.init(t.allocator, .{});
            var engine = try text.Engine.init(counts.allocator(), .failing, .{});
            defer engine.deinit();
            _ = try engine.addStyle(.{ .name = "body", .size = 16, .mode = .bitmap, .fonts = text.bundled_fonts });
            const before = counts.allocated_bytes - counts.freed_bytes;
            try engine.reserveText(cap);
            return counts.allocated_bytes - counts.freed_bytes - before;
        }
    }.reserve;
    const mixed = try measure(.{ .classes = &.{ small, large }, .atlas_entries = 513 });
    const uniform = try measure(.{
        .max_text_bytes = large.max_text_bytes,
        .max_glyphs = large.max_glyphs,
        .max_lines = large.max_lines,
        .layouts = small.layouts + large.layouts,
        .atlas_entries = 513,
    });
    std.debug.print("308-layout text reserve: {d} bytes with size classes, {d} bytes with one class\n", .{ mixed, uniform });
    try t.expect(mixed * 2 < uniform);
}

fn stopsOf(engine: *text.Engine, buffer: []text.api.caret.Stop, req: text.api.Request) ![]const text.api.caret.Stop {
    return engine.apiEngine().caretStops(&req, buffer);
}

fn expectBytes(stops: []const text.api.caret.Stop, bytes: []const u32) !void {
    var actual: [64]u32 = undefined;
    for (stops, 0..) |stop, i| actual[i] = stop.byte;
    try t.expectEqualSlices(u32, bytes, actual[0..stops.len]);
}

fn expectRoundTrip(stops: []const text.api.caret.Stop) !void {
    for (stops, 0..) |stop, i| {
        try t.expectEqual(i, text.api.caret.indexAt(stops, stop.x, stop.top + 1));
        try t.expectEqual(i, text.api.caret.indexOfByte(stops, stop.byte));
        const rect = text.api.caret.rectAt(stops, i);
        try t.expectEqual(stop.x, rect.x);
        try t.expectEqual(stop.bottom - stop.top, rect.h);
    }
}

test "caret stops cover Latin, trailing spaces and end of text with round trips" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    var buffer: [32]text.api.caret.Stop = undefined;
    const hello = try stopsOf(&engine, &buffer, .{ .style = style, .text = "Hello", .max_width = null });
    try expectBytes(hello, &.{ 0, 1, 2, 3, 4, 5 });
    try t.expectEqual(@as(f32, 0), hello[0].x);
    for (hello[1..], hello[0 .. hello.len - 1]) |next, prev| try t.expect(next.x > prev.x);
    const measured = try engine.layout(&.{ .style = style, .text = "Hello", .max_width = null });
    defer engine.release(measured.id);
    try t.expectApproxEqAbs(measured.metrics.w, hello[5].x, 0.001);
    try t.expectEqual(measured.metrics.h, hello[0].bottom - hello[0].top);
    try expectRoundTrip(hello);

    // The caret after trailing spaces moves even though the laid-out width does not.
    const padded = try stopsOf(&engine, &buffer, .{ .style = style, .text = "ab  ", .max_width = null });
    try expectBytes(padded, &.{ 0, 1, 2, 3, 4 });
    const plain = try engine.layout(&.{ .style = style, .text = "ab  ", .max_width = null });
    defer engine.release(plain.id);
    try t.expectApproxEqAbs(plain.metrics.w, padded[2].x, 0.001);
    try t.expect(padded[3].x > padded[2].x);
    try t.expectApproxEqAbs(padded[3].x - padded[2].x, padded[4].x - padded[3].x, 0.001);
    try expectRoundTrip(padded);

    const empty = try stopsOf(&engine, &buffer, .{ .style = style, .text = "", .max_width = null });
    try expectBytes(empty, &.{0});
    try t.expect(empty[0].bottom > 0);
    const spaces = try stopsOf(&engine, &buffer, .{ .style = style, .text = "  ", .max_width = null });
    try expectBytes(spaces, &.{ 0, 1, 2 });
    try t.expect(spaces[2].x > 0);

    try t.expectError(error.OutOfMemory, stopsOf(&engine, buffer[0..5], .{ .style = style, .text = "Hello", .max_width = null }));
    try t.expectError(error.InvalidAttributes, stopsOf(&engine, &buffer, .{ .style = style, .text = "Hello", .max_width = null, .max_lines = 1 }));
    try t.expectError(error.InvalidAttributes, stopsOf(&engine, &buffer, .{ .style = style, .text = "Hello", .max_width = null, .rich = .{} }));
}

test "caret stops skip combining marks, ligature interiors and count Japanese per character" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    var buffer: [32]text.api.caret.Stop = undefined;
    const marks = try stopsOf(&engine, &buffer, .{ .style = style, .lang = "vi", .text = "a\u{302}\u{301}x\u{302}\u{301}e", .max_width = null });
    try expectBytes(marks, &.{ 0, 5, 10, 11 });
    try expectRoundTrip(marks);
    // "ffi" is one glyph: the caret may sit before and after it but not inside.
    const ligature = try stopsOf(&engine, &buffer, .{ .style = style, .text = "office", .max_width = null });
    try expectBytes(ligature, &.{ 0, 1, 4, 5, 6 });
    try expectRoundTrip(ligature);
    const split = try engine.addStyle(.{ .name = "plain", .size = 24, .fonts = raw_fonts, .features = &.{"-liga"} });
    const letters = try stopsOf(&engine, &buffer, .{ .style = split, .text = "office", .max_width = null });
    try expectBytes(letters, &.{ 0, 1, 2, 3, 4, 5, 6 });
    const japanese = try stopsOf(&engine, &buffer, .{ .style = style, .lang = "ja", .text = "日本語", .max_width = null });
    try expectBytes(japanese, &.{ 0, 3, 6, 9 });
    for (japanese, 0..) |stop, i| try t.expectApproxEqAbs(@as(f32, 24) * @as(f32, @floatFromInt(i)), stop.x, 0.001);
}

test "right-to-left Arabic stops run right to left in logical order" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const fonts: []const text.FontFile = &.{.{ .path = "arabic.ttf" }};
    const style = try engine.addStyle(.{ .name = "arabic", .fonts = fonts, .size = 24 });
    var buffer: [32]text.api.caret.Stop = undefined;
    const stops = try stopsOf(&engine, &buffer, .{ .style = style, .text = "ببب", .max_width = null });
    try expectBytes(stops, &.{ 0, 2, 4, 6 });
    const measured = try engine.layout(&.{ .style = style, .text = "ببب", .max_width = null });
    defer engine.release(measured.id);
    try t.expectApproxEqAbs(measured.metrics.w, stops[0].x, 0.001);
    try t.expectApproxEqAbs(@as(f32, 0), stops[3].x, 0.001);
    for (stops[1..], stops[0 .. stops.len - 1]) |next, prev| try t.expect(next.x < prev.x);
    try expectRoundTrip(stops);
    var rects: [2]text.api.Rect = undefined;
    try t.expectEqual(@as(usize, 1), text.api.caret.selectionRects(stops, 2, 4, &rects));
    try t.expectApproxEqAbs(stops[2].x, rects[0].x, 0.001);
    try t.expectApproxEqAbs(stops[1].x - stops[2].x, rects[0].w, 0.001);
}

test "caret stops follow wrapped lines, hard breaks and selections across lines" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    var buffer: [32]text.api.caret.Stop = undefined;
    const one = try engine.layout(&.{ .style = style, .text = "aaa", .max_width = null });
    defer engine.release(one.id);
    // Room for one word per line.
    const wrapped = try stopsOf(&engine, &buffer, .{ .style = style, .text = "aaa bbb ccc", .max_width = one.metrics.w + 2 });
    try expectBytes(wrapped, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 });
    try t.expectEqual(@as(u32, 0), wrapped[3].line);
    try t.expectEqual(@as(u32, 1), wrapped[4].line);
    try t.expectEqual(@as(u32, 2), wrapped[8].line);
    try t.expectEqual(@as(u32, 2), wrapped[11].line);
    // The hanging space stays on its line after the word's end.
    try t.expect(wrapped[3].x > wrapped[2].x);
    try t.expectEqual(@as(f32, 0), wrapped[4].x);
    try expectRoundTrip(wrapped);
    var rects: [4]text.api.Rect = undefined;
    const count = text.api.caret.selectionRects(wrapped, 1, 9, &rects);
    try t.expectEqual(@as(usize, 3), count);
    try t.expectEqual(wrapped[1].x, rects[0].x);
    try t.expectEqual(wrapped[0].top, rects[0].y);
    try t.expectEqual(wrapped[4].top, rects[1].y);
    try t.expectApproxEqAbs(wrapped[7].x, rects[1].w, 0.001);
    try t.expectApproxEqAbs(wrapped[9].x, rects[2].w, 0.001);

    const breaks = try stopsOf(&engine, &buffer, .{ .style = style, .text = "a\r\nb\n\nc", .max_width = null });
    try expectBytes(breaks, &.{ 0, 1, 3, 4, 5, 6, 7 });
    for (breaks, [_]u32{ 0, 0, 1, 1, 2, 3, 3 }) |stop, line| try t.expectEqual(line, stop.line);
    try expectRoundTrip(breaks);
}

test "caret stops allocate nothing once the scratch is warm" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counting.allocator(), t.io, .{ .font_root = test_font_root, .default_fonts = raw_fonts });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    var buffer: [64]text.api.caret.Stop = undefined;
    const warm = "Tiếng Việt office 日本語 ";
    _ = try stopsOf(&engine, &buffer, .{ .style = style, .text = warm, .max_width = null });
    const before = counting.allocated_bytes;
    for (0..8) |_| {
        _ = try stopsOf(&engine, &buffer, .{ .style = style, .text = warm, .max_width = null });
        _ = try stopsOf(&engine, &buffer, .{ .style = style, .text = "office ", .max_width = null });
    }
    try t.expectEqual(before, counting.allocated_bytes);
}



fn caretAt(byte: u32, line: u32, x: f32) text.api.caret.Stop {
    return .{ .byte = byte, .line = line, .x = x, .top = @as(f32, @floatFromInt(line)) * 10, .bottom = @as(f32, @floatFromInt(line + 1)) * 10 };
}

test "caret point and byte queries over two lines" {
    const stops = [_]text.api.caret.Stop{ caretAt(0, 0, 0), caretAt(1, 0, 8), caretAt(2, 0, 16), caretAt(3, 1, 0), caretAt(4, 1, 8) };
    try t.expectEqual(@as(usize, 1), text.api.caret.indexAt(&stops, 7, 3));
    try t.expectEqual(@as(usize, 2), text.api.caret.indexAt(&stops, 100, -5));
    try t.expectEqual(@as(usize, 3), text.api.caret.indexAt(&stops, -4, 12));
    try t.expectEqual(@as(usize, 4), text.api.caret.indexAt(&stops, 9, 99));
    try t.expectEqual(@as(usize, 2), text.api.caret.indexOfByte(&stops, 2));
    try t.expectEqual(@as(usize, 4), text.api.caret.indexOfByte(&stops, 40));
    try t.expectEqual(@as(usize, 0), text.api.caret.indexOfByte(&stops, 0));
    for (stops, 0..) |s, i| try t.expectEqual(i, text.api.caret.indexAt(&stops, s.x, s.top + 1));
    try t.expectEqual(text.api.Rect{ .x = 8, .y = 10, .w = 0, .h = 10 }, text.api.caret.rectAt(&stops, 4));
}

test "caret selection rectangles split per line and skip empty spans" {
    const stops = [_]text.api.caret.Stop{ caretAt(0, 0, 0), caretAt(1, 0, 8), caretAt(2, 0, 16), caretAt(3, 1, 0), caretAt(4, 1, 8), caretAt(5, 1, 16) };
    var out: [4]text.api.Rect = undefined;
    try t.expectEqual(@as(usize, 1), text.api.caret.selectionRects(&stops, 1, 2, &out));
    try t.expectEqual(text.api.Rect{ .x = 8, .y = 0, .w = 8, .h = 10 }, out[0]);
    try t.expectEqual(@as(usize, 2), text.api.caret.selectionRects(&stops, 1, 4, &out));
    try t.expectEqual(text.api.Rect{ .x = 8, .y = 0, .w = 8, .h = 10 }, out[0]);
    try t.expectEqual(text.api.Rect{ .x = 0, .y = 10, .w = 8, .h = 10 }, out[1]);
    try t.expectEqual(@as(usize, 0), text.api.caret.selectionRects(&stops, 2, 2, &out));
    try t.expectEqual(@as(usize, 1), text.api.caret.selectionRects(&stops, 0, 99, out[0..1]));
}

test "caret right-to-left stops report ascending bytes with falling x" {
    const stops = [_]text.api.caret.Stop{ caretAt(0, 0, 24), caretAt(2, 0, 16), caretAt(4, 0, 8), caretAt(6, 0, 0) };
    var out: [1]text.api.Rect = undefined;
    try t.expectEqual(@as(usize, 1), text.api.caret.selectionRects(&stops, 2, 4, &out));
    try t.expectEqual(text.api.Rect{ .x = 8, .y = 0, .w = 8, .h = 10 }, out[0]);
    try t.expectEqual(@as(usize, 1), text.api.caret.indexAt(&stops, 15, 1));
}

test "caret stops at the reserved bound allocate nothing on first use" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counting.allocator(), t.io, .{ .font_root = test_font_root, .default_fonts = raw_fonts });
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = raw_fonts });
    try engine.reserveText(.{ .max_text_bytes = 64, .max_glyphs = 64, .layouts = 1, .atlas_entries = 64 });
    try t.expectEqual(0, try engine.prewarmAt(style, &.{"ab"}, .{}));
    var buffer: [65]text.api.caret.Stop = undefined;
    const before = counting.allocated_bytes;
    const stops = try stopsOf(&engine, &buffer, .{ .style = style, .text = "Tiếng Việt office 日本語 ab  ", .max_width = null });
    try t.expect(stops.len > 20);
    try t.expectEqual(before, counting.allocated_bytes);
}

const warm_paragraph = "静かな朝、窓から入る光が机の上を照らします。Tiếng Việt: 日本語の文章は、句読点と文字の間で自然に折り返されます。";

fn bundledEngine(a: std.mem.Allocator, threads: ?u8) !text.Engine {
    var engine = try text.Engine.init(a, t.io, .{ .raster_threads = threads });
    errdefer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    return engine;
}

test "worker-thread rasterization places the same pixels and quads as the engine thread" {
    var serial = try bundledEngine(t.allocator, 0);
    defer serial.deinit();
    var parallel = try bundledEngine(t.allocator, 3);
    defer parallel.deinit();
    const a = serial.apiEngine();
    const b = parallel.apiEngine();
    const style = try a.style("body");
    const bitmap = try a.style("body-bitmap");
    var results: [2]text.api.Layout = undefined;
    for ([_]text.api.StyleId{ style, bitmap }) |id| {
        results[0] = try a.layout(&.{ .style = id, .text = warm_paragraph, .lang = "ja", .max_width = 390 });
        results[1] = try b.layout(&.{ .style = id, .text = warm_paragraph, .lang = "ja", .max_width = 390 });
        defer a.release(results[0].id);
        defer b.release(results[1].id);
        try t.expectEqual(results[0].metrics, results[1].metrics);
        try t.expectEqualSlices(text.api.Glyph, a.glyphs(results[0].id), b.glyphs(results[1].id));
    }
    try t.expectEqual(serial.atlas.lookup.count(), parallel.atlas.lookup.count());
    const serial_uploads = a.takeUploads();
    const parallel_uploads = b.takeUploads();
    try t.expectEqual(serial_uploads.len, parallel_uploads.len);
    for (serial_uploads, parallel_uploads) |left, right| {
        try t.expectEqual(left.atlas, right.atlas);
        try t.expectEqualSlices(u8, left.pixels, right.pixels);
    }
    // The batch left nothing behind for the next layout.
    try t.expectEqual(@as(usize, 0), parallel.atlas.ready.count());
}

test "prewarmSet leaves the first layout nothing to rasterize or allocate" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counting.allocator(), t.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body");
    try t.expectEqual(@as(usize, 0), try engine.prewarmSet(.{ .scripts = &.{.latin}, .glyphs = warm_paragraph, .lang = "ja" }));
    try t.expect(engine.atlas.lookup.count() > 100);
    try t.expect(api.takeUploads().len > 0);
    const resident = engine.atlas.lookup.count();
    const before = counting.allocated_bytes;
    const layout = try api.layout(&.{ .style = style, .text = warm_paragraph, .lang = "ja", .max_width = 390 });
    defer api.release(layout.id);
    try t.expectEqual(resident, engine.atlas.lookup.count());
    try t.expectEqual(@as(usize, 0), api.takeUploads().len);
    try t.expect(counting.allocated_bytes - before < 64 * 1024);
}

test "prewarmPoll warms in bounded steps with and without worker threads" {
    for ([_]?u8{ 0, 2 }) |threads| {
        var engine = try bundledEngine(t.allocator, threads);
        defer engine.deinit();
        const api = engine.apiEngine();
        const style = try api.style("body");
        try engine.prewarmStart(.{ .glyphs = warm_paragraph, .lang = "ja" });
        var polls: usize = 0;
        while (try engine.prewarmPoll(8) == .running) : (polls += 1) {
            try t.expect(polls < 10_000);
            if (engine.warm) |job| if (job.phase == .raster and job.threaded) job.job.join();
        }
        try t.expect(polls > 3);
        try t.expectEqual(text.Engine.PrewarmState.done, try engine.prewarmPoll(8));
        try t.expect(engine.warm == null);
        const resident = engine.atlas.lookup.count();
        const layout = try api.layout(&.{ .style = style, .text = "静かな朝、窓から入る光が", .lang = "ja", .max_width = 390 });
        defer api.release(layout.id);
        try t.expectEqual(resident, engine.atlas.lookup.count());
    }
}

test "prewarmStart rejects bad sets and deinit ends a warm whose workers are still running" {
    var engine = try bundledEngine(t.allocator, 3);
    defer engine.deinit();
    try t.expectError(error.UnknownStyle, engine.prewarmStart(.{ .styles = &.{99} }));
    try t.expectError(error.FontLoad, engine.prewarmStart(.{ .scale = 0 }));
    const long_lang: [128]u8 = @splat('x');
    try t.expectError(error.FontLoad, engine.prewarmStart(.{ .lang = &long_lang }));
    try t.expect(engine.warm == null);
    // Latin plus kana is several hundred glyphs: the workers need far longer than the polls below.
    try engine.prewarmStart(.{ .scripts = &.{ .latin, .kana }, .glyphs = warm_paragraph, .lang = "ja" });
    while (engine.warm.?.phase == .collect) _ = try engine.prewarmPoll(1000);
    const job = engine.warm.?;
    try t.expectEqual(.raster, job.phase);
    try t.expect(job.job.spawned > 0);
    // Leaving the test runs deinit, which cancels the warm and joins those workers.
}

test "a style whose font is missing is skipped and the warm still completes" {
    var engine = try bundledEngine(t.allocator, 2);
    defer engine.deinit();
    const api = engine.apiEngine();
    const body = try api.style("body");
    const missing = try engine.addStyle(.{ .name = "missing", .size = 24, .fonts = &.{.{ .path = "no-such-font.ttf" }} });
    try engine.prewarmStart(.{ .styles = &.{ missing, body }, .glyphs = warm_paragraph, .lang = "ja" });
    var polls: usize = 0;
    while (try engine.prewarmPoll(64) == .running) polls += 1;
    try t.expect(engine.warm == null);
    try t.expect(engine.atlas.lookup.count() > 40);
    // The warm is over, so layouts batch again.
    const batches = engine.ahead_batches;
    const layout = try api.layout(&.{ .style = body, .text = "ぁぃぅぇぉゃゅょゎっ", .lang = "ja", .max_width = 390 });
    defer api.release(layout.id);
    try t.expectEqual(batches + 1, engine.ahead_batches);
    // A set of only the missing style ends cleanly too, and an error from a later set does not wedge the engine.
    try t.expectEqual(@as(usize, 0), try engine.prewarmSet(.{ .styles = &.{missing}, .glyphs = "abc" }));
    try t.expect(engine.warm == null);
}

test "prewarmAt batches its cold glyphs on the worker threads and prewarmSet reports glyphs the atlas could not hold" {
    var engine = try bundledEngine(t.allocator, 2);
    defer engine.deinit();
    const style = try engine.apiEngine().style("body");
    try t.expectEqual(@as(usize, 0), try engine.prewarmAt(style, &.{warm_paragraph}, .{ .lang = "ja" }));
    try t.expect(engine.ahead_batches > 0);

    var tiny = try text.Engine.init(t.allocator, t.io, .{ .atlas = .{ .page_size = 64, .sdf_pages = 0, .bitmap_pages = 1 } });
    defer tiny.deinit();
    const large = try tiny.addStyle(.{ .name = "large bitmap", .size = 75, .mode = .bitmap, .fonts = text.bundled_fonts });
    try t.expect(try tiny.prewarmSet(.{ .styles = &.{large}, .glyphs = "WiMmQ@gR" }) > 0);
    try t.expectEqual(tiny.prewarmSkipped(), tiny.prewarmFinish() catch unreachable);
}

test "prewarmStart cancels a warm in its raster phase and the new set completes" {
    var engine = try bundledEngine(t.allocator, 3);
    defer engine.deinit();
    try engine.prewarmStart(.{ .scripts = &.{ .latin, .kana, .cyrillic, .greek }, .glyphs = warm_paragraph, .lang = "ja" });
    while (engine.warm.?.phase == .collect) _ = try engine.prewarmPoll(1000);
    try t.expectEqual(.raster, engine.warm.?.phase);
    try t.expect(engine.warm.?.job.spawned > 0);
    // The cancelled warm merges nothing; the new, small set is all that becomes resident.
    try engine.prewarmStart(.{ .glyphs = "abc" });
    while (try engine.prewarmPoll(64) == .running) {}
    try t.expect(engine.warm == null);
    try t.expect(engine.atlas.lookup.count() >= 3);
    try t.expect(engine.atlas.lookup.count() < 50);
}

test "prewarmSet places the same glyphs and pixels with worker threads as without" {
    var serial = try bundledEngine(t.allocator, 0);
    defer serial.deinit();
    var threaded = try bundledEngine(t.allocator, 3);
    defer threaded.deinit();
    const set: text.Engine.PrewarmSet = .{ .scripts = &.{.latin}, .glyphs = warm_paragraph, .lang = "ja" };
    try t.expectEqual(@as(usize, 0), try serial.prewarmSet(set));
    try t.expectEqual(@as(usize, 0), try threaded.prewarmSet(set));
    try t.expectEqual(serial.atlas.lookup.count(), threaded.atlas.lookup.count());
    const left = serial.takeUploads();
    const right = threaded.takeUploads();
    try t.expectEqual(left.len, right.len);
    for (left, right) |a, b| {
        try t.expectEqual(a.atlas, b.atlas);
        try t.expectEqualSlices(u8, a.pixels, b.pixels);
    }
}

test "an allocation failure during a warm ends it and the engine warms again" {
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(failing.allocator(), t.io, .{ .raster_threads = 2 });
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    try engine.prewarmStart(.{ .glyphs = warm_paragraph, .lang = "ja" });
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, engine.prewarmPoll(64));
    try t.expect(engine.warm == null);
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(@as(usize, 0), try engine.prewarmSet(.{ .glyphs = warm_paragraph, .lang = "ja" }));
    try t.expect(engine.warm == null);
    try t.expect(engine.atlas.lookup.count() > 40);
}

test "golden raster pixels: a change forces a fonts.raster_version bump" {
    // Baked glyph atlases store pixels made by `rasterGlyph` and placed by `Page.write`. If this hash changes,
    // bump `fonts.raster_version` (so baked atlases go stale) and update both constants below.
    const golden_pixels: u64 = 0x472df56662198e0a;
    const golden_raster_hash: u64 = 0x3819ce4ac14d705e;
    var engine = try bundledEngine(t.allocator, 0);
    defer engine.deinit();
    const files: []const text.FontFile = &.{ .{ .path = "NotoSans.ttf.zst" }, .{ .path = "NotoSansJP.ttf.zst" } };
    const styles = [_]text.api.StyleId{
        try engine.apiEngine().style("body"),
        try engine.apiEngine().style("body-bitmap"),
        try engine.addStyle(.{ .name = "golden-bold", .fonts = files, .size = 24, .weight = 700 }),
        try engine.addStyle(.{ .name = "golden-italic", .fonts = files, .size = 24, .italic = true }),
        try engine.addStyle(.{ .name = "golden-bitmap-bold", .fonts = files, .size = 24, .weight = 700, .mode = .bitmap }),
    };
    const api = engine.apiEngine();
    var hasher = std.hash.XxHash3.init(0);
    for (styles) |style| {
        const layout = try api.layout(&.{ .style = style, .text = "Ag字ẫ", .lang = "vi", .max_width = null });
        defer api.release(layout.id);
        for (api.glyphs(layout.id)) |quad| {
            hasher.update(std.mem.asBytes(&quad.atlas));
            hasher.update(std.mem.asBytes(&quad.src));
            hasher.update(std.mem.asBytes(&quad.dst));
        }
    }
    for (api.takeUploads()) |upload| {
        hasher.update(std.mem.asBytes(&upload.atlas));
        hasher.update(upload.pixels);
    }
    const pixels = hasher.final();
    if (pixels != golden_pixels or text.raster_hash != golden_raster_hash) {
        std.debug.print("golden raster: pixels 0x{x}, raster_hash 0x{x}\n", .{ pixels, text.raster_hash });
        return error.TestExpectedEqual;
    }
}

test "trim frees unpinned atlas pages, keeps pinned ones and a later glyph opens the page again" {
    var engine = try text.Engine.init(t.allocator, t.io, .{
        .atlas = .{ .page_size = 64, .sdf_pages = 1, .bitmap_pages = 0 },
    });
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const api = engine.apiEngine();
    const style = try api.style("body");
    const a = try api.layout(&.{ .style = style, .text = "A", .max_width = null });
    _ = api.takeUploads();
    try t.expectEqual(@as(usize, 4096), engine.stats().atlas_bytes);
    // Pinned by the live layout: the page stays.
    _ = engine.trim();
    try t.expectEqual(@as(usize, 4096), engine.stats().atlas_bytes);
    api.release(a.id);
    // The release is deferred to the next take, as for the host's frame.
    _ = engine.trim();
    try t.expectEqual(@as(usize, 4096), engine.stats().atlas_bytes);
    _ = api.takeUploads();
    // The page: pixels, upload snapshot and one u32 owner per 8 x 8 tile.
    try t.expect(engine.trim() >= 4096 * 2 + 64 * 4);
    try t.expectEqual(@as(usize, 0), engine.stats().atlas_bytes);
    try t.expectEqual(@as(usize, 0), engine.trim());
    try t.expectEqual(@as(usize, 0), api.takeUploads().len);
    const again = try api.layout(&.{ .style = style, .text = "A", .max_width = null });
    defer api.release(again.id);
    try t.expectEqual(@as(usize, 4096), engine.stats().atlas_bytes);
    const uploads = api.takeUploads();
    try t.expectEqual(@as(usize, 1), uploads.len);
    try t.expectEqual(@as(u16, 64), uploads[0].h);
    try t.expectEqual(@as(usize, 1), api.glyphs(again.id).len);
}

test "trim cuts layout scratch to the reserve and keeps reserved layouts allocation free" {
    var counts = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counts.allocator(), .failing, .{});
    defer engine.deinit();
    const style = try engine.addStyle(.{ .name = "body", .size = 16, .mode = .bitmap, .fonts = text.bundled_fonts });
    try engine.reserveText(.{ .max_text_bytes = 32, .max_glyphs = 32, .max_lines = 1, .layouts = 1, .atlas_entries = 64 });
    const floor = engine.scratch_floor;
    try t.expectEqualSlices(usize, &floor, &engine.scratchCapacities());
    var long: [400]u8 = undefined;
    for (&long, 0..) |*ch, i| ch.* = if (i % 7 == 6) ' ' else 'a' + @as(u8, @intCast(i % 5));
    const big = try engine.layout(&.{ .style = style, .text = &long, .max_width = 120 });
    engine.release(big.id);
    _ = engine.takeUploads();
    try t.expect(engine.cps.capacity > floor[0]);
    const before = counts.allocated_bytes - counts.freed_bytes;
    const freed = engine.trim();
    try t.expect(freed > 0);
    try t.expectEqualSlices(usize, &floor, &engine.scratchCapacities());
    try t.expect(counts.allocated_bytes - counts.freed_bytes < before);
    // Layouts outside the reserve gave their storage back; the engine still lays out.
    const small = "ab abab";
    const first = try engine.layout(&.{ .style = style, .text = small, .max_width = null, .use_reserved_layout = true });
    engine.release(first.id);
    _ = engine.takeUploads();
    // The first glyphs reopened the atlas page; from here the reserved path allocates nothing again.
    const allocations = counts.allocations;
    const second = try engine.layout(&.{ .style = style, .text = small, .max_width = null, .use_reserved_layout = true });
    defer engine.release(second.id);
    try t.expectEqual(allocations, counts.allocations);
}

const latin_file: text.FontFile = .{ .path = "NotoSans-test.ttf" };
const japanese_file: text.FontFile = .{ .path = "NotoSansJP-test.ttf" };

fn widthOf(engine: *text.Engine, style: text.api.StyleId, string: []const u8) !f32 {
    const result = try engine.layout(&.{ .style = style, .text = string, .max_width = null, .lang = "ja" });
    defer engine.release(result.id);
    return result.metrics.w;
}

test "a font set swaps a style's fonts, and its fallbacks and the registered fonts come back" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = &.{latin_file} });
    const reference = try engine.addStyle(.{ .name = "reference", .size = 24, .fonts = &.{japanese_file} });
    try engine.addFontSet(.{ .name = "ja", .variants = &.{.{ .style = "body", .fonts = &.{japanese_file} }} });
    try engine.addFontSet(.{ .name = "fallback", .fallbacks = &.{japanese_file} });
    // The text is laid out before the switch too, so a coverage result cached for the old chain would show.
    const text_ja = "日本語";
    const before = try widthOf(&engine, body, text_ja);
    const expected = try widthOf(&engine, reference, text_ja);
    try t.expect(before != expected);

    try t.expect(try engine.useFontSet("ja"));
    try t.expectEqualStrings("ja", engine.fontSet().?);
    try t.expectEqual(expected, try widthOf(&engine, body, text_ja));
    try t.expect(!try engine.useFontSet("ja"));
    try t.expectEqualStrings(japanese_file.path, engine.styleSpec(body).?.fonts[0].path);

    try t.expect(try engine.useFontSet("fallback"));
    try t.expectEqual(expected, try widthOf(&engine, body, text_ja));
    try t.expectEqual(@as(usize, 2), engine.styleSpec(body).?.fonts.len);
    // A style that is added while a set is active gets the set's fallbacks too.
    const late = try engine.addStyle(.{ .name = "late", .size = 24, .fonts = &.{latin_file} });
    try t.expectEqual(expected, try widthOf(&engine, late, text_ja));

    try t.expect(try engine.useFontSet(null));
    try t.expectEqual(@as(?[]const u8, null), engine.fontSet());
    try t.expectEqual(before, try widthOf(&engine, body, text_ja));
    try t.expectError(error.UnknownFontSet, engine.useFontSet("th"));
    try t.expectError(error.UnknownStyle, engine.addFontSet(.{ .name = "bad", .variants = &.{.{ .style = "nope", .fonts = &.{latin_file} }} }));
    try t.expectError(error.UnknownStyle, engine.addFontSet(.{ .name = "ja" }));
}

test "a switch drops the glyphs and words of fonts no style uses and keeps the ones still in use" {
    // The default fonts stay live for lazily imported styles, so this engine has none.
    var engine = try text.Engine.init(t.allocator, t.io, .{ .font_root = test_font_root, .default_fonts = &.{} });
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = &.{latin_file} });
    const ui = try engine.addStyle(.{ .name = "ui", .size = 24, .fonts = &.{latin_file} });
    try engine.addFontSet(.{ .name = "half", .variants = &.{.{ .style = "body", .fonts = &.{japanese_file} }} });
    try engine.addFontSet(.{ .name = "all", .variants = &.{
        .{ .style = "body", .fonts = &.{japanese_file} },
        .{ .style = "ui", .fonts = &.{japanese_file} },
    } });
    const api = engine.apiEngine();
    const first = try api.layout(&.{ .style = body, .text = "Hello", .max_width = null });
    const second = try api.layout(&.{ .style = ui, .text = "Hello", .max_width = null });
    api.release(first.id);
    api.release(second.id);
    _ = api.takeUploads();
    const resident = engine.atlas.lookup.count();
    try t.expect(resident >= 4);
    const sans_face: usize = 0;

    // `ui` still names the Latin font: its face, glyphs and words stay.
    try t.expect(try engine.useFontSet("half"));
    try t.expectEqual(resident, engine.atlas.lookup.count());
    var words: usize = 0;
    for (engine.words.entries) |entry| words += @intFromBool(entry.valid and entry.face == sans_face);
    try t.expect(words > 0);

    // Now nothing names it.
    try t.expect(try engine.useFontSet("all"));
    try t.expectEqual(@as(usize, 0), engine.atlas.lookup.count());
    for (engine.words.entries) |entry| try t.expect(!(entry.valid and entry.face == sans_face));
}

test "a glyph a live layout pins survives the switch and ages out once released" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = &.{latin_file} });
    try engine.addFontSet(.{ .name = "ja", .variants = &.{.{ .style = "body", .fonts = &.{japanese_file} }} });
    const api = engine.apiEngine();
    const held = try api.layout(&.{ .style = body, .text = "Hi", .max_width = null });
    _ = api.takeUploads();
    try t.expect(try engine.useFontSet("ja"));
    try t.expectEqual(@as(usize, 2), engine.atlas.lookup.count());
    api.release(held.id);
    _ = api.takeUploads();
    try t.expectEqual(@as(usize, 2), engine.atlas.lookup.count());
    try t.expect(engine.trim() > 0);
    try t.expectEqual(@as(usize, 0), engine.atlas.lookup.count());
}

test "font sets in a catalog and a failed switch leaves the old fonts in effect" {
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(failing.allocator(), t.io, .{ .font_root = test_font_root, .default_fonts = raw_fonts });
    defer engine.deinit();
    try engine.loadCatalog(
        \\.{
        \\    .styles = .{ .{ .name = "body", .fonts = .{ .{ .path = "NotoSans-test.ttf" } }, .size = 24 } },
        \\    .font_sets = .{
        \\        .{ .name = "ja", .variants = .{ .{ .style = "body", .fonts = .{ .{ .path = "NotoSansJP-test.ttf" } }, .size = 30 } } },
        \\    },
        \\}
    );
    const body = try engine.apiEngine().style("body");
    const before = try widthOf(&engine, body, "日本語");

    var failures: usize = 0;
    while (true) : (failures += 1) {
        failing.fail_index = failing.alloc_index + failures;
        const changed = engine.useFontSet("ja") catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(@as(?[]const u8, null), engine.fontSet());
            try t.expectEqual(before, try widthOf(&engine, body, "日本語"));
            continue;
        };
        try t.expect(changed);
        break;
    }
    failing.fail_index = std.math.maxInt(usize);
    try t.expect(failures > 0);
    try t.expectEqual(@as(f32, 30), engine.styleSpec(body).?.size);
    try t.expect((try widthOf(&engine, body, "日本語")) > before);
}

test "after a switch settles, laying out warm text allocates nothing and uploads nothing" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var engine = try text.Engine.init(counting.allocator(), t.io, .{});
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    const bundled_jp: text.FontFile = .{ .path = "NotoSansJP.ttf.zst" };
    try engine.addFontSet(.{ .name = "ja", .variants = &.{.{ .style = "body", .fonts = &.{bundled_jp} }} });
    const api = engine.apiEngine();
    const style = try api.style("body");
    var storage: [100][64]u8 = undefined;
    var strings: [100][]const u8 = undefined;
    for (&strings, &storage, 0..) |*string, *buffer, i| string.* = try std.fmt.bufPrint(buffer, "{d}: 日本語。かな、山。", .{i});
    try engine.prewarm(style, &strings);
    _ = api.takeUploads();

    for ([_]?[]const u8{ "ja", null, "ja" }) |set| {
        try t.expect(try engine.useFontSet(set));
        try engine.prewarm(style, &strings);
        _ = api.takeUploads();
        var frames: [strings.len]text.api.Layout = undefined;
        var bytes: usize = 0;
        for (0..4) |frame| {
            const before = counting.allocated_bytes;
            for (strings, &frames) |string, *result| result.* = try api.layout(&.{ .style = style, .text = string, .max_width = 300 });
            for (frames) |result| api.release(result.id);
            try t.expectEqual(@as(usize, 0), api.takeUploads().len);
            if (frame != 0) bytes += counting.allocated_bytes - before;
        }
        try t.expectEqual(@as(usize, 0), bytes);
    }
}

test "a set naming a missing font is refused and the old fonts stay in effect" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = &.{latin_file} });
    try engine.addFontSet(.{ .name = "typo", .variants = &.{.{ .style = "body", .fonts = &.{.{ .path = "NoSuchFont.ttf" }} }} });
    // One loadable font in the chain is enough.
    try engine.addFontSet(.{ .name = "partial", .variants = &.{.{ .style = "body", .fonts = &.{ .{ .path = "NoSuchFont.ttf" }, japanese_file } }} });
    const before = try widthOf(&engine, body, "Hello");
    try t.expectError(error.FontLoad, engine.useFontSet("typo"));
    try t.expectEqual(@as(?[]const u8, null), engine.fontSet());
    try t.expectEqual(before, try widthOf(&engine, body, "Hello"));
    try t.expect(try engine.useFontSet("partial"));
}

test "a variant can name a style added while another set is active, and a failed catalog rolls back" {
    var engine = try fixture(t.allocator);
    defer engine.deinit();
    const body = try engine.addStyle(.{ .name = "body", .size = 24, .fonts = &.{latin_file} });
    try engine.addFontSet(.{ .name = "fallback", .fallbacks = &.{japanese_file} });
    try t.expect(try engine.useFontSet("fallback"));
    const late = try engine.addStyle(.{ .name = "late", .size = 24, .fonts = &.{latin_file} });
    try engine.addFontSet(.{ .name = "late-ja", .variants = &.{.{ .style = "late", .fonts = &.{japanese_file}, .size = 30 }} });
    try t.expect(try engine.useFontSet("late-ja"));
    try t.expectEqual(@as(f32, 30), engine.styleSpec(late).?.size);
    try t.expectEqual(@as(f32, 24), engine.styleSpec(body).?.size);
    try t.expect(try engine.useFontSet("fallback"));
    try t.expectEqual(@as(f32, 24), engine.styleSpec(late).?.size);
    try t.expectEqual(@as(usize, 2), engine.styleSpec(late).?.fonts.len);

    // A catalog whose second set names an unknown style adds nothing, not even its first set or its styles.
    const sets = engine.fonts.sets.items.len;
    const styles = engine.fonts.styles.items.len;
    try t.expectError(error.UnknownStyle, engine.loadCatalog(
        \\.{
        \\    .styles = .{ .{ .name = "extra", .fonts = .{ .{ .path = "NotoSans-test.ttf" } }, .size = 20 } },
        \\    .font_sets = .{
        \\        .{ .name = "ok", .variants = .{ .{ .style = "extra", .fonts = .{ .{ .path = "NotoSansJP-test.ttf" } } } } },
        \\        .{ .name = "bad", .variants = .{ .{ .style = "nope", .fonts = .{ .{ .path = "NotoSansJP-test.ttf" } } } } },
        \\    },
        \\}
    ));
    try t.expectEqual(sets, engine.fonts.sets.items.len);
    try t.expectEqual(styles, engine.fonts.styles.items.len);
    try t.expectEqual(styles, engine.fonts.base.items.len);
    try t.expectError(error.UnknownFontSet, engine.useFontSet("ok"));
    _ = try engine.addStyle(.{ .name = "extra", .size = 20, .fonts = &.{latin_file} });
}
