using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Newtonsoft.Json.Linq;
using NUnit.Framework;
using UnityEngine;

/// Consumes the repository's cross-language conformance vectors. These are
/// intentionally inside the throwaway Unity project rather than adding
/// "csharp" to api/vectors language declarations.
public sealed class ConformanceVectorTests {
    private static string VectorPath(string name) {
        return Path.GetFullPath(Path.Combine(Application.dataPath, "../../../api/vectors", name));
    }

    private static JObject LoadVector(string name) {
        var path = VectorPath(name);
        Assert.IsTrue(File.Exists(path), $"missing vector: {path}");
        return JObject.Parse(File.ReadAllText(path));
    }

    private static TreeNode NodeFromJson(JObject obj) {
        return new TreeNode {
            name = obj.Value<string>("name"),
            type = obj.Value<string>("type"),
            children = obj["children"]?.Type == JTokenType.Array
                ? obj["children"].Select(c => NodeFromJson((JObject)c)).ToList()
                : null,
            thumb = obj.Value<string>("thumb")
        };
    }

    private static List<PageRef> ImagesFromJson(JToken token) {
        return token?.Select(x => new PageRef(
            x.Value<string>("name"),
            x.Value<string>("folder"),
            x.Value<bool?>("isSpacer") ?? false)).ToList() ?? new List<PageRef>();
    }

    private static List<int> Ints(JToken token) => token?.Select(x => x.Value<int>()).ToList() ?? new List<int>();
    private static List<List<int>> IntLists(JToken token) => token?.Select(x => Ints(x)).ToList() ?? new List<List<int>>();

    private static void AssertPageList(List<PageRef> actual, JToken expected, string caseName) {
        Assert.AreEqual(expected.Count(), actual.Count, $"{caseName}: image count");
        for (var i = 0; i < actual.Count; i++) {
            Assert.AreEqual(expected[i].Value<string>("folder") ?? "", actual[i].folder ?? "", $"{caseName}: folder[{i}]");
            Assert.AreEqual(expected[i].Value<string>("name"), actual[i].name, $"{caseName}: name[{i}]");
            Assert.AreEqual(expected[i].Value<bool?>("isSpacer") ?? false, actual[i].isSpacer, $"{caseName}: spacer[{i}]");
        }
    }

    private static void AssertNestedInts(List<List<int>> actual, JToken expected, string label) {
        Assert.AreEqual(expected.Count(), actual.Count, label + ": outer count");
        for (var i = 0; i < actual.Count; i++) {
            CollectionAssert.AreEqual(expected[i].Select(x => x.Value<int>()).ToArray(), actual[i].ToArray(), $"{label}[{i}]");
        }
    }

    private static List<bool> ChapterStarts(ReaderWork work) {
        return Enumerable.Range(0, work.spreads.Count).Select(work.ChapterStartSpread).ToList();
    }

    [Test]
    public void EncodePathVectorsPass() {
        var vector = LoadVector("encode-path.json");
        foreach (var c in vector["cases"]) {
            var name = c.Value<string>("name");
            var input = c.Value<string>("path");
            Assert.AreEqual(c.Value<string>("expect"), ImageUrlEncoding.EncodePath(input), name);
            var folder = c.Value<string>("folder");
            var file = c.Value<string>("file");
            var expectedUrl = c.Value<string>("expectImageUrl");
            if (folder != null && file != null && expectedUrl != null) {
                var rel = folder.Length == 0 ? file : folder + "/" + file;
                Assert.AreEqual(expectedUrl, "/image/" + ImageUrlEncoding.EncodePath(rel), name + ": image url");
            }
        }
    }

    [Test]
    public void WorkChapterVectorsPass() {
        var vector = LoadVector("work-chapters.json");
        foreach (var c in vector["cases"]) {
            var caseName = c.Value<string>("name");
            var roots = c["tree"].Select(x => NodeFromJson((JObject)x)).ToList();
            var (chapters, cross) = ReaderWork.ChaptersFor(c.Value<string>("folder"), roots);
            Assert.AreEqual(c.Value<bool>("expectCross"), cross, caseName + ": cross");
            CollectionAssert.AreEqual(c["expectChapterFolders"].Select(x => x.Value<string>()).ToArray(), chapters.Select(x => x.fullPath).ToArray(), caseName + ": folders");
            var expectedChapters = c["expectChapters"];
            Assert.AreEqual(expectedChapters.Count(), chapters.Count, caseName + ": chapter count");
            for (var i = 0; i < chapters.Count; i++) {
                Assert.AreEqual(expectedChapters[i].Value<string>("name"), chapters[i].name, $"{caseName}: chapter name[{i}]");
                CollectionAssert.AreEqual(expectedChapters[i]["pages"].Select(x => x.Value<string>()).ToArray(), chapters[i].images.Select(x => x.name).ToArray(), $"{caseName}: pages[{i}]");
            }
        }
    }

    [Test]
    public void ChapterPaddingVectorsPass() {
        var vector = LoadVector("chapter-padding.json");
        foreach (var c in vector["cases"]) {
            var caseName = c.Value<string>("name");
            var chapters = c["chapters"].Select(ch => new ReaderChapter(
                ch.Value<string>("folder"),
                ch.Value<string>("folder"),
                ch["pages"].Select(p => new PageRef(p.Value<string>(), ch.Value<string>("folder"))).ToList())).ToList();
            var mode = c.Value<string>("pageMode") == "spread" ? ReaderPageMode.Spread : ReaderPageMode.Single;
            var work = ReaderWork.Assemble("vector", chapters, mode, c.Value<int>("spreadOffset"));
            AssertPageList(work.images, c["expectImages"], caseName);
            CollectionAssert.AreEqual(Ints(c["expectBoundaries"]).ToArray(), work.boundaries.ToArray(), caseName + ": boundaries");
            AssertNestedInts(work.spreads, c["expectSpreads"], caseName + ": spreads");
            CollectionAssert.AreEqual(Ints(c["expectIdxToSpread"]).ToArray(), work.idxToSpread.ToArray(), caseName + ": idxToSpread");
            CollectionAssert.AreEqual(c["expectChapterStart"].Select(x => x.Value<bool>()).ToArray(), ChapterStarts(work).ToArray(), caseName + ": chapterStart");
        }
    }

    [Test]
    public void SoloSpreadVectorsPass() {
        var vector = LoadVector("solo-spreads.json");
        foreach (var c in vector["cases"]) {
            var caseName = c.Value<string>("name");
            var work = new ReaderWork {
                images = ImagesFromJson(c["images"]),
                boundaries = Ints(c["chapterBoundaries"]),
                pageMode = c.Value<string>("pageMode") == "spread" ? ReaderPageMode.Spread : ReaderPageMode.Single
            };
            work.RebuildSpreads(c.Value<int>("spreadOffset"));
            AssertNestedInts(work.spreads, c["expectSpreads"], caseName + ": spreads");
            CollectionAssert.AreEqual(Ints(c["expectIdxToSpread"]).ToArray(), work.idxToSpread.ToArray(), caseName + ": idxToSpread");
            CollectionAssert.AreEqual(c["expectChapterStart"].Select(x => x.Value<bool>()).ToArray(), ChapterStarts(work).ToArray(), caseName + ": chapterStart");
        }
    }
}
