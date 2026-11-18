//! gum-diff a.png b.png [diff.png] [--tol N] [--ratio R]
//! Exit 0 when within tolerance, 1 when not, 2 on usage or load error.

const std = @import("std");
const gk = @import("gk_gum_raylib");

pub fn main(init: std.process.Init) !u8 {
    gk.Window.quietLogs();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var pos: [3]?[:0]const u8 = .{ null, null, null };
    var n: usize = 0;
    var opts: gk.diff.Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--tol") or std.mem.eql(u8, a, "--ratio")) {
            i += 1;
            if (i >= args.len) return usage();
            if (a[2] == 't') {
                opts.tolerance = std.fmt.parseInt(u8, args[i], 10) catch return usage();
            } else {
                opts.max_ratio = std.fmt.parseFloat(f64, args[i]) catch return usage();
            }
        } else {
            if (n >= pos.len) return usage();
            pos[n] = a;
            n += 1;
        }
    }
    if (n < 2) return usage();
    const res = gk.diff.compareFiles(init.gpa, pos[0].?, pos[1].?, pos[2], opts) catch |e| {
        std.debug.print("gum-diff: {s}\n", .{@errorName(e)});
        return 2;
    };
    std.debug.print("{s}: {d}/{d} pixels differ ({d:.4}%), max channel delta {d}, tolerance {d}, allowed {d:.4}%\n", .{
        if (res.pass) "PASS" else "FAIL",
        res.differing,
        res.total,
        res.ratio() * 100,
        res.max_delta,
        opts.tolerance,
        opts.max_ratio * 100,
    });
    return if (res.pass) 0 else 1;
}

fn usage() u8 {
    std.debug.print("usage: gum-diff a.png b.png [diff.png] [--tol N] [--ratio R]\n", .{});
    return 2;
}
