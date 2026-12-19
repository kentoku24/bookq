using System;
using System.Collections.Generic;
using System.Linq;

public enum ReaderPageMode {
    Single,
    Spread
}

public struct PageRef : IEquatable<PageRef> {
    public string name;
    public string folder;
    public bool isSpacer;
    public PageRef(string name, string folder, bool isSpacer = false) {
        this.name = name; this.folder = folder; this.isSpacer = isSpacer;
    }
    public static PageRef Spacer => new("__spacer__", "", true);
    public bool Equals(PageRef other) => name == other.name && folder == other.folder && isSpacer == other.isSpacer;
}

public sealed class ReaderChapter {
    public string name;
    public string fullPath;
    public List<PageRef> images = new();
    public ReaderChapter(string name, string fullPath, List<PageRef> images) {
        this.name = name; this.fullPath = fullPath; this.images = images ?? new List<PageRef>();
    }
}

public static class BrowseRules {
    public static string FullPath(string parent, string name) => string.IsNullOrEmpty(parent) ? name : parent + "/" + name;
    public static bool HasOnlyImages(TreeNode node) => node?.children != null && node.children.Count > 0 && node.children.All(c => c.IsImage);
    public static bool HasImages(TreeNode node) => node?.children != null && node.children.Any(c => c.IsImage);
    public static bool IsMixed(TreeNode node) => HasImages(node) && !HasOnlyImages(node);

    public static TreeNode NodeAt(string path, List<TreeNode> roots) {
        if (string.IsNullOrEmpty(path) || roots == null) return null;
        foreach (var node in roots) if (node.name == path) return node;
        foreach (var node in roots) {
            var full = node.name;
            if (path.StartsWith(full + "/", StringComparison.Ordinal)) {
                var found = Find(path, node.children ?? new List<TreeNode>(), full);
                if (found != null) return found;
            }
        }
        return null;
    }

    private static TreeNode Find(string path, List<TreeNode> nodes, string parent) {
        foreach (var node in nodes) {
            var full = parent + "/" + node.name;
            if (full == path) return node;
            if (path.StartsWith(full + "/", StringComparison.Ordinal)) {
                var found = Find(path, node.children ?? new List<TreeNode>(), full);
                if (found != null) return found;
            }
        }
        return null;
    }

    public static string LeafName(string path) {
        var idx = (path ?? "").LastIndexOf('/');
        return idx < 0 ? path : path[(idx + 1)..];
    }
}

public sealed class ReaderWork {
    public string clickedPath;
    public List<PageRef> images = new();
    public List<ReaderChapter> chapters = new();
    public List<int> boundaries = new();
    public List<int> globalToReal = new();
    public int realCount;
    public List<List<int>> spreads = new();
    public List<int> idxToSpread = new();
    public ReaderPageMode pageMode;
    public bool IsCrossChapter => chapters.Count > 1;

    public static List<(TreeNode node, string path)> SiblingLeaves(string path, List<TreeNode> roots) {
        if ((path ?? "").Split('/').Length - 1 < 2) return null;
        return Walk(roots ?? new List<TreeNode>(), "");

        List<(TreeNode, string)> Walk(List<TreeNode> nodes, string parent) {
            foreach (var n in nodes.Where(x => x.IsFolder)) {
                var full = BrowseRules.FullPath(parent, n.name);
                foreach (var c in n.children ?? new List<TreeNode>()) {
                    if (full + "/" + c.name == path) {
                        return (n.children ?? new List<TreeNode>())
                            .Select(x => (x, full + "/" + x.name)).ToList();
                    }
                }
                var nested = Walk(n.children ?? new List<TreeNode>(), full);
                if (nested != null) return nested;
            }
            return null;
        }
    }

    public static (List<ReaderChapter> list, bool cross) ChaptersFor(string path, List<TreeNode> roots) {
        var siblings = SiblingLeaves(path, roots) ?? new List<(TreeNode node, string path)>();
        var leaves = siblings.Where(s => s.node.IsFolder && BrowseRules.HasOnlyImages(s.node)).ToList();
        var selfNode = BrowseRules.NodeAt(path, roots);
        var isSelfMixed = selfNode != null && BrowseRules.IsMixed(selfNode);
        var cross = leaves.Count > 1 && !isSelfMixed;
        if (cross) {
            var list = leaves.Select(sib => new ReaderChapter(
                sib.node.name,
                sib.path,
                (sib.node.children ?? new List<TreeNode>()).Where(c => c.IsImage)
                    .Select(c => new PageRef(c.name, sib.path)).ToList())).ToList();
            return (list, true);
        }
        var leafName = BrowseRules.LeafName(path);
        if (selfNode != null && (BrowseRules.HasOnlyImages(selfNode) || isSelfMixed)) {
            var imgs = (selfNode.children ?? new List<TreeNode>()).Where(c => c.IsImage)
                .Select(c => new PageRef(c.name, path)).ToList();
            return (new List<ReaderChapter> { new(leafName, path, imgs) }, false);
        }
        return (new List<ReaderChapter> { new(leafName, path, new List<PageRef>()) }, false);
    }

    public static ReaderWork Assemble(string clickedPath, List<ReaderChapter> chapters, ReaderPageMode pageMode, int spreadOffset) {
        var images = new List<PageRef>();
        var boundaries = new List<int>();
        if (chapters.Count > 1) {
            foreach (var ch in chapters) {
                boundaries.Add(images.Count);
                images.AddRange(ch.images);
            }
            var spreadOff = pageMode == ReaderPageMode.Spread ? spreadOffset : 0;
            for (var c = 0; c < chapters.Count; c++) {
                var startIdx = boundaries[c];
                var pad = (startIdx - spreadOff + 2) % 2;
                if (pad > 0) {
                    images.Insert(boundaries[c], PageRef.Spacer);
                    for (var j = c + 1; j < boundaries.Count; j++) boundaries[j] += pad;
                    boundaries[c] += pad;
                }
            }
        } else {
            images = new List<PageRef>(chapters.FirstOrDefault()?.images ?? new List<PageRef>());
            boundaries = new List<int> { 0 };
        }

        var g2r = new List<int>();
        var spacerCount = 0;
        for (var g = 0; g < images.Count; g++) {
            if (images[g].isSpacer) { g2r.Add(-1); spacerCount++; }
            else g2r.Add(g - spacerCount);
        }
        var work = new ReaderWork {
            clickedPath = clickedPath,
            images = images,
            chapters = chapters,
            boundaries = boundaries,
            globalToReal = g2r,
            realCount = images.Count - spacerCount,
            pageMode = pageMode
        };
        return work.RebuildSpreads(spreadOffset);
    }

    private static List<List<int>> SpreadGroups(int n, int offset) {
        var groups = new List<List<int>>();
        var i = 0;
        while (i < offset && i < n) { groups.Add(new List<int> { i }); i++; }
        while (i < n) {
            var g = i + 1 < n ? new List<int> { i, i + 1 } : new List<int> { i };
            groups.Add(g);
            i += g.Count;
        }
        return groups;
    }

    public ReaderWork RebuildSpreads(int offset) {
        var n = images.Count;
        var groups = pageMode == ReaderPageMode.Spread
            ? SpreadGroups(n, offset)
            : Enumerable.Range(0, n).Select(i => new List<int> { i }).ToList();
        var newSpreads = new List<List<int>>();
        var i2s = Enumerable.Repeat(-1, n).ToList();
        foreach (var g in groups) {
            var pages = g.Where(p => !images[p].isSpacer).ToList();
            if (pages.Count == 0) continue;
            var s = newSpreads.Count;
            foreach (var p in pages) i2s[p] = s;
            newSpreads.Add(pages);
        }
        spreads = newSpreads;
        idxToSpread = i2s;
        return this;
    }

    public int SpreadOf(int idx) {
        if (idx < 0 || idx >= idxToSpread.Count) return 0;
        return Math.Max(0, idxToSpread[idx]);
    }

    public bool ChapterStartSpread(int spreadIndex) {
        if (spreadIndex < 0 || spreadIndex >= spreads.Count || spreads[spreadIndex].Count == 0) return false;
        var first = spreads[spreadIndex][0];
        var at = boundaries.IndexOf(first);
        return at > 0;
    }

    public (int chapterIdx, string name, int localIdx) ChapterInfoAt(int globalIdx) {
        var ci = 0;
        if (boundaries.Count > 1) {
            for (var i = 1; i < boundaries.Count; i++) if (globalIdx >= boundaries[i]) ci = i;
        }
        var b = ci < boundaries.Count ? boundaries[ci] : 0;
        var name = ci < chapters.Count ? chapters[ci].name : "";
        return (ci, name, globalIdx - b);
    }
}

public static class PageTurnMath {
    public const float DecideDistance = 12f;
    public const float EdgeRubber = 0.35f;
    public const float CommitPredictedFrac = 0.5f;
    public const float CommitDistanceCap = 70f;
    public const float OvershootDamping = 0.3f;
    public const float ChaseSpreadsPerSecond = 12f;
    public const int FastPageWidth = 1600;

    public static int? DragDirection(float dx, float dy) {
        var ax = Math.Abs(dx); var ay = Math.Abs(dy);
        if (ax <= DecideDistance || ax <= ay) return null;
        return dx > 0 ? 1 : -1;
    }

    public static float DragDelta(float dx, float viewWidth) {
        if (viewWidth <= 0) return 0;
        var p = dx / viewWidth;
        var a = Math.Abs(p);
        var mag = a <= 1 ? a : 1 + (a - 1) * OvershootDamping;
        return p < 0 ? -mag : mag;
    }

    public static float RangeClamp(float p, int lo, int hi) {
        var l = lo; var h = Math.Max(hi, lo);
        if (p < l) return l + (p - l) * EdgeRubber;
        if (p > h) return h + (p - h) * EdgeRubber;
        return p;
    }

    public static int? CommitDirection(float translation, float predicted, float viewWidth) {
        if (viewWidth <= 0) return null;
        if (Math.Abs(predicted) >= viewWidth * CommitPredictedFrac) return predicted > 0 ? 1 : -1;
        if (Math.Abs(translation) >= Math.Min(viewWidth * 0.10f, CommitDistanceCap)) return translation > 0 ? 1 : -1;
        return null;
    }
}
