using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;

namespace GabKit.Mono.Conformance;

/// <summary>One screen to render: its element name, the target size, and an optional reference PNG.</summary>
sealed record Screen(string Name, int Width, int Height, string? Reference);

sealed class Options
{
    public bool Bench;
    public string Repo = FindRepo();
    public string Tools = "";
    public string OutDir = "";
    public string ProjectDir = "";
    public string Gumx = "Resss02.gumx";
    public string? Bin;
    public int CanvasW, CanvasH;
    public List<Screen> Screens = new();
    public bool ShowWindow;
    /// <summary>Camera zoom (`--zoom`, a number or a fraction such as 8/3) and Gum text oversampling (`--text-scale`).</summary>
    public float Zoom = 1, TextScale = 1;
    /// <summary>`--viewport-offset X,Y`: draw into a target X,Y pixels larger, through a viewport at (X, Y) (a letterboxed window).</summary>
    public int ViewportX, ViewportY;
    /// <summary>`--gum-ref`: screens without a reference PNG get one from Gum.MonoGame in-process at the zoom and text scale.</summary>
    public bool GumRef;
    /// <summary>`--informational`: a `--gum-ref` difference is printed but does not fail the run (a case whose reference differs by design).</summary>
    public bool Informational;
    public string TextVar = "Title.Text";
    /// <summary>`--crop-node PATH`: also save and compare (pixel count) the target region of that node, padded by 6 px, from both renders.</summary>
    public string? CropNode;
    /// <summary>`--expect-oversampled`: with a text scale above 1, fail unless every text node of each screen draws from a raster page (`gum-bake --dump-text`).</summary>
    public bool ExpectOversampled;
    /// <summary>`--split NODE`: draw `[0, end(NODE))` then the rest and compare with one full draw, and sweep other split points.</summary>
    public string? SplitNode;
    public string? TransformNode;
    /// <summary>`--swap NODE=PATH` (repeatable): set the node's SourceFile at runtime and check sizing and drawing follow the new texture.</summary>
    public List<(string Node, string Path)> Swaps = new();
    public int Frames = 2000, Warmup = 500;

    /// <summary>The project's `&lt;TextureFilter&gt;` (Gum clamps either way): Linear selects LinearClamp, anything else PointClamp.</summary>
    public bool Linear
    {
        get
        {
            var m = System.Text.RegularExpressions.Regex.Match(File.ReadAllText(Path.Combine(ProjectDir, Gumx)), @"<TextureFilter>\s*(\w+)\s*</TextureFilter>");
            return m.Success && m.Groups[1].Value == "Linear";
        }
    }

    public SamplerState Sampler => Linear ? SamplerState.LinearClamp : SamplerState.PointClamp;

    static string FindRepo()
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d != null; d = d.Parent)
            if (File.Exists(Path.Combine(d.FullName, "build.zig.zon")) && Directory.Exists(Path.Combine(d.FullName, "mono"))) return d.FullName;
        return Directory.GetCurrentDirectory();
    }

    public static Options Parse(string[] args)
    {
        var o = new Options();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            string Next() => i + 1 < args.Length ? args[++i] : throw new ArgumentException($"{a} needs a value");
            switch (a)
            {
                case "--bench": o.Bench = true; break;
                case "--text-var": o.TextVar = Next(); break;
                case "--frames": o.Frames = int.Parse(Next()); break;
                case "--show-window": o.ShowWindow = true; break;
                case "--zoom": o.Zoom = Number(Next()); break;
                case "--text-scale": o.TextScale = Number(Next()); break;
                case "--gum-ref": o.GumRef = true; break;
                case "--viewport-offset": (o.ViewportX, o.ViewportY) = Pair(Next()); break;
                case "--informational": o.Informational = true; break;
                case "--crop-node": o.CropNode = Next(); break;
                case "--expect-oversampled": o.ExpectOversampled = true; break;
                case "--split": o.SplitNode = Next(); break;
                case "--paint-transform": o.TransformNode = Next(); break;
                case "--swap":
                    var sw = Next().Split('=', 2);
                    if (sw.Length != 2) throw new ArgumentException("--swap NODE=PATH");
                    o.Swaps.Add((sw[0], sw[1]));
                    break;
                case "--repo": o.Repo = Path.GetFullPath(Next()); break;
                case "--tools": o.Tools = Path.GetFullPath(Next()); break;
                case "--out": o.OutDir = Path.GetFullPath(Next()); break;
                case "--gum-project": o.ProjectDir = Path.GetFullPath(Next()); break;
                case "--gumx": o.Gumx = Next(); break;
                case "--bin": o.Bin = Path.GetFullPath(Next()); break;
                case "--canvas": (o.CanvasW, o.CanvasH) = Size(Next()); break;
                case "--screen":
                    // Name:WxH[:reference.png]
                    var p = Next().Split(':', 3);
                    if (p.Length < 2) throw new ArgumentException("--screen Name:WxH[:ref.png]");
                    var (w, h) = Size(p[1]);
                    o.Screens.Add(new Screen(p[0], w, h, p.Length == 3 ? Path.GetFullPath(p[2]) : null));
                    break;
                default: throw new ArgumentException($"unknown option {a}");
            }
        }
        if (o.Tools.Length == 0) o.Tools = Path.Combine(o.Repo, "gum/zig-out/bin");
        if (o.OutDir.Length == 0) o.OutDir = Path.Combine(o.Repo, "artifacts/mono/conformance");
        if (o.Screens.Count == 0)
        {
            // The resss02 screens the Zig conformance test compares, at its reference size (render/conformance_test.zig).
            // resss02's Gum project was removed in U4b: it must come from resss02 history through --gum-project.
            if (o.ProjectDir.Length == 0)
                throw new ArgumentException("pass --gum-project DIR (with --gumx NAME.gumx and --screen Name:WxH[:ref.png]); the former default, resss02's Gum project, was removed in U4b");
            foreach (var n in new[] { "Forge", "Shop" })
                o.Screens.Add(new Screen(n, 1080, 2160, Path.Combine(o.Repo, "gum/tests/ref", n + ".png")));
            if (o.CanvasW == 0) (o.CanvasW, o.CanvasH) = (1080, 2160);
        }
        if (o.CanvasW == 0) (o.CanvasW, o.CanvasH) = (o.Screens[0].Width, o.Screens[0].Height);
        return o;
    }

    /// <summary>A positive number or a fraction "a/b", divided in f32 like the code that would write 8f / 3f.</summary>
    static float Number(string s)
    {
        var p = s.Split('/');
        float v = float.Parse(p[0], System.Globalization.CultureInfo.InvariantCulture);
        if (p.Length == 2) v /= float.Parse(p[1], System.Globalization.CultureInfo.InvariantCulture);
        else if (p.Length != 1) throw new ArgumentException($"bad number {s}");
        if (!(v > 0) || !float.IsFinite(v)) throw new ArgumentException($"{s} must be positive");
        return v;
    }

    static (int, int) Size(string s)
    {
        var p = s.Split('x');
        return (int.Parse(p[0]), int.Parse(p[1]));
    }

    static (int, int) Pair(string s)
    {
        var p = s.Split(',');
        return (int.Parse(p[0]), int.Parse(p[1]));
    }
}

static class Program
{
    static int Main(string[] args)
    {
        Options o;
        try { o = Options.Parse(args); }
        catch (ArgumentException e)
        {
            Console.Error.WriteLine(e.Message);
            Console.Error.WriteLine("usage: GabKit.Mono.Conformance [--bench] [--gum-project DIR] [--gumx FILE] [--bin BAKE] [--canvas WxH]\n" +
                                    "       [--screen Name:WxH[:ref.png]]... [--text-var Node.Var] [--frames N] [--tools DIR] [--out DIR] [--repo DIR] [--show-window]\n" +
                                    "       [--zoom Z] [--text-scale K] [--gum-ref [--informational]] [--crop-node PATH] [--expect-oversampled]\n" +
                                    "       [--split NODE] [--paint-transform NODE] [--swap NODE=PATH]...   (target = canvas * Z; --gum-ref renders the reference with Gum.MonoGame in-process)");
            return 2;
        }
        Directory.CreateDirectory(o.OutDir);
        using var host = new Host(o);
        host.RunOneFrame(); // the work runs in that frame's Update; Run()/Exit() never return here on DesktopGL
        return host.ExitCode;
    }
}

/// <summary>A MonoGame host whose only job is to own a GL context; the work runs on its first update.</summary>
sealed class Host : Game
{
    readonly Options options;
    public int ExitCode = 1;

    public Host(Options options)
    {
        this.options = options;
        new GraphicsDeviceManager(this) { PreferredBackBufferWidth = 64, PreferredBackBufferHeight = 64 };
        IsFixedTimeStep = false;
        if (!options.ShowWindow) WindowHider.Hide(Window.Handle);
    }

    protected override void Update(GameTime gameTime)
    {
        try
        {
            ExitCode = options.Bench ? Bench.Run(GraphicsDevice, options) : Conformance.Run(GraphicsDevice, options);
        }
        catch (Exception e)
        {
            Console.Error.WriteLine(e);
            ExitCode = 1;
        }
    }

    protected override bool BeginDraw() => false; // nothing is ever presented

}

/// <summary>Hides the SDL window (MonoGame offers no switch); the GL context keeps working. Failure leaves it visible.</summary>
static unsafe class WindowHider
{
    public static void Hide(IntPtr window)
    {
        try
        {
            if (window == IntPtr.Zero) return;
            string[] candidates =
            {
                "libSDL2-2.0.so.0",
                Path.Combine(AppContext.BaseDirectory, "runtimes/linux-x64/native/libSDL2-2.0.so.0"),
                Path.Combine(AppContext.BaseDirectory, "runtimes/osx/native/libSDL2-2.0.0.dylib"),
                Path.Combine(AppContext.BaseDirectory, "runtimes/win-x64/native/SDL2.dll"),
            };
            foreach (var c in candidates)
                if (NativeLibrary.TryLoad(c, out var lib) && NativeLibrary.TryGetExport(lib, "SDL_HideWindow", out var fn))
                {
                    ((delegate* unmanaged[Cdecl]<IntPtr, void>)fn)(window);
                    return;
                }
        }
        catch { /* the window stays visible */ }
    }
}
