//! Whether the player's own music is playing, so a game can leave its soundtrack off (docs/host.md "Audio focus"). The
//! host never asks Android for audio focus, so the player's music keeps playing under the game's audio. This read lets
//! the game decide whether to add its own music on top.
//!
//! Android: `AudioManager.isMusicActive()`, a binder call, so do not read it every frame. Elsewhere it is always false.
//! Device state, not game state: read it in `frame` or `draw`, never in `tick`.
//!
//! The platform counts every app, the game included. Once `audio.Mixer` has opened its device the game's own silent
//! stream makes the answer true. So read `isActive()` once at startup, before `Mixer.init`. After a stay in the
//! background read `activeBeforeForeground()` instead: the host samples it when SDL announces the return
//! (`SDL_EVENT_WILL_ENTER_FOREGROUND`), before SDL restarts the game's audio stream, and a live read on `Event.foreground`
//! would see that restarted stream.

const std = @import("std");
const android = @import("music_android.zig");

var before_foreground: std.atomic.Value(bool) = .init(false);

/// True when some app is playing music right now. Meaningful before `audio.Mixer.init` only (see above).
pub fn isActive() bool {
    return android.isMusicActive() orelse false;
}

/// Whether music was playing when the app last returned from the background, sampled before the game's own audio
/// restarted. False until the first return.
pub fn activeBeforeForeground() bool {
    return before_foreground.load(.acquire);
}

/// For the host: call it from the SDL event callback on `SDL_EVENT_WILL_ENTER_FOREGROUND`, any thread.
pub fn noteWillEnterForeground() void {
    if (!android.supported) return;
    before_foreground.store(isActive(), .release);
}
