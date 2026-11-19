using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;
using Gum.DataTypes;
using Gum.Managers;
using Gum;
using RenderingLibrary;

namespace GabKit.Mono.Conformance;

/// <summary>
/// Per-frame CPU cost of GabKit.Mono against Gum.MonoGame drawing the same screen into a render target.
///
/// Method: each frame clears the target (untimed), then times only the draw call (and the set, in the "text" cases) with
/// Stopwatch.GetTimestamp, and reads the thread's allocated bytes around it. The timed region is everything the CPU does to
/// submit a frame: for GabKit.Mono the tree update (cache check or layout and emit), the SpriteBatch Draw calls and End; for
/// Gum.MonoGame GumService.Draw (its layer walk, batching and End). Afterwards, untimed, the target is unbound and one
/// pixel is read back, which waits for the GPU, so one frame's GPU work never leaks into the next frame's CPU time. Warm-up
/// frames run first (JIT is full-opt from the first call, see the csproj); then `--frames` frames are measured.
/// </summary>
static class Bench
{
    record Stats(string Label, double MedianUs, double P95Us, double MeanUs, double AllocPerFrame, long AllocMax);

    public static int Run(GraphicsDevice device, Options o)
    {
        var results = new System.Collections.Generic.List<(string screen, Stats[] stats)>();
        // Both libraries run in one process but never at the same time; GabKit first so Gum's init cannot touch its state.
        var gk = new System.Collections.Generic.Dictionary<string, Stats[]>();
        byte[] bake = Common.Bake(o);
        using (var rt = new GumRuntime())
        using (var project = GumProject.Load(rt, bake, Common.Loader(device, o.ProjectDir)))
        using (var batch = new SpriteBatch(device))
        {
            var drawer = new GumDrawer { Sampler = o.Sampler };
            foreach (var s in o.Screens)
            {
                using var tree = project.CreateTree(s.Name);
                tree.SetTextScale(o.TextScale);
                using var target = new RenderTarget2D(device, s.Width, s.Height, false, SurfaceFormat.Color, DepthFormat.None);
                var values = MakeValues();
                bool changed = true;
                Console.WriteLine($"{s.Name}: GabKit.Mono text set changes the render: " + Differs(device, target,
                    () => { tree.Set(GumNode.Root, o.TextVar, "12,345"); drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom); },
                    () => { tree.Set(GumNode.Root, o.TextVar, "98"); drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom); }));
                var a = Measure(device, target, "GabKit.Mono, unchanged", o, i => { changed = drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom); });
                if (changed) Console.WriteLine($"warning: {s.Name} still reported changed on the last steady frame");
                var b = Measure(device, target, "GabKit.Mono, text set per frame", o, i =>
                {
                    tree.Set(GumNode.Root, o.TextVar, values[i & 63]);
                    drawer.Draw(tree, batch, o.CanvasW, o.CanvasH, o.Zoom);
                });
                gk[s.Name] = new[] { a, b };
            }
        }

        var gum = new System.Collections.Generic.Dictionary<string, Stats[]>();
        int failures = 0;
        var service = Gum.GumService.Default;
        {
            var first = o.Screens[0];
            using var target0 = new RenderTarget2D(device, first.Width, first.Height, false, SurfaceFormat.Color, DepthFormat.None);
            Gum.GueDeriving.TextRuntime.UseFontOversampling = o.TextScale > 1;
            device.SetRenderTarget(target0); // Gum reads the canvas size from the bound target's viewport at Initialize
            service.Initialize(device, Path.Combine(o.ProjectDir, o.Gumx));
            device.SetRenderTarget(null);
            SystemManagers.Default.Renderer.Camera.Zoom = o.Zoom;
            service.CanvasWidth = o.CanvasW;
            service.CanvasHeight = o.CanvasH;
            service.Root.UpdateLayout();
            foreach (var s in o.Screens)
            {
                using var target = new RenderTarget2D(device, s.Width, s.Height, false, SurfaceFormat.Color, DepthFormat.None);
                ElementSave element = ObjectFinder.Self.GumProjectSave!.Screens.First(x => x.Name == s.Name);
                var gue = element.ToGraphicalUiElement(SystemManagers.Default)!;
                gue.AddToRoot();
                var values = MakeValues();
                if (o.TextScale != o.Zoom && o.TextScale > 1) GumReference.Oversample(gue, o.TextScale);
                // Gum swaps fonts in the frame after a change; two frames settle them before anything is timed.
                for (int i = 0; i < 2; i++) { device.SetRenderTarget(target); device.Clear(Common.Background); service.Draw(); device.SetRenderTarget(null); }

                // A correct render first: the timings mean nothing if Gum drew something else.
                device.SetRenderTarget(target);
                device.Clear(Common.Background);
                service.Draw();
                device.SetRenderTarget(null);
                string shot = Path.Combine(o.OutDir, Path.GetFileName(s.Name) + "-gum-inprocess.png");
                Common.SavePng(device, target, shot);
                if (s.Reference != null)
                {
                    Console.Write($"{s.Name}: Gum.MonoGame in-process vs reference: ");
                    if (Common.Run(Path.Combine(o.Tools, "gum-diff"), new[] { shot, s.Reference, "--tol", "0" }) != 0) failures++;
                }

                Console.WriteLine($"{s.Name}: Gum.MonoGame text set changes the render: " + Differs(device, target,
                    () => { gue.SetProperty(o.TextVar, "12,345"); service.Draw(); },
                    () => { gue.SetProperty(o.TextVar, "98"); service.Draw(); }));
                var c = Measure(device, target, "Gum.MonoGame, unchanged", o, i => service.Draw());
                var d = Measure(device, target, "Gum.MonoGame, text set per frame", o, i =>
                {
                    gue.SetProperty(o.TextVar, values[i & 63]);
                    service.Draw();
                });
                gue.RemoveFromRoot();
                gum[s.Name] = new[] { c, d };
            }
        }

        Console.WriteLine();
        if (o.Zoom != 1 || o.TextScale != 1) Console.WriteLine($"Zoom {o.Zoom:0.####}, text scale {o.TextScale:0.####}");
        Console.WriteLine($"Per-frame CPU, {o.Frames} frames after {o.Warmup} warm-up, microseconds (alloc = managed bytes per frame in the timed region):");
        Console.WriteLine();
        Console.WriteLine("| Screen | Case | median | p95 | mean | alloc B/frame (max) |");
        Console.WriteLine("|---|---|---:|---:|---:|---:|");
        foreach (var s in o.Screens)
            foreach (var st in gk[s.Name].Concat(gum[s.Name]))
                Console.WriteLine($"| {s.Name} | {st.Label} | {st.MedianUs:F1} | {st.P95Us:F1} | {st.MeanUs:F1} | {st.AllocPerFrame:F0} ({st.AllocMax}) |");
        bool gkAlloc = gk.Values.SelectMany(x => x).Any(x => x.AllocMax != 0);
        Console.WriteLine();
        Console.WriteLine(gkAlloc ? "GabKit.Mono allocates in the frame path" : "GabKit.Mono: 0 allocated bytes in every measured frame");
        return failures == 0 && !gkAlloc ? 0 : 1;
    }

    /// <summary>True when the two draws render different pixels (guards against a set that silently does nothing).</summary>
    static bool Differs(GraphicsDevice device, RenderTarget2D target, Action drawA, Action drawB)
    {
        var a = Render(device, target, drawA);
        var b = Render(device, target, drawB);
        return !a.AsSpan().SequenceEqual(b);
    }

    static Color[] Render(GraphicsDevice device, RenderTarget2D target, Action draw)
    {
        device.SetRenderTarget(target);
        device.Clear(Common.Background);
        draw();
        device.SetRenderTarget(null);
        var px = new Color[target.Width * target.Height];
        target.GetData(px);
        return px;
    }

    static string[] MakeValues()
    {
        var v = new string[64];
        for (int i = 0; i < v.Length; i++) v[i] = (10_000 + i * 37).ToString("N0");
        return v;
    }

    static Stats Measure(GraphicsDevice device, RenderTarget2D target, string label, Options o, Action<int> frame)
    {
        var one = new Color[1];
        var corner = new Rectangle(0, 0, 1, 1);
        var times = new double[o.Frames];
        long alloc = 0, allocMax = 0;
        GC.Collect();
        for (int i = 0; i < o.Warmup + o.Frames; i++)
        {
            device.SetRenderTarget(target);
            device.Clear(Common.Background);
            long a0 = GC.GetAllocatedBytesForCurrentThread();
            long t0 = Stopwatch.GetTimestamp();
            frame(i);
            long t1 = Stopwatch.GetTimestamp();
            long a1 = GC.GetAllocatedBytesForCurrentThread();
            device.SetRenderTarget(null);
            target.GetData(0, corner, one, 0, 1); // waits for the GPU
            if (i < o.Warmup) continue;
            times[i - o.Warmup] = (t1 - t0) * 1e6 / Stopwatch.Frequency;
            alloc += a1 - a0;
            allocMax = Math.Max(allocMax, a1 - a0);
        }
        double mean = times.Average();
        Array.Sort(times);
        return new Stats(label, times[times.Length / 2], times[(int)(times.Length * 0.95)], mean, (double)alloc / o.Frames, allocMax);
    }
}
