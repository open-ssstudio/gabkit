pub const Paragraph = struct { lang: []const u8, text: []const u8 };
pub const paragraphs = [_]Paragraph{
    .{ .lang = "en", .text = "The morning light fills the quiet office. Letters flow across the page, with room for every accent and punctuation mark." },
    .{ .lang = "vi", .text = "Tiếng Việt có nhiều dấu. Những buổi sáng yên tĩnh, ánh nắng tràn qua khung cửa sổ và soi lên từng trang giấy." },
    .{ .lang = "ja", .text = "静かな朝、窓から入る光が机の上を照らします。日本語の文章は、句読点と文字の間で自然に折り返されます。" },
};
