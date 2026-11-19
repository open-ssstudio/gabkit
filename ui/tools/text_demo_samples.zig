const text = @import("gk_ui_text");

pub const Paragraph = struct { lang: []const u8, text: []const u8, rich: ?text.api.Attributes = null };
pub const paragraphs = [_]Paragraph{
    .{ .lang = "en", .text = "The morning light fills the quiet office. Letters flow across the page, with room for every accent and punctuation mark." },
    .{ .lang = "vi", .text = "Tiếng Việt có nhiều dấu. Những buổi sáng yên tĩnh, ánh nắng tràn qua khung cửa sổ và soi lên từng trang giấy." },
    .{ .lang = "ja", .text = "静かな朝、窓から入る光が机の上を照らします。日本語の文章は、句読点と文字の間で自然に折り返されます。" },
};

pub const rich_paragraphs = [_]Paragraph{
    .{
        .lang = "en",
        .text = "<b>Real bold</b> and <style=italic><i>Real italic</i></style>\n" ++
            "<i>Synthetic italic</i> and <style=static><b>♥</b></style>\n" ++
            "The quiet o<color=accent>ffi</color>ce and of<color=accent>f</color>ice <icon=gem/> has <size=150%><color=accent>room</color></size> for a <link=help><color=#28538E>link</color></link>.",
    },
    .{
        .lang = "vi",
        .text = "Tiếng Việt có nh<color=accent>iều</color> dấu. Những buổi sáng <icon=gem/> yên tĩnh.\n" ++
            "Trên trang giấy: a<color=accent>\u{302}\u{301}</color> và <size=1.5em>ánh nắng</size>.",
    },
    .{
        .lang = "ja",
        .text = "静かな朝、窓から入る<color=accent>光</color>が机の上を照らします。\n" ++
            "<link=read>日<color=accent>本語</color><icon=gem/>の文章</link>は、<size=140%>句読点</size>と文字の間で自然に折り返されます。",
    },
};
