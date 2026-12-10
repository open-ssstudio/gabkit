//! Direct bindings for the editor's toolbar, panel actions and keyboard shortcuts.
const sdl = @import("gk_host").sdl;
const Name = @import("agent.zig").Name;
const Preset = @import("seeing.zig").Preset;
const Tool = @import("gizmo.zig").Tool;

const Action = union(enum) {
    plain: Name,
    tool: Tool,
    camera: Preset,
    snap_step: usize,

    pub fn command(action: Action) Name {
        return switch (action) {
            .plain => |name| name,
            .tool => .set_tool,
            .camera => .set_camera,
            .snap_step => .set_snap,
        };
    }
};

const Button = struct { path: []const u8, action: Action };
pub const buttons = [_]Button{
    .{ .path = "Toolbar/Move", .action = .{ .tool = .move } },
    .{ .path = "Toolbar/Rotate", .action = .{ .tool = .rotate } },
    .{ .path = "Toolbar/Scale", .action = .{ .tool = .scale } },
    .{ .path = "Toolbar/Space", .action = .{ .plain = .set_space } },
    .{ .path = "Toolbar/Snap", .action = .{ .plain = .set_snap } },
    .{ .path = "Toolbar/MoveStep", .action = .{ .snap_step = 0 } },
    .{ .path = "Toolbar/RotateStep", .action = .{ .snap_step = 1 } },
    .{ .path = "Toolbar/ScaleStep", .action = .{ .snap_step = 2 } },
    .{ .path = "Toolbar/Mode", .action = .{ .plain = .set_mode } },
    .{ .path = "Toolbar/Perspective", .action = .{ .camera = .perspective } },
    .{ .path = "Toolbar/Front", .action = .{ .camera = .front } },
    .{ .path = "Toolbar/Side", .action = .{ .camera = .side } },
    .{ .path = "Toolbar/Top", .action = .{ .camera = .top } },
    .{ .path = "Toolbar/Frame", .action = .{ .plain = .frame } },
    .{ .path = "Toolbar/Undo", .action = .{ .plain = .undo } },
    .{ .path = "Toolbar/Redo", .action = .{ .plain = .redo } },
    .{ .path = "Workspace/Left/Assets/Actions/Place", .action = .{ .plain = .place_asset } },
    .{ .path = "Workspace/Left/Assets/Actions/Reload", .action = .{ .plain = .reload } },
    .{ .path = "Workspace/Left/Assets/Actions/Scene", .action = .{ .plain = .return_to_scene } },
    .{ .path = "Workspace/Left/Hierarchy/Actions/Rename", .action = .{ .plain = .begin_rename } },
    .{ .path = "Workspace/Left/Hierarchy/Actions/Duplicate", .action = .{ .plain = .duplicate } },
    .{ .path = "Workspace/Left/Hierarchy/Actions/Delete", .action = .{ .plain = .delete } },
    .{ .path = "Workspace/Inspector/Playback/Play", .action = .{ .plain = .toggle_clip } },
};

const Shortcut = struct { key: u32, ctrl: bool = false, shift: bool = false, action: Action };
pub const shortcuts = [_]Shortcut{
    .{ .key = sdl.SDLK_Z, .ctrl = true, .action = .{ .plain = .undo } },
    .{ .key = sdl.SDLK_Z, .ctrl = true, .shift = true, .action = .{ .plain = .redo } },
    .{ .key = sdl.SDLK_D, .ctrl = true, .action = .{ .plain = .duplicate } },
    .{ .key = sdl.SDLK_P, .ctrl = true, .action = .{ .plain = .palette } },
    .{ .key = sdl.SDLK_W, .action = .{ .tool = .move } },
    .{ .key = sdl.SDLK_E, .action = .{ .tool = .rotate } },
    .{ .key = sdl.SDLK_R, .action = .{ .tool = .scale } },
    .{ .key = sdl.SDLK_F, .action = .{ .plain = .frame } },
    .{ .key = sdl.SDLK_KP_1, .action = .{ .camera = .front } },
    .{ .key = sdl.SDLK_KP_3, .action = .{ .camera = .side } },
    .{ .key = sdl.SDLK_KP_7, .action = .{ .camera = .top } },
    .{ .key = sdl.SDLK_F2, .action = .{ .plain = .begin_rename } },
    .{ .key = sdl.SDLK_DELETE, .action = .{ .plain = .delete } },
};

pub fn run(w: anytype, action: Action) !void {
    switch (action) {
        .tool => |tool| try w.action(.set_tool, .{ .tool = tool }),
        .camera => |preset| try w.action(.set_camera, .{ .preset = preset }),
        .snap_step => {},
        .plain => |name| switch (name) {
            // Greyed out in a scene file, so their shortcuts do nothing there either.
            .place_asset, .begin_rename, .duplicate, .delete => if (w.doc == null) switch (name) {
                .place_asset => if (w.asset_choice) |i| try w.placeFromGui(i, .zero),
                else => try w.action(name, .{}),
            },
            .set_space => try w.action(name, .{ .local = !w.stage.local }),
            .set_snap => try w.action(name, .{ .enabled = !w.stage.snap.enabled }),
            .set_mode => try w.action(name, .{ .mode = if (w.model.mode == .@"3d") "2d" else "3d" }),
            else => try w.action(name, .{}),
        },
    }
}

/// Check the authored UI as well as the tables. A new control must have a binding and
/// that binding must resolve to an action actually installed in this Agent.
pub fn verify(w: anytype, registry: *const @import("gk_host").agent.Agent) !void {
    const rt = &w.panels.screen.runtime;
    const groups = [_][]const u8{
        "Toolbar",
        "Workspace/Left/Hierarchy/Actions",
        "Workspace/Left/Assets/Actions",
        "Workspace/Inspector/Playback",
    };
    for (groups) |group| {
        const group_id = rt.find(group) orelse return error.MissingBoundControl;
        var at = rt.nodes[rt.slot(group_id).?].first;
        while (at) |index| : (at = rt.nodes[index].next) {
            const id = rt.publicId(index);
            const kind = w.panels.controls.kindOf(id) orelse continue;
            if (kind != .button and kind != .number_field) continue;
            var count: usize = 0;
            for (buttons) |binding| {
                if (rt.find(binding.path) == id) count += 1;
            }
            if (count != 1) return error.MissingControlBinding;
        }
    }
    for (buttons) |binding| {
        if (rt.find(binding.path) == null) return error.MissingBoundControl;
        try expectRegistered(registry, binding.action.command());
    }
    for (shortcuts) |binding| try expectRegistered(registry, binding.action.command());
}

fn expectRegistered(registry: *const @import("gk_host").agent.Agent, name: Name) !void {
    const std = @import("std");
    for (registry.actions[0..registry.action_count]) |action| {
        if (std.mem.eql(u8, action.name, @tagName(name)) and action.spec.description.len != 0) return;
    }
    return error.MissingRegisteredAction;
}
