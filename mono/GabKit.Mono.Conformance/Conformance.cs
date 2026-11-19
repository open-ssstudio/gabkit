using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using Gum.DataTypes;
using Gum.Managers;
using Gum;
using RenderingLibrary;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;

namespace GabKit.Mono.Conformance;

/// <summary>Shared by conformance and bench: bake a project, load its textures, render a tree into a target.</summary>
static class Common
{
    public static readonly Color Background = new(0x1C, 0x15, 0x20, 255);

    /// <summary>The resss02 roots of the Zig conformance test (render/conformance_test.zig).</summary>
    static readonly string[] Roots = { "Kit/", "Gallery/", "Forge", "Shop" };

    /// <summary>The bake to load: `--bin`, or `gum-bake` of the project with the Zig test's roots (when the project is resss02's).</summary>
    public static byte[] Bake(Options o)
    {
        if (o.Bin != null) return File.ReadAllBytes(o.Bin);
        string bin = Path.Combine(o.OutDir, Path.GetFileNameWithoutExtension(o.Gumx) + ".bin");
        var args = new System.Collections.Generic.List<string> { Path.Combine(o.ProjectDir, o.Gumx), bin };
        foreach (var r in Roots) { args.Add("--root"); args.Add(r); }
        int code = Run(Path.Combine(o.Tools, "gum-bake"), args);
        if (code != 0) throw new InvalidOperationException($"gum-bake failed ({code})");
        return File.ReadAllBytes(bin);
    }

    public static int Run(string exe, System.Collections.Generic.IEnumerable<string> args)
    {
        var psi = new ProcessStartInfo(exe) { UseShellExecute = false };
        foreach (var a in args) psi.ArgumentList.Add(a);
        using var p = Process.Start(psi) ?? throw new InvalidOperationException($"cannot start {exe}");
        p.WaitForExit();
        return p.ExitCode;
    }

    /// <summary>Loads a texture the way Gum does (straight alpha plus the load-time edge bleed): see <see cref="GumTextures"/>.</summary>
    public static Func<string, Texture2D> Loader(GraphicsDevice device, string projectDir) => path =>
    {
        using var s = File.OpenRead(Path.GetFullPath(Path.Combine(projectDir, path)));
        return GumTextures.Load(device, s);
    };

    public static void SavePng(GraphicsDevice device, RenderTarget2D rt, string path)
    {
        var px = new Color[rt.Width * rt.Height];
        rt.GetData(px);
        // gumcli's screenshot forces alpha to 255 for a requested background (ScreenshotAlphaFlattener), so does the Zig renderer.
        for (int i = 0; i < px.Length; i++) px[i].A = 255;
        using var tmp = new Texture2D(device, rt.Width, rt.Height, false, SurfaceFormat.Color);
        tmp.SetData(px);
        using var f = File.Create(path);
        tmp.SaveAsPng(f, rt.Width, rt.Height);
    }
}

static class Conformance
{
    public static int Run(GraphicsDevice device, Options o)
    {
        byte[] bake = Common.Bake(o);
        using var rt = new GumRuntime();
        using var project = GumProject.Load(rt, bake, Common.Loader(device, o.ProjectDir));
        using var batch = new SpriteBatch(device);
        var drawer = new GumDrawer { Sampler = o.Sampler };
        int failures = 0;
        var gumRefs = new System.Collections.Generic.List<(Screen s, string reference, string shot, string diff)>();
        foreach (var s in o.Screens)
        {
            using var tree = project.CreateTree(s.Name);
            tree.SetTextScale(o.TextScale);
            using var target = new RenderTarget2D(device, s.Width, s.Height, false, SurfaceFormat.Color, DepthFormat.None);
            device.SetRenderTarget(target);
            device.Clear(Common.Background);
            drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom);
            device.SetRenderTarget(null);

            string baseName = Path.GetFileName(s.Name);
            string shot = Path.Combine(o.OutDir, baseName + ".png");
            Common.SavePng(device, target, shot);
            if (s.Reference == null && !o.GumRef) { Console.WriteLine($"{s.Name}: rendered {shot} (no reference)"); continue; }
            string diff = Path.Combine(o.OutDir, baseName + "-diff.png");
            string reference = s.Reference ?? Path.Combine(o.OutDir, baseName + "-gum.png");
            if (s.Reference == null) gumRefs.Add((s, reference, shot, diff));
            else
            {
                Console.Write($"{s.Name}: ");
                int code = Common.Run(Path.Combine(o.Tools, "gum-diff"), new[] { shot, s.Reference, diff, "--tol", "0" });
                if (code != 0) failures++;
            }
        }
        // Gum.MonoGame is a process-wide singleton: it runs after every GabKit render, like in the bench.
        if (gumRefs.Count > 0)
        {
            using var scope = GumReference.Begin(device, o);
            foreach (var (s, reference, shot, diff) in gumRefs)
            {
                scope.Render(device, s, reference);
                Console.Write($"{s.Name} (zoom {o.Zoom:0.####}, text scale {o.TextScale:0.####}) vs Gum.MonoGame in-process: ");
                if (Common.Run(Path.Combine(o.Tools, "gum-diff"), new[] { shot, reference, diff, "--tol", "0" }) != 0 && !o.Informational) failures++;
            }
        }
        Console.WriteLine(failures == 0 ? "conformance: PASS" : $"conformance: FAIL ({failures} screen(s))");
        return failures == 0 ? 0 : 1;
    }
}

/// <summary>
/// Gum.MonoGame in-process as the reference of a zoomed render: <c>Camera.Zoom = zoom</c>, and with a text scale above 1
/// <c>TextRuntime.UseFontOversampling</c>, so a text rasterizes at <c>FontSize * max(1, FontScale * zoom)</c> from the
/// project's FontCache when that page exists and keeps its regular font when it does not. Gum has no knob for a text
/// scale that differs from the zoom (GabKit.Mono's <c>SetTextScale</c>): then each text is first asked for the raster
/// size of the text scale with <c>RegenerateOversampledFont(k)</c>, and Gum's own zoom-driven request that follows
/// swaps a text to <c>FontSize * zoom</c> whenever that page exists, so such a reference differs by design wherever the
/// two sizes both exist (the case is <c>--informational</c>).
/// </summary>
sealed class GumReference : IDisposable
{
    readonly Options o;
    readonly Gum.GumService service = Gum.GumService.Default;

    GumReference(Options o) => this.o = o;

    public static GumReference Begin(GraphicsDevice device, Options o)
    {
        var first = o.Screens[0];
        using var target0 = new RenderTarget2D(device, first.Width, first.Height, false, SurfaceFormat.Color, DepthFormat.None);
        var self = new GumReference(o);
        Gum.GueDeriving.TextRuntime.UseFontOversampling = o.TextScale > 1;
        device.SetRenderTarget(target0); // Gum reads the camera's client size from the bound target's viewport at Initialize
        self.service.Initialize(device, Path.Combine(o.ProjectDir, o.Gumx));
        device.SetRenderTarget(null);
        // The order of Gum's own window-fit policy (GumService.WindowFit): zoom first, then the canvas it maps to the target.
        SystemManagers.Default.Renderer.Camera.Zoom = o.Zoom;
        self.service.CanvasWidth = o.CanvasW;
        self.service.CanvasHeight = o.CanvasH;
        self.service.Root.UpdateLayout();
        return self;
    }

    /// <summary>Renders screen <paramref name="s"/> and saves it to <paramref name="png"/>; the element is removed afterwards.</summary>
    public void Render(GraphicsDevice device, Screen s, string png)
    {
        ElementSave element = ObjectFinder.Self.GumProjectSave!.Screens.First(x => x.Name == s.Name);
        var gue = element.ToGraphicalUiElement(SystemManagers.Default)!;
        gue.AddToRoot();
        using var target = new RenderTarget2D(device, s.Width, s.Height, false, SurfaceFormat.Color, DepthFormat.None);
        // Two frames: the zoom-driven font swap runs in the first frame's pre-render, the second draws with the swapped fonts.
        for (int i = 0; i < 2; i++)
        {
            device.SetRenderTarget(target);
            device.Clear(Common.Background);
            if (i == 0 && o.TextScale != o.Zoom && o.TextScale > 1) Oversample(gue, o.TextScale);
            service.Draw();
            device.SetRenderTarget(null);
        }
        Common.SavePng(device, target, png);
        gue.RemoveFromRoot();
    }

    internal static void Oversample(Gum.Wireframe.GraphicalUiElement e, float k)
    {
        if (e is Gum.GueDeriving.TextRuntime t) t.RegenerateOversampledFont(k);
        foreach (var c in e.Children) Oversample(c, k);
    }

    public void Dispose() { }
}
