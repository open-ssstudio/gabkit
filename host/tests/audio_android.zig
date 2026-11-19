//! Android link fixture for the audio entry points and the SDL callback lifecycle.
const std = @import("std");
const host = @import("gk_host");

comptime {
    host.app.Callbacks(Game).exportMobile();
}

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit Audio" };
    mixer: *host.audio.Mixer,

    pub fn init(game: *Game, _: *host.app.Context, _: [][*c]u8) !void {
        game.mixer = try host.audio.Mixer.init(std.heap.c_allocator, .{ .clips = 2, .voices = 4 });
        errdefer game.mixer.deinit();
        const mono: [2205]f32 = @splat(0.25);
        const clip = try game.mixer.loadPcm(.{
            .format = host.sdl.SDL_AUDIO_F32,
            .channels = 1,
            .freq = 22_050,
        }, std.mem.asBytes(&mono), .{});
        const wav = "RIFF\x28\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\xbb\x00\x00\x00\x77\x01\x00\x02\x00\x10\x00data\x04\x00\x00\x00\x00\x40\x00\xc0";
        const wav_clip = try game.mixer.loadWav(wav, .{});
        _ = game.mixer.setMasterDb(-3);
        _ = try game.mixer.setBusDb(0, -6);
        const handle = (try game.mixer.play(wav_clip, .{ .loop = true })).?;
        _ = try game.mixer.setVoice(handle, .{ .volume = 0.5 });
        _ = game.mixer.stop(handle);
        _ = game.mixer.stopAll();
        _ = try game.mixer.play(clip, .{});
        try game.mixer.@"resume"();
    }

    pub fn event(game: *Game, _: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .background => try game.mixer.pause(),
            .foreground => try game.mixer.@"resume"(),
            else => {},
        }
    }

    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn frame(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn quit(game: *Game, _: *host.app.Context) void {
        game.mixer.deinit();
    }
};
