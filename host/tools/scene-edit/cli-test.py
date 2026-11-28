"""Fixture transcript for the installed gk-scene CLI."""
import json
import os
from pathlib import Path
import subprocess
import sys

cli, root, output, gui_flow = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
env = os.environ.copy()
for var in ("DISPLAY", "WAYLAND_DISPLAY"):
    env.pop(var, None)
env["XDG_DATA_HOME"] = str(output / "prefs")
base = [
    str(cli.resolve()), "--cache", str(output / "cache"),
    "--gk-headless", "--gk-fixed-step", "60",
]


def run(*args, code=0, rooted=False):
    command = base + (["--root", str(root)] if rooted else []) + list(map(str, args))
    proc = subprocess.run(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.returncode == code, (command, proc.returncode, proc.stderr.decode())
    return [json.loads(line) for line in proc.stdout.splitlines()]


def execute(*commands, code=0):
    return run("exec", *(arg for command in commands for arg in ("--cmd", command)), rooted=True, code=code)


def error(command, expected, code=2):
    reply = execute(command, code=code)[-1]
    assert reply["ok"] is False and reply["error"]["code"] == expected, reply
    assert reply["error"]["message"] and reply["error"]["hint"], reply


registry = run("help")[0]["result"]
assert len(registry) >= 40 and all(item["description"] for item in registry.values())
spec = run("help", "set_transform")[0]["result"]["set_transform"]
assert spec == registry["set_transform"]
assert spec["description"]
assert json.loads(spec["example"])["rotation"] == [0, 30, 0]
assert {arg["name"]: arg["type"] for arg in spec["args"]}["rotation"] == "vec3"
for arg in spec["args"]:
    assert set(arg) == {"name", "type", "required", "default", "doc"}

assets = run("assets", root, "--filter", "characters")[0]["result"]
assert "tube.gltf" in json.dumps(assets) and "triangle.glb" not in json.dumps(assets)
asset = run("inspect", root / "characters/tube.gltf")[0]["result"]
assert "wave" in json.dumps(asset["clips"]) and asset["mesh"]["triangles"] > 0, asset
assert run("bake", root)[0]["result"]["baked"] == 2
run("turntable", root / "characters/tube.gltf", "--views", 2, "--clip", "wave",
    "--times", "0,0.25", "--shot", output / "contact.png")

error('select_path {"ref":"missing"}', "not_found")
error('set_transform {"scale":[1,2]}', "invalid_arg")
error("delete", "nothing_selected")
error("unknown_command", "not_found")
assert execute('set_mode {"mode":"2d"}', 'orbit {"dx":1,"dy":1}', code=2)[-1]["error"]["code"] == "unsupported_mode"

place = 'place_asset {"path":"props/triangle.glb"}'
assert execute(place, 'reparent {"parent":"#1"}', code=2)[-1]["error"]["code"] == "cycle"
assert execute(place, place, 'rename {"name":"triangle"}', 'object {"ref":"triangle"}',
               code=2)[-1]["error"]["code"] == "ambiguous"

bad = output / "broken"
bad.mkdir(exist_ok=True)
(bad / "broken.glb").write_bytes(b"broken")
assert execute(f'asset {json.dumps({"path": str(bad / "broken.glb")})}', code=3)[-1]["error"]["code"] == "bake_failed"

def script_call(name, args):
    return f'.{{ .call = .{{ .name = {json.dumps(name)}, .args = {json.dumps(args)} }} }}'


failure_flow = output / "failure.zon"
for name, args, code, expected in (
    ("object", '{"ref":"#999"}', 2, "not_found"),
    ("asset", json.dumps({"path": str(bad / "broken.glb")}), 3, "bake_failed"),
):
    failure_flow.write_text(f'.{{ .steps = .{{ {script_call(name, args)}, }} }}')
    assert run("run", failure_flow, code=code)[-1]["error"]["code"] == expected

page = execute(place, place, 'set_transform {"ref":"#1","scale":[-1,2,3]}', 'scene {"limit":1}')[-1]["result"]
assert page["total"] == 2 and page["next_offset"] == 1 and len(page["objects"]) == 1
assert page["objects"][0]["world_transform"]["scale"] == [-1, 2, 3]
assert page["objects"][0]["world_trs_exact"] is True

for filename in ("a.png", "b.png"):
    run("preview", root / "characters/tube.gltf", "--clip", "wave", "--t", "0.25",
        "--camera", "iso", "--size", "384,256", "--shot", output / filename)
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
    return script_call("shot", json.dumps({"path": str(path), "size": [384, 256]}))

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
steps_end = replay_source.rindex("    },")
animation_record.write_text(replay_source[:steps_end] + "        " + capture(paused_replay) + ",\n" + replay_source[steps_end:])
run("run", animation_record)
assert paused.read_bytes() == paused_replay.read_bytes(), "recording changed the paused animation pose"

history = execute(place, place, "undo", place, 'reparent {"parent":"#1"}', "scene",
                  "history --script")
history_path = output / "history.zon"
history_path.write_text(history[-1]["result"]["script"])
assert run("run", history_path)[-1] == history[-2], "active undo history changed scene JSON"

exported = output / "exported-history.zon"
execute(place, f'history {json.dumps({"script": True, "path": str(exported)})}')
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
assert run("exec", "--cmd", "open_root 0", code=2)[-1]["error"]["code"] == "not_found"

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
