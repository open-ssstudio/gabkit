"""Remap Effekseer's Vulkan GLSL to SDL GPU's resource layout, and emit the Zig shader table.

  efk-shaders.py remap <Effekseer checkout>   write host/shaders/effekseer/*, LICENSE and src/efk/shaders.zig
  efk-shaders.py metal <remapped.glsl> <out>  variant whose storage buffers follow the uniforms (MSL only)

Effekseer's bindings: uniforms set 0, samplers set 1, storage set 2. SDL (SDL_gpu.h):
  vertex   set 0 samplers, storage textures, storage buffers; set 1 uniforms
  fragment set 2 samplers; set 3 uniforms
  compute  set 0 samplers, ro storage; set 1 rw storage; set 2 uniforms
Binding indices of uniforms and samplers are kept, so the counts are max binding + 1 (callers bind dummies in gaps).
"""

import re
import subprocess
import sys
from pathlib import Path

HOST = Path(__file__).resolve().parent.parent
OUT = HOST / "shaders" / "effekseer"
TABLE = HOST / "src" / "efk" / "shaders.zig"
SRC = "Dev/Cpp/EffekseerRendererVulkan/EffekseerRendererVulkan/Shader"
STAGES = {"vert": "vertex", "frag": "fragment", "comp": "compute"}
# Block names of Effekseer's own layout; the remapper checks them so an upstream change fails loudly.
LAYOUT = re.compile(r"^layout\(set = (\d+), binding = (\d+)((?:, std\d+)?)\) ((?:readonly )?buffer|uniform sampler\w+|uniform) ", re.M)
LOCAL = re.compile(r"local_size_x = (\d+), local_size_y = (\d+), local_size_z = (\d+)")


def resources(text):
    """[(kind, set, binding, readonly)] in declaration order; kind is ubo, sampler or ssbo."""
    found = []
    for m in LAYOUT.finditer(text):
        word = m.group(4)
        kind = "ssbo" if word.endswith("buffer") else "sampler" if word.startswith("uniform sampler") else "ubo"
        found.append((kind, int(m.group(1)), int(m.group(2)), word.startswith("readonly")))
    return found


def sdl_layout(stage, found):
    """New (set, binding) per resource, in order, plus the counts SDL needs."""
    ubos = [r for r in found if r[0] == "ubo"]
    samplers = [r for r in found if r[0] == "sampler"]
    ssbos = sorted((r for r in found if r[0] == "ssbo"), key=lambda r: r[2])
    assert len({(r[0], r[2]) for r in found}) == len(found), "duplicate binding"
    u = max((r[2] for r in ubos), default=-1) + 1
    s = max((r[2] for r in samplers), default=-1) + 1
    ro = [r for r in ssbos if r[3]]
    rw = [r for r in ssbos if not r[3]]
    new = {}
    for r in found:
        kind, _, binding, readonly = r
        if kind == "ubo":
            new[r] = ({"vertex": 1, "fragment": 3, "compute": 2}[stage], binding)
        elif kind == "sampler":
            new[r] = ({"vertex": 0, "fragment": 2, "compute": 0}[stage], binding)
        elif stage == "vertex":
            new[r] = (0, s + ssbos.index(r))
        elif stage == "compute":
            new[r] = (0, s + ro.index(r)) if readonly else (1, rw.index(r))
        else:
            raise AssertionError("fragment storage buffers are not supported")
    return new, dict(samplers=s, ubos=u, ro=len(ro), rw=len(rw), ssbos=len(ssbos))


def rewrite(text, new):
    """Apply new[(kind, set, binding, readonly)] to each layout qualifier, in declaration order."""
    found = iter(resources(text))

    def sub(m):
        set_, binding = new[next(found)]
        return f"layout(set = {set_}, binding = {binding}{m.group(3)}) {m.group(4)} "

    return LAYOUT.sub(sub, text)


def metal(text):
    """Same module for MSL: storage buffers move behind the uniform buffers, as SDL Metal expects."""
    found = resources(text)
    ssbos = [r for r in found if r[0] == "ssbo"]
    if not ssbos:
        return text
    u = max(r[2] for r in found if r[0] == "ubo") + 1
    new = {r: (r[1], r[2]) for r in found}
    # Metal order: read-only first, then read-write; each by SDL binding. Set 7 keeps them clear of every other binding.
    for i, r in enumerate(sorted(ssbos, key=lambda r: (not r[3], r[2]))):
        new[r] = (7, u + i)
    return rewrite(text, new)


def zstr(s):
    return '"' + s + '"'


def remap(root):
    src = root / SRC
    rev = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
    OUT.mkdir(parents=True, exist_ok=True)
    for old in OUT.iterdir():
        old.unlink()
    (OUT / "LICENSE").write_bytes((root / "LICENSE").read_bytes())
    entries = []
    for path in sorted(src.glob("*.fx.*")):
        base, _, ext = path.name.partition(".fx.")
        stage = STAGES[ext]
        text = path.read_text()
        assert text.startswith("#version 430\n")
        found = resources(text)
        new, c = sdl_layout(stage, found)
        out = rewrite(text, new)
        if base in ("model_distortion_vs", "model_lit_vs", "model_unlit_vs", "ad_model_distortion_vs", "ad_model_lit_vs", "ad_model_unlit_vs"):
            # SDL's Vulkan backend binds uniform blocks with a 4096 byte range; the advanced block needs 160 + 208 bytes per
            # instance, so 18 instances (Effekseer uses 40). Keep in step with kModelInstances in src/efk/renderer.cpp.
            assert "[40]" in out
            out = out.replace("[40]", "[18]")
        out = out.replace("\n", f"\n// Effekseer {SRC}/{path.name} @ {rev}\n// Descriptor sets remapped for SDL GPU by host/scripts/efk-shaders.py\n", 1)
        (OUT / f"{base}.{ext}").write_text(out)
        threads = [int(x) for x in LOCAL.search(text).groups()] if stage == "compute" else [0, 0, 0]
        entries.append((base, ext, stage, c, threads))
    assert len(entries) == 23, len(entries)
    write_table(entries)


def write_table(entries):
    rows, pairs = [], []
    for base, ext, stage, c, threads in entries:
        file = f"{base}.{ext}"
        if stage == "compute":
            counts = f".num_samplers = {c['samplers']}, .num_storage_buffers = {c['ro']}, .num_readwrite_storage_buffers = {c['rw']}, .num_uniform_buffers = {c['ubos']}, .threadcount = .{{ {threads[0]}, {threads[1]}, {threads[2]} }}"
        else:
            counts = f".num_samplers = {c['samplers']}, .num_storage_buffers = {c['ssbos']}, .num_uniform_buffers = {c['ubos']}"
        rows.append(
            f'    .{{ .name = {zstr(base)}, .stage = .{stage}, .spirv = @embedFile("../../shaders/effekseer/{file}.spv"), '
            f'.msl = @embedFile("../../shaders/effekseer/{file}.msl"), {counts} }},'
        )
        pairs.append(f'    .{{ "effekseer/{file}", "effekseer/{file}" }},')
    TABLE.parent.mkdir(parents=True, exist_ok=True)
    TABLE.write_text(
        HEADER.replace("@ROWS@", "\n".join(rows)).replace("@PAIRS@", "\n".join(pairs)).replace("@COUNT@", str(len(entries)))
    )


HEADER = '''//! Effekseer's shaders in SDL GPU's resource layout. Generated by host/scripts/efk-shaders.py; do not edit.
//! Sources, remap rules and regeneration: docs/host.md, "Effekseer shaders".
//! Uniform and sampler binding indices are Effekseer's: bind a dummy texture in every sampler gap and push
//! uniforms to the same slot numbers (pixel uniforms usually start at slot 1).
const sdl = @import("../../root.zig").sdl;

pub const Stage = enum { vertex, fragment, compute };

pub const Shader = struct {
    name: [:0]const u8,
    stage: Stage,
    spirv: []const u8,
    msl: []const u8,
    /// Max sampler binding + 1.
    num_samplers: u32,
    num_storage_textures: u32 = 0,
    /// Graphics: storage buffers. Compute: read-only storage buffers.
    num_storage_buffers: u32 = 0,
    num_readwrite_storage_textures: u32 = 0,
    num_readwrite_storage_buffers: u32 = 0,
    /// Max uniform binding + 1.
    num_uniform_buffers: u32,
    threadcount: [3]u32 = .{ 0, 0, 0 },

    pub fn entry(_: Shader, metal: bool) [*:0]const u8 {
        return if (metal) "main0" else "main";
    }

    pub fn code(s: Shader, metal: bool) []const u8 {
        return if (metal) s.msl else s.spirv;
    }

    pub fn graphicsInfo(s: Shader, metal: bool) sdl.SDL_GPUShaderCreateInfo {
        const bytes = s.code(metal);
        return .{
            .code_size = bytes.len,
            .code = bytes.ptr,
            .entrypoint = s.entry(metal),
            .format = if (metal) sdl.SDL_GPU_SHADERFORMAT_MSL else sdl.SDL_GPU_SHADERFORMAT_SPIRV,
            .stage = if (s.stage == .vertex) sdl.SDL_GPU_SHADERSTAGE_VERTEX else sdl.SDL_GPU_SHADERSTAGE_FRAGMENT,
            .num_samplers = s.num_samplers,
            .num_storage_textures = s.num_storage_textures,
            .num_storage_buffers = s.num_storage_buffers,
            .num_uniform_buffers = s.num_uniform_buffers,
        };
    }

    pub fn computeInfo(s: Shader, metal: bool) sdl.SDL_GPUComputePipelineCreateInfo {
        const bytes = s.code(metal);
        return .{
            .code_size = bytes.len,
            .code = bytes.ptr,
            .entrypoint = s.entry(metal),
            .format = if (metal) sdl.SDL_GPU_SHADERFORMAT_MSL else sdl.SDL_GPU_SHADERFORMAT_SPIRV,
            .num_samplers = s.num_samplers,
            .num_readonly_storage_textures = s.num_storage_textures,
            .num_readonly_storage_buffers = s.num_storage_buffers,
            .num_readwrite_storage_textures = s.num_readwrite_storage_textures,
            .num_readwrite_storage_buffers = s.num_readwrite_storage_buffers,
            .num_uniform_buffers = s.num_uniform_buffers,
            .threadcount_x = s.threadcount[0],
            .threadcount_y = s.threadcount[1],
            .threadcount_z = s.threadcount[2],
        };
    }
};

pub const all = [_]Shader{
@ROWS@
};

/// Artifact names under host/shaders for the SHA-256 check in root.zig.
pub const artifact_pairs = .{
@PAIRS@
};

pub fn find(name: []const u8) ?*const Shader {
    for (&all) |*s| if (@import("std").mem.eql(u8, s.name, name)) return s;
    return null;
}
'''

if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "remap":
        remap(Path(sys.argv[2]))
    elif mode == "metal":
        src, dst = Path(sys.argv[2]), Path(sys.argv[3])
        dst.write_text(metal(src.read_text()))
    else:
        sys.exit(__doc__)
