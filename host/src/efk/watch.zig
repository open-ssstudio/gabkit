//! Dev helper: notices that an effect file changed on disk. Poll it from the game loop and call
//! `Manager.reloadEffect` when it reports a change. Desktop only: on Android and iOS the files live in the app bundle,
//! so `host.efk` does not export it there. No threads and no inotify: one `stat` at most once per interval, and nothing
//! allocates.
const std = @import("std");

pub const Watch = struct {
    /// Borrowed; must outlive the watch.
    path: []const u8,
    dir: std.Io.Dir,
    interval_ns: u64 = std.time.ns_per_s,
    /// The file's modification time and size when last seen, or null while it is missing.
    seen: ?Signature = null,
    next_ns: u64 = 0,

    const Signature = struct { mtime: i96, size: u64 };

    /// Watches `path` relative to the current directory.
    pub fn init(io: std.Io, path: []const u8) Watch {
        return initIn(io, std.Io.Dir.cwd(), path);
    }

    pub fn initIn(io: std.Io, dir: std.Io.Dir, path: []const u8) Watch {
        var watch: Watch = .{ .path = path, .dir = dir };
        watch.seen = watch.signature(io);
        return watch;
    }

    fn signature(watch: *const Watch, io: std.Io) ?Signature {
        const stat = watch.dir.statFile(io, watch.path, .{}) catch return null;
        return .{ .mtime = stat.mtime.nanoseconds, .size = stat.size };
    }

    /// True once per change of the file's modification time or size. `now_ns` is any monotonic clock the caller owns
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
        if (previous.mtime == current.mtime and previous.size == current.size) return false;
        watch.seen = current;
        return true;
    }
};
