using System;
using System.Buffers;
using System.Text;

namespace GabKit.Mono;

/// <summary>
/// Owns one <c>gk_runtime</c>. Every Gum project and tree made through it dies with it. One thread at a time, like the
/// handles it owns.
/// </summary>
public sealed unsafe class GumRuntime : IDisposable
{
    gk_runtime* ptr;

    public GumRuntime()
    {
        ptr = GabKitNative.gk_runtime_create(null);
        if (ptr == null) throw new GabKitException(gk_status.out_of_memory, "gk_runtime_create returned null");
    }

    internal bool IsDisposed => ptr == null;

    internal gk_runtime* Ptr
    {
        get
        {
            if (ptr == null) throw new ObjectDisposedException(nameof(GumRuntime));
            return ptr;
        }
    }

    /// <summary>Throws with the runtime's last-error detail unless <paramref name="status"/> is ok.</summary>
    internal void Check(gk_status status, string what)
    {
        if (status != gk_status.ok) Throw(status, what);
    }

    internal void Throw(gk_status status, string what)
    {
        byte* buf = stackalloc byte[512];
        nuint n = GabKitNative.gk_last_error(ptr, buf, 512);
        int len = (int)Math.Min(n, 512);
        string detail = Encoding.UTF8.GetString(buf, len);
        throw new GabKitException(status, $"{what}: {status}" + (detail.Length > 0 ? $" ({detail})" : ""));
    }

    public void Dispose()
    {
        if (ptr == null) return;
        GabKitNative.gk_runtime_destroy(ptr);
        ptr = null;
    }
}

/// <summary>A failed GabKit call: a programmer error or bad data, never routine control flow.</summary>
public sealed class GabKitException : Exception
{
    public gk_status Status { get; }

    public GabKitException(gk_status status, string message) : base(message) => Status = status;
}

/// <summary>UTF-8 conversion into a caller's stack buffer, falling back to the array pool for long text.</summary>
internal static class Utf8
{
    /// <summary>
    /// Returns a buffer that holds `chars` characters in UTF-8: <paramref name="stack"/> when it is big enough, else a
    /// pooled array (<paramref name="rented"/>, which the caller returns with <see cref="Return"/>).
    /// </summary>
    public static Span<byte> Buffer(Span<byte> stack, int chars, out byte[]? rented)
    {
        int max = Encoding.UTF8.GetMaxByteCount(chars);
        if (max <= stack.Length)
        {
            rented = null;
            return stack;
        }
        rented = ArrayPool<byte>.Shared.Rent(max);
        return rented;
    }

    public static void Return(byte[]? rented)
    {
        if (rented != null) ArrayPool<byte>.Shared.Return(rented);
    }
}
