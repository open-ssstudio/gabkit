using System;
using System.Diagnostics;
using System.Text;
using Microsoft.Xna.Framework.Graphics;

namespace GabKit.Mono;

/// <summary>A baked Gum project loaded into a <see cref="GumRuntime"/>, with every texture its draw lists name resolved.</summary>
public sealed unsafe class GumProject : IDisposable
{
    readonly GumRuntime runtime;
    ulong handle;
    readonly Texture2D[] textures;
    readonly string[] texturePaths;
    int liveTrees;

    GumProject(GumRuntime runtime, ulong handle, ulong contentHash, Texture2D[] textures, string[] paths)
    {
        this.runtime = runtime;
        this.handle = handle;
        ContentHash = contentHash;
        this.textures = textures;
        texturePaths = paths;
    }

    /// <summary>
    /// Decodes <paramref name="bake"/> (gum-bake output; read during the call only) and resolves every texture of the
    /// project's table once through <paramref name="loadTexture"/>, which receives the path relative to the Gum project
    /// directory. The textures stay the host's: the project never disposes them. A texture whose size differs from the
    /// bake's records is a data error.
    /// </summary>
    public static GumProject Load(GumRuntime runtime, ReadOnlySpan<byte> bake, Func<string, Texture2D> loadTexture)
    {
        ulong h = 0;
        Texture2D[]? textures = null;
        fixed (byte* bp = bake)
            runtime.Check(GabKitNative.gk_gum_project_load(runtime.Ptr, bp, (nuint)bake.Length, &h), "gum project load");
        try
        {
            ulong hash = 0;
            runtime.Check(GabKitNative.gk_gum_project_content_hash(runtime.Ptr, h, &hash), "gum project content hash");
            uint count = 0;
            runtime.Check(GabKitNative.gk_gum_project_texture_count(runtime.Ptr, h, &count), "gum texture count");
            textures = new Texture2D[count];
            var paths = new string[count];
            for (uint i = 0; i < count; i++)
            {
                gk_gum_texture info;
                runtime.Check(GabKitNative.gk_gum_project_texture(runtime.Ptr, h, i, &info), "gum texture");
                string path = Encoding.UTF8.GetString(info.path_ptr, (int)info.path_len);
                Texture2D tex = loadTexture(path) ?? throw new InvalidOperationException($"texture loader returned null for {path}");
                textures[i] = tex;
                if (tex.Width != info.w || tex.Height != info.h)
                    throw new InvalidOperationException($"texture {path} is {tex.Width}x{tex.Height}, the bake expects {info.w}x{info.h}");
                paths[i] = path;
            }
            return new GumProject(runtime, h, hash, textures, paths);
        }
        catch
        {
            // The host never receives a failed project's textures, so they are not the host's to free: dispose them.
            if (textures != null)
                foreach (Texture2D? t in textures) t?.Dispose();
            GabKitNative.gk_gum_project_destroy(runtime.Ptr, h);
            throw;
        }
    }

    public int TextureCount => textures.Length;

    /// <summary>The seed-zero xxHash3-64 of the exact loaded bake bytes.</summary>
    public ulong ContentHash { get; }

    /// <summary>The path (relative to the project directory) of texture <paramref name="index"/>, as the bake records it.</summary>
    public string TexturePath(int index) => texturePaths[index];

    internal Texture2D[] Textures => textures;
    internal GumRuntime Runtime => runtime;

    internal ulong Handle
    {
        get
        {
            if (handle == 0) throw new ObjectDisposedException(nameof(GumProject));
            return handle;
        }
    }

    internal void TreeCreated() => liveTrees++;
    internal void TreeDestroyed() => liveTrees--;

    /// <summary>Instantiates a screen or component of the project by name ("Forge", "Gallery/Panel").</summary>
    public GumTree CreateTree(ReadOnlySpan<char> name)
    {
        Span<byte> stack = stackalloc byte[128];
        Span<byte> nb = Utf8.Buffer(stack, name.Length, out byte[]? rented);
        try
        {
            int n = Encoding.UTF8.GetBytes(name, nb);
            string element = name.ToString();
            ulong t = 0;
            fixed (byte* np = nb)
                runtime.Check(GabKitNative.gk_gum_tree_create(runtime.Ptr, Handle, np, (nuint)n, &t), "gum tree create");
            try { return new GumTree(this, t, element); }
            catch
            {
                GabKitNative.gk_gum_tree_destroy(runtime.Ptr, t);
                throw;
            }
        }
        finally { Utf8.Return(rented); }
    }

    /// <summary>
    /// Destroys the project; dispose its trees first. Disposing never throws: with live trees the native project is
    /// kept until the runtime goes (a defect, asserted in debug builds), and after the runtime is disposed there is
    /// nothing left to free.
    /// </summary>
    public void Dispose()
    {
        if (handle == 0) return;
        Debug.Assert(liveTrees == 0, $"GumProject disposed with {liveTrees} live tree(s)");
        ulong h = handle;
        handle = 0;
        if (liveTrees != 0 || runtime.IsDisposed) return;
        runtime.Check(GabKitNative.gk_gum_project_destroy(runtime.Ptr, h), "gum project destroy");
    }
}
