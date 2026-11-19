using System.Runtime.InteropServices;
using System.Runtime.CompilerServices;
using System.Text;
using GabKit;

// Smoke test of the generated bindings against the real library. Exits non-zero on the first failed check.
static unsafe partial class Program
{
    static int failures;

    static void Check(bool ok, string what)
    {
        if (ok) { Console.WriteLine($"ok   {what}"); return; }
        failures++;
        Console.WriteLine($"FAIL {what}");
    }

    static void Eq<T>(T expected, T actual, string what) where T : notnull =>
        Check(expected.Equals(actual), $"{what}: expected {expected}, got {actual}");

    [StructLayout(LayoutKind.Sequential)]
    struct Probe<T> where T : unmanaged { public byte b; public T t; }

    static int AlignOf<T>() where T : unmanaged => (int)Marshal.OffsetOf<Probe<T>>("t");

    static int Main()
    {
        Eq(0x000100u, GabKitNative.gk_version(), "gk_version packs 0.1.0");

        // Replay contract: pinned xoshiro256** sequence for seed 42.
        gk_rng r;
        Eq(gk_status.ok, GabKitNative.gk_rng_init(42, &r), "rng init");
        Eq(0x15780b2e0c2ec716UL, GabKitNative.gk_rng_next(&r), "rng seed 42, draw 1");
        Eq(0x6104d9866d113a7eUL, GabKitNative.gk_rng_next(&r), "rng seed 42, draw 2");
        Eq(0xae17533239e499a1UL, GabKitNative.gk_rng_next(&r), "rng seed 42, draw 3");
        Eq(gk_status.ok, GabKitNative.gk_rng_init(42, &r), "rng init");
        Eq(8u, GabKitNative.gk_rng_below(&r, 100), "below(100) #1");
        Eq(37u, GabKitNative.gk_rng_below(&r, 100), "below(100) #2");
        Eq(68u, GabKitNative.gk_rng_below(&r, 100), "below(100) #3");
        Eq(0u, GabKitNative.gk_rng_below(&r, 0), "below(0) is 0");
        float f = GabKitNative.gk_rng_float01(&r);
        Check(f >= 0f && f < 1f, "float01 in [0,1)");
        int ri = GabKitNative.gk_rng_range(&r, -3, 4);
        Check(ri >= -3 && ri < 4, "range in [-3,4)");

        // Hashes.
        Eq(0xe40c292cu, GabKitNative.gk_fnv32("a"u8.AsPtr(), 1), "fnv32(\"a\")");
        Eq(0xaf63dc4c8601ec8cUL, GabKitNative.gk_fnv64("a"u8.AsPtr(), 1), "fnv64(\"a\")");
        Eq(0x811c9dc5u, GabKitNative.gk_fnv32(null, 0), "fnv32(empty)");
        Eq(0x2d06800538d394c2UL, GabKitNative.gk_xxh3_64(null, 0, 0), "xxh3_64(empty, seed 0)");
        Eq(0xeacf018fbf1678baUL, GabKitNative.gk_schema_id("abc"u8.AsPtr(), 3), "schema_id(\"abc\")");

        // Runtime, status and last-error round trip.
        gk_runtime_options bad = new() { struct_size = 4, flags = 0 };
        Check(GabKitNative.gk_runtime_create(&bad) == null, "create rejects a short options struct");
        gk_runtime* rt = GabKitNative.gk_runtime_create(null);
        Check(rt != null, "create(null) gives a runtime");
        byte* buf = stackalloc byte[64];
        Eq((nuint)0, GabKitNative.gk_last_error(rt, buf, 64), "no error yet");

        byte* bytes = stackalloc byte[32];
        Eq(gk_status.ok, GabKitNative.gk_rng_save(rt, &r, bytes, 32), "save ok");
        gk_rng r2;
        Eq(gk_status.ok, GabKitNative.gk_rng_load(rt, bytes, 32, &r2), "load ok");
        Eq(GabKitNative.gk_rng_next(&r), GabKitNative.gk_rng_next(&r2), "loaded stream continues identically");

        Eq(gk_status.invalid_argument, GabKitNative.gk_rng_load(rt, bytes, 31, &r2), "load rejects 31 bytes");
        nuint n = GabKitNative.gk_last_error(rt, buf, 64);
        Eq("rng state needs 32 bytes, got 31", Encoding.UTF8.GetString(buf, (int)n), "last error text");
        Eq((nuint)32, GabKitNative.gk_last_error(rt, buf, 4), "truncated copy returns the full length");
        Eq(gk_status.invalid_argument, GabKitNative.gk_rng_save(null, &r, bytes, 8), "save with null runtime still reports status");
        Eq((nuint)0, GabKitNative.gk_last_error(null, buf, 64), "null runtime has no error");
        GabKitNative.gk_runtime_destroy(rt);
        GabKitNative.gk_runtime_destroy(null);

        Eq(0, (int)gk_status.ok, "gk_status.ok");
        Eq(99, (int)gk_status.@internal, "gk_status.internal");

        // Layout: every generated type that carries Zig's layout constants must match what .NET computes.
        LayoutSweep();
        // Pointer-bearing structs carry no layout constants (they depend on the pointer width); the v1 prefix is fixed.
        Eq(IntPtr.Size == 8 ? 24 : 16, sizeof(gk_runtime_options), "sizeof(gk_runtime_options)");
        Eq(0, (int)Marshal.OffsetOf<gk_runtime_options>("struct_size"), "offsetof(struct_size)");
        Eq(4, (int)Marshal.OffsetOf<gk_runtime_options>("flags"), "offsetof(flags)");
        Eq(8, (int)Marshal.OffsetOf<gk_runtime_options>("root_dir"), "offsetof(root_dir)");

        Services();
        Gum();

        Console.WriteLine(failures == 0 ? "PASS" : $"{failures} FAILED");
        return failures == 0 ? 0 : 1;
    }

    // Reflection over every type of the bindings: ZigSize, ZigAlign and each ZigOffset_<field> must equal the size,
    // alignment and field offsets .NET computes for the mirror struct.
    static void LayoutSweep()
    {
        int types = 0, fields = 0;
        foreach (var t in typeof(GabKitNative).Assembly.GetTypes())
        {
            var size = t.GetField("ZigSize");
            if (size is null) continue;
            types++;
            Eq((int)size.GetRawConstantValue()!, Marshal.SizeOf(t), $"{t.Name}: size");
            var probe = typeof(Probe<>).MakeGenericType(t);
            Eq((int)t.GetField("ZigAlign")!.GetRawConstantValue()!, (int)Marshal.OffsetOf(probe, "t"), $"{t.Name}: alignment");
            foreach (var f in t.GetFields())
            {
                if (!f.Name.StartsWith("ZigOffset_")) continue;
                fields++;
                var name = f.Name["ZigOffset_".Length..];
                Eq((int)f.GetRawConstantValue()!, (int)Marshal.OffsetOf(t, name), $"{t.Name}.{name}: offset");
            }
        }
        Check(types >= 10 && fields >= 30, $"layout sweep covered {types} types and {fields} fields");
    }

    static unsafe byte* AsPtr(this ReadOnlySpan<byte> s) => (byte*)Unsafe.AsPointer(ref MemoryMarshal.GetReference(s));
}
