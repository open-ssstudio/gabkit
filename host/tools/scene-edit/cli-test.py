"""Fixture transcript for the installed gk-scene CLI."""
import json
import os
from pathlib import Path
import subprocess
import sys

cli, root, output, gui_flow = (Path(arg).resolve() for arg in sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
env = os.environ.copy()
for var in ("DISPLAY", "WAYLAND_DISPLAY"):
    env.pop(var, None)
env["XDG_DATA_HOME"] = str(output / "prefs")
base = [
    str(cli.resolve()), "--cache", str(output / "cache"),
    "--gk-headless", "--gk-fixed-step", "60", "--gk-out", str(output),
]


def run(*args, code=0, rooted=False, gpu=True):
    command = base + (["--root", str(root)] if rooted else []) + list(map(str, args))
    proc = subprocess.run(command, env=env if gpu else {**env, "VK_DRIVER_FILES": str(output / "no-driver.json")},
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.returncode == code, (command, proc.returncode, proc.stderr.decode())
    return [json.loads(line) for line in proc.stdout.splitlines()]


def execute(*commands, code=0):
    return run("exec", *(arg for command in commands for arg in ("--cmd", command)), rooted=True, code=code)


def error(command, expected, code=2):
    reply = execute(command, code=code)[-1]
    assert reply["ok"] is False and reply["code"] == expected, reply
    assert isinstance(reply["error"], str) and reply["error"] and reply["hint"], reply


registry = run("help")[0]["result"]
assert len(registry) >= 40 and all(item["description"] for item in registry.values())
spec = run("help", "set_transform")[0]["result"]["set_transform"]
assert spec == registry["set_transform"]
assert spec["description"]
assert json.loads(spec["example"])["rotation"] == [0, 30, 0]
assert {arg["name"]: arg["type"] for arg in spec["args"]}["rotation"] == "vec3"
for arg in spec["args"]:
    assert set(arg) == {"name", "type", "required", "default", "doc"}
shot_args = {arg["name"]: arg for arg in registry["shot"]["args"]}
assert shot_args["path"]["required"] and shot_args["path"]["default"] is None
assert not shot_args["size"]["required"] and json.loads(shot_args["size"]["default"]) == [800, 600]
assert json.loads(shot_args["camera"]["default"]) is None

assert run("help", "TYPO", code=2)[0]["code"] == "not_found"

assets = run("assets", root, "--filter", "characters", gpu=False)[0]["result"]
assert "tube.gltf" in json.dumps(assets) and "triangle.glb" not in json.dumps(assets)
asset = run("inspect", root / "characters/tube.gltf", gpu=False)[0]["result"]
assert "wave" in json.dumps(asset["clips"]) and asset["mesh"]["triangles"] > 0, asset
assert run("bake", root, gpu=False)[0]["result"]["baked"] == 2
assert run("--gk-listen=bad", "assets", root, code=2, gpu=False)[0]["code"] == "invalid_arg"
run("turntable", root / "characters/tube.gltf", "--views", 2, "--clip", "wave",
    "--times", "0,0.25", "--shot", "contact.png")

error('select_path {"ref":"missing"}', "not_found")
error('set_transform {"scale":[1,2]}', "invalid_arg")
error("delete", "nothing_selected")
error("unknown_command", "not_found")
for path in (str(output / "absolute.png"), "../escape.png", "nested/../escape.png", "nested/", ".", "nested/."):
    error(f'shot {json.dumps({"path": path})}', "invalid_arg")
    error(f'turntable {json.dumps({"ref": "characters/tube.gltf", "path": path})}', "invalid_arg")
    error(f'history {json.dumps({"script": True, "path": path})}', "invalid_arg")
assert not (output / "absolute.png").exists()
if os.name != "nt":
    link = output / "escape-link"
    link.unlink(missing_ok=True)
    link.symlink_to(output.parent.resolve(), target_is_directory=True)
    error('history {"script":true,"path":"escape-link/escaped.zon"}', "invalid_arg")
    final_link = output / "linked-history.zon"
    final_link.unlink(missing_ok=True)
    final_link.symlink_to(output.parent / "escaped.zon")
    error('history {"script":true,"path":"linked-history.zon"}', "invalid_arg")
assert execute('set_mode {"mode":"2d"}', 'orbit {"dx":1,"dy":1}', code=2)[-1]["code"] == "unsupported_mode"

place = 'place_asset {"path":"props/triangle.glb"}'
reserved = execute('reserve_ids {"next_id":4097}', 'reserve_ids {"next_id":8193}', place, "scene", "history --script")
assert reserved[-2]["result"]["objects"][0]["id"] == 8193
reserved_replay = output / "reserved-history.zon"
reserved_replay.write_text(reserved[-1]["result"]["script"])
assert run("run", reserved_replay)[-1] == reserved[-2]
assert execute('reserve_ids {"next_id":4098}', code=2)[-1]["code"] == "invalid_arg"
assert execute(place, 'set_transform {"rotation":[0,90,0],"quaternion":[0,0,0,1]}', code=2)[-1]["code"] == "invalid_arg"
assert execute(place, 'set_transform {"rotation":[0,0,0],"quaternion":[0,0,0,-1]}')[-1]["ok"] is True
assert execute(place, 'reparent {"parent":"#1"}', code=2)[-1]["code"] == "cycle"
assert execute(place, place, 'rename {"name":"triangle"}', 'object {"ref":"triangle"}',
               code=2)[-1]["code"] == "ambiguous"

bad = output / "broken"
bad.mkdir(exist_ok=True)
(bad / "broken.glb").write_bytes(b"broken")
assert execute(f'asset {json.dumps({"path": str(bad / "broken.glb")})}', code=3)[-1]["code"] == "bake_failed"

def script_call(name, args):
    return f'.{{ .call = .{{ .name = {json.dumps(name)}, .args = {json.dumps(args)} }} }}'


reload_flow = output / "scrub-reload.zon"
reload_record = output / "scrub-reload-record.zon"
reload_flow.write_text('.{ .steps = .{ ' + ", ".join([
    script_call("place_asset", '{"path":"props/triangle.glb"}'),
    script_call("preview_asset", "characters/tube.gltf"),
    script_call("play_clip", "wave"),
    ".{ .wait_frames = 8 }",
    script_call("expect_playing", "wave"),
    script_call("scrub_reload", ""),
]) + ' } }')
scrubbed = run("--record", reload_record, "run", reload_flow, rooted=True)[-1]
reload_source = reload_record.read_text()
assert reload_source.index(".wait_frames = 8") < reload_source.index('.name = "set_transform"') < reload_source.index('.name = "reload"')
assert reload_source.count('.name = "set_transform"') == 1
assert run("run", reload_record)[-1] == scrubbed
assert scrubbed["result"]["objects"][0]["transform"]["rotation"] != [0, 0, 0, 1]

if os.name != "nt":
    real_output = output / "real-output"
    real_output.mkdir(exist_ok=True)
    linked_output = output / "linked-output"
    linked_output.unlink(missing_ok=True)
    linked_output.symlink_to(real_output, target_is_directory=True)
    for command, relative in (
        ("shot", "linked-shot.png"),
        ("turntable", "linked-turntable.png"),
        ("history", "linked-nested/linked-history.zon"),
    ):
        dest = real_output / relative
        dest.unlink(missing_ok=True)
        args = {"path": relative}
        if command == "history":
            args["script"] = True
        if command == "turntable":
            args.update(ref="characters/tube.gltf", views=2)
        replies = run("--gk-out", linked_output, "exec", "--cmd", place, "--cmd",
                      f'{command} {json.dumps(args)}', rooted=True)
        assert dest.is_file() and Path(replies[-1]["result"]["path"]) == dest, replies[-1]


failure_flow = output / "failure.zon"
for name, args, code, expected in (
    ("object", '{"ref":"#999"}', 2, "not_found"),
    ("asset", json.dumps({"path": str(bad / "broken.glb")}), 3, "bake_failed"),
):
    failure_flow.write_text(f'.{{ .steps = .{{ {script_call(name, args)}, }} }}')
    assert run("run", failure_flow, code=code)[-1]["code"] == expected

crowded = output / "crowded"
crowded.mkdir(exist_ok=True)
for i in range(384):
    (crowded / (f"{i:03}_" + "asset" * 16 + ".glb")).touch()
failure_flow.write_text('.{ .steps = .{ ' + script_call("assets", json.dumps({"root": str(crowded)})) + ' } }')
assert run("run", failure_flow, code=2)[-1]["code"] == "reply_too_large"

page = execute(place, place, 'set_transform {"ref":"#1","scale":[-1,2,3]}', 'scene {"limit":1}')[-1]["result"]
assert page["total"] == 2 and page["next_offset"] == 1 and len(page["objects"]) == 1
assert page["objects"][0]["transform"] == {
    "translation": [0, 0, 0], "rotation": [0, 0, 0, 1], "scale": [-1, 2, 3],
}
assert page["objects"][0]["world_transform"] == page["objects"][0]["transform"]
assert page["objects"][0]["world_trs_exact"] is True

for filename in ("a.png", "b.png"):
    run("preview", root / "characters/tube.gltf", "--clip", "wave", "--t", "0.25",
        "--camera", "iso", "--size", "384,256", "--shot", filename)
png = b"\x89PNG\r\n\x1a\n"
first = (output / "a.png").read_bytes()
assert first.startswith(png) and len(first) > 2000
assert first == (output / "b.png").read_bytes(), "fixed-step shots differ"
assert (output / "contact.png").read_bytes().startswith(png)

# Capture a paused animation through the normal script executor, then replay its semantic recording.
animation_flow = output / "animation.zon"
animation_record = output / "animation-record.zon"
paused = output / "paused.png"
paused_replay = output / "paused-replay.png"

def capture(path):
    return script_call("shot", json.dumps({"path": path.name, "size": [384, 256]}))

actions = [
    script_call("preview_asset", "characters/tube.gltf"),
    script_call("play_clip", "wave"),
    ".{ .wait_frames = 8 }",
    script_call("pause_clip", ""),
    capture(paused),
]
animation_flow.write_text('.{ .steps = .{ ' + ", ".join(actions) + ' } }')
run("--record", animation_record, "run", animation_flow, rooted=True)
replay_source = animation_record.read_text()
assert ".wait_frames = 8" in replay_source
assert 'recording_info' in replay_source
wrong_version = output / "wrong-version.zon"
wrong_version.write_text(replay_source.replace(r'\"version\":1', r'\"version\":999', 1))
assert run("run", wrong_version, code=2)[-1]["code"] == "recording_version_mismatch"
assert run("--gk-fixed-step", "30", "run", animation_record, code=2)[-1]["code"] == "recording_rate_mismatch"
steps_end = replay_source.rindex("    },")
animation_record.write_text(replay_source[:steps_end] + "        " + capture(paused_replay) + ",\n" + replay_source[steps_end:])
run("run", animation_record)
assert paused.read_bytes() == paused_replay.read_bytes(), "recording changed the paused animation pose"

custom_rate = output / "custom-rate.zon"
run("--gk-fixed-step", "30", "--record", custom_rate, "run", animation_flow, rooted=True)
assert run("--gk-fixed-step", "30", "run", custom_rate)[-1]["ok"] is True
assert run("run", custom_rate, code=2)[-1]["code"] == "recording_rate_mismatch"

history = execute(place, place, "undo", place, 'reparent {"parent":"#1"}', "scene",
                  "history --script")
history_path = output / "history.zon"
history_source = history[-1]["result"]["script"]
assert '.name = "recording_info"' in history_source and "fixed_hz" not in history_source
history_path.write_text(history_source)
assert run("--gk-fixed-step", "30", "run", history_path)[-1] == history[-2], "active undo history changed scene JSON"

exported = output / "exported-history.zon"
execute(place, f'history {json.dumps({"script": True, "path": exported.name})}')
assert run("run", exported)[-1]["result"]["objects"][0]["path"] == "/triangle"

discovered = output / "discovered-root.zon"
discover = run("--record", discovered, "exec",
               "--cmd", f'assets {json.dumps({"root": str(root)})}',
               "--cmd", place, "--cmd", "scene")[-1]
assert run("run", discovered)[-1] == discover, "recording lost a dynamically opened asset root"
shadow = output / "shadow"
(shadow / "props").mkdir(parents=True, exist_ok=True)
(shadow / "props/triangle.glb").write_bytes(b"wrong asset root")
shifted = run("--root", shadow, "run", discovered)[-1]
assert shifted["result"]["objects"][0]["components"]["mesh"]["asset_path"]["root"] == 1
assert run("exec", "--cmd", "open_root 0", rooted=True, code=2)[-1]["code"] == "not_found"

record = output / "session.zon"
original = run("--gk-out", output, "--root", root, "--record", record, "run", gui_flow)[-1]
assert [(obj["id"], obj["parent"]) for obj in original["result"]["objects"]] == [
    (1, None), (2, None), (3, None), (4, 1), (5, None), (6, 5),
], original
assert '.name = "set_transform"' in record.read_text()
assert '.name = "rename"' in record.read_text()
replayed = run("run", record)[-1]
assert replayed == original, "recording replay changed scene JSON"
print("gk-scene fixture transcript: schemas, assets, bake, error codes, turntable, PNG identity, history, GUI recording and replay passed")
