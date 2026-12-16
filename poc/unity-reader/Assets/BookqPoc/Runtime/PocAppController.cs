using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using UnityEngine;

/// Composition root for the throwaway PoC. No production lifecycle, auth,
/// offline, pair-sync, or settings behavior lives here.
public sealed class PocAppController : MonoBehaviour {
    private PocConfig config;
    private PerfRecorder perf;
    private VsyncBridge vsync;
    private BookqApi api;
    private ImagePipeline pipeline;
    private BrowseGridController browse;
    private ReaderController reader;
    private TreeResponse tree;
    private readonly float[] frameDts = new float[512];
    private readonly double[] frameTimestamps = new double[512];
    private float finishTimer;
    private bool finishStarted;
    private bool bootMarked;

    private async void Start() {
        config = PocConfig.FromCommandLine();
        Application.targetFrameRate = config.targetFrameRate;
        QualitySettings.vSyncCount = 0;
        EnsureCamera();
        perf = new PerfRecorder(config);
        vsync = new VsyncBridge();
        vsync.Start();
        perf.NativeVsyncActive = vsync.UsingNativeVsync;
        perf.Mark("engine-ready");
        bootMarked = true;

        api = new BookqApi(config.serverUrl, config.testToken);
        pipeline = new ImagePipeline(config, perf, config.testToken);
        try {
            tree = await api.GetTree();
            perf.Mark("tree-loaded");
            ValidateFixtureTree();
            BuildControllers();
            if (config.autoOpenReader || config.scenario.StartsWith("reader", StringComparison.Ordinal) || config.scenario == "memory-soak") {
                await OpenReader(config.readerPath);
            }
        } catch (Exception e) {
            Debug.LogError($"bookq poc boot failed: {e}");
            perf.Mark("boot-failed");
        }
    }

    private void EnsureCamera() {
        var cam = Camera.main;
        if (cam == null) {
            var go = new GameObject("PocCamera");
            cam = go.AddComponent<Camera>();
            go.tag = "MainCamera";
        }
        cam.orthographic = true;
        cam.orthographicSize = 5f;
        cam.clearFlags = CameraClearFlags.SolidColor;
        cam.backgroundColor = Color.black;
        cam.transform.position = new Vector3(0, 0, -10);
        cam.nearClipPlane = 0.1f;
        cam.farClipPlane = 100f;
    }

    private void ValidateFixtureTree() {
        var roots = tree?.nodes ?? new List<TreeNode>();
        var ok = roots.All(n =>
            n.name.StartsWith("grid_work_", StringComparison.Ordinal)
            || n.name == "format_work"
            || n.name == "archive_work.zip"
            || n.name.StartsWith("reader_stress", StringComparison.Ordinal));
        if (!ok) {
            perf.Mark("fixture-validation-failed");
            throw new InvalidOperationException("server tree is not the synthetic perf fixture");
        }
        perf.Mark("fixture-validation-ok");
    }

    private void BuildControllers() {
        var browseGo = new GameObject("BrowseGrid");
        browseGo.transform.SetParent(transform, false);
        browse = browseGo.AddComponent<BrowseGridController>();
        var entries = RootEntries(tree.nodes);
        browse.Init(entries, api, pipeline, perf, config, path => _ = OpenReader(path));

        var readerGo = new GameObject("Reader");
        readerGo.transform.SetParent(transform, false);
        reader = readerGo.AddComponent<ReaderController>();
        reader.Init(api, pipeline, perf, config);
        readerGo.SetActive(false);
    }

    private static List<BrowseEntry> RootEntries(List<TreeNode> roots) {
        var entries = new List<BrowseEntry>();
        foreach (var node in roots ?? new List<TreeNode>()) {
            if (!node.IsFolder) continue;
            entries.Add(new BrowseEntry {
                path = node.name,
                node = node,
                leaf = BrowseRules.HasOnlyImages(node)
            });
        }
        return entries;
    }

    private async Task OpenReader(string path) {
        if (tree?.nodes == null || reader == null) return;
        perf.Input("open-reader");
        var (chapters, _) = ReaderWork.ChaptersFor(path, tree.nodes);
        for (var i = 0; i < chapters.Count; i++) {
            if (chapters[i].images.Count == 0) {
                var names = await api.GetImages(chapters[i].fullPath);
                chapters[i].images = names.Select(n => new PageRef(n, chapters[i].fullPath)).ToList();
            }
        }
        var landscape = Screen.width >= Screen.height;
        var mode = landscape ? ReaderPageMode.Spread : ReaderPageMode.Single;
        var work = ReaderWork.Assemble(path, chapters, mode, spreadOffset: 0);
        if (work.images.Count == 0) {
            perf.Mark("reader-empty");
            return;
        }
        if (browse != null) browse.gameObject.SetActive(false);
        reader.gameObject.SetActive(true);
        reader.Open(work);
    }

    private void Update() {
        if (vsync != null) {
            var n = vsync.Read(frameDts, frameTimestamps);
            for (var i = 0; i < n; i++) perf?.Frame(frameDts[i], frameTimestamps[i]);
        }
        if (!bootMarked || perf == null) return;
        // Do not serialize periodic snapshots during the measured window.
        // JSON serialization and file IO run on Unity's main thread here and
        // would contaminate the very frame pacing being measured; the final
        // write happens after the configured input window.
        finishTimer += Time.unscaledDeltaTime;
        if (!finishStarted && finishTimer >= config.perfDurationSec) {
            finishStarted = true;
            _ = FinishPerf();
        }
    }

    private async Task FinishPerf() {
        var path = await perf.FinishAndWriteAsync();
        if (!string.IsNullOrEmpty(path)) Debug.Log($"perf written: {path}");
    }

    private void OnDestroy() {
        vsync?.Dispose();
    }
}
