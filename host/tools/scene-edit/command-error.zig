//! Editor command failures with stable reply codes.
const std = @import("std");

pub const CommandError = error{
    AmbiguousAssetPath,
    AmbiguousObject,
    AssetBakeFailed,
    AssetNotFound,
    AssetNotLoaded,
    ChangedOnDisk,
    ClipNotPlaying,
    ExpectationFailed,
    ExpectedAssetPath,
    FileNotFound,
    InvalidArg,
    InvalidCamera,
    InvalidCharacter,
    InvalidMode,
    InvalidName,
    InvalidNumber,
    InvalidObject,
    InvalidRoot,
    InvalidTransform,
    NoAnimation,
    NoMesh,
    NoSelection,
    NoSuchClip,
    NoSuchFile,
    NoSuchHandle,
    NoSuchObject,
    NoSuchRoot,
    NoSceneFile,
    NotDir,
    NotInSceneFile,
    NothingToRedo,
    NothingToUndo,
    ObjectCountMismatch,
    Offscreen,
    Overflow,
    ParentCycle,
    ParseZon,
    RecordingRateMismatch,
    RecordingVersionMismatch,
    ReadOnlyObject,
    ReplyTooLarge,
    RotationDisplayMismatch,
    SceneBakeRejected,
    SelectionMismatch,
    TooManyObjects,
    TransformMismatch,
    UnknownCommand,
    UnsupportedMode,
};

pub const Failure = struct { code: []const u8, message: []const u8, hint: []const u8 };

pub fn failure(err: anyerror) Failure {
    const command_errors = @typeInfo(CommandError).error_set.error_names.?;
    inline for (command_errors) |name| {
        const command_error = @field(CommandError, name);
        if (err == command_error) return classify(command_error, @errorName(err));
    }
    return .{ .code = "io_failure", .message = @errorName(err), .hint = "Check paths, permissions, GPU availability, and stderr." };
}

fn classify(err: CommandError, message: []const u8) Failure {
    const fields: struct { []const u8, []const u8 } = switch (err) {
        error.NoSuchObject, error.AssetNotFound, error.NoSuchClip, error.NoSuchRoot, error.NoSuchFile, error.FileNotFound, error.UnknownCommand, error.NoMesh, error.AssetNotLoaded, error.NotDir => .{ "not_found", "List assets, scene, or commands and use an existing reference." },
        error.AmbiguousObject, error.AmbiguousAssetPath => .{ "ambiguous", "Use an object #id or a canonical asset path." },
        error.NoSelection => .{ "nothing_selected", "Pass a ref or select an object first." },
        error.ParentCycle => .{ "cycle", "Choose a parent outside the object's subtree." },
        error.AssetBakeFailed => .{ "bake_failed", "Query diagnostics and check the source and its import settings." },
        error.UnsupportedMode => .{ "unsupported_mode", "Change the editor mode with set_mode or use this action in the window." },
        error.NothingToUndo, error.NothingToRedo => .{ "empty_history", "Run history to inspect the undo and redo stack." },
        error.NoAnimation => .{ "no_animation", "Select or preview an asset with animation clips." },
        error.Offscreen, error.NoSuchHandle => .{ "not_visible", "Frame the object and ensure the requested handle is visible." },
        error.ExpectationFailed, error.SelectionMismatch, error.TransformMismatch, error.ObjectCountMismatch, error.RotationDisplayMismatch, error.ClipNotPlaying => .{ "expect_failed", "Inspect the state at the failed script step." },
        error.InvalidArg, error.ParseZon, error.InvalidMode, error.InvalidName, error.InvalidObject, error.InvalidTransform, error.InvalidCamera, error.InvalidNumber, error.ExpectedAssetPath, error.InvalidRoot, error.TooManyObjects, error.Overflow, error.InvalidCharacter => .{ "invalid_arg", "Use help for the command's argument types and example." },
        error.RecordingVersionMismatch => .{ "recording_version_mismatch", "Use a scene editor that supports the recording's command set version." },
        error.ReplyTooLarge => .{ "reply_too_large", "Page with limit/offset or export history to a file." },
        error.RecordingRateMismatch => .{ "recording_rate_mismatch", "Set --gk-fixed-step to the rate in the recording's first step." },
        error.ReadOnlyObject => .{ "read_only", "An instance or a variant's base brings this object in: edit it in its own scene file (prefab mode is 0.4.0)." },
        error.NotInSceneFile => .{ "not_in_scene_file", "A scene file edits transforms and component fields; adding, renaming, moving and deleting objects is not built yet." },
        error.NoSceneFile => .{ "no_scene_file", "Open a *.scene.zon with open_scene first." },
        error.SceneBakeRejected => .{ "bake_rejected", "The scene bake rejected the file, which keeps its old text; query document for the diagnostics." },
        error.ChangedOnDisk => .{ "changed_on_disk", "Another program changed the scene file; run reload to read it again." },
    };
    return .{ .code = fields[0], .message = message, .hint = fields[1] };
}

test "editor command errors always have a specific reply code" {
    inline for (@typeInfo(CommandError).error_set.error_names.?) |name| {
        try std.testing.expect(!std.mem.eql(u8, failure(@field(CommandError, name)).code, "io_failure"));
    }
    for ([_]CommandError{ error.NoMesh, error.AssetNotLoaded, error.NotDir }) |err| {
        try std.testing.expectEqualStrings("not_found", failure(err).code);
    }
    for ([_]CommandError{ error.TooManyObjects, error.Overflow, error.InvalidCharacter }) |err| {
        try std.testing.expectEqualStrings("invalid_arg", failure(err).code);
    }
}
