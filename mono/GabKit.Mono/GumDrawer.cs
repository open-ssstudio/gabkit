using System;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;

namespace GabKit.Mono;

/// <summary>
/// Executes a <see cref="GumTree"/>'s draw list with <see cref="SpriteBatch"/>, the way Gum.MonoGame submits it
/// (docs/gum-runtime.md, Renderer): point (or linear) sampling with clamp, <see cref="BlendState.NonPremultiplied"/>, and every
/// sprite snapped like Gum's SpriteRenderer at the camera zoom the drawer is given (SideSnapping for sprites, size snapping
/// for text glyphs, the clip rectangles rounded in screen space). Make one per <see cref="GraphicsDevice"/>; it holds the
/// render states and the scissor stack, and allocates nothing per frame once the stack has grown to the tree's clip depth.
/// </summary>
public sealed class GumDrawer
{
    /// <summary>
    /// The sampler of every draw: <see cref="SamplerState.PointClamp"/> by default; set <see cref="SamplerState.LinearClamp"/>
    /// for a project whose .gumx says <c>&lt;TextureFilter&gt;Linear&lt;/TextureFilter&gt;</c> (Gum clamps either way).
    /// </summary>
    public SamplerState Sampler { get; set; } = SamplerState.PointClamp;

    // Gum's `scissorTestDisabled` is a default RasterizerState (counter-clockwise culling); `scissorTestEnabled` turns
    // culling off and the scissor test on. Instances are per drawer because a state binds to one device.
    readonly RasterizerState unclipped = new() { CullMode = CullMode.CullCounterClockwiseFace, ScissorTestEnable = false };
    readonly RasterizerState clipped = new() { CullMode = CullMode.None, ScissorTestEnable = true };

    /// <summary>Intersected clip rectangles in target pixels, [x0, y0, x1, y1] per level.</summary>
    int[] stack = new int[4 * 8];
    int depth;
    float zoom = 1;

    /// <summary>`GlyphTieBreakBiasInScreenPixels` of Gum's SpriteRenderer.</summary>
    const float GlyphTieBreakBias = 1f / 64f;

    /// <summary>
    /// Updates <paramref name="tree"/> for the canvas size and draws it into the current render target (or back buffer) as
    /// Gum.MonoGame does with <c>Camera.Zoom = zoom</c>: the target is <paramref name="canvasW"/> * <paramref name="zoom"/>
    /// pixels wide (the camera's client rectangle is the target), canvas point p lands on target pixel p * zoom, and sprite
    /// and glyph edges snap to that grid by Gum's rules. Pair a zoom above 1 with <see cref="GumTree.SetTextScale"/> for
    /// crisp text. Begins and ends the batch itself, more than once when the list clips: the batch must not be open on
    /// entry, and is ended on return. The device's scissor rectangle is restored. Returns the tree's `changed` flag.
    /// </summary>
    public bool Draw(GumTree tree, SpriteBatch batch, float canvasW, float canvasH, float zoom = 1f) =>
        DrawRange(tree, batch, canvasW, canvasH, zoom, 0, -1);

    /// <summary>
    /// <see cref="Draw(GumTree, SpriteBatch, float, float, float)"/> for the commands <c>[start, end)</c> of the tree's list
    /// only (see <see cref="GumTree.CommandRange"/>: a node's subtree is one range), so a host can draw its own sprites
    /// between two parts of a screen. It updates the tree, then begins and ends the batch itself, like the full draw
    /// (<c>0..count</c>, which gives the same pixels). The range must not split a clip: it throws
    /// <see cref="InvalidOperationException"/> when it starts or ends inside a scissor push/pop pair, and
    /// <see cref="ArgumentOutOfRangeException"/> when it is not within the list.
    /// </summary>
    public bool Draw(GumTree tree, SpriteBatch batch, float canvasW, float canvasH, float zoom, int start, int end)
    {
        if (end < 0) throw new ArgumentOutOfRangeException(nameof(end), end, "end must not be negative");
        return DrawRange(tree, batch, canvasW, canvasH, zoom, start, end);
    }

    /// <summary>`end` of -1 is the whole list.</summary>
    unsafe bool DrawRange(GumTree tree, SpriteBatch batch, float canvasW, float canvasH, float zoom, int start, int end)
    {
        if (!(zoom > 0) || !float.IsFinite(zoom)) throw new ArgumentOutOfRangeException(nameof(zoom), zoom, "zoom must be finite and positive");
        this.zoom = zoom;
        tree.SetZoom(zoom);
        bool changed = tree.Update(canvasW, canvasH);
        ReadOnlySpan<gk_gum_cmd> all = tree.Commands;
        if (end < 0) end = all.Length;
        if (start < 0 || start > end || end > all.Length)
            throw new ArgumentOutOfRangeException(nameof(start), $"range [{start}, {end}) is not within the {all.Length} commands of the list");
        if (start != 0 || end != all.Length) CheckClipBalance(all, start, end);
        if (start == end) return changed;
        ReadOnlySpan<gk_gum_cmd> cmds = all.Slice(start, end - start);

        Texture2D[] textures = tree.Project.Textures;
        GraphicsDevice device = batch.GraphicsDevice;
        Rectangle savedScissor = device.ScissorRectangle;
        Viewport vp = device.Viewport;
        // Gum's camera matrix in TopLeft mode: Translation(-x, -y, 0) * Scale(zoom, zoom, 1), x = y = 0.
        Matrix transform = Matrix.CreateScale(zoom, zoom, 1);
        depth = 0;
        // One bad command must not leave the batch open or the device scissor changed for later frames.
        try
        {
            Begin(batch, transform, clipped: false);
            for (int i = 0; i < cmds.Length; i++)
            {
                ref readonly gk_gum_cmd c = ref cmds[i];
                switch (c.kind)
                {
                    case gk_gum_cmd_kind.quad:
                        if (c.glyph_scale != 0)
                            Glyph(batch, textures[c.texture], in c);
                        else
                            Sprite(batch, textures[c.texture], c.src.x, c.src.y, c.src.width, c.src.height,
                                c.dst.x, c.dst.y, c.dst.width, c.dst.height, c.tint);
                        break;
                    case gk_gum_cmd_kind.nine_slice:
                        NineSlice(batch, textures[c.texture], in c);
                        break;
                    case gk_gum_cmd_kind.scissor_push:
                        Push(c.dst, vp);
                        ApplyScissor(batch, device, transform);
                        break;
                    case gk_gum_cmd_kind.scissor_pop:
                        if (depth == 0) throw new InvalidOperationException("unbalanced scissor_pop in the draw list");
                        depth--;
                        if (depth > 0) ApplyScissor(batch, device, transform);
                        else { End(batch); Begin(batch, transform, clipped: false); }
                        break;
                }
            }
        }
        finally
        {
            if (open) End(batch);
            device.ScissorRectangle = savedScissor;
            depth = 0;
        }
        return changed;
    }

    /// <summary>Throws when `[start, end)` starts or ends inside a scissor push/pop pair (no allocation).</summary>
    static void CheckClipBalance(ReadOnlySpan<gk_gum_cmd> all, int start, int end)
    {
        int depth = 0;
        for (int i = 0; i < end; i++)
        {
            gk_gum_cmd_kind k = all[i].kind;
            if (k == gk_gum_cmd_kind.scissor_push) depth++;
            else if (k == gk_gum_cmd_kind.scissor_pop) depth--;
            if (i == start - 1 && depth != 0)
                throw new InvalidOperationException($"command range starts at {start}, inside a clip");
        }
        if (start == 0 && depth < 0) throw new InvalidOperationException("unbalanced scissor_pop in the draw list");
        if (depth != 0) throw new InvalidOperationException($"command range ends at {end}, inside a clip");
    }

    bool open;

    void End(SpriteBatch batch)
    {
        open = false; // cleared first: a throwing End is not retried by Draw's finally
        batch.End();
    }

    void Begin(SpriteBatch batch, in Matrix transform, bool clipped)
    {
        BeginBatch(batch, transform, clipped);
        open = true;
    }

    void BeginBatch(SpriteBatch batch, in Matrix transform, bool clipped) =>
        batch.Begin(SpriteSortMode.Deferred, BlendState.NonPremultiplied, Sampler, null,
            clipped ? this.clipped : unclipped, null, transform);

    // Round half away from zero, like Gum's MathFunctions.RoundToInt (and Zig's @round).
    static float Round(float v) => MathF.Round(v, MidpointRounding.AwayFromZero);

    /// <summary>`SpriteRenderer.IsNearWholeNumber`.</summary>
    static bool NearWhole(float v) => MathF.Abs(Round(v) - v) < .01f;

    /// <summary>
    /// One sprite through Gum's two stages, in f32 like Gum. <c>Sprite.Render</c> turns the destination size into a scale
    /// (<c>w / (ratio * textureWidth)</c>, ratio = sourceWidth / textureWidth); <see cref="Submit"/> (SideSnapping) then
    /// snaps the sides and hands SpriteBatch <c>scale = roundedSize / sourceSize</c>, which draws <c>sourceSize * scale</c>.
    /// The round trips decide which side an exact .5 lands on and which texel a pixel-centre tie picks when a sprite is
    /// minified.
    /// </summary>
    void Sprite(SpriteBatch batch, Texture2D tex, float sx, float sy, float sw, float sh,
        float px, float py, float w, float h, gk_gum_color tint)
    {
        if (sw <= 0 || sh <= 0) return;
        int isw = (int)MathF.Round(sw), ish = (int)MathF.Round(sh);
        float ratioW = isw / (float)tex.Width;
        float ratioH = ish / (float)tex.Height;
        float scaleX = w / (ratioW * tex.Width);
        float scaleY = h / (ratioH * tex.Height);
        Submit(batch, tex, (int)MathF.Round(sx), (int)MathF.Round(sy), isw, ish, px, py, scaleX, scaleY, tint, glyph: false);
    }

    /// <summary>A text glyph: <c>BitmapFont.DrawTextLines</c> hands SpriteRenderer the origin and the one font scale.</summary>
    void Glyph(SpriteBatch batch, Texture2D tex, in gk_gum_cmd c)
    {
        int sw = (int)MathF.Round(c.src.width), sh = (int)MathF.Round(c.src.height);
        if (sw <= 0 || sh <= 0) return;
        // Preserve Gum's original scale arithmetic when the destination has that same width or height.
        float scaleX = c.dst.width == sw * c.glyph_scale ? c.glyph_scale : c.dst.width / sw;
        float scaleY = c.dst.height == sh * c.glyph_scale ? c.glyph_scale : c.dst.height / sh;
        Submit(batch, tex, (int)MathF.Round(c.src.x), (int)MathF.Round(c.src.y), sw, sh, c.dst.x, c.dst.y,
            scaleX, scaleY, c.tint, glyph: true);
    }

    /// <summary>
    /// <c>SpriteRenderer.Draw</c> at <see cref="zoom"/> (no rotation, no pixel-perfect offset): whole-number scales snap
    /// the origin and the size (sprites by their sides, glyphs by their size); any other scale snaps only a glyph's
    /// origin, its bottom edge and a small tie-break bias, and sprites draw as given.
    /// </summary>
    void Submit(SpriteBatch batch, Texture2D tex, int sx, int sy, int sw, int sh, float px, float py,
        float scaleX, float scaleY, gk_gum_color tint, bool glyph)
    {
        float z = zoom;
        // Extreme finite transforms can overflow the command or the projection to screen pixels.
        if (!float.IsFinite((MathF.Abs(px) + MathF.Abs(sw * scaleX)) * z) ||
            !float.IsFinite((MathF.Abs(py) + MathF.Abs(sh * scaleY)) * z)) return;
        bool whole = NearWhole(z);
        if (!whole && scaleX == scaleY) whole = NearWhole(z * scaleX);
        if (whole || glyph)
        {
            float x = Round(px * z) / z;
            float y = Round(py * z) / z;
            if (!whole)
            {
                float worldH = sh * scaleY;
                y = Round((py + worldH) * z) / z - worldH;
                x += GlyphTieBreakBias / z;
                y += GlyphTieBreakBias / z;
            }
            if (whole)
            {
                float worldW = sw * scaleX;
                float worldH = sh * scaleY;
                float rw, rh;
                if (glyph)
                {
                    rw = Round(worldW * z) / z;
                    rh = Round(worldH * z) / z;
                }
                else
                {
                    rw = Round((px + worldW) * z) / z - x;
                    rh = Round((py + worldH) * z) / z - y;
                }
                scaleX = rw / sw;
                scaleY = rh / sh;
            }
            px = x;
            py = y;
        }
        if (!float.IsFinite(px) || !float.IsFinite(py) || !float.IsFinite(scaleX) || !float.IsFinite(scaleY)) return;
        batch.Draw(tex, new Vector2(px, py), new Rectangle(sx, sy, sw, sh),
            new Color(tint.r, tint.g, tint.b, tint.a), 0f, Vector2.Zero, new Vector2(scaleX, scaleY), SpriteEffects.None, 0f);
    }

    /// <summary>
    /// Nine sprite pieces laid out like Gum's NineSlice (RefreshSourceRectangles, NineSliceBorders, Render), in f32. Per
    /// axis, a length under two scaled borders shrinks the destination border to half the length and the source border to
    /// <c>min(full, round(length / (2 * scale)))</c> (the two axes shrink independently); the middle is
    /// <c>max(0, length - border - border)</c>; the far pieces sit at <c>border + middle</c> from the near edge. A bottom
    /// row of an odd-height nine-slice no taller than two full borders takes one source row less.
    /// </summary>
    void NineSlice(SpriteBatch batch, Texture2D tex, in gk_gum_cmd n)
    {
        gk_rect s = n.src, d = n.dst;
        if (!float.IsFinite(n.dst_border) || !float.IsFinite(d.width) || !float.IsFinite(d.height)) return;
        int full = (int)MathF.Round(n.border);
        int usedW = (int)MathF.Round(s.width), usedH = (int)MathF.Round(s.height);
        float scale = n.border == 0 ? 0 : n.dst_border / n.border;
        Axis(full, scale, n.dst_border, d.width, out float dbx, out int sbx);
        Axis(full, scale, n.dst_border, d.height, out float dby, out int sby);
        int sbBottom = sby;
        if (d.height <= full * 2 && d.height % 2 == 1) sbBottom--;

        float midW = MathF.Max(0, d.width - dbx - dbx);
        float midH = MathF.Max(0, d.height - dby - dby);
        Span<float> dx = stackalloc float[3] { d.x, d.x + dbx, d.x + (dbx + midW) };
        Span<float> dy = stackalloc float[3] { d.y, d.y + dby, d.y + (dby + midH) };
        Span<float> dw = stackalloc float[3] { dbx, midW, dbx };
        Span<float> dh = stackalloc float[3] { dby, midH, dby };
        Span<float> sx = stackalloc float[3] { s.x, s.x + sbx, s.x + usedW - sbx };
        Span<float> sy = stackalloc float[3] { s.y, s.y + sby, s.y + usedH - sbBottom };
        Span<float> sw = stackalloc float[3] { sbx, usedW - full * 2, sbx };
        Span<float> sh = stackalloc float[3] { sby, usedH - full * 2, sbBottom };
        for (int j = 0; j < 3; j++)
            for (int i = 0; i < 3; i++)
            {
                if (dw[i] <= 0 || dh[j] <= 0 || sw[i] <= 0 || sh[j] <= 0) continue;
                Sprite(batch, tex, sx[i], sy[j], sw[i], sh[j], dx[i], dy[j], dw[i], dh[j], n.tint);
            }
    }

    /// <summary>NineSliceBorders.ComputeAxis for equal near and far scales: destination border and shared source border.</summary>
    static void Axis(int full, float scale, float dstBorder, float length, out float dest, out int source)
    {
        float sum = scale + scale;
        if (length < 0) length = 0;
        float scaledLength = length * scale;
        dest = full * sum > length ? (float.IsFinite(scaledLength) ? scaledLength / sum : length * 0.5f) : dstBorder;
        source = sum == 0 ? (length > 0 ? full : 0) : (int)MathF.Min(full, Round(length / sum));
    }

    /// <summary>
    /// Pushes the clip `r` (canvas pixels) as Gum's <c>GetScissorRectangleFor</c> makes it: both corners through the camera
    /// matrix, offset by the viewport's corner (<c>Camera.WorldToScreen</c> adds <c>ClientLeft</c>/<c>ClientTop</c>, which
    /// <c>Renderer.Draw</c> sets from <c>Viewport.X</c>/<c>Y</c>: sprites draw relative to the viewport, a scissor rectangle is in
    /// target pixels) and rounded to whole pixels, clamped to the viewport, then intersected with the level below
    /// (<c>Rectangle.Intersect</c>: no overlap is the empty rectangle at the origin).
    /// </summary>
    void Push(gk_rect r, Viewport vp)
    {
        int minX = vp.X, maxX = vp.X + vp.Width, minY = vp.Y, maxY = vp.Y + vp.Height;
        int x0 = ClipEdge(r.x * zoom + minX, minX, maxX);
        int y0 = ClipEdge(r.y * zoom + minY, minY, maxY);
        int x1 = ClipEdge((r.x + r.width) * zoom + minX, minX, maxX);
        int y1 = ClipEdge((r.y + r.height) * zoom + minY, minY, maxY);
        int w = Math.Max(0, x1 - x0), h = Math.Max(0, y1 - y0);
        x1 = x0 + w;
        y1 = y0 + h;
        if (depth > 0)
        {
            int p = (depth - 1) * 4;
            int ix0 = Math.Max(x0, stack[p]), iy0 = Math.Max(y0, stack[p + 1]);
            int ix1 = Math.Min(x1, stack[p + 2]), iy1 = Math.Min(y1, stack[p + 3]);
            if (ix1 >= ix0 && iy1 >= iy0) { x0 = ix0; y0 = iy0; x1 = ix1; y1 = iy1; }
            else x0 = y0 = x1 = y1 = 0;
        }
        if ((depth + 1) * 4 > stack.Length) Array.Resize(ref stack, stack.Length * 2);
        int q = depth * 4;
        stack[q] = x0; stack[q + 1] = y0; stack[q + 2] = x1; stack[q + 3] = y1;
        depth++;
    }

    static int ClipEdge(float v, int min, int max) =>
        float.IsNaN(v) ? min : (int)Math.Clamp(Round(v), min, max);

    /// <summary>Restarts the batch with the top clip as the device scissor rectangle.</summary>
    void ApplyScissor(SpriteBatch batch, GraphicsDevice device, in Matrix transform)
    {
        int p = (depth - 1) * 4;
        End(batch);
        device.ScissorRectangle = new Rectangle(stack[p], stack[p + 1], stack[p + 2] - stack[p], stack[p + 3] - stack[p + 1]);
        Begin(batch, transform, clipped: true);
    }
}
