//! Thin platform layer under raylib: swap interval, EGL/GL diagnostics and GPU timing.
//! Android talks to EGL/GLES directly (raylib's context is current on the main thread); desktop uses
//! libGL's glFinish and GLFW's swap interval.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const opts = @import("bench_options");

pub const is_android = builtin.abi.isAndroid();

extern fn glFinish() void;
extern fn glGetString(name: c_uint) ?[*:0]const u8;
extern fn glGetIntegerv(pname: c_uint, data: *c_int) void;

const GL_RENDERER = 0x1F01;
const GL_VERSION = 0x1F02;
const GL_EXTENSIONS = 0x1F03;
const GL_TIME_ELAPSED_EXT = 0x88BF;
const GL_QUERY_RESULT_EXT = 0x8866;
const GL_QUERY_RESULT_AVAILABLE_EXT = 0x8867;
const GL_GPU_DISJOINT_EXT = 0x8FBB;

// ---- EGL (Android) ---------------------------------------------------------------------
const EGLDisplay = ?*anyopaque;
const EGLSurface = ?*anyopaque;
const EGLConfig = ?*anyopaque;
const GenericFn = *const fn () callconv(.c) void;

extern fn eglGetCurrentDisplay() EGLDisplay;
extern fn eglGetCurrentSurface(readdraw: c_int) EGLSurface;
extern fn eglSwapInterval(dpy: EGLDisplay, interval: c_int) c_uint;
extern fn eglGetError() c_int;
extern fn eglQuerySurface(dpy: EGLDisplay, surf: EGLSurface, attribute: c_int, value: *c_int) c_uint;
extern fn eglChooseConfig(dpy: EGLDisplay, attrib_list: [*]const c_int, configs: *EGLConfig, config_size: c_int, num_config: *c_int) c_uint;
extern fn eglGetConfigAttrib(dpy: EGLDisplay, config: EGLConfig, attribute: c_int, value: *c_int) c_uint;
extern fn eglGetProcAddress(name: [*:0]const u8) ?GenericFn;

const EGL_DRAW = 0x3059;
const EGL_NONE = 0x3038;
const EGL_CONFIG_ID = 0x3028;
const EGL_WIDTH = 0x3057;
const EGL_HEIGHT = 0x3056;
const EGL_RED_SIZE = 0x3024;
const EGL_GREEN_SIZE = 0x3023;
const EGL_BLUE_SIZE = 0x3022;
const EGL_ALPHA_SIZE = 0x3021;
const EGL_DEPTH_SIZE = 0x3025;
const EGL_STENCIL_SIZE = 0x3026;
const EGL_SAMPLES = 0x3031;

// ---- GLFW (desktop; compiled into raylib) ----------------------------------------------
extern fn glfwSwapInterval(interval: c_int) void;

/// Disables vsync. Android: eglSwapInterval(eglGetCurrentDisplay(), 0). Desktop: glfwSwapInterval(0).
/// Returns whether the call reported success.
pub fn disableVsync() bool {
    if (is_android) {
        const ok = eglSwapInterval(eglGetCurrentDisplay(), 0) == 1;
        log.print("eglSwapInterval(0): {s} (eglGetError=0x{x})", .{ if (ok) "ok" else "FAILED", eglGetError() });
        return ok;
    }
    glfwSwapInterval(0);
    log.print("glfwSwapInterval(0): called (desktop)", .{});
    return true;
}

fn glStr(name: c_uint) []const u8 {
    const p = glGetString(name) orelse return "(null)";
    return std.mem.span(p);
}

/// Startup diagnostics: GL strings and, on Android, the EGL surface size and config bits.
pub fn logContext() void {
    log.print("GL_RENDERER: {s}", .{glStr(GL_RENDERER)});
    log.print("GL_VERSION: {s}", .{glStr(GL_VERSION)});
    if (!is_android) {
        log.print("EGL config: n/a on desktop (GLFW context)", .{});
        return;
    }
    const dpy = eglGetCurrentDisplay();
    const surf = eglGetCurrentSurface(EGL_DRAW);
    var w: c_int = 0;
    var h: c_int = 0;
    _ = eglQuerySurface(dpy, surf, EGL_WIDTH, &w);
    _ = eglQuerySurface(dpy, surf, EGL_HEIGHT, &h);
    log.print("EGL surface size: {d}x{d}", .{ w, h });
    var id: c_int = 0;
    _ = eglQuerySurface(dpy, surf, EGL_CONFIG_ID, &id);
    const attribs = [_]c_int{ EGL_CONFIG_ID, id, EGL_NONE };
    var cfg: EGLConfig = null;
    var n: c_int = 0;
    if (eglChooseConfig(dpy, &attribs, &cfg, 1, &n) == 1 and n == 1) {
        var r: c_int = 0;
        var g: c_int = 0;
        var bl: c_int = 0;
        var a: c_int = 0;
        var d: c_int = 0;
        var s: c_int = 0;
        var smp: c_int = 0;
        _ = eglGetConfigAttrib(dpy, cfg, EGL_RED_SIZE, &r);
        _ = eglGetConfigAttrib(dpy, cfg, EGL_GREEN_SIZE, &g);
        _ = eglGetConfigAttrib(dpy, cfg, EGL_BLUE_SIZE, &bl);
        _ = eglGetConfigAttrib(dpy, cfg, EGL_ALPHA_SIZE, &a);
        _ = eglGetConfigAttrib(dpy, cfg, EGL_DEPTH_SIZE, &d);
        _ = eglGetConfigAttrib(dpy, cfg, EGL_STENCIL_SIZE, &s);
        _ = eglGetConfigAttrib(dpy, cfg, EGL_SAMPLES, &smp);
        log.print("EGL config id={d}: rgba={d}{d}{d}{d} depth={d} stencil={d} samples={d}", .{ id, r, g, bl, a, d, s, smp });
    } else {
        log.print("EGL config id={d}: lookup failed", .{id});
    }
}

pub const Method = enum {
    finish,
    query,

    pub fn name(self: Method) []const u8 {
        return switch (self) {
            .finish => "glFinish",
            .query => "EXT_disjoint_timer_query",
        };
    }
};

const GenQueries = *const fn (c_int, [*]c_uint) callconv(.c) void;
const BeginQuery = *const fn (c_uint, c_uint) callconv(.c) void;
const EndQuery = *const fn (c_uint) callconv(.c) void;
const GetQueryObjectuiv = *const fn (c_uint, c_uint, *c_uint) callconv(.c) void;
const GetQueryObjectui64v = *const fn (c_uint, c_uint, *u64) callconv(.c) void;

const ring = 8;

pub const GpuTimer = struct {
    method: Method = .finish,
    now: *const fn () f64,
    // timer-query state
    gen: GenQueries = undefined,
    begin_q: BeginQuery = undefined,
    end_q: EndQuery = undefined,
    get_u: GetQueryObjectuiv = undefined,
    get_u64: GetQueryObjectui64v = undefined,
    ids: [ring]c_uint = undefined,
    oldest: usize = 0,
    count: usize = 0,
    active: bool = false,

    pub fn init(now: *const fn () f64) GpuTimer {
        var self: GpuTimer = .{ .now = now };
        const want_query = !std.mem.eql(u8, opts.gpu_mode, "finish");
        var have_ext = false;
        if (is_android) {
            const ext = glStr(GL_EXTENSIONS);
            have_ext = std.mem.find(u8, ext, "GL_EXT_disjoint_timer_query") != null;
            log.print("GL_EXT_disjoint_timer_query: {s}", .{if (have_ext) "present" else "absent"});
        }
        if (is_android and want_query and have_ext and self.loadQueryFns()) {
            self.method = .query;
        } else if (std.mem.eql(u8, opts.gpu_mode, "query")) {
            log.print("gpu=query requested but unavailable; falling back to glFinish", .{});
        }
        log.print("GPU timing method: {s}", .{self.method.name()});
        return self;
    }

    fn loadQueryFns(self: *GpuTimer) bool {
        const g = eglGetProcAddress("glGenQueriesEXT") orelse return false;
        const b = eglGetProcAddress("glBeginQueryEXT") orelse return false;
        const e = eglGetProcAddress("glEndQueryEXT") orelse return false;
        const u = eglGetProcAddress("glGetQueryObjectuivEXT") orelse return false;
        const u64f = eglGetProcAddress("glGetQueryObjectui64vEXT") orelse return false;
        self.gen = @ptrCast(g);
        self.begin_q = @ptrCast(b);
        self.end_q = @ptrCast(e);
        self.get_u = @ptrCast(u);
        self.get_u64 = @ptrCast(u64f);
        self.gen(ring, &self.ids);
        // Clear any stale disjoint flag.
        var dj: c_int = 0;
        glGetIntegerv(GL_GPU_DISJOINT_EXT, &dj);
        return true;
    }

    /// Call right before the first draw call of the frame.
    pub fn beginFrame(self: *GpuTimer) void {
        if (self.method != .query) return;
        self.active = self.count < ring;
        if (self.active) self.begin_q(GL_TIME_ELAPSED_EXT, self.ids[(self.oldest + self.count) % ring]);
    }

    /// Call after rlDrawRenderBatchActive(). Writes finished GPU times (ms) into `out`, returns how many.
    /// glFinish mode: blocks until the GPU is done and returns the wait as the frame's GPU time.
    pub fn endFrame(self: *GpuTimer, out: []f32) usize {
        if (self.method == .finish) {
            const t0 = self.now();
            glFinish();
            out[0] = @floatCast((self.now() - t0) * 1000.0);
            return 1;
        }
        if (self.active) {
            self.end_q(GL_TIME_ELAPSED_EXT);
            self.count += 1;
        }
        var disjoint: c_int = 0;
        glGetIntegerv(GL_GPU_DISJOINT_EXT, &disjoint);
        var n: usize = 0;
        while (self.count > 0) {
            const id = self.ids[self.oldest];
            var avail: c_uint = 0;
            self.get_u(id, GL_QUERY_RESULT_AVAILABLE_EXT, &avail);
            if (avail == 0) break;
            var ns: u64 = 0;
            self.get_u64(id, GL_QUERY_RESULT_EXT, &ns);
            self.oldest = (self.oldest + 1) % ring;
            self.count -= 1;
            if (disjoint == 0 and n < out.len) {
                out[n] = @floatCast(@as(f64, @floatFromInt(ns)) / 1.0e6);
                n += 1;
            }
        }
        return n;
    }
};
