//! Whether the player's own music is playing, so a game can leave its soundtrack off (docs/host.md "Audio focus"). The
//! host never asks Android for audio focus, so the player's music keeps playing under the game's audio. This read lets
//! the game decide whether to add its own music on top.
//!
//! Android: `AudioManager.isMusicActive()`, a binder call, so the answer is cached for a quarter of a second. Elsewhere
//! it is always false. Device state, not game state: read it in `frame` or `draw`, never in `tick`.
//!
//! The platform counts every app, the game included. Once `audio.Mixer` has opened its device the game's own silent
//! stream makes the answer true, so read it before `Mixer.init` (at startup) and once more when `Event.foreground`
//! arrives after a stay in the background, where SDL has paused the device. Not from the game's frame loop.

const std = @import("std");
const sdl = @import("sdl");
const android = @import("music_android.zig");

/// How long one platform answer is reused.
pub const cache_ms: u64 = 250;

var cached: bool = false;
var cached_at: ?u64 = null;

/// True when some app is playing music. Call it from the frame thread only.
pub fn isActive() bool {
    if (!android.supported) return false;
    const now = sdl.SDL_GetTicks();
    if (cached_at) |at| if (now -% at < cache_ms) return cached;
    // A failed read keeps the last answer and is retried after the same interval.
    if (android.isMusicActive()) |active| cached = active;
    cached_at = now;
    return cached;
}

test "desktop has no player music" {
    try std.testing.expect(!isActive());
}
