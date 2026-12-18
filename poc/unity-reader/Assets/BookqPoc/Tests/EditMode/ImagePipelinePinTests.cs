using System;
using System.Collections;
using System.Collections.Generic;
using System.Reflection;
using System.Threading.Tasks;
using NUnit.Framework;
using UnityEngine;

/// Pin-lifecycle regression coverage. Pins exist so eviction never destroys a
/// texture a page is displaying or about to display; they must be released the
/// moment that protection is no longer needed, or pinCounts inflates and the
/// optimized arm's eviction metrics are distorted.
public sealed class ImagePipelinePinTests {
    private static readonly BindingFlags InstanceFlags = BindingFlags.NonPublic | BindingFlags.Instance;

    private static ImagePipeline Pipeline() {
        var config = new PocConfig {
            pipeline = PerfPipelineMode.Optimized,
            concurrency = 1,
        };
        return new ImagePipeline(config, new PerfRecorder(config));
    }

    private static IDictionary PinCounts(ImagePipeline pipeline) {
        return (IDictionary)typeof(ImagePipeline).GetField("pinCounts", InstanceFlags).GetValue(pipeline);
    }

    private static IDictionary DestroyOnUnpin(ImagePipeline pipeline) {
        return (IDictionary)typeof(ImagePipeline).GetField("destroyOnUnpin", InstanceFlags).GetValue(pipeline);
    }

    private static void AddMemory(ImagePipeline pipeline, string url, Texture2D texture) {
        typeof(ImagePipeline).GetMethod("AddMemory", InstanceFlags).Invoke(pipeline, new object[] { url, texture });
    }

    [Test]
    public void ReplacedTextureSurvivesWhilePinnedAndIsDestroyedOnFinalUnpin() {
        var pipeline = Pipeline();
        var url = "http://127.0.0.1:9/pinned-replacement.jpg";
        var first = new Texture2D(2, 2, TextureFormat.RGBA32, false);
        var second = new Texture2D(2, 2, TextureFormat.RGBA32, false);
        try {
            pipeline.Pin(url);
            AddMemory(pipeline, url, first);
            // A duplicate completion for the same URL replaces the cache entry.
            // The pinned first texture may still be visible in a page whose
            // replacement has not bound; destroying it here blanks content.
            AddMemory(pipeline, url, second);

            var deferred = DestroyOnUnpin(pipeline);
            Assert.IsTrue(deferred.Contains(url), "pinned replaced texture was not deferred for destruction");
            Assert.AreEqual(1, ((ICollection)deferred[url]).Count);

            pipeline.Unpin(url);
            Assert.IsFalse(deferred.Contains(url), "final unpin did not flush deferred destructions");
            Assert.IsFalse(PinCounts(pipeline).Contains(url));
        } finally {
            UnityEngine.Object.DestroyImmediate(second);
        }
    }

    [Test]
    public void ReplacedUnpinnedTextureIsDestroyedImmediately() {
        var pipeline = Pipeline();
        var url = "http://127.0.0.1:9/unpinned-replacement.jpg";
        var first = new Texture2D(2, 2, TextureFormat.RGBA32, false);
        var second = new Texture2D(2, 2, TextureFormat.RGBA32, false);
        try {
            AddMemory(pipeline, url, first);
            AddMemory(pipeline, url, second);
            Assert.IsFalse(DestroyOnUnpin(pipeline).Contains(url),
                "unpinned replacement must not defer destruction — the old texture is unreachable");
        } finally {
            UnityEngine.Object.DestroyImmediate(second);
        }
    }

    [Test]
    public async Task FailedPageLoadReleasesInflightPin() {
        var config = new PocConfig {
            pipeline = PerfPipelineMode.Optimized,
            concurrency = 1,
            readerWidth = 1600,
        };
        var perf = new PerfRecorder(config);
        var pipeline = new ImagePipeline(config, perf);
        var api = new BookqApi("http://127.0.0.1:9", "test");
        var root = new GameObject("failed-page-load-pin-test");
        try {
            var controller = root.AddComponent<ReaderController>();
            controller.Init(api, pipeline, perf, config);
            var pages = new List<PageRef> {
                new("001.jpg", "fixture"),
                new("002.jpg", "fixture"),
                new("003.jpg", "fixture"),
            };
            var work = ReaderWork.Assemble(
                "fixture",
                new List<ReaderChapter> { new("chapter", "fixture", pages) },
                ReaderPageMode.Single,
                0);
            typeof(ReaderController).GetField("work", InstanceFlags).SetValue(controller, work);

            // Port 9 connections fail fast, so LoadAsync completes with a null
            // texture. The pin taken at load start protected only the in-flight
            // fetch and must be released when nothing ever binds.
            var pool = (IList)typeof(ReaderController).GetField("pool", InstanceFlags).GetValue(controller);
            typeof(ReaderController).GetMethod("ActivateSpread", InstanceFlags)
                .Invoke(controller, new object[] { pool[0], 1 });

            var deadline = DateTime.UtcNow.AddSeconds(10);
            var pinCleared = false;
            while (DateTime.UtcNow < deadline) {
                await Task.Delay(100);
                if (PinCounts(pipeline).Count == 0) { pinCleared = true; break; }
            }
            Assert.IsTrue(pinCleared, "failed page load leaked its in-flight pin");
        } finally {
            UnityEngine.Object.DestroyImmediate(root);
        }
    }
}
