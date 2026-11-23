//! Ogg Vorbis decoding for the mixer, on the vendored stb_vorbis (third_party/stb_vorbis).
//!
//! The decoder reads from caller-owned memory and takes every byte it needs from a caller-provided arena, so decoding
//! never calls malloc or alloca and is safe on the audio thread. Input is checked before stb_vorbis sees it: the pages
//! must tile the bytes exactly, with one logical stream that ends in an end-of-stream page, so a truncated file is an
//! error instead of a clip that silently ends early.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Frame = [2]f32;
pub const Arena = []align(16) u8;

/// The most memory one decoder may use. A file whose codebooks need more is rejected as too complex. Typical music
/// needs 100 to 300 KiB.
pub const max_decoder_bytes = 1 << 20;
pub const min_rate = 8_000;
pub const max_rate = 192_000;

pub const Error = error{ AudioOgg, OggTooComplex, OutOfMemory };

const Vorbis = opaque {};
// These mirror stb_vorbis.c's public header (v1.25); the C file is compiled with STB_VORBIS_MAX_CHANNELS 2 and no comments.
const Alloc = extern struct { alloc_buffer: ?[*]u8, alloc_buffer_length_in_bytes: c_int };
const Info = extern struct {
    sample_rate: c_uint,
    channels: c_int,
    setup_memory_required: c_uint,
    setup_temp_memory_required: c_uint,
    temp_memory_required: c_uint,
    max_frame_size: c_int,
};
extern fn stb_vorbis_open_memory(data: [*]const u8, len: c_int, err: *c_int, alloc: *const Alloc) ?*Vorbis;
extern fn stb_vorbis_close(f: *Vorbis) void;
extern fn stb_vorbis_get_info(f: *Vorbis) Info;
extern fn stb_vorbis_stream_length_in_samples(f: *Vorbis) c_uint;
extern fn stb_vorbis_seek(f: *Vorbis, sample_number: c_uint) c_int;
extern fn stb_vorbis_seek_start(f: *Vorbis) c_int;
extern fn stb_vorbis_get_samples_float_interleaved(f: *Vorbis, channels: c_int, buffer: [*]f32, num_floats: c_int) c_int;

const vorbis_outofmem = 3;

// Four tables for the CRC-32 (polynomial 0x04c11db7, most significant bit first) so a page is checked four bytes a step.
// std.hash.crc.Generic computes the same checksum a byte at a time (a test compares them); on a 3.3 MB file the
// byte-wise version took 11.7 ms to open against 4.2 ms here, and every open checks the file twice.
const crc_tables = blk: {
    @setEvalBranchQuota(20_000);
    var tables: [4][256]u32 = undefined;
    for (&tables[0], 0..) |*entry, i| {
        var value: u32 = @as(u32, @intCast(i)) << 24;
        for (0..8) |_| value = (value << 1) ^ (if (value & 0x8000_0000 != 0) @as(u32, 0x04c11db7) else 0);
        entry.* = value;
    }
    for (1..4) |k| {
        for (&tables[k], tables[k - 1]) |*entry, previous| entry.* = (previous << 8) ^ tables[0][previous >> 24];
    }
    break :blk tables;
};

fn crcUpdate(start: u32, bytes: []const u8) u32 {
    var crc = start;
    var rest = bytes;
    while (rest.len >= 4) : (rest = rest[4..]) {
        crc ^= std.mem.readInt(u32, rest[0..4], .big);
        crc = crc_tables[3][crc >> 24] ^ crc_tables[2][(crc >> 16) & 0xff] ^ crc_tables[1][(crc >> 8) & 0xff] ^ crc_tables[0][crc & 0xff];
    }
    for (rest) |byte| crc = (crc << 8) ^ crc_tables[0][(crc >> 24) ^ byte];
    return crc;
}

/// The Ogg checksum of one page (CRC-32, polynomial 0x04c11db7, not reflected), with its own checksum field taken as zero.
pub fn pageCrc(page: []const u8) u32 {
    std.debug.assert(page.len >= 27);
    const head = crcUpdate(0, page[0..22]);
    return crcUpdate(crcUpdate(head, &.{ 0, 0, 0, 0 }), page[26..]);
}

/// Walks the Ogg pages and returns the last page's granule position (the stream length in frames). The pages must
/// tile `bytes` exactly, each with a valid checksum: one logical stream, a first page flagged beginning-of-stream and a
/// last flagged end-of-stream. stb_vorbis itself checks checksums only when it searches for a page (length and seeks).
pub fn checkStructure(bytes: []const u8) error{AudioOgg}!u64 {
    var pos: usize = 0;
    var serial: u32 = 0;
    var granule: i64 = -1;
    var first = true;
    var ended = false;
    while (pos < bytes.len) {
        if (ended or bytes.len - pos < 27 or !std.mem.eql(u8, bytes[pos..][0..4], "OggS") or bytes[pos + 4] != 0)
            return error.AudioOgg;
        const kind = bytes[pos + 5];
        const page_serial = std.mem.readInt(u32, bytes[pos + 14 ..][0..4], .little);
        if ((kind & 0x02 != 0) != first or (!first and page_serial != serial)) return error.AudioOgg;
        serial = page_serial;
        granule = std.mem.readInt(i64, bytes[pos + 6 ..][0..8], .little);
        const segments: usize = bytes[pos + 26];
        if (bytes.len - pos < 27 + segments) return error.AudioOgg;
        var body: usize = 0;
        for (bytes[pos + 27 ..][0..segments]) |size| body += size;
        const page = 27 + segments + body;
        if (bytes.len - pos < page) return error.AudioOgg;
        if (pageCrc(bytes[pos..][0..page]) != std.mem.readInt(u32, bytes[pos + 22 ..][0..4], .little)) return error.AudioOgg;
        pos += page;
        ended = kind & 0x04 != 0;
        first = false;
    }
    if (!ended or granule <= 0) return error.AudioOgg;
    return @intCast(granule);
}

pub const Decoder = struct {
    vorbis: *Vorbis,
    rate: u32,
    channels: u8,
    /// Total frames at the file's own rate.
    frames: u32,
    info: Info,

    /// Opens `bytes` with all decoder memory taken from `arena`, which must stay untouched until the decoder is closed.
    pub fn open(arena: Arena, bytes: []const u8) Error!Decoder {
        if (bytes.len == 0 or bytes.len > std.math.maxInt(c_int) or arena.len > std.math.maxInt(c_int)) return error.AudioOgg;
        const granule = try checkStructure(bytes);
        if (granule > std.math.maxInt(u32)) return error.AudioOgg;
        const alloc: Alloc = .{ .alloc_buffer = arena.ptr, .alloc_buffer_length_in_bytes = @intCast(arena.len) };
        var code: c_int = 0;
        const vorbis = stb_vorbis_open_memory(bytes.ptr, @intCast(bytes.len), &code, &alloc) orelse
            return if (code == vorbis_outofmem) error.OggTooComplex else error.AudioOgg;
        errdefer stb_vorbis_close(vorbis);
        const info = stb_vorbis_get_info(vorbis);
        const frames = stb_vorbis_stream_length_in_samples(vorbis);
        if ((info.channels != 1 and info.channels != 2) or info.sample_rate < min_rate or info.sample_rate > max_rate or
            frames == 0 or frames != granule)
            return error.AudioOgg;
        return .{ .vorbis = vorbis, .rate = info.sample_rate, .channels = @intCast(info.channels), .frames = frames, .info = info };
    }

    pub fn close(self: *Decoder) void {
        stb_vorbis_close(self.vorbis);
        self.* = undefined;
    }

    /// Decodes up to `out.len / channels` frames interleaved at the file's channel count. Returns the frame count; zero
    /// at the end of the stream or at a corrupt packet. Samples are finite and within [-1, 1].
    pub fn readRaw(self: *Decoder, out: []f32) usize {
        const channels: usize = self.channels;
        const whole = out[0..@min(out.len, std.math.maxInt(c_int)) / channels * channels];
        const got = stb_vorbis_get_samples_float_interleaved(self.vorbis, self.channels, whole.ptr, @intCast(whole.len));
        if (got <= 0) return 0;
        const frames: usize = @intCast(got);
        for (out[0 .. frames * channels]) |*sample| sample.* = if (std.math.isFinite(sample.*)) std.math.clamp(sample.*, -1, 1) else 0;
        return frames;
    }

    /// Like `readRaw` into stereo frames; a mono file is copied to both channels.
    pub fn read(self: *Decoder, out: []Frame) usize {
        const floats = std.mem.sliceAsBytes(out);
        const samples: []f32 = @alignCast(std.mem.bytesAsSlice(f32, floats));
        if (self.channels == 2) return self.readRaw(samples);
        const frames = self.readRaw(samples[0..out.len]);
        // Spread the mono samples from the back so each is read before its slot is overwritten.
        var i = frames;
        while (i > 0) {
            i -= 1;
            const sample = samples[i];
            out[i] = .{ sample, sample };
        }
        return frames;
    }

    /// Positions the next read at `frame`; false if the position cannot be found.
    pub fn seek(self: *Decoder, frame: u32) bool {
        if (frame >= self.frames) return false;
        return (if (frame == 0) stb_vorbis_seek_start(self.vorbis) else stb_vorbis_seek(self.vorbis, frame)) != 0;
    }

    /// Positions the next read at `frame` the way a loop does: back to the start of the file, then on to `frame`. stb's
    /// seek depends on where the decoder was (for example at the end of the file); starting from the first frame makes
    /// the sequence the same every time, and the same one `openStream` proved at open.
    pub fn rewind(self: *Decoder, frame: u32) bool {
        return self.seek(0) and (frame == 0 or self.seek(frame));
    }
};

pub const Opened = struct {
    decoder: Decoder,
    arena: Arena,

    pub fn close(self: *Opened, allocator: Allocator) void {
        self.decoder.close();
        allocator.free(self.arena);
        self.* = undefined;
    }
};

/// Opens `bytes` with a transient arena of `max_decoder_bytes`. For a decoder that is used once, such as `loadOgg`.
pub fn openCapped(allocator: Allocator, bytes: []const u8) Error!Opened {
    const arena = try allocator.alignedAlloc(u8, .@"16", max_decoder_bytes);
    errdefer allocator.free(arena);
    return .{ .decoder = try Decoder.open(arena, bytes), .arena = arena };
}

/// Opens `bytes` in an arena of exactly the size the file needs, found with a first open in a transient capped arena.
/// The arena is the decoder's only memory, so a stream can decode on the audio thread without allocating.
pub fn openSized(allocator: Allocator, bytes: []const u8) Error!Opened {
    var needed: usize = undefined;
    {
        var probe = try openCapped(allocator, bytes);
        defer probe.close(allocator);
        const info = probe.decoder.info;
        // The setup region plus the larger of the per-frame temp need and the largest setup temporary.
        needed = @as(usize, info.setup_memory_required) + @max(info.temp_memory_required, info.setup_temp_memory_required);
    }
    var size = std.mem.alignForward(usize, @min(needed, max_decoder_bytes), 16);
    while (true) {
        const arena = try allocator.alignedAlloc(u8, .@"16", size);
        if (Decoder.open(arena, bytes)) |decoder| {
            return .{ .decoder = decoder, .arena = arena };
        } else |err| {
            allocator.free(arena);
            if (err != error.OggTooComplex or size >= max_decoder_bytes) return err;
        }
        size = @min(max_decoder_bytes, std.mem.alignForward(usize, size + size / 8 + 64, 16));
    }
}
