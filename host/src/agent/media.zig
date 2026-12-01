//! Video and audio capture during a scripted run (`media_start` and `media_stop` steps, `--gk-capture`). See docs/host.md
//! "Capture video and audio".
//!
//! Every drawn frame (`agent.captureFrame`, which the render plugin calls after presenting) is re-rendered into an
//! offscreen target, read back and written as `frame_000000.png`, `frame_000001.png`, ... The mixer's output is mixed
//! offline, one frame's worth of samples per frame at the fixed step, and written as 16-bit stereo 48 kHz `audio.wav`.
//! Nothing here reads a clock: the files depend on the script, the seed, the game and the build.
//!
//! Buffers are allocated when capture starts (audio) or at the first drawn frame (video, which needs the drawable's
//! size) and reused, so a warm frame allocates nothing through the Zig allocator. Files are written on the game thread.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const audio = host.audio;
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const max_dir = 900;

/// False without the `capture` build option: nothing below but `renderAgain` (the shots') is then analyzed, so none of it is compiled.
pub const enabled = @import("host_options").capture;
pub const off_message = "capture is not compiled into this build; -Dcapture or HostOptions.capture";

pub const Request = struct {
    /// Output directory; created when missing.
    dir: []const u8,
    /// Write every Nth drawn frame as an image; the audio is continuous either way.
    every: u32 = 1,
    video: bool = true,
    audio: bool = true,
};

pub const Summary = struct {
    /// Images written.
    images: u32,
    /// Audio frames (stereo samples) written to the WAV.
    audio_frames: u64,
};

/// The samples frame `index` of a capture holds at `hz` frames per second: `sample_rate / hz` on average, and the same
/// whole number on every run, so the WAV's length is exactly `frames * sample_rate / hz` rounded down.
pub fn samplesInFrame(index: u64, hz: u16) usize {
    const rate: u64 = audio.sample_rate;
    return @intCast((index + 1) * rate / hz - index * rate / hz);
}

/// Writes RGBA pixels as an 8-bit RGB PNG with the allocation-free `std.compress.flate` (fastest level, Up filter).
/// The output is the same bytes for the same pixels.
pub const PngEncoder = struct {
    width: u32,
    height: u32,
    window: []u8,
    row: []u8,
    /// The whole file: signature, IHDR, one IDAT around the zlib stream, IEND.
    file: []u8,
    compress: *flate.Compress,

    const idat_at = 8 + 25 + 8;

    pub fn init(gpa: Allocator, width: u32, height: u32) !PngEncoder {
        const raw = @as(usize, height) * (1 + @as(usize, width) * 3);
        // A deflate block never takes more than 9 bits for a byte, plus a header per block.
        const body_cap = raw + raw / 8 + 1024;
        const window = try gpa.alloc(u8, flate.max_window_len);
        errdefer gpa.free(window);
        const row = try gpa.alloc(u8, 1 + @as(usize, width) * 3);
        errdefer gpa.free(row);
        const file = try gpa.alloc(u8, idat_at + body_cap + 4 + 12);
        errdefer gpa.free(file);
        const compress = try gpa.create(flate.Compress);
        return .{ .width = width, .height = height, .window = window, .row = row, .file = file, .compress = compress };
    }

    pub fn deinit(e: *PngEncoder, gpa: Allocator) void {
        gpa.free(e.window);
        gpa.free(e.row);
        gpa.free(e.file);
        gpa.destroy(e.compress);
        e.* = undefined;
    }

    /// `rgba` is `width * height * 4` bytes; alpha is dropped. The result borrows the encoder until the next call.
    pub fn encode(e: *PngEncoder, rgba: []const u8) ![]const u8 {
        const stride = @as(usize, e.width) * 4;
        std.debug.assert(rgba.len == stride * e.height);
        const body = e.file[idat_at .. e.file.len - 16];
        var out: Writer = .fixed(body);
        e.compress.* = try flate.Compress.init(&out, e.window, .zlib, .fastest);
        const w: usize = e.width;
        for (0..e.height) |y| {
            const cur = rgba[y * stride ..][0..stride];
            const prev: ?[]const u8 = if (y == 0) null else rgba[(y - 1) * stride ..][0..stride];
            e.row[0] = 2; // Up
            const dst = e.row[1..];
            if (prev) |p| {
                for (0..w) |x| inline for (0..3) |c| {
                    dst[x * 3 + c] = cur[x * 4 + c] -% p[x * 4 + c];
                };
            } else {
                for (0..w) |x| inline for (0..3) |c| {
                    dst[x * 3 + c] = cur[x * 4 + c];
                };
            }
            try e.compress.writer.writeAll(e.row);
        }
        try e.compress.finish();
        const z_len = out.buffered().len;

        const f = e.file;
        @memcpy(f[0..8], "\x89PNG\r\n\x1a\n");
        std.mem.writeInt(u32, f[8..12], 13, .big);
        @memcpy(f[12..16], "IHDR");
        std.mem.writeInt(u32, f[16..20], e.width, .big);
        std.mem.writeInt(u32, f[20..24], e.height, .big);
        f[24] = 8; // bit depth
        f[25] = 2; // RGB
        f[26] = 0;
        f[27] = 0;
        f[28] = 0;
        std.mem.writeInt(u32, f[29..33], std.hash.Crc32.hash(f[12..29]), .big);
        std.mem.writeInt(u32, f[33..37], @intCast(z_len), .big);
        @memcpy(f[37..41], "IDAT");
        const idat_end = idat_at + z_len;
        std.mem.writeInt(u32, f[idat_end..][0..4], std.hash.Crc32.hash(f[37..idat_end]), .big);
        const iend = idat_end + 4;
        std.mem.writeInt(u32, f[iend..][0..4], 0, .big);
        @memcpy(f[iend + 4 ..][0..4], "IEND");
        std.mem.writeInt(u32, f[iend + 8 ..][0..4], 0xAE426082, .big);
        return f[0 .. iend + 12];
    }
};

/// A 44-byte canonical WAV header for 16-bit stereo PCM at `audio.sample_rate`; the sizes are patched when the file closes.
fn wavHeader(data_bytes: u32) [44]u8 {
    var h: [44]u8 = undefined;
    @memcpy(h[0..4], "RIFF");
    std.mem.writeInt(u32, h[4..8], 36 + data_bytes, .little);
    @memcpy(h[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, h[16..20], 16, .little);
    std.mem.writeInt(u16, h[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, h[22..24], 2, .little);
    std.mem.writeInt(u32, h[24..28], audio.sample_rate, .little);
    std.mem.writeInt(u32, h[28..32], audio.sample_rate * 4, .little);
    std.mem.writeInt(u16, h[32..34], 4, .little);
    std.mem.writeInt(u16, h[34..36], 16, .little);
    @memcpy(h[36..40], "data");
    std.mem.writeInt(u32, h[40..44], data_bytes, .little);
    return h;
}

fn toPcm(frames: []const audio.Frame, pcm: []i16) void {
    for (frames, 0..) |f, i| inline for (0..2) |c| {
        const v = std.math.clamp(f[c], -1.0, 1.0);
        pcm[i * 2 + c] = @intFromFloat(@round(v * 32767.0));
    };
}

/// Draws `frame` once more into `target`, as a shot or a captured image does after the present.
pub fn renderAgain(drawer: *host.gpu.Drawer, target: host.gpu.Offscreen, frame: host.gpu.Frame) !void {
    var again = frame;
    // The present that came first already uploaded this frame's glyphs.
    if (again.text) |*text| text.uploads = &.{};
    _ = try drawer.render(target, again);
}

/// Host frames between WAV header patches.
const header_every = 120;

pub const Media = struct {
    active: bool = false,
    video: bool = false,
    audio: bool = false,
    every: u32 = 1,
    hz: u16 = 60,
    gpa: Allocator = std.heap.c_allocator,
    dir: [max_dir + 1:0]u8 = undefined,
    dir_len: usize = 0,

    /// Drawn frames seen since the start, and images written.
    drawn: u32 = 0,
    images: u32 = 0,
    target: ?host.gpu.Offscreen = null,
    pixels: []u8 = &.{},
    encoder: ?PngEncoder = null,

    /// Frames ended since the start, and audio frames written.
    ended: u64 = 0,
    audio_frames: u64 = 0,
    wav: ?*sdl.SDL_IOStream = null,
    mix: []audio.Frame = &.{},
    pcm: []i16 = &.{},

    /// Begins a capture into `dir` (already joined with `--gk-out`). Allocates and opens the WAV; the video buffers wait for
    /// the first drawn frame. `hz` is the fixed step.
    pub fn start(m: *Media, gpa: Allocator, hz: u16, dir: []const u8, req: Request) !void {
        std.debug.assert(!m.active);
        if (dir.len == 0 or dir.len > max_dir) return error.PathTooLong;
        if (hz == 0) return error.ZeroRate;
        m.* = .{ .gpa = gpa, .hz = hz, .every = @max(req.every, 1), .video = req.video, .audio = req.audio };
        @memcpy(m.dir[0..dir.len], dir);
        m.dir[dir.len] = 0;
        m.dir_len = dir.len;
        if (!sdl.SDL_CreateDirectory(&m.dir)) return error.CreateDirectory;
        if (req.audio) {
            var path: [max_dir + 16:0]u8 = undefined;
            const joined = std.fmt.bufPrintSentinel(&path, "{s}/audio.wav", .{m.dir[0..m.dir_len]}, 0) catch return error.PathTooLong;
            const wav = sdl.SDL_IOFromFile(joined.ptr, "wb") orelse return error.WavOpen;
            errdefer _ = sdl.SDL_CloseIO(wav);
            const per_frame = samplesInFrame(0, hz) + 1;
            const mix = try gpa.alloc(audio.Frame, per_frame);
            errdefer gpa.free(mix);
            const pcm = try gpa.alloc(i16, per_frame * 2);
            errdefer gpa.free(pcm);
            const header = wavHeader(0);
            if (sdl.SDL_WriteIO(wav, &header, header.len) != header.len) return error.WavWrite;
            try audio.requestOffline(true);
            m.mix = mix;
            m.pcm = pcm;
            m.wav = wav;
        }
        m.active = true;
    }

    /// Called from `agent.captureFrame` for each drawn frame.
    pub fn drawnFrame(m: *Media, ctx: *host.app.Context, drawer: *host.gpu.Drawer, frame: host.gpu.Frame) !void {
        if (!m.active or !m.video) return;
        const index = m.drawn;
        m.drawn +%= 1;
        if (index % m.every != 0) return;
        const w: u32 = @intFromFloat(ctx.metrics.pixels[0]);
        const h: u32 = @intFromFloat(ctx.metrics.pixels[1]);
        try m.ensureVideo(ctx, w, h);
        var target = &m.target.?;
        try renderAgain(drawer, target.*, frame);
        try target.readRgba(m.pixels);
        const png = try m.encoder.?.encode(m.pixels);
        var path: [max_dir + 32:0]u8 = undefined;
        const joined = std.fmt.bufPrintSentinel(&path, "{s}/frame_{d:0>6}.png", .{ m.dir[0..m.dir_len], m.images }, 0) catch return error.PathTooLong;
        if (!sdl.SDL_SaveFile(joined.ptr, png.ptr, png.len)) return error.ImageWrite;
        m.images += 1;
    }

    fn ensureVideo(m: *Media, ctx: *host.app.Context, w: u32, h: u32) !void {
        if (m.target) |t| {
            if (t.width == w and t.height == h) return;
            // The drawable changed size: a new set of buffers; frames after this one have the new size.
            t.deinit();
            m.target = null;
            m.gpa.free(m.pixels);
            m.pixels = &.{};
            m.encoder.?.deinit(m.gpa);
            m.encoder = null;
        }
        m.target = try host.gpu.Offscreen.init(ctx.device, w, h);
        errdefer {
            m.target.?.deinit();
            m.target = null;
        }
        m.pixels = try m.gpa.alloc(u8, @as(usize, w) * h * 4);
        errdefer {
            m.gpa.free(m.pixels);
            m.pixels = &.{};
        }
        m.encoder = try PngEncoder.init(m.gpa, w, h);
    }

    /// Called once per host frame, after it is drawn: mixes this frame's audio.
    pub fn endFrame(m: *Media) !void {
        if (!m.active) return;
        const index = m.ended;
        m.ended += 1;
        if (!m.audio) return;
        // The WAV header is patched now and then, so a run that dies mid-capture leaves a file that plays up to the
        // last patch rather than one that claims no data.
        if (index != 0 and index % header_every == 0) try m.patchHeader();
        const n = samplesInFrame(index, m.hz);
        const out = m.mix[0..n];
        if (audio.primaryMixer()) |mixer| mixer.renderOffline(out) else @memset(out, .{ 0, 0 });
        toPcm(out, m.pcm[0 .. n * 2]);
        const bytes = n * 4;
        if (sdl.SDL_WriteIO(m.wav, m.pcm.ptr, bytes) != bytes) return error.WavWrite;
        m.audio_frames += n;
    }

    /// Rewrites the WAV header for the audio written so far and returns to the end of the file.
    fn patchHeader(m: *Media) !void {
        const wav = m.wav.?;
        const bytes: u32 = @intCast(@min(m.audio_frames * 4, std.math.maxInt(u32) - 36));
        const header = wavHeader(bytes);
        if (sdl.SDL_SeekIO(wav, 0, sdl.SDL_IO_SEEK_SET) < 0) return error.WavSeek;
        if (sdl.SDL_WriteIO(wav, &header, header.len) != header.len) return error.WavWrite;
        if (sdl.SDL_SeekIO(wav, 0, sdl.SDL_IO_SEEK_END) < 0) return error.WavSeek;
    }

    /// Ends the capture and closes the files; the audio goes back to the device. Safe to call when idle (null).
    /// Everything is released even when it fails; the error is the first that happened (a full disk shows here).
    pub fn stop(m: *Media) !?Summary {
        if (!m.active) return null;
        m.active = false;
        var failed: ?anyerror = null;
        if (m.wav) |wav| {
            m.patchHeader() catch |failure| {
                failed = failure;
            };
            if (!sdl.SDL_CloseIO(wav) and failed == null) failed = error.WavClose;
            m.wav = null;
            m.gpa.free(m.mix);
            m.gpa.free(m.pcm);
            m.mix = &.{};
            m.pcm = &.{};
            audio.requestOffline(false) catch {};
        }
        if (m.target) |t| t.deinit();
        m.target = null;
        if (m.encoder) |*e| e.deinit(m.gpa);
        m.encoder = null;
        m.gpa.free(m.pixels);
        m.pixels = &.{};
        if (failed) |failure| return failure;
        return .{ .images = m.images, .audio_frames = m.audio_frames };
    }
};

test "samples per frame sum to the exact whole at any rate" {
    if (comptime !enabled) return error.SkipZigTest;
    for ([_]u16{ 1, 24, 30, 44, 60, 90, 120, 144 }) |hz| {
        var total: u64 = 0;
        for (0..hz * 3) |i| total += samplesInFrame(i, hz);
        try std.testing.expectEqual(@as(u64, audio.sample_rate) * 3, total);
    }
    try std.testing.expectEqual(@as(usize, 800), samplesInFrame(5, 60));
}

test "the PNG encoder writes a valid file, the same bytes twice, and allocates nothing warm" {
    if (comptime !enabled) return error.SkipZigTest;
    const w = 37;
    const h = 23;
    var pixels: [w * h * 4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate((i / 4) * 7 + (i % 4) * 31 + (i / (w * 4)) * 5);
    // A flat band compresses; the rest varies.
    @memset(pixels[0 .. w * 4 * 8], 200);

    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var enc = try PngEncoder.init(counting.allocator(), w, h);
    defer enc.deinit(counting.allocator());
    counting.fail_index = counting.alloc_index; // any further allocation fails
    const first = try std.testing.allocator.dupe(u8, try enc.encode(&pixels));
    defer std.testing.allocator.free(first);
    const second = try enc.encode(&pixels);
    try std.testing.expectEqualSlices(u8, first, second);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", first[0..8]);
    try std.testing.expectEqual(@as(u32, w), std.mem.readInt(u32, first[16..20], .big));
    try std.testing.expectEqual(@as(u32, h), std.mem.readInt(u32, first[20..24], .big));

    // Decode it back through std's inflate: unfilter Up rows and compare with the source RGB.
    const idat_len = std.mem.readInt(u32, first[33..37], .big);
    try std.testing.expectEqualSlices(u8, "IDAT", first[37..41]);
    var in: std.Io.Reader = .fixed(first[41..][0..idat_len]);
    var window: [flate.max_window_len]u8 = undefined;
    var inflate: flate.Decompress = .init(&in, .zlib, &window);
    var raw: [h * (1 + w * 3)]u8 = undefined;
    try inflate.reader.readSliceAll(&raw);
    // Rebuild the pixels row by row (Up adds the previous reconstructed row).
    var prev: [w * 3]u8 = @splat(0);
    for (0..h) |y| {
        const row = raw[y * (1 + w * 3) ..][0 .. 1 + w * 3];
        try std.testing.expectEqual(@as(u8, 2), row[0]);
        for (0..w * 3) |i| prev[i] = row[1 + i] +% prev[i];
        for (0..w) |x| for (0..3) |c| try std.testing.expectEqual(pixels[(y * w + x) * 4 + c], prev[x * 3 + c]);
    }
    try std.testing.expectEqualSlices(u8, "IEND", first[first.len - 8 ..][0..4]);
    try std.testing.expectEqual(@as(u32, std.hash.Crc32.hash(first[37 .. 41 + idat_len])), std.mem.readInt(u32, first[41 + idat_len ..][0..4], .big));
}

test "WAV header and PCM conversion" {
    if (comptime !enabled) return error.SkipZigTest;
    const h = wavHeader(8);
    try std.testing.expectEqualSlices(u8, "RIFF", h[0..4]);
    try std.testing.expectEqual(@as(u32, 44), std.mem.readInt(u32, h[4..8], .little));
    try std.testing.expectEqual(@as(u32, audio.sample_rate * 4), std.mem.readInt(u32, h[28..32], .little));
    var pcm: [4]i16 = undefined;
    toPcm(&.{ .{ 1, -1 }, .{ 0.5, 0 } }, &pcm);
    try std.testing.expectEqualSlices(i16, &.{ 32767, -32767, 16384, 0 }, &pcm);
}
