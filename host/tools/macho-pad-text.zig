//! Build-time helper: `macho-pad-text IN OUT` copies a 64-bit Mach-O executable and rounds the `__TEXT` segment's size up to
//! 16 KiB. Zig's Mach-O linker ends `__TEXT` at its last byte, and an iPhone's kernel refuses such a binary at launch
//! ("Launchd job spawn failed", error 85); the simulator and macOS accept it. The bytes up to the next segment are already
//! zero padding, so only the two size fields change. The bundle step signs the result afterwards.
const std = @import("std");

const page = 16384;
const lc_segment_64 = 0x19;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.MissingArguments;
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.readFileAlloc(io, args[1], a, .limited(1 << 30));

    if (file.len < 32 or std.mem.readInt(u32, file[0..4], .little) != 0xfeedfacf) return error.NotMachO64;
    const ncmds = std.mem.readInt(u32, file[16..20], .little);
    var text: ?usize = null;
    var next_segment: u64 = file.len;
    var at: usize = 32;
    for (0..ncmds) |_| {
        const cmd = std.mem.readInt(u32, file[at..][0..4], .little);
        const size = std.mem.readInt(u32, file[at + 4 ..][0..4], .little);
        if (cmd == lc_segment_64) {
            const fileoff = std.mem.readInt(u64, file[at + 40 ..][0..8], .little);
            if (std.mem.eql(u8, std.mem.sliceTo(file[at + 8 ..][0..16], 0), "__TEXT")) text = at else if (fileoff != 0) next_segment = @min(next_segment, fileoff);
        }
        at += size;
    }
    const at_text = text orelse return error.NoTextSegment;
    const vmsize = std.mem.readInt(u64, file[at_text + 32 ..][0..8], .little);
    const filesize = std.mem.readInt(u64, file[at_text + 48 ..][0..8], .little);
    const new_filesize = std.mem.alignForward(u64, filesize, page);
    if (new_filesize > next_segment) return error.NoRoomToPad;
    std.mem.writeInt(u64, file[at_text + 32 ..][0..8], std.mem.alignForward(u64, vmsize, page), .little);
    std.mem.writeInt(u64, file[at_text + 48 ..][0..8], new_filesize, .little);
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = file, .flags = .{ .permissions = .executable_file } });
}
