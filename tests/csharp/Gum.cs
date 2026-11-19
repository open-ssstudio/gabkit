using System.Text;
using GabKit;
using GabKit.Mono;
using Smoke.Ui;

// Gum runtime through the generated bindings: load the fixture bake (`zig build gum-fixture`), instantiate a screen,
// set a value, read the cached draw list through a span. The fixture screen draws glyph A, glyph B, a sprite and a
// nine-slice (src/abi/gum_fixture.zig).
static unsafe partial class Program
{
    static void Gum()
    {
        var path = Path.Combine(AppContext.BaseDirectory, "gum-fixture.bin");
        if (!File.Exists(path)) { Check(false, "gum fixture bake present (run `zig build gum-fixture`)"); return; }
        byte[] bake = File.ReadAllBytes(path);

        gk_runtime* rt = GabKitNative.gk_runtime_create(null);
        ulong project = 0, tree = 0;
        fixed (byte* bp = bake)
            Eq(gk_status.ok, GabKitNative.gk_gum_project_load(rt, bp, (nuint)bake.Length, &project), "gum project load");
        Eq(gk_status.invalid_argument, GabKitNative.gk_gum_project_load(rt, "junk"u8.AsPtr(), 4, &tree), "gum rejects junk bytes");
        Eq(0UL, tree, "failed load leaves the handle 0");

        uint textures = 0;
        Eq(gk_status.ok, GabKitNative.gk_gum_project_texture_count(rt, project, &textures), "gum texture count");
        Eq(3u, textures, "gum texture count is 3");
        gk_gum_texture tx;
        Eq(gk_status.ok, GabKitNative.gk_gum_project_texture(rt, project, 1, &tx), "gum texture 1");
        Eq("Kit/n.png", Encoding.UTF8.GetString(tx.path_ptr, (int)tx.path_len), "gum texture 1 path");
        Eq(48u, tx.w, "gum texture 1 width");

        Eq(gk_status.ok, GabKitNative.gk_gum_tree_create(rt, project, "S"u8.AsPtr(), 1, &tree), "gum tree create");
        Eq(gk_status.invalid_argument, GabKitNative.gk_gum_project_destroy(rt, project), "gum project refuses destroy with a live tree");
        ulong bad;
        Eq(gk_status.not_found, GabKitNative.gk_gum_tree_create(rt, project, "Nope"u8.AsPtr(), 4, &bad), "gum unknown screen");

        gk_gum_frame f;
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_draw(rt, tree, 540, 960, &f), "gum draw");
        Eq((byte)1, f.changed, "first draw changed");
        var cmds = new ReadOnlySpan<gk_gum_cmd>(f.cmds_ptr, (int)f.cmd_count);
        Eq(4, cmds.Length, "gum command count");
        Eq(gk_gum_cmd_kind.quad, cmds[0].kind, "glyph is a quad");
        Eq(2u, cmds[0].texture, "glyph uses project texture 2 (the font page)");
        Eq(gk_gum_cmd_kind.nine_slice, cmds[3].kind, "last command is the nine-slice");
        Eq(1u, cmds[3].texture, "nine-slice uses project texture 1");
        Check(cmds[3].border > 0 && cmds[3].dst_border > 0, "nine-slice borders");
        float glyphB = cmds[1].dst.x;

        gk_gum_frame f2;
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_draw(rt, tree, 540, 960, &f2), "gum second draw");
        Eq((byte)0, f2.changed, "second draw unchanged");
        Check(f2.cmds_ptr == f.cmds_ptr, "unchanged draw keeps the buffer");

        uint t1;
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_find(rt, tree, "T1"u8.AsPtr(), 2, &t1), "gum find T1");
        Eq(gk_status.ok, GabKitNative.gk_gum_set_string(rt, tree, t1, "Text"u8.AsPtr(), 4, "CDE"u8.AsPtr(), 3), "gum set Text");
        Eq(gk_status.not_found, GabKitNative.gk_gum_set_float(rt, tree, t1, "Bogus"u8.AsPtr(), 5, 1), "gum unknown variable");
        nuint n = 0; byte* eb = stackalloc byte[64];
        n = GabKitNative.gk_last_error(rt, eb, 64);
        Eq("unknown variable `Bogus`", Encoding.UTF8.GetString(eb, (int)n), "gum unknown variable detail");
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_draw(rt, tree, 540, 960, &f), "gum draw after set");
        Eq((byte)1, f.changed, "draw after set changed");
        cmds = new ReadOnlySpan<gk_gum_cmd>(f.cmds_ptr, (int)f.cmd_count);
        Eq(5, cmds.Length, "three glyphs now");
        Check(cmds[2].dst.x != glyphB, "the third glyph sits where B was not");

        Eq(gk_status.invalid_argument, GabKitNative.gk_gum_tree_set_text_scale(rt, tree, 0), "gum text scale 0 rejected");
        Eq(gk_status.invalid_argument, GabKitNative.gk_gum_tree_set_text_scale(rt, tree, float.NaN), "gum text scale NaN rejected");
        Eq(gk_status.invalid_argument, GabKitNative.gk_gum_tree_set_zoom(rt, tree, -1), "gum zoom -1 rejected");
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_set_text_scale(rt, tree, 1), "gum text scale 1 (unchanged)");
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_draw(rt, tree, 540, 960, &f), "gum draw after unchanged text scale");
        Eq((byte)0, f.changed, "unchanged text scale keeps the draw list");
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_set_text_scale(rt, tree, 3), "gum text scale 3");
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_draw(rt, tree, 540, 960, &f), "gum draw after text scale");
        Eq((byte)1, f.changed, "text scale change re-emits");
        cmds = new ReadOnlySpan<gk_gum_cmd>(f.cmds_ptr, (int)f.cmd_count);
        Eq(1f, cmds[0].glyph_scale, "glyph scale is 1 when the fixture has no scaled page");
        Eq(0f, cmds[4].glyph_scale, "nine-slice has no glyph scale");
        Eq(gk_status.ok, GabKitNative.gk_gum_tree_set_text_scale(rt, tree, 1), "gum text scale back to 1");

        uint cb, ce, root = 0;
        Eq(gk_status.ok, GabKitNative.gk_gum_node_cmd_range(rt, tree, root, &cb, &ce), "gum command range of the root");
        Eq(0u, cb, "root range begins at 0");
        Eq(f.cmd_count, ce, "root range ends at the command count");
        Eq(gk_status.ok, GabKitNative.gk_gum_node_cmd_range(rt, tree, t1, &cb, &ce), "gum command range of T1");
        Eq(3u, ce - cb, "T1 owns its three glyphs");
        Eq(gk_status.invalid_argument, GabKitNative.gk_gum_node_cmd_range(rt, tree, 999, &cb, &ce), "gum command range of an unknown node");

        Eq(gk_status.ok, GabKitNative.gk_gum_tree_set_paint_transform(rt, tree, t1, 1.25f, 0.75f, 2, -1, 0.5f, 0.5f), "gum paint transform");

        uint hit;
        Eq(gk_status.ok, GabKitNative.gk_gum_hit_test(rt, tree, 20, 20, &hit), "gum hit test");
        gk_rect r;
        Eq(gk_status.ok, GabKitNative.gk_gum_node_rect(rt, tree, hit, &r), "gum node rect");
        Eq(10f, r.x, "hit node x");
        Eq(50f, r.width, "hit node width");
        Eq(gk_status.not_found, GabKitNative.gk_gum_hit_test(rt, tree, 400, 400, &hit), "gum hit test misses");

        Eq(gk_status.ok, GabKitNative.gk_gum_tree_destroy(rt, tree), "gum tree destroy");
        Eq(gk_status.stale_handle, GabKitNative.gk_gum_tree_draw(rt, tree, 540, 960, &f), "gum draw on a destroyed tree");
        Eq(gk_status.ok, GabKitNative.gk_gum_project_destroy(rt, project), "gum project destroy");
        GabKitNative.gk_runtime_destroy(rt);
        GumTypedBindings();
    }

    static void GumTypedBindings()
    {
        var path = Path.Combine(AppContext.BaseDirectory, "gum-bindings-fixture.bin");
        byte[] bake = File.ReadAllBytes(path);
        using var runtime = new GumRuntime();
        using var project = GumProject.Load(runtime, bake, _ => throw new InvalidOperationException("Unexpected fixture texture"));
        using var tree = project.CreateTree("Bindings");
        var nodes = new BindingsNodes(tree);
        Eq(BindingsNodes.BakeHash, project.ContentHash, "gum binding matches the loaded bake hash");
        Eq(BindingsNodes.NodeCount, tree.NodeCount, "gum binding includes all nodes");
        Eq(tree.Find("Card"), nodes.Card.Node, "gum binding component base id");
        Eq(tree.Find("Card.Label"), nodes.Card.Label, "gum binding nested node id");
        Eq(tree.NodeRect(tree.Find("Play")), tree.NodeRect(nodes.Play), "gum binding node rect");
        Eq(25f, tree.NodeRect(nodes.Play).Width, "gum binding node rect identifies Play");

        try
        {
            GumBinding.Check(tree, BindingsNodes.BakeHash ^ 1, "Bindings");
            Check(false, "gum binding rejects mismatched hash");
        }
        catch (InvalidOperationException ex)
        {
            Check(ex.Message.Contains("Bindings") &&
                  ex.Message.Contains($"{BindingsNodes.BakeHash ^ 1:x16}") &&
                  ex.Message.Contains($"{project.ContentHash:x16}"), "gum binding mismatch reports the element and both hashes");
        }

        using var small = project.CreateTree("Small");
        try
        {
            _ = new BindingsNodes(small);
            Check(false, "gum binding rejects too few nodes");
        }
        catch (InvalidOperationException ex)
        {
            Check(ex.Message.Contains($"requires {BindingsNodes.NodeCount} nodes"), "gum binding reports the required node count");
        }

        try
        {
            GumBinding.Check(tree, BindingsNodes.BakeHash, "Other", BindingsNodes.NodeCount);
            Check(false, "gum binding rejects a different element of the same bake");
        }
        catch (InvalidOperationException ex)
        {
            Check(ex.Message.Contains("'Other'") && ex.Message.Contains("'Bindings'"), "gum binding reports the expected and actual element names");
        }
    }
}
