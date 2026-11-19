using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Xna.Framework;
using Microsoft.Xna.Framework.Graphics;

namespace GabKit.Mono;

/// <summary>
/// Texture loading that matches Gum.MonoGame, for the <c>loadTexture</c> callback of <see cref="GumProject.Load"/>:
/// `Texture2D.FromStream` (straight alpha, as Gum's non-premultiplied pipeline), then Gum's load-time edge bleed
/// (<c>BleedTransparentTextureEdgesOnLoad</c>, on by default regardless of the filter): each fully transparent texel
/// takes the mean RGB of its visible 8-neighbours and keeps alpha 0. It is invisible under point sampling and decides
/// the colour of anti-aliased edges under linear sampling. Apply it to font pages too.
/// </summary>
public static class GumTextures
{
    public static Texture2D Load(GraphicsDevice device, Stream stream, bool bleedTransparentEdges = true)
    {
        Texture2D texture = Texture2D.FromStream(device, stream);
        if (bleedTransparentEdges && texture.Format == SurfaceFormat.Color)
        {
            var pixels = new Color[texture.Width * texture.Height];
            texture.GetData(pixels);
            BleedTransparentEdges(MemoryMarshal.AsBytes(pixels.AsSpan()), texture.Width, texture.Height);
            texture.SetData(pixels);
        }
        return texture;
    }

    /// <summary>Gum's RgbaPixels.BleedTransparentEdges: one pass over a snapshot, integer mean, alpha kept at 0.</summary>
    public static void BleedTransparentEdges(Span<byte> rgba, int width, int height)
    {
        if (width <= 0 || height <= 0) return;
        byte[] source = rgba.ToArray();
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
            {
                int index = ((y * width) + x) * 4;
                if (source[index + 3] != 0) continue;
                int r = 0, g = 0, b = 0, count = 0;
                for (int dy = -1; dy <= 1; dy++)
                {
                    int ny = y + dy;
                    if (ny < 0 || ny >= height) continue;
                    for (int dx = -1; dx <= 1; dx++)
                    {
                        if (dx == 0 && dy == 0) continue;
                        int nx = x + dx;
                        if (nx < 0 || nx >= width) continue;
                        int nb = ((ny * width) + nx) * 4;
                        if (source[nb + 3] != 0)
                        {
                            r += source[nb]; g += source[nb + 1]; b += source[nb + 2];
                            count++;
                        }
                    }
                }
                if (count > 0)
                {
                    rgba[index] = (byte)(r / count);
                    rgba[index + 1] = (byte)(g / count);
                    rgba[index + 2] = (byte)(b / count);
                }
            }
    }
}
