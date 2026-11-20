"""Record a source hash in MSL and in a SPIR-V 1.0 debug instruction."""

from hashlib import sha256
from pathlib import Path
from struct import pack, unpack_from
import sys

source = Path(sys.argv[1])
artifact = sys.argv[2]
marker = b"GabKit source SHA-256: " + sha256(source.read_bytes()).hexdigest().encode()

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
