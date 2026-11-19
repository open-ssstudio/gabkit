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

    /// <summary>A target for screen <paramref name="s"/>, larger by the viewport offset (`--viewport-offset`).</summary>
    public static RenderTarget2D Target(GraphicsDevice device, Screen s, Options o) =>
        new(device, s.Width + o.ViewportX, s.Height + o.ViewportY, false, SurfaceFormat.Color, DepthFormat.None);

    /// <summary>Binds <paramref name="target"/>, clears it, and draws through a viewport at the offset (`--viewport-offset`).</summary>
    public static void Bind(GraphicsDevice device, RenderTarget2D target, Options o)
    {
        device.SetRenderTarget(target);
        device.Clear(Background);
        if (o.ViewportX != 0 || o.ViewportY != 0)
            device.Viewport = new Viewport(o.ViewportX, o.ViewportY, target.Width - o.ViewportX, target.Height - o.ViewportY);
    }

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

    /// <summary>The target's pixels with alpha forced to 255: gumcli's screenshot does so for a requested background (ScreenshotAlphaFlattener), and so does the Zig renderer.</summary>
    public static Color[] Pixels(RenderTarget2D rt)
    {
        var px = new Color[rt.Width * rt.Height];
        rt.GetData(px);
        for (int i = 0; i < px.Length; i++) px[i].A = 255;
        return px;
    }

    public static void SavePixels(GraphicsDevice device, Color[] px, int w, int h, string path)
    {
        using var tmp = new Texture2D(device, w, h, false, SurfaceFormat.Color);
        tmp.SetData(px);
        using var f = File.Create(path);
        tmp.SaveAsPng(f, w, h);
    }

    public static void SavePng(GraphicsDevice device, RenderTarget2D rt, string path) => SavePixels(device, Pixels(rt), rt.Width, rt.Height, path);

    public static Color[] Crop(Color[] px, int stride, Rectangle r)
    {
        var o = new Color[r.Width * r.Height];
        for (int y = 0; y < r.Height; y++) Array.Copy(px, (r.Y + y) * stride + r.X, o, y * r.Width, r.Width);
        return o;
    }

    public static int CountDiff(Color[] a, Color[] b)
    {
        int n = 0;
        for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) n++;
        return n;
    }

    /// <summary>The canvas rectangle of `node` as target pixels at `zoom`, padded and clamped to the target.</summary>
    public static Rectangle CropRect(GumTree tree, string path, float zoom, int pad, int w, int h)
    {
        GumRect r = tree.NodeRect(tree.Find(path));
        int x0 = Math.Max(0, (int)MathF.Floor(r.X * zoom) - pad), y0 = Math.Max(0, (int)MathF.Floor(r.Y * zoom) - pad);
        int x1 = Math.Min(w, (int)MathF.Ceiling((r.X + r.Width) * zoom) + pad), y1 = Math.Min(h, (int)MathF.Ceiling((r.Y + r.Height) * zoom) + pad);
        return new Rectangle(x0, y0, Math.Max(1, x1 - x0), Math.Max(1, y1 - y0));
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
        var gumRefs = new System.Collections.Generic.List<(Screen s, string reference, string shot, string diff, Rectangle crop, Color[]? gabCrop)>();
        foreach (var s in o.Screens)
        {
            using var tree = project.CreateTree(s.Name);
            tree.SetTextScale(o.TextScale);
            using var target = Common.Target(device, s, o);
            Common.Bind(device, target, o);
            drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom);
            device.SetRenderTarget(null);

            string baseName = Path.GetFileName(s.Name);
            string shot = Path.Combine(o.OutDir, baseName + ".png");
            Common.SavePng(device, target, shot);
            Rectangle crop = default;
            Color[]? gabCrop = null;
            if (o.CropNode != null)
            {
                crop = Common.CropRect(tree, o.CropNode, o.Zoom, 6, s.Width, s.Height);
                crop.Offset(o.ViewportX, o.ViewportY); // the canvas starts at the viewport corner of the target
                gabCrop = Common.Crop(Common.Pixels(target), s.Width + o.ViewportX, crop);
                Common.SavePixels(device, gabCrop, crop.Width, crop.Height, Path.Combine(o.OutDir, baseName + "-crop-gabkit.png"));
            }
            if (o.TextScale > 1 && o.Bin != null) failures += TextPages(o, s);
            if (o.SplitNode != null && s == o.Screens[0]) failures += Splits(device, batch, drawer, tree, o, s, target);
            if (o.TransformNode != null && s == o.Screens[0]) failures += PaintTransform(device, batch, drawer, tree, o, s, target);
            if (o.Swaps.Count > 0 && s == o.Screens[0]) failures += Swaps(device, batch, drawer, tree, project, o, s, target);
            if (s.Reference == null && !o.GumRef) { Console.WriteLine($"{s.Name}: rendered {shot} (no reference)"); continue; }
            string diff = Path.Combine(o.OutDir, baseName + "-diff.png");
            string reference = s.Reference ?? Path.Combine(o.OutDir, baseName + "-gum.png");
            if (s.Reference == null) gumRefs.Add((s, reference, shot, diff, crop, gabCrop));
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
            foreach (var (s, reference, shot, diff, crop, gabCrop) in gumRefs)
            {
                Color[] gumPx = scope.Render(device, s, reference);
                Console.Write($"{s.Name} (zoom {o.Zoom:0.####}, text scale {o.TextScale:0.####}) vs Gum.MonoGame in-process: ");
                if (Common.Run(Path.Combine(o.Tools, "gum-diff"), new[] { shot, reference, diff, "--tol", "0" }) != 0 && !o.Informational) failures++;
                if (gabCrop != null)
                {
                    Color[] gumCrop = Common.Crop(gumPx, s.Width + o.ViewportX, crop);
                    string baseName = Path.GetFileName(s.Name);
                    Common.SavePixels(device, gumCrop, crop.Width, crop.Height, Path.Combine(o.OutDir, baseName + "-crop-gum.png"));
                    Console.WriteLine($"{s.Name} crop {o.CropNode} ({crop.Width}x{crop.Height} at {crop.X},{crop.Y}): {Common.CountDiff(gabCrop, gumCrop)} of {gumCrop.Length} pixels differ " +
                                      $"(crops in {o.OutDir}: {baseName}-crop-gabkit.png, {baseName}-crop-gum.png)");
                }
            }
        }
        Console.WriteLine(failures == 0 ? "conformance: PASS" : $"conformance: FAIL ({failures} screen(s))");
        return failures == 0 ? 0 : 1;
    }

    /// <summary>
    /// GabKit-only: which FontCache page each text node of the screen resolves to at the text scale (`gum-bake --dump-text` on the
    /// bake), printed as a count. Fails only with `--expect-oversampled` and a node left on its regular font.
    /// </summary>
    static int TextPages(Options o, Screen s)
    {
        var psi = new ProcessStartInfo(Path.Combine(o.Tools, "gum-bake")) { UseShellExecute = false, RedirectStandardOutput = true };
        foreach (var a in new[] { o.Bin!, "--text-scale", o.TextScale.ToString("R", System.Globalization.CultureInfo.InvariantCulture), "--dump-text", s.Name })
            psi.ArgumentList.Add(a);
        using var p = Process.Start(psi) ?? throw new InvalidOperationException("cannot start gum-bake");
        string output = p.StandardOutput.ReadToEnd();
        p.WaitForExit();
        var lines = output.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        string summary = lines.LastOrDefault(l => l.StartsWith("text nodes:")) ?? "no summary";
        Console.WriteLine($"{s.Name} text pages at text scale {o.TextScale:0.####} (GabKit): {summary}");
        bool allRaster = p.ExitCode == 0 && summary.Contains("regular: 0 ");
        if (!allRaster)
            foreach (var l in lines.Where(l => l.Contains("-> regular") || l.Contains("MissingFont"))) Console.WriteLine("  " + l);
        return o.ExpectOversampled && !allRaster ? 1 : 0;
    }

    static bool SamePixels(Color[] a, Color[] b) => Common.CountDiff(a, b) == 0;

    /// <summary>
    /// Draws `[0, end(node))` then `[end(node), count)` into one target and requires the pixels of one full draw; then the same for
    /// a sweep of other split points, each of which either draws identically or throws for splitting a clip (and leaves the
    /// drawer usable).
    /// </summary>
    static int Splits(GraphicsDevice device, SpriteBatch batch, GumDrawer drawer, GumTree tree, Options o, Screen s, RenderTarget2D target)
    {
        int failures = 0;
        float cw = o.CanvasW, ch = o.CanvasH;
        void Full()
        {
            device.SetRenderTarget(target);
            device.Clear(Common.Background);
            drawer.Draw(tree, batch, cw, ch, o.Zoom);
            device.SetRenderTarget(null);
        }
        Full();
        Color[] full = Common.Pixels(target);
        int count = tree.CommandRange(GumNode.Root).end;
        int at = tree.CommandRange(tree.Find(o.SplitNode!)).end;
        // 0 identical, 1 refused (a clip is split), 2 different
        int Split(int cut)
        {
            device.SetRenderTarget(target);
            device.Clear(Common.Background);
            try
            {
                drawer.Draw(tree, batch, cw, ch, o.Zoom, 0, cut);
                drawer.Draw(tree, batch, cw, ch, o.Zoom, cut, count);
            }
            catch (InvalidOperationException) { return 1; }
            finally { device.SetRenderTarget(null); }
            return SamePixels(Common.Pixels(target), full) ? 0 : 2;
        }
        bool ok = Split(at) == 0;
        Console.WriteLine($"{s.Name}: draw [0,{at}) + [{at},{count}) ({o.SplitNode}) == one full draw: {(ok ? "identical" : "DIFFERENT or split a clip")}");
        if (!ok) failures++;
        int identical = 0, threw = 0, differ = 0;
        int step = Math.Max(1, count / 64);
        for (int cut = 1; cut < count; cut += step)
        {
            switch (Split(cut))
            {
                case 0: identical++; break;
                case 1: threw++; break;
                default: differ++; break;
            }
        }
        Full();
        bool recovered = SamePixels(Common.Pixels(target), full);
        Console.WriteLine($"{s.Name}: split sweep of {count} commands: {identical} identical, {threw} refused (inside a clip), {differ} different; full draw after the sweep: {(recovered ? "identical" : "DIFFERENT")}");
        if (differ != 0 || !recovered) failures++;
        // an out-of-range slice
        try { drawer.Draw(tree, batch, cw, ch, o.Zoom, 0, count + 1); failures++; Console.WriteLine("range past the end was not refused"); }
        catch (ArgumentOutOfRangeException) { }
        return failures;
    }

    static int PaintTransform(GraphicsDevice device, SpriteBatch batch, GumDrawer drawer, GumTree tree, Options o, Screen s, RenderTarget2D target)
    {
        GumNode node = tree.Find(o.TransformNode!);
        GumRect rect = tree.NodeRect(node);
        var range = tree.CommandRange(node);
        Color[] before = Common.Pixels(target);
        const float sx = 1.25f, sy = 1.125f, dx = 2, dy = -1;
        tree.SetPaintTransform(node, sx, sy, dx, dy);
        Common.Bind(device, target, o);
        drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom);
        device.SetRenderTarget(null);
        Color[] after = Common.Pixels(target);
        float left = (rect.X + (1 - sx) * rect.Width / 2 + dx) * o.Zoom + o.ViewportX;
        float top = (rect.Y + (1 - sy) * rect.Height / 2 + dy) * o.Zoom + o.ViewportY;
        int x0 = (int)MathF.Floor(left), x1 = (int)MathF.Ceiling(left + rect.Width * sx * o.Zoom);
        int y0 = (int)MathF.Floor(top), y1 = (int)MathF.Ceiling(top + rect.Height * sy * o.Zoom);
        int inside = 0, outside = 0;
        for (int i = 0; i < before.Length; i++)
        {
            if (before[i] == after[i]) continue;
            int x = i % target.Width, y = i / target.Width;
            if (x >= x0 && x < x1 && y >= y0 && y < y1) inside++;
            else outside++;
        }
        bool sameGeometry = tree.NodeRect(node) == rect && tree.CommandRange(node) == range;
        Console.WriteLine($"{s.Name}: paint transform on {o.TransformNode}: {inside} differing pixels inside the scaled rect, {outside} outside, layout and range {(sameGeometry ? "identical" : "DIFFERENT")}");
        tree.SetPaintTransform(node, 1, 1);
        Common.Bind(device, target, o);
        drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom);
        device.SetRenderTarget(null);
        return inside > 0 && outside == 0 && sameGeometry && SamePixels(before, Common.Pixels(target)) ? 0 : 1;
    }

    /// <summary>
    /// A runtime SourceFile write with a path the bake holds through `gum-bake --texture` (a host-swapped sprite): sizing in
    /// percent of the source file follows the new texture, and the render changes. A path outside the table is refused.
    /// </summary>
    static int Swaps(GraphicsDevice device, SpriteBatch batch, GumDrawer drawer, GumTree tree, GumProject project, Options o, Screen s, RenderTarget2D target)
    {
        int failures = 0;
        var load = Common.Loader(device, o.ProjectDir);
        Color[] Render()
        {
            device.SetRenderTarget(target);
            device.Clear(Common.Background);
            drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom);
            device.SetRenderTarget(null);
            return Common.Pixels(target);
        }
        foreach (var (nodePath, path) in o.Swaps)
        {
            GumNode node = tree.Find(nodePath);
            using Texture2D tex = load(path);
            Color[] before = Render();
            tree.Set(node, "WidthUnits", 3); // PercentageOfSourceFile
            tree.Set(node, "HeightUnits", 3);
            tree.Set(node, "Width", 100f);
            tree.Set(node, "Height", 100f);
            tree.Set(node, "SourceFile", path);
            Color[] after = Render();
            GumRect r = tree.NodeRect(node);
            bool sized = MathF.Abs(r.Width - tex.Width) < 1e-3f && MathF.Abs(r.Height - tex.Height) < 1e-3f;
            bool changed = Common.CountDiff(before, after) > 0;
            Console.WriteLine($"{s.Name}: swap {nodePath} -> {Path.GetFileName(path)}: node {r.Width:0.###}x{r.Height:0.###} vs texture {tex.Width}x{tex.Height} " +
                              $"({(sized ? "sizing follows" : "SIZING DOES NOT FOLLOW")}), render {(changed ? "changed" : "UNCHANGED")}");
            if (!sized || !changed) failures++;
        }
        bool refused = false;
        try { tree.Set(tree.Find(o.Swaps[0].Node), "SourceFile", "../../not-baked.png"); }
        catch (Exception) { refused = true; }
        Console.WriteLine($"{s.Name}: swap to a texture outside the bake is {(refused ? "refused" : "NOT REFUSED")}");
        return failures + (refused ? 0 : 1);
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
    public Color[] Render(GraphicsDevice device, Screen s, string png)
    {
        ElementSave element = ObjectFinder.Self.GumProjectSave!.Screens.First(x => x.Name == s.Name);
        var gue = element.ToGraphicalUiElement(SystemManagers.Default)!;
        gue.AddToRoot();
        using var target = Common.Target(device, s, o);
        // Two frames: the zoom-driven font swap runs in the first frame's pre-render, the second draws with the swapped fonts.
        for (int i = 0; i < 2; i++)
        {
            Common.Bind(device, target, o);
            if (i == 0 && o.TextScale != o.Zoom && o.TextScale > 1) Oversample(gue, o.TextScale);
            service.Draw();
            device.SetRenderTarget(null);
        }
        Color[] px = Common.Pixels(target);
        Common.SavePixels(device, px, target.Width, target.Height, png);
        gue.RemoveFromRoot();
        return px;
    }

    internal static void Oversample(Gum.Wireframe.GraphicalUiElement e, float k)
    {
        if (e is Gum.GueDeriving.TextRuntime t) t.RegenerateOversampledFont(k);
        foreach (var c in e.Children) Oversample(c, k);
    }

    public void Dispose() { }
}
