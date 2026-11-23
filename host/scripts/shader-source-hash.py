"""Record a source hash in MSL and in a SPIR-V 1.0 debug instruction.

Usage: shader-source-hash.py [-I DIR]... SOURCE ARTIFACT [INCLUDE...]. The digest covers SOURCE, then every file
it `#include "..."`s, directly or through another include (found next to the including file, then in each -I DIR; each
file once, in discovery order), then each explicit INCLUDE.
"""

from hashlib import sha256
from pathlib import Path
from struct import pack, unpack_from
import re
import sys

args = sys.argv[1:]
search = []
while args and args[0].startswith("-I"):
    flag = args.pop(0)
    search.append(Path(flag[2:] if len(flag) > 2 else args.pop(0)))
source = Path(args[0])
artifact = args[1]


def includes_of(path, seen):
    found = []
    for name in re.findall(rb'^\s*#\s*include\s+"([^"]+)"', path.read_bytes(), re.M):
        for base in [path.parent, *search]:
            candidate = base / name.decode()
            if candidate.is_file():
                break
        else:
            raise FileNotFoundError(f"{path}: cannot find include {name.decode()}")
        key = candidate.resolve()
        if key not in seen:
            seen.add(key)
            found.append(candidate)
            found += includes_of(candidate, seen)
    return found


seen = {source.resolve()}
files = [source] + includes_of(source, seen) + [Path(extra) for extra in args[2:]]
text = b"".join(f.read_bytes() for f in files)
marker = b"GabKit source SHA-256: " + sha256(text).hexdigest().encode()

msl = Path(artifact + ".msl")
msl.write_bytes(b"// " + marker + b"\n" + msl.read_bytes())

spv = Path(artifact + ".spv")
module = spv.read_bytes()
assert module[:4] == b"\x03\x02\x23\x07"
offset = 20
while offset < len(module):
    instruction, = unpack_from("<I", module, offset)
    words, op = instruction >> 16, instruction & 0xffff
    assert words > 0
    # OpSource precedes OpName and annotations in glslang's output.
    offset += words * 4
    if op == 3:
        break
else:
    raise ValueError("missing OpSource")
literal = marker + bytes(4 - len(marker) % 4)
header = pack("<I", ((1 + len(literal) // 4) << 16) | 4)  # OpSourceExtension
spv.write_bytes(module[:offset] + header + literal + module[offset:])
