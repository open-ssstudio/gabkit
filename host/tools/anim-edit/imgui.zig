//! Dear ImGui through cimgui (`c`) plus the two backends' C shims (gk_imgui_backend.cpp).
const std = @import("std");
const sdl = @import("gk_host").sdl;
pub const c = @import("cimgui");

extern fn gk_imgui_sdl3_init(window: *sdl.SDL_Window) bool;
extern fn gk_imgui_sdl3_shutdown() void;
extern fn gk_imgui_sdl3_new_frame() void;
extern fn gk_imgui_sdl3_process_event(event: *const sdl.SDL_Event) bool;
extern fn gk_imgui_gpu_init(device: *sdl.SDL_GPUDevice, format: sdl.SDL_GPUTextureFormat) bool;
extern fn gk_imgui_gpu_shutdown() void;
extern fn gk_imgui_gpu_new_frame() void;
extern fn gk_imgui_gpu_prepare(data: *c.ImDrawData, cmd: *sdl.SDL_GPUCommandBuffer) void;
extern fn gk_imgui_gpu_render(data: *c.ImDrawData, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass) void;

pub const Vec2 = c.ImVec2_c;
pub const zero: Vec2 = .{ .x = 0, .y = 0 };

pub fn v2(x: f32, y: f32) Vec2 {
    return .{ .x = x, .y = y };
}

pub fn v4(r: f32, g: f32, b: f32, a: f32) c.ImVec4_c {
    return .{ .x = r, .y = g, .z = b, .w = a };
}

/// IM_COL32.
pub fn col32(r: u8, g: u8, b: u8, a: u8) c.ImU32 {
    return @as(u32, a) << 24 | @as(u32, b) << 16 | @as(u32, g) << 8 | r;
}

/// Starts ImGui and its backends. `window` is null for an offscreen target (no input, caller sets the display
/// size every frame); `format` is the color target's format.
pub fn init(window: ?*sdl.SDL_Window, device: *sdl.SDL_GPUDevice, format: sdl.SDL_GPUTextureFormat) !void {
    if (c.igCreateContext(null) == null) return error.ImGui;
    const io = c.igGetIO_Nil();
    io.*.IniFilename = null; // The editor lays its panels out itself; nothing to persist.
    // No keyboard navigation: it would also drive buttons from the editor's own Space and arrow shortcuts.
    c.igStyleColorsDark(null);
    if (window) |w| if (!gk_imgui_sdl3_init(w)) return error.ImGuiPlatform;
    if (!gk_imgui_gpu_init(device, format)) return error.ImGuiRenderer;
}

pub fn deinit(window: bool) void {
    gk_imgui_gpu_shutdown();
    if (window) gk_imgui_sdl3_shutdown();
    c.igDestroyContext(null);
}

pub fn processEvent(event: *const sdl.SDL_Event) void {
    _ = gk_imgui_sdl3_process_event(event);
}

/// Backend and core frame start. Offscreen callers set `igGetIO_Nil().DisplaySize` and `DeltaTime` first.
pub fn newFrame(window: bool) void {
    gk_imgui_gpu_new_frame();
    if (window) gk_imgui_sdl3_new_frame();
    c.igNewFrame();
}

/// Ends the frame and records its draw lists into one render pass on `target`, clearing it first.
pub fn render(cmd: *sdl.SDL_GPUCommandBuffer, target: *sdl.SDL_GPUTexture, clear: c.ImVec4_c) !void {
    c.igRender();
    const data = c.igGetDrawData();
    gk_imgui_gpu_prepare(data, cmd);
    const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
        .texture = target,
        .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
        .store_op = sdl.SDL_GPU_STOREOP_STORE,
        .clear_color = .{ .r = clear.x, .g = clear.y, .b = clear.z, .a = clear.w },
    }, 1, null) orelse return error.GpuPass;
    gk_imgui_gpu_render(data, cmd, pass);
    sdl.SDL_EndGPURenderPass(pass);
}

pub fn textureRef(texture: *sdl.SDL_GPUTexture) c.ImTextureRef_c {
    return .{ ._TexData = null, ._TexID = @intFromPtr(texture) };
}

/// Formatted text through a fixed buffer; long lines are cut.
pub fn text(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    c.igTextUnformatted(s.ptr, s.ptr + s.len);
}

pub fn textColored(color: c.ImVec4_c, comptime fmt: []const u8, args: anytype) void {
    c.igPushStyleColor_Vec4(c.ImGuiCol_Text, color);
    defer c.igPopStyleColor(1);
    text(fmt, args);
}

/// Edits a NUL-terminated buffer in place; true when it changed.
pub fn inputText(label: [:0]const u8, buf: []u8, flags: c.ImGuiInputTextFlags) bool {
    return c.igInputText(label.ptr, buf.ptr, buf.len, flags, null, null);
}

pub fn button(label: [:0]const u8) bool {
    return c.igButton(label.ptr, zero);
}

/// The NUL-terminated text in `buf`.
pub fn cstr(buf: []const u8) []const u8 {
    return std.mem.sliceTo(buf, 0);
}

pub fn setCstr(buf: []u8, value: []const u8) void {
    const n = @min(value.len, buf.len - 1);
    @memcpy(buf[0..n], value[0..n]);
    buf[n] = 0;
}
