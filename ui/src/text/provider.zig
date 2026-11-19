const std = @import("std");
const api = @import("gk_ui_text_api");
const c = @import("text_native");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const File = struct {
    path: []const u8,
    index: u32 = 0,
};

pub const Candidate = struct {
    file: File,
    languages: []const u8 = "",
    weight: u16 = 400,
    italic: bool = false,
    inspect_cmap: bool = false,
};

pub const Provider = struct {
    ptr: *const anyopaque,
    at: *const fn (*const anyopaque, usize) ?Candidate,

    pub fn candidate(p: Provider, index: usize) ?Candidate {
        return p.at(p.ptr, index);
    }

    pub const none: Provider = .{ .ptr = &empty, .at = noneAt };
    const empty: u8 = 0;
    fn noneAt(_: *const anyopaque, _: usize) ?Candidate {
        return null;
    }

    // TODO(iOS): enumerate CoreText's language cascade and expose file URLs and face indices.
    pub const ios: Provider = none;
};

pub const SystemFonts = struct {
    entries: []const Candidate,
    arena: std.heap.ArenaAllocator,

    pub fn provider(self: *const SystemFonts) Provider {
        return .{ .ptr = self, .at = at };
    }

    pub fn deinit(self: *SystemFonts) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn at(ptr: *const anyopaque, index: usize) ?Candidate {
        const self: *const SystemFonts = @ptrCast(@alignCast(ptr));
        return if (index < self.entries.len) self.entries[index] else null;
    }

    pub fn desktop(a: Allocator, io: Io, directory: []const u8) !SystemFonts {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const own = arena.allocator();
        var dir = try Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
        defer dir.close(io);
        var iter = dir.iterate();
        var entries: std.ArrayList(Candidate) = .empty;
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            const ext = std.fs.path.extension(entry.name);
            if (!std.ascii.eqlIgnoreCase(ext, ".ttf") and !std.ascii.eqlIgnoreCase(ext, ".otf") and
                !std.ascii.eqlIgnoreCase(ext, ".ttc") and !std.ascii.eqlIgnoreCase(ext, ".otc")) continue;
            try entries.append(own, .{
                .file = .{ .path = try std.fs.path.join(own, &.{ directory, entry.name }) },
                .inspect_cmap = true,
            });
        }
        std.mem.sort(Candidate, entries.items, {}, struct {
            fn less(_: void, lhs: Candidate, rhs: Candidate) bool {
                return std.mem.lessThan(u8, lhs.file.path, rhs.file.path);
            }
        }.less);
        return .{ .entries = entries.items, .arena = arena };
    }

    pub fn android(a: Allocator, io: Io) !SystemFonts {
        const xml = try Io.Dir.cwd().readFileAlloc(io, "/system/etc/fonts.xml", a, .limited(4 << 20));
        defer a.free(xml);
        return fromAndroidXml(a, "/system/fonts", xml);
    }

    pub fn fromAndroidXml(a: Allocator, directory: []const u8, xml: []const u8) api.Error!SystemFonts {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const own = arena.allocator();
        var entries: std.ArrayList(Candidate) = .empty;
        var rest = xml;
        var languages: ?[]const u8 = null;
        while (std.mem.indexOfScalar(u8, rest, '<')) |open| {
            rest = rest[open..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                const close = std.mem.find(u8, rest, "-->") orelse return error.FontLoad;
                rest = rest[close + 3 ..];
                continue;
            }
            const close = std.mem.indexOfScalar(u8, rest, '>') orelse return error.FontLoad;
            const tag = rest[1..close];
            rest = rest[close + 1 ..];
            const name = tag[0 .. std.mem.indexOfAny(u8, tag, " \r\n\t/") orelse tag.len];
            if (std.mem.startsWith(u8, tag, "/family") and !std.mem.startsWith(u8, tag, "/familyset")) {
                languages = null;
            } else if (std.mem.eql(u8, name, "family")) {
                languages = try own.dupe(u8, attribute(tag, "lang") orelse "");
            } else if (std.mem.eql(u8, name, "font") and languages != null and !std.mem.endsWith(u8, tag, "/")) {
                const end = std.mem.indexOfScalar(u8, rest, '<') orelse return error.FontLoad;
                const file = std.mem.trim(u8, rest[0..end], " \r\n\t");
                if (file.len == 0 or !std.mem.eql(u8, std.fs.path.basename(file), file)) continue;
                try entries.append(own, .{
                    .file = .{
                        .path = try std.fs.path.join(own, &.{ directory, file }),
                        .index = std.fmt.parseInt(u32, attribute(tag, "index") orelse "0", 10) catch return error.FontLoad,
                    },
                    .languages = languages.?,
                    .weight = std.fmt.parseInt(u16, attribute(tag, "weight") orelse "400", 10) catch return error.FontLoad,
                    .italic = std.mem.eql(u8, attribute(tag, "style") orelse "", "italic"),
                });
            }
        }
        return .{ .entries = entries.items, .arena = arena };
    }
};

fn attribute(tag: []const u8, name: []const u8) ?[]const u8 {
    var rest = tag[std.mem.indexOfAny(u8, tag, " \r\n\t") orelse return null ..];
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \r\n\t");
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
        const key = std.mem.trimEnd(u8, rest[0..eq], " \r\n\t");
        rest = std.mem.trimStart(u8, rest[eq + 1 ..], " \r\n\t");
        if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) return null;
        const close = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return null;
        if (std.mem.eql(u8, key, name)) return rest[1..close];
        rest = rest[close + 1 ..];
    }
}

pub fn languageRank(language: []const u8, tags: []const u8) u2 {
    if (tags.len == 0) return 2;
    var rank: u2 = 3;
    const wanted = cjkScript(language);
    var iter = std.mem.tokenizeAny(u8, tags, " ,\t\r\n");
    while (iter.next()) |tag| {
        if (std.ascii.eqlIgnoreCase(language, tag)) return 0;
        const actual = cjkScript(tag);
        if (wanted != null and actual != null) {
            if (wanted == actual) rank = 1;
        } else if (!std.ascii.eqlIgnoreCase(primary(language), "und") and
            std.ascii.eqlIgnoreCase(primary(language), primary(tag)))
        {
            rank = 1;
        }
    }
    return rank;
}

pub fn matchesScript(script: c.hb_script_t, tags: []const u8) bool {
    if (script == c.HB_SCRIPT_COMMON) return true;
    var iter = std.mem.tokenizeAny(u8, tags, " ,\t\r\n");
    while (iter.next()) |language| {
        var subtags = std.mem.splitScalar(u8, language, '-');
        const lang = subtags.first();
        if (subtags.next()) |subtag| {
            if (subtag.len == 4 and std.ascii.isAlphabetic(subtag[0])) {
                const tag = c.hb_script_from_string(subtag.ptr, 4);
                if (script == tag or matchesCjk(script, cjkTag(subtag))) return true;
                continue;
            }
        }
        if (matchesCjk(script, cjkScript(language))) return true;
        const languages: []const []const u8 = switch (script) {
            c.HB_SCRIPT_THAI => &.{"th"},
            c.HB_SCRIPT_LATIN => &.{ "en", "es", "fr", "de", "it", "pt", "vi", "id", "ms", "tr", "pl", "nl" },
            c.HB_SCRIPT_CYRILLIC => &.{ "ru", "uk", "bg", "mk", "sr", "be", "kk", "ky", "mn" },
            c.HB_SCRIPT_ARABIC => &.{ "ar", "fa", "ur", "ps", "sd", "ug" },
            c.HB_SCRIPT_HEBREW => &.{ "he", "iw", "yi" },
            c.HB_SCRIPT_GREEK => &.{"el"},
            c.HB_SCRIPT_DEVANAGARI => &.{ "hi", "mr", "ne", "sa" },
            c.HB_SCRIPT_BENGALI => &.{ "bn", "as" },
            c.HB_SCRIPT_GUJARATI => &.{"gu"},
            c.HB_SCRIPT_GURMUKHI => &.{"pa"},
            c.HB_SCRIPT_TAMIL => &.{"ta"},
            c.HB_SCRIPT_TELUGU => &.{"te"},
            c.HB_SCRIPT_KANNADA => &.{"kn"},
            c.HB_SCRIPT_MALAYALAM => &.{"ml"},
            c.HB_SCRIPT_ORIYA => &.{"or"},
            c.HB_SCRIPT_SINHALA => &.{"si"},
            c.HB_SCRIPT_LAO => &.{"lo"},
            c.HB_SCRIPT_KHMER => &.{"km"},
            c.HB_SCRIPT_MYANMAR => &.{"my"},
            c.HB_SCRIPT_TIBETAN => &.{ "bo", "dz" },
            c.HB_SCRIPT_ETHIOPIC => &.{ "am", "ti" },
            c.HB_SCRIPT_ARMENIAN => &.{"hy"},
            c.HB_SCRIPT_GEORGIAN => &.{"ka"},
            else => &.{},
        };
        for (languages) |item| if (std.ascii.eqlIgnoreCase(lang, item)) return true;
    }
    return false;
}

fn matchesCjk(script: c.hb_script_t, family: ?CjkScript) bool {
    return switch (family orelse return false) {
        .hans => script == c.HB_SCRIPT_HAN,
        .hant => script == c.HB_SCRIPT_HAN or script == c.HB_SCRIPT_BOPOMOFO,
        .jpan => script == c.HB_SCRIPT_HAN or script == c.HB_SCRIPT_HIRAGANA or script == c.HB_SCRIPT_KATAKANA,
        .kore => script == c.HB_SCRIPT_HAN or script == c.HB_SCRIPT_HANGUL,
    };
}

const CjkScript = enum { hans, hant, jpan, kore };

fn cjkTag(tag: []const u8) ?CjkScript {
    for ([_]CjkScript{ .hans, .hant, .jpan, .kore }) |script| {
        if (std.ascii.eqlIgnoreCase(tag, @tagName(script))) return script;
    }
    return null;
}

fn cjkScript(language: []const u8) ?CjkScript {
    var fields = std.mem.splitScalar(u8, language, '-');
    const lang = fields.first();
    if (std.ascii.eqlIgnoreCase(lang, "ja")) return .jpan;
    if (std.ascii.eqlIgnoreCase(lang, "ko")) return .kore;
    const chinese = std.ascii.eqlIgnoreCase(lang, "zh");
    if (!chinese and !std.ascii.eqlIgnoreCase(lang, "und")) return null;
    var region_script: CjkScript = .hans;
    while (fields.next()) |subtag| {
        if (cjkTag(subtag)) |script| return script;
        if (std.ascii.eqlIgnoreCase(subtag, "TW") or std.ascii.eqlIgnoreCase(subtag, "HK") or
            std.ascii.eqlIgnoreCase(subtag, "MO")) region_script = .hant;
    }
    return if (chinese) region_script else null;
}

pub fn primary(language: []const u8) []const u8 {
    return language[0 .. std.mem.indexOfScalar(u8, language, '-') orelse language.len];
}

test "Android language cascade and TTC indices" {
    const xml =
        \\<familyset version="29">
        \\  <!-- <family lang="ja"><font>Ignored.ttf</font></family> -->
        \\  <family lang="zh-Hans,zh-CN"><font index="2">Noto.ttc</font></family>
        \\  <family lang='ja' variant="compact">
        \\    <font weight="700" index="0">Noto.ttc<axis tag="wght" stylevalue="700"/></font>
        \\  </family>
        \\</familyset>
    ;
    var system = try SystemFonts.fromAndroidXml(std.testing.allocator, "/system/fonts", xml);
    defer system.deinit();
    const entries = system.provider();
    try std.testing.expectEqual(@as(u32, 2), entries.candidate(0).?.file.index);
    try std.testing.expectEqual(@as(u16, 700), entries.candidate(1).?.weight);
    try std.testing.expectEqualStrings("/system/fonts/Noto.ttc", entries.candidate(1).?.file.path);
    try std.testing.expectEqual(@as(u2, 1), languageRank("ja-JP", entries.candidate(1).?.languages));
    try std.testing.expectEqual(@as(u2, 3), languageRank("ja-JP", entries.candidate(0).?.languages));
    try std.testing.expect(entries.candidate(2) == null);
    try std.testing.expectEqual(@as(u2, 1), languageRank("zh-HK", "und-Hant"));
    try std.testing.expectEqual(@as(u2, 1), languageRank("zh-Hans-TW", "und-Hans"));
    try std.testing.expectEqual(@as(u2, 3), languageRank("zh-Hant", "zh-Hans"));
    try std.testing.expectEqual(@as(u2, 1), languageRank("zh", "und-Hans"));
    try std.testing.expectEqual(@as(u2, 1), languageRank("ko-KR", "und-Kore"));
    try std.testing.expect(matchesScript(c.HB_SCRIPT_BOPOMOFO, "und-Hant"));
}
