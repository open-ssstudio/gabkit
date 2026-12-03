# Pipeline cache file v1

Implemented by `host/src/gpu/pipeline_cache.zig`. The Vulkan pipeline cache a GabKit app keeps between launches
(`pipeline-cache.bin`, [../host.md](../host.md#pipeline-cache)). GabKit's own envelope around the opaque bytes the driver
returned from `vkGetPipelineCacheData`; the driver's format is private to the driver and is never parsed here beyond its
fixed 32-byte header (checked by the SDL Vulkan patch).

All integers are little-endian. A file is `32 + payload length` bytes, and the payload is at most 32 MiB (inclusive).

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `GKPC` |
| 4 | 4 | `version`, 1 |
| 8 | 4 | `payload_len`, the driver blob's size in bytes (32 ..= 33554432) |
| 12 | 4 | `driver_version`, `VkPhysicalDeviceProperties.driverVersion` of the device that produced the payload |
| 16 | 8 | `digest`, XXH64 (`std.hash.XxHash64`, seed 0) of the payload: a torn-write check, not a security one |
| 24 | 8 | `build`, FNV-1a 64 (`gk_hash.fnv64`) of the build string: the executable's GNU build id (`host.crash.buildId()`, hex) and `Config.app_version` joined as `<build id>/<app version>`, or the app version alone when the executable has no build id |
| 32 | `payload_len` | the driver's cache data, exactly as `vkGetPipelineCacheData` returned it |

Why an envelope: Vulkan requires `initialDataSize` to be the size the driver returned, so a file cut short, padded or
partly rewritten must never reach `vkCreatePipelineCache`. The driver's own 32-byte header (length, version, vendor id,
device id, `pipelineCacheUUID`) says nothing about the rest of the blob.

Loading refuses, with one log line and no failure, a file that is: shorter than 32 bytes or with a payload under 32
(`TooSmall`); the wrong magic or version (`BadMagic`, `BadVersion`); a payload over the cap (`TooLarge`); not exactly
`32 + payload_len` bytes, which covers truncation and trailing bytes (`BadLength`); or whose digest does not match
(`BadDigest`). A file from another build (`OtherBuild`) is refused and **deleted**, so a cache neither outlives an update nor
grows across updates; a rebuild changes the GNU build id, so even an app that keeps the default `app_version` drops its cache on every new build; only an executable with neither a build id nor an `app_version` keeps it for good. The
payload then goes to the SDL Vulkan patch with `driver_version`, which seeds the driver only if the payload's own header
matches the selected GPU (vendor id, device id, `pipelineCacheUUID`) and `driver_version` equals the device's; otherwise the
cache starts empty and the next save replaces the file.

Saving writes the whole file with `gk_io.files.writeAtomic` (random temporary name, fsync, rename, directory sync), so a
reader or a crash sees the old file or the new one whole. A payload over the cap is not written.

A layout change bumps `version` and this document; a reader of another version ignores the file.
