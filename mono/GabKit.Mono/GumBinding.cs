using System;

namespace GabKit.Mono;

/// <summary>Validates generated node bindings before their baked ids are used.</summary>
public static class GumBinding
{
    /// <summary>Checks the bake hash and element name.</summary>
    public static void Check(GumTree tree, ulong hash, string element) => Check(tree, hash, element, 1);

    /// <summary>Checks the bake hash, element name and minimum node count for a generated binding.</summary>
    public static void Check(GumTree tree, ulong hash, string element, uint nodeCount)
    {
        ulong actual = tree.Project.ContentHash;
        if (actual != hash)
            throw new InvalidOperationException($"Gum binding for '{element}' expects bake hash 0x{hash:x16}, but the tree's project has 0x{actual:x16}.");

        uint actualCount = tree.NodeCount;
        if (actualCount < nodeCount)
            throw new InvalidOperationException($"Gum binding for '{element}' requires {nodeCount} nodes, but the tree has {actualCount} (binding hash 0x{hash:x16}, loaded hash 0x{actual:x16}).");

        if (!string.Equals(tree.Element, element, StringComparison.Ordinal))
            throw new InvalidOperationException($"Gum binding for '{element}' received a tree for '{tree.Element}' (binding hash 0x{hash:x16}, loaded hash 0x{actual:x16}).");
    }
}
