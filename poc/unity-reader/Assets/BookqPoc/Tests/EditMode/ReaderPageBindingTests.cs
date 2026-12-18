using System;
using System.Collections;
using System.Collections.Generic;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using NUnit.Framework;
using UnityEngine;

/// Regression coverage for pooled page rebinding. A stale texture may stand in
/// only while the same page upgrades tiers; crossing to another page must reset
/// to the placeholder immediately rather than display the wrong page.
public sealed class ReaderPageBindingTests {
    private static readonly BindingFlags InstanceFlags = BindingFlags.NonPublic | BindingFlags.Instance;

    [Test]
    public async Task RebindingPooledPageClearsPreviousPageTexture() {
        var fixture = CreateFixture();
        Texture2D stale = null;
        try {
            BlockImageNetwork(fixture.pipeline);
            var pool = Pool(fixture.controller);
            var spread = pool[0];
            var page = PageAt(spread, 0);
            var pageType = page.GetType();
            var renderer = (MeshRenderer)Field(page, "renderer");
            stale = new Texture2D(2, 2, TextureFormat.RGBA32, false);
            renderer.sharedMaterial.mainTexture = stale;
            pageType.GetField("pageIndex").SetValue(page, 0);
            pageType.GetField("url").SetValue(page, fixture.api.ViewUrl("fixture", "001.jpg", 1600));

            Invoke(fixture.controller, "ActivateSpread", spread, 1);

            Assert.AreEqual(1, (int)pageType.GetField("pageIndex").GetValue(page));
            Assert.AreNotSame(stale, renderer.sharedMaterial.mainTexture,
                "cross-page rebinding kept the previous page texture visible");

            CancelAllPageLoads(pool);
            await Task.Delay(50);
        } finally {
            if (stale != null) UnityEngine.Object.DestroyImmediate(stale);
            UnityEngine.Object.DestroyImmediate(fixture.root);
        }
    }

    [Test]
    public async Task SpreadIdentityStaysInStablePoolSlotWhenCentreAdvances() {
        var fixture = CreateFixture();
        try {
            BlockImageNetwork(fixture.pipeline);
            SetControllerValue(fixture.controller, "pos", 0f);
            SetControllerValue(fixture.controller, "posTarget", 0);
            Invoke(fixture.controller, "AssignSpreads");

            var pool = Pool(fixture.controller);
            var originalOwner = FindSpread(pool, 0);
            Assert.NotNull(originalOwner, "spread 0 was not mounted at the initial centre");
            var originalPage = PageAt(originalOwner, 0);

            SetControllerValue(fixture.controller, "pos", 1f);
            SetControllerValue(fixture.controller, "posTarget", 1);
            Invoke(fixture.controller, "AssignSpreads");

            Assert.AreSame(originalOwner, FindSpread(pool, 0),
                "advancing the centre reassigned an already-resident spread to another pooled view");
            Assert.AreEqual(0, (int)originalPage.GetType().GetField("pageIndex").GetValue(originalPage));

            CancelAllPageLoads(pool);
            await Task.Delay(50);
        } finally {
            UnityEngine.Object.DestroyImmediate(fixture.root);
        }
    }

    [Test]
    public async Task ModeChangeRebindsPooledSpreadToRebuiltPages() {
        var fixture = CreateFixture();
        try {
            BlockImageNetwork(fixture.pipeline);
            SetControllerValue(fixture.controller, "currentIdx", 2);
            SetControllerValue(fixture.controller, "pos", 2f);
            SetControllerValue(fixture.controller, "posTarget", 2);
            Invoke(fixture.controller, "AssignSpreads");

            var pool = Pool(fixture.controller);
            var singleModeNeighbour = FindSpread(pool, 1);
            Assert.NotNull(singleModeNeighbour, "single-page neighbour spread was not mounted");
            Assert.AreEqual(1, (int)Field(PageAt(singleModeNeighbour, 0), "pageIndex"));

            typeof(ReaderController).GetMethod("HandleModeChange", InstanceFlags, null,
                new[] { typeof(ReaderPageMode) }, null).Invoke(fixture.controller, new object[] { ReaderPageMode.Spread });
            Invoke(fixture.controller, "AssignSpreads");

            var spreadIndex = (int)Field(fixture.controller, "posTarget");
            Assert.AreEqual(1, spreadIndex);
            var spread = FindSpread(pool, spreadIndex);
            Assert.NotNull(spread, "rebuilt landscape spread was not mounted");
            Assert.AreEqual(2, (int)Field(PageAt(spread, 0), "pageIndex"));
            Assert.AreEqual(3, (int)Field(PageAt(spread, 1), "pageIndex"),
                "mode change reused the stale single-page binding instead of the rebuilt spread");

            CancelAllPageLoads(pool);
            await Task.Delay(50);
        } finally {
            UnityEngine.Object.DestroyImmediate(fixture.root);
        }
    }

    private sealed class Fixture {
        public GameObject root;
        public ReaderController controller;
        public ImagePipeline pipeline;
        public BookqApi api;
    }

    private static Fixture CreateFixture() {
        var config = new PocConfig {
            pipeline = PerfPipelineMode.Optimized,
            concurrency = 1,
            readerWidth = 1600,
        };
        var perf = new PerfRecorder(config);
        var pipeline = new ImagePipeline(config, perf);
        var api = new BookqApi("http://127.0.0.1:9", "test");
        var root = new GameObject("reader-page-binding-test");
        var controller = root.AddComponent<ReaderController>();
        controller.Init(api, pipeline, perf, config);
        var pages = new List<PageRef> {
            new("001.jpg", "fixture"),
            new("002.jpg", "fixture"),
            new("003.jpg", "fixture"),
            new("004.jpg", "fixture"),
            new("005.jpg", "fixture"),
            new("006.jpg", "fixture"),
        };
        var work = ReaderWork.Assemble(
            "fixture",
            new List<ReaderChapter> { new("chapter", "fixture", pages) },
            ReaderPageMode.Single,
            0);
        typeof(ReaderController).GetField("work", InstanceFlags).SetValue(controller, work);
        return new Fixture { root = root, controller = controller, pipeline = pipeline, api = api };
    }

    private static void BlockImageNetwork(ImagePipeline pipeline) {
        // These tests isolate view rebinding, not networking. Keep queued image
        // work unstarted so assertions do not depend on a local server or race
        // a successful texture completion.
        typeof(ImagePipeline).GetField("active", InstanceFlags).SetValue(pipeline, int.MaxValue);
    }

    private static IList Pool(ReaderController controller) {
        return (IList)typeof(ReaderController).GetField("pool", InstanceFlags).GetValue(controller);
    }

    private static object Field(object target, string name) {
        return target.GetType().GetField(name,
            BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance).GetValue(target);
    }

    private static object PageAt(object spread, int index) {
        return ((Array)Field(spread, "pages")).GetValue(index);
    }

    private static object FindSpread(IList pool, int spreadIndex) {
        foreach (var spread in pool) {
            if ((int)Field(spread, "spreadIndex") == spreadIndex) return spread;
        }
        return null;
    }

    private static void Invoke(ReaderController controller, string method, params object[] args) {
        typeof(ReaderController).GetMethod(method, InstanceFlags).Invoke(controller, args);
    }

    private static void SetControllerValue(ReaderController controller, string field, object value) {
        var f = typeof(ReaderController).GetField(field, InstanceFlags);
        if (f != null) { f.SetValue(controller, value); return; }
        // pos is a recording property (timestamped position history), not a
        // plain field; route test writes through the property setter.
        var prop = typeof(ReaderController).GetProperty(field, InstanceFlags);
        Assert.NotNull(prop, $"no field or property named {field}");
        prop.SetValue(controller, value);
    }

    private static void CancelAllPageLoads(IList pool) {
        foreach (var spread in pool) {
            foreach (var page in (Array)Field(spread, "pages")) {
                var cts = (CancellationTokenSource)Field(page, "cts");
                cts?.Cancel();
            }
        }
    }
}
