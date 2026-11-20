const std = @import("std");
const host = @import("gk_host");
const Rng = @import("gk_rng").Rng;

pub const desktop_fonts: []const host.text.FontFile = &.{
    .{ .path = "/usr/share/fonts/google-noto-vf/NotoSansArabic[wght].ttf" },
    .{ .path = "/usr/share/fonts/google-noto-vf/NotoSansHebrew[wght].ttf" },
    .{ .path = "/usr/share/fonts/google-noto-vf/NotoSansThai[wght].ttf" },
    .{ .path = "/usr/share/fonts/google-noto-sans-cjk-vf-fonts/NotoSansCJK-VF.ttc" },
};

pub fn checkDesktopFonts(io: std.Io) !void {
    var missing = false;
    for (desktop_fonts) |file| {
        checkDesktopFont(io, file.path) catch |err| {
            std.debug.print("--intl requires a readable font at {s} ({s})\n", .{ file.path, @errorName(err) });
            missing = true;
        };
    }
    if (missing) return error.IntlFontsUnavailable;
}

fn checkDesktopFont(io: std.Io, path: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    const stat = try dir.statFile(io, path, .{});
    if (stat.kind != .file) return error.NotARegularFile;
    try dir.access(io, path, .{ .read = true });
}

const Paragraph = struct {
    sample: []const u8,
    words: []const []const u8,
    // Match the sample's approximate visible length, including spacing.
    churn_words: usize,
    separator: []const u8 = " ",
    stop: []const u8 = ".",
};

pub const cjk = 5;
pub const paragraphs = [_]Paragraph{
    .{
        .sample = "Đường phố Hà Nội ồn ào; người già kể chuyện ngày xưa; ặ ẫ ỡ ữ ự ẩ ỳ ỷ ỹ.",
        .churn_words = 8,
        .words = &.{ "đường phố", "Hà Nội", "ồn ào", "người già", "kể chuyện", "ngày xưa", "buổi chiều", "trời mưa", "vỉa hè", "quán nhỏ", "ánh đèn", "tiếng cười" },
    },
    .{
        .sample = "Du\u{031b}o\u{031b}\u{0300}ng pho\u{0302}\u{0301} Ha\u{0300} No\u{0323}\u{0302}i; e\u{0323}\u{0302}\u{0301} a\u{0323}\u{0306}\u{0301} o\u{031b}\u{0323}\u{0303} u\u{031b}\u{0323}\u{0301}\u{0303}.",
        .churn_words = 7,
        .words = &.{ "pho\u{0302}\u{0301}", "Ha\u{0300}", "No\u{0323}\u{0302}i", "nga\u{0300}y", "xu\u{031b}a", "e\u{0323}\u{0302}\u{0301}", "a\u{0323}\u{0306}\u{0301}", "o\u{031b}\u{0323}\u{0303}", "u\u{031b}\u{0323}\u{0301}\u{0303}", "ke\u{0302}\u{0309}", "chuye\u{0323}\u{0302}n", "be\u{0302}n" },
    },
    .{
        .sample = "في شوارع المدينة القديمة يجلس الناس قرب النهر ويتحدثون عن حكايات المساء والأسواق المزدحمة.",
        .churn_words = 10,
        .words = &.{ "شوارع المدينة", "النهر", "النافذة", "الحديقة", "يتحدثون", "حكايات", "المساء", "الصباح", "الأسواق", "يجلس الناس", "عند الجسر", "قرب البحر" },
    },
    .{
        .sample = "ברחובות העיר העתיקה אנשים יושבים ליד הנהר ומספרים סיפורים על השוק ועל האורות בערב.",
        .churn_words = 12,
        .words = &.{ "רחובות העיר", "אנשים", "ליד הנהר", "הגן", "אורות", "סיפורים", "בשוק", "בערב", "בבוקר", "חלון", "הגשר", "ליד הים" },
    },
    .{
        .sample = "Gia đình 👨‍👩‍👧‍👦 và bạn bè 🏳️‍🌈 gặp 🧑🏽‍💻 ở quán. A kiss 👩‍❤️‍💋‍👨, thumbs 👍🏻 👍🏿, flags 🇻🇳 🇮🇱, heart ❤️.",
        .churn_words = 9,
        .words = &.{ "gia đình", "quán nhỏ", "bạn bè", "cà phê", "family 👨‍👩‍👧‍👦", "pride 🏳️‍🌈", "coder 🧑🏽‍💻", "kiss 👩‍❤️‍💋‍👨", "thumbs 👍🏻 👍🏿", "flags 🇻🇳 🇮🇱", "heart ❤️", "see you" },
    },
    .{
        .sample = "春天的城市街道充滿了花香，孩子們沿著河岸散步。古い町の市場には朝から人が集まり、橋の向こうに明かりがともる。",
        .churn_words = 23,
        .words = &.{ "春天", "街道", "花香", "孩子們", "河岸", "散步", "市場", "古い町", "朝日", "明かり", "向こう", "小雨" },
        .separator = "",
        .stop = "。",
    },
    .{
        .sample = "ผู้คนเดินผ่านตลาดริมแม่น้ำในตอนเย็นและหยุดฟังเรื่องราวของเมืองเก่าใต้แสงไฟ",
        .churn_words = 11,
        .words = &.{ "ผู้คน", "เดินผ่าน", "ตลาด", "ริมแม่น้ำ", "ตอนเย็น", "หยุดฟัง", "เรื่องราว", "เมืองเก่า", "แสงไฟ", "สะพาน", "ต้นไม้", "สายฝน" },
        .separator = "",
        .stop = "",
    },
};

pub const buffer_size = 384;

pub fn sentence(buf: *[buffer_size]u8, script: usize, rng: *Rng, han_index: usize) ![]const u8 {
    const paragraph = paragraphs[script];
    var w = std.Io.Writer.fixed(buf);
    for (0..paragraph.churn_words) |i| {
        if (i != 0) try w.writeAll(paragraph.separator);
        try w.writeAll(paragraph.words[rng.below(@intCast(paragraph.words.len))]);
    }
    if (script == cjk) {
        // Walk a finite Han repertoire in a permuted order, past the warm-up prefix.
        const cp: u21 = @intCast(0x4e00 + ((han_index *% 37 + 1237) % 8192));
        var utf8: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &utf8) catch unreachable;
        try w.writeAll(utf8[0..len]);
    }
    try w.writeAll(paragraph.stop);
    return w.buffered();
}
