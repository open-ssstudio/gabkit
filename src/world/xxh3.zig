//! Derived from Zig's std.hash.XxHash3 (MIT, Copyright (c) Zig contributors), itself from xxHash (BSD-2-Clause, Yann
//! Collet).
//!
//! Streaming XXH3-64, seed 0: the same function as `std.hash.XxHash3` (same bytes in, same u64 out), with the 64-byte
//! block loads written as unaligned vector loads.
//!
//! Why it exists: in Zig 0.17.1 std's `InputBlock.load` is a `@bitCast` of a `[64]u8` to a vector, which LLVM lowers to
//! a byte-by-byte shift loop in the accumulate round, so std's hasher runs at about 0.6 GB/s even with AVX2 available.
//! The world hash is a persisted value, so only the loads differ: the constants, the update/final control flow and the
//! digest follow std exactly, and `tests_hash.zig` checks this type against std over every length and chunking.

const std = @import("std");
const builtin = @import("builtin");

const Block = @Vector(8, u64);
const block_bytes = 64;

// The loads below read little-endian bytes as native words, and the one-shot path for short inputs is std's.
comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

const default_secret: [192]u8 = .{
    0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad, 0x1c,
    0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3, 0x67, 0x1f,
    0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc, 0xff, 0x72, 0x21,
    0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6, 0x81, 0x3a, 0x26, 0x4c,
    0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65, 0x8b, 0x1b, 0x53, 0x2e, 0xa3,
    0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19, 0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8,
    0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9, 0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d,
    0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31, 0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64,
    0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb, 0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb,
    0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0, 0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e,
    0x2b, 0x16, 0xbe, 0x58, 0x7d, 0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce,
    0x45, 0xcb, 0x3a, 0x8f, 0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
};

const secret_bytes = default_secret;

const prime32_1: u64 = 0x9E3779B1;
const prime32_2: u64 = 0x85EBCA77;
const prime32_3: u64 = 0xC2B2AE3D;
const prime64_1: u64 = 0x9E3779B185EBCA87;
const prime64_2: u64 = 0xC2B2AE3D27D4EB4F;
const prime64_3: u64 = 0x165667B19E3779F9;
const prime64_4: u64 = 0x85EBCA77C2B2AE63;
const prime64_5: u64 = 0x27D4EB2F165667C5;
const prime_mx1: u64 = 0x165667919E3779F9;

/// Unaligned little-endian load of 64 bytes as eight u64 lanes.
inline fn load(p: *const [block_bytes]u8) Block {
    const words: [8]u64 = @as(*align(1) const [8]u64, @ptrCast(p)).*;
    return words;
}

inline fn round(state: *Block, input: *const [block_bytes]u8, secret: *const [block_bytes]u8) void {
    const data = load(input);
    const mixed = data ^ load(secret);
    state.* +%= (mixed & @as(Block, @splat(0xffffffff))) *% (mixed >> @splat(32));
    state.* +%= @shuffle(u64, data, undefined, [_]i32{ 1, 0, 3, 2, 5, 4, 7, 6 });
}

inline fn fold(a: u64, b: u64) u64 {
    const wide: [2]u64 = @bitCast(@as(u128, a) *% b);
    return wide[0] ^ wide[1];
}

pub const Xxh3 = struct {
    buffered: usize = 0,
    buffer: [256]u8 = undefined,
    total_len: usize = 0,
    /// Blocks accumulated since the last scramble (a scramble every 16).
    consumed: usize = 0,
    state: Block = .{ prime32_3, prime64_1, prime64_2, prime64_3, prime64_4, prime32_2, prime64_5, prime32_1 },

    pub fn init() Xxh3 {
        return .{};
    }

    /// Accumulate whole 64-byte blocks (`input.len` is a multiple of 64).
    fn consume(self: *Xxh3, input: []const u8) void {
        std.debug.assert(input.len % block_bytes == 0);
        const blocks_per_scramble = 1024 / block_bytes;
        var state = self.state;
        var consumed = self.consumed;
        var off: usize = 0;
        while (off < input.len) {
            const until = blocks_per_scramble - consumed;
            const n = @min(until, (input.len - off) / block_bytes);
            for (0..n) |i| {
                const at = off + i * block_bytes;
                @prefetch(input.ptr + at + 320, .{});
                round(&state, input[at..][0..block_bytes], secret_bytes[(consumed + i) * 8 ..][0..block_bytes]);
            }
            off += n * block_bytes;
            consumed += n;
            if (consumed == blocks_per_scramble) {
                state ^= state >> @splat(47);
                state ^= load(secret_bytes[192 - block_bytes ..][0..block_bytes]);
                state *%= @as(Block, @splat(prime32_1));
                consumed = 0;
            }
        }
        self.state = state;
        self.consumed = consumed;
    }

    pub fn update(self: *Xxh3, input: []const u8) void {
        self.total_len += input.len;
        std.debug.assert(self.buffered <= self.buffer.len);

        // Copy the input into the buffer if we haven't filled it up yet.
        const remaining = self.buffer.len - self.buffered;
        if (input.len <= remaining) {
            @memcpy(self.buffer[self.buffered..][0..input.len], input);
            self.buffered += input.len;
            return;
        }

        // Input will overflow the buffer. Fill up the buffer with some input and consume it.
        var consumable: []const u8 = input;
        if (self.buffered > 0) {
            @memcpy(self.buffer[self.buffered..], consumable[0..remaining]);
            consumable = consumable[remaining..];
            self.consume(&self.buffer);
            self.buffered = 0;
        }

        // The input isn't small enough to fit in the buffer. Consume it directly.
        if (consumable.len > self.buffer.len) {
            const block_count = ((consumable.len - 1) / block_bytes) * block_bytes;
            self.consume(consumable[0..block_count]);
            consumable = consumable[block_count..];

            // In case we consume all remaining input, keep the last consumed block at the end of the buffer: it is
            // the block `final` digests (XXH3's last stripe overlaps the previous block).
            @memcpy(
                self.buffer[self.buffer.len - block_bytes .. self.buffer.len],
                (consumable.ptr - block_bytes)[0..block_bytes],
            );
        }

        // Copy in any remaining input into the buffer.
        std.debug.assert(consumable.len <= self.buffer.len);
        @memcpy(self.buffer[0..consumable.len], consumable);
        self.buffered = consumable.len;
    }

    pub fn final(self: *const Xxh3) u64 {
        std.debug.assert(self.buffered <= self.total_len);
        std.debug.assert(self.buffered <= self.buffer.len);

        // Up to 240 bytes XXH3 does not use the accumulator at all (std hashes the buffer in one shot).
        if (self.total_len <= 240) return std.hash.XxHash3.hash(0, self.buffer[0..self.total_len]);

        // Work on a copy so `self` stays usable, as std does.
        var copy = self.*;
        var last_block_copy: [block_bytes]u8 = undefined;
        const last_block: *const [block_bytes]u8 = last_block: {
            if (copy.buffered >= block_bytes) {
                const block_count = ((copy.buffered - 1) / block_bytes) * block_bytes;
                copy.consume(copy.buffer[0..block_count]);
                break :last_block copy.buffer[copy.buffered - block_bytes ..][0..block_bytes];
            } else {
                const missing = block_bytes - copy.buffered;
                @memcpy(last_block_copy[0..missing], copy.buffer[copy.buffer.len - missing ..][0..missing]);
                @memcpy(last_block_copy[missing..][0..copy.buffered], copy.buffer[0..copy.buffered]);
                break :last_block &last_block_copy;
            }
        };

        round(&copy.state, last_block, secret_bytes[192 - block_bytes - 7 ..][0..block_bytes]);
        copy.state ^= load(secret_bytes[11..][0..block_bytes]);

        var result = prime64_1 *% @as(u64, self.total_len);
        inline for (0..4) |i| result +%= fold(copy.state[i * 2], copy.state[i * 2 + 1]);
        const x1 = (result ^ (result >> 37)) *% prime_mx1;
        return x1 ^ (x1 >> 32);
    }
};
