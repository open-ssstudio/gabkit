# Device settings (`gk_save.Settings`)

A typed, versioned file for what belongs to the device and not to a run: volumes, vsync, haptics, language, a tutorial hint
that was seen. It replaces the hand-written settings files games had (a JSON file with its own tolerant parser in one, a
second slot of the run save in another). The on-disk format is the save envelope with one module, documented in
[formats/save.md](formats/save.md) "Device settings".

```zig
const gk = @import("gabkit");

const Prefs = gk.save.Settings(gk.save.Module(struct {
    master: f32 = 1,
    music: f32 = 0.7,
    vsync: bool = true,
    haptics: bool = true,
    language: Language = .en,           // an enum, not a string: settings are plain data

    pub fn sanitize(s: *@This()) void { // optional: runs after every load
        s.master = std.math.clamp(s.master, 0, 1);
    }
}, .{ .id = "settings", .version = 1 }));

// SDL host: the saves root, or the per-user data directory
const loaded = try engine.settings.load(Prefs, ctx);   // loaded.value, loaded.outcome (.fresh .loaded .unsupported .unreadable)
try engine.settings.save(Prefs, ctx, value);            // when the player changes one, not every frame

// No engine: any gk_io.Runtime
const loaded = try Prefs.load(rt);
try Prefs.save(rt, value);
```

- Every field needs a default, and the type holds no slices or pointers (checked at compile time). Bump `.version` and add a
  migration step when a field is renamed or changes meaning; adding a field needs neither.
- `load` always gives a usable value. `outcome` says what happened, so the game can tell the player when `unreadable` threw
  their settings away. Only a failing file system is an error. `engine.settings` reads and writes nothing in a driven run
  (`Context.driven`: script, recording, given seed), and in a headless run without a saves root, so a script
  gives the same result on every machine. `save` also does nothing while the history replays an event or the World is in the past.
  A file whose module version this build cannot read is set aside by the next `save` as `.newer-<n>` (`.older-<n>` when it is older than `min_version`; a `.bak` that holds such a version becomes `.bak.newer-<n>`, `Store.setAside`). Nothing deletes these files: they are kept so a person can recover them by hand.
  The first language launch is C5's job, not this module's: use `.fresh` to pick it.
- A setting that changes the simulation does not belong here. These are applied to the host (audio, swapchain) or to
  presentation, so replays are unaffected.

## Prior art taken

- Unity `PlayerPrefs`: a flat key-value store per platform (registry on Windows, a plist on macOS, shared preferences on Android),
  written on save or quit. Not taken: untyped keys, one global namespace and no versioning are what the game files replaced.
- Godot `ConfigFile`: a text file of sections and keys, in memory until `save()`, with an encrypted variant. Taken: text on disk and
  an explicit save call. Not taken: values without types.
- SDL has no preferences API, only `SDL_GetPrefPath(org, app)`: a per-user, per-app directory that SDL creates and that ends in a
  separator. Taken: the file lives under it, where the saves already are.
- resss04's `preferences.zig` and snkrx's `save_host.zig` were read: both ended up with a versioned file, tolerant of unknown
  fields, clamped on load and written atomically. That is what this does once.
