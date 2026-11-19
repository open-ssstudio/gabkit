using System;
using System.Text;

namespace GabKit.Mono;

/// <summary>A node of a <see cref="GumTree"/>: <c>default</c> is the root. Valid for the life of the tree.</summary>
public readonly struct GumNode : IEquatable<GumNode>
{
    internal readonly uint Id;
    internal GumNode(uint id) => Id = id;

    public static GumNode Root => default;

    /// <summary>Creates a node from a baked id for generated bindings. Validate the binding against its tree first.</summary>
    public static GumNode FromId(uint id) => new(id);
    public bool Equals(GumNode other) => Id == other.Id;
    public override bool Equals(object? obj) => obj is GumNode n && Equals(n);
    public override int GetHashCode() => (int)Id;
}

/// <summary>A rectangle in canvas pixels.</summary>
public readonly record struct GumRect(float X, float Y, float Width, float Height);

/// <summary>
/// One live instance of a screen or component: its variables, layout and draw-list cache. Setting a value is cheap
/// and lazy; layout runs at the next draw. Names and values are converted to UTF-8 on the stack, so no call allocates.
/// </summary>
public sealed unsafe class GumTree : IDisposable
{
    readonly GumProject project;
    ulong handle;
    gk_gum_cmd* cmds;
    int cmdCount;

    internal GumTree(GumProject project, ulong handle, string element)
    {
        this.project = project;
        this.handle = handle;
        Element = element;
        project.TreeCreated();
    }

    public GumProject Project => project;
    internal string Element { get; }
    GumRuntime Rt => project.Runtime;

    ulong Handle
    {
        get
        {
            if (handle == 0) throw new ObjectDisposedException(nameof(GumTree));
            return handle;
        }
    }

    public GumNode Root => GumNode.Root;

    /// <summary>The number of nodes, including the root at id 0.</summary>
    public uint NodeCount
    {
        get
        {
            uint count = 0;
            Rt.Check(GabKitNative.gk_gum_tree_node_count(Rt.Ptr, Handle, &count), "gum tree node count");
            return count;
        }
    }

    /// <summary>The node at a path of instance names ("Title", "Card.Icon"); throws when there is none.</summary>
    public GumNode Find(ReadOnlySpan<char> path)
    {
        if (!TryFind(path, out GumNode node)) Rt.Throw(gk_status.not_found, $"gum find `{path}`");
        return node;
    }

    public bool TryFind(ReadOnlySpan<char> path, out GumNode node)
    {
        Span<byte> stack = stackalloc byte[128];
        Span<byte> pb = Utf8.Buffer(stack, path.Length, out byte[]? rented);
        try
        {
            int n = Encoding.UTF8.GetBytes(path, pb);
            uint id = 0;
            gk_status s;
            fixed (byte* pp = pb) s = GabKitNative.gk_gum_tree_find(Rt.Ptr, Handle, pp, (nuint)n, &id);
            if (s == gk_status.not_found) { node = default; return false; }
            Rt.Check(s, "gum find");
            node = new GumNode(id);
            return true;
        }
        finally { Utf8.Return(rented); }
    }

    public void Set(GumNode node, ReadOnlySpan<char> name, float value)
    {
        Span<byte> stack = stackalloc byte[128];
        Span<byte> nb = Utf8.Buffer(stack, name.Length, out byte[]? rented);
        try
        {
            int n = Encoding.UTF8.GetBytes(name, nb);
            fixed (byte* np = nb) Rt.Check(GabKitNative.gk_gum_set_float(Rt.Ptr, Handle, node.Id, np, (nuint)n, value), "gum set float");
        }
        finally { Utf8.Return(rented); }
    }

    public void Set(GumNode node, ReadOnlySpan<char> name, int value)
    {
        Span<byte> stack = stackalloc byte[128];
        Span<byte> nb = Utf8.Buffer(stack, name.Length, out byte[]? rented);
        try
        {
            int n = Encoding.UTF8.GetBytes(name, nb);
            fixed (byte* np = nb) Rt.Check(GabKitNative.gk_gum_set_int(Rt.Ptr, Handle, node.Id, np, (nuint)n, value), "gum set int");
        }
        finally { Utf8.Return(rented); }
    }

    public void Set(GumNode node, ReadOnlySpan<char> name, bool value)
    {
        Span<byte> stack = stackalloc byte[128];
        Span<byte> nb = Utf8.Buffer(stack, name.Length, out byte[]? rented);
        try
        {
            int n = Encoding.UTF8.GetBytes(name, nb);
            fixed (byte* np = nb) Rt.Check(GabKitNative.gk_gum_set_bool(Rt.Ptr, Handle, node.Id, np, (nuint)n, value ? (byte)1 : (byte)0), "gum set bool");
        }
        finally { Utf8.Return(rented); }
    }

    public void Set(GumNode node, ReadOnlySpan<char> name, ReadOnlySpan<char> value)
    {
        Span<byte> stackN = stackalloc byte[128];
        Span<byte> stackV = stackalloc byte[512];
        Span<byte> nb = Utf8.Buffer(stackN, name.Length, out byte[]? rentedN);
        Span<byte> vb = Utf8.Buffer(stackV, value.Length, out byte[]? rentedV);
        try
        {
            int n = Encoding.UTF8.GetBytes(name, nb);
            int v = Encoding.UTF8.GetBytes(value, vb);
            fixed (byte* np = nb, vp = vb)
                Rt.Check(GabKitNative.gk_gum_set_string(Rt.Ptr, Handle, node.Id, np, (nuint)n, vp, (nuint)v), "gum set string");
        }
        finally { Utf8.Return(rentedN); Utf8.Return(rentedV); }
    }

    public void SetState(GumNode node, ReadOnlySpan<char> category, ReadOnlySpan<char> state)
    {
        Span<byte> stackC = stackalloc byte[128];
        Span<byte> stackS = stackalloc byte[128];
        Span<byte> cb = Utf8.Buffer(stackC, category.Length, out byte[]? rentedC);
        Span<byte> sb = Utf8.Buffer(stackS, state.Length, out byte[]? rentedS);
        try
        {
            int c = Encoding.UTF8.GetBytes(category, cb);
            int s = Encoding.UTF8.GetBytes(state, sb);
            fixed (byte* cp = cb, sp = sb)
                Rt.Check(GabKitNative.gk_gum_set_state(Rt.Ptr, Handle, node.Id, cp, (nuint)c, sp, (nuint)s), "gum set state");
        }
        finally { Utf8.Return(rentedC); Utf8.Return(rentedS); }
    }

    public void SetEnabled(GumNode node, bool enabled) =>
        Rt.Check(GabKitNative.gk_gum_set_enabled(Rt.Ptr, Handle, node.Id, enabled ? (byte)1 : (byte)0), "gum set enabled");

    /// <summary>The topmost node under a canvas point, or null.</summary>
    public GumNode? HitTest(float x, float y)
    {
        uint id = 0;
        gk_status s = GabKitNative.gk_gum_hit_test(Rt.Ptr, Handle, x, y, &id);
        if (s == gk_status.not_found) return null;
        Rt.Check(s, "gum hit test");
        return new GumNode(id);
    }

    public GumRect NodeRect(GumNode node)
    {
        gk_rect r;
        Rt.Check(GabKitNative.gk_gum_node_rect(Rt.Ptr, Handle, node.Id, &r), "gum node rect");
        return new GumRect(r.x, r.y, r.width, r.height);
    }

    /// <summary>
    /// Lays out when anything changed and refreshes the draw list <see cref="GumDrawer"/> executes. Returns false while
    /// nothing changed since the previous update at the same canvas size (the list is then the previous one).
    /// </summary>
    public bool Update(float canvasW, float canvasH)
    {
        gk_gum_frame f;
        Rt.Check(GabKitNative.gk_gum_tree_draw(Rt.Ptr, Handle, canvasW, canvasH, &f), "gum tree draw");
        cmds = f.cmds_ptr;
        cmdCount = (int)f.cmd_count;
        return f.changed != 0;
    }

    /// <summary>
    /// The commands <c>[start, end)</c> of the last <see cref="Update"/>'s list that <paramref name="node"/>'s subtree produced
    /// (itself, its clip, its descendants, in paint order); <c>start == end</c> for a hidden or empty node. Execute a range with
    /// <see cref="GumDrawer.Draw(GumTree, Microsoft.Xna.Framework.Graphics.SpriteBatch, float, float, float, int, int)"/>. An update
    /// that reports no change keeps the previous ranges. Throws when the tree has never been updated. Ask after
    /// <see cref="SetZoom"/> and <see cref="Update"/> in the same frame, before the ranged draws, or a change made this frame
    /// (a set, a zoom) leaves the ranges of the previous list.
    /// </summary>
    public (int start, int end) CommandRange(GumNode node)
    {
        uint b, e;
        Rt.Check(GabKitNative.gk_gum_node_cmd_range(Rt.Ptr, Handle, node.Id, &b, &e), "gum node command range");
        return ((int)b, (int)e);
    }

    /// <summary>Scales and offsets the node's drawn subtree about a fractional pivot in its laid-out rectangle.</summary>
    public void SetPaintTransform(GumNode node, float sx, float sy, float dx = 0, float dy = 0, float pivotX = 0.5f, float pivotY = 0.5f) =>
        Rt.Check(GabKitNative.gk_gum_tree_set_paint_transform(Rt.Ptr, Handle, node.Id, sx, sy, dx, dy, pivotX, pivotY), "gum set paint transform");

    float textScale = 1, zoomSet = 1;

    /// <summary>
    /// Gum's text oversampling: rasterize text at <paramref name="k"/> times its size (Gum.MonoGame does so at the camera
    /// zoom). A text then draws from the FontCache page of size <c>FontSize * max(1, FontScale * k)</c> when the bake
    /// holds it (<c>gum-bake --text-scale k</c>), else from the smallest baked page of the same font above that size, else
    /// from its regular page, with the same layout either way. 1 is off.
    /// </summary>
    public void SetTextScale(float k)
    {
        if (k == textScale) return;
        Rt.Check(GabKitNative.gk_gum_tree_set_text_scale(Rt.Ptr, Handle, k), "gum set text scale");
        textScale = k;
    }

    /// <summary>
    /// The camera zoom <see cref="GumDrawer"/> draws at; glyph positions snap to that screen grid. The drawer sets it
    /// itself; a host calls it only before <see cref="Update"/> + <see cref="CommandRange"/>, so the ranges come from the
    /// list the ranged draws will execute: <c>SetZoom(z); Update(w, h); CommandRange(n); Draw(.., z, 0, end); Draw(.., z, end, CommandRange(Root).end)</c>.
    /// </summary>
    public void SetZoom(float zoom)
    {
        if (zoom == zoomSet) return;
        Rt.Check(GabKitNative.gk_gum_tree_set_zoom(Rt.Ptr, Handle, zoom), "gum set zoom");
        zoomSet = zoom;
    }

    /// <summary>The list of the last <see cref="Update"/>; valid until the next set, update or dispose of this tree.</summary>
    internal ReadOnlySpan<gk_gum_cmd> Commands => new(cmds, cmdCount);

    public void Dispose()
    {
        if (handle == 0) return;
        ulong h = handle;
        handle = 0;
        cmds = null;
        cmdCount = 0;
        project.TreeDestroyed();
        if (Rt.IsDisposed) return; // the runtime freed every tree with itself
        Rt.Check(GabKitNative.gk_gum_tree_destroy(Rt.Ptr, h), "gum tree destroy");
    }
}
