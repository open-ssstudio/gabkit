//! Sprite: what to draw, as data. Drawing needs the host frame, so the host or the game reads these fields and
//! calls its own draw (the part has no `draw`). `step` advances the frame animation only.

pub const Sprite = struct {
    /// Id in the game's sprite set; 0 is the game's choice of "none".
    id: u32 = 0,
    /// 0xRRGGBBAA, multiplied into the sprite colour.
    tint: u32 = 0xffffffff,
    layer: i16 = 0,
    flip_x: bool = false,
    flip_y: bool = false,
    /// Frame to draw, in `0..frames`.
    frame: u16 = 0,
    /// Frames in the current animation; 1 means a still image.
    frames: u16 = 1,
    /// Playback rate; 0 holds `frame`.
    fps: f32 = 0,
    /// Seconds into the current animation.
    time: f32 = 0,
    looping: bool = true,
};

pub fn rgba(r: u8, g: u8, b: u8, a: u8) u32 {
    return @as(u32, r) << 24 | @as(u32, g) << 16 | @as(u32, b) << 8 | a;
}

/// Advances `time` and sets `frame`. Looping time wraps, so it never grows without bound. A non-looping sprite
/// keeps counting time while `fps > 0`, so `finished` works for a single frame too.
pub fn step(s: *Sprite, dt: f32) void {
    if (s.fps <= 0) return;
    s.time += dt;
    if (s.frames <= 1) {
        if (s.looping) s.time = 0;
        return;
    }
    const count: f32 = @floatFromInt(s.frames);
    if (s.looping) {
        const duration = count / s.fps;
        s.time -= @floor(s.time / duration) * duration;
        if (s.time < 0) s.time = 0;
    }
    s.frame = @intFromFloat(@max(0, @min(@floor(s.time * s.fps), count - 1)));
}

/// Starts an animation from its first frame.
pub fn play(s: *Sprite, frames: u16, fps: f32, looping: bool) void {
    s.frames = frames;
    s.fps = fps;
    s.looping = looping;
    s.time = 0;
    s.frame = 0;
}

/// True when a non-looping animation has shown its last frame for its full length.
pub fn finished(s: Sprite) bool {
    if (s.looping or s.fps <= 0) return false;
    return s.time * s.fps >= @as(f32, @floatFromInt(@max(s.frames, 1)));
}
