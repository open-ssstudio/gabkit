//! Monotonic, allocation-free polling for a single development file.
const std = @import("std");

pub const Watch = struct {
    /// Borrowed; must outlive the watch.
    path: []const u8,
    dir: std.Io.Dir,
    interval_ns: u64 = std.time.ns_per_s,
    /// The file seen at the last poll or written by this process, or null while it is missing.
    seen: ?Signature = null,
    next_ns: u64 = 0,

    const Signature = struct {
        inode: std.Io.File.INode,
        mtime: i96,
        size: u64,

        fn fromStat(stat: std.Io.File.Stat) Signature {
            return .{ .inode = stat.inode, .mtime = stat.mtime.nanoseconds, .size = stat.size };
        }
    };

    /// Watches `path` relative to the current directory.
    pub fn init(io: std.Io, path: []const u8) Watch {
        return initIn(io, std.Io.Dir.cwd(), path);
    }

    pub fn initIn(io: std.Io, dir: std.Io.Dir, path: []const u8) Watch {
        var watch: Watch = .{ .path = path, .dir = dir };
        watch.refresh(io);
        return watch;
    }

    pub fn refresh(watch: *Watch, io: std.Io) void {
        watch.seen = watch.signature(io);
    }

    /// Acknowledge the file we wrote, even if another process has since replaced the path.
    pub fn acknowledgeWrite(watch: *Watch, stat: ?std.Io.File.Stat) void {
        watch.seen = if (stat) |value| .fromStat(value) else null;
    }

    fn signature(watch: *const Watch, io: std.Io) ?Signature {
        const stat = watch.dir.statFile(io, watch.path, .{}) catch return null;
        return .fromStat(stat);
    }

    /// True once per change of the file's identity, modification time or size. `now_ns` is any monotonic clock the caller owns
    /// (for example `SDL_GetTicksNS`): calls less than an interval after the last check return false without
    /// touching the file system. A file that disappears and comes back counts as changed when it returns.
    pub fn poll(watch: *Watch, io: std.Io, now_ns: u64) bool {
        if (now_ns < watch.next_ns) return false;
        watch.next_ns = now_ns + watch.interval_ns;
        const current = watch.signature(io) orelse {
            watch.seen = null;
            return false;
        };
        const previous = watch.seen orelse {
            watch.seen = current;
            return true;
        };
        if (std.meta.eql(previous, current)) return false;
        watch.seen = current;
        return true;
    }
};
