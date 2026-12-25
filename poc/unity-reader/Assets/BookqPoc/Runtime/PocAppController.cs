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
    private readonly double[] frameReceiptTimestamps = new double[512];
    private readonly double[] frameDisplayTimestamps = new double[512];
    private float finishTimer;
    private bool finishStarted;
    private bool bootMarked;
    private double engineReadyAt;

    /// iOS local-network privacy blocks LAN unicast until the user grants the
    /// one-time prompt, but direct unicast HTTP does not reliably *trigger*
    /// that prompt — the app can end up blocked without ever asking. A throwaway
    /// UDP broadcast datagram is a reliable trigger (system-level enforcement
    /// treats multicast/broadcast as a local-network operation), so the user
    /// gets the one prompt that unblocks everything. Best-effort only: every
    /// failure mode here already surfaces through the tree fetch itself.
    private static void TriggerLocalNetworkPrompt() {
        try {
            using var udp = new System.Net.Sockets.UdpClient();
            udp.EnableBroadcast = true;
            var bytes = System.Text.Encoding.UTF8.GetBytes("bookq-perf-lan-probe");
            udp.Send(bytes, bytes.Length, new System.Net.IPEndPoint(System.Net.IPAddress.Parse("255.255.255.255"), 47809));
        } catch (Exception e) {
            Debug.LogWarning($"lan prompt trigger failed: {e.Message}");
        }
    }

    /// Every launch starts cold-equivalent except warm measured runs
    /// (positive run index), which exist precisely to inherit their seed's
    /// disk cache. In-app clearing replaces the per-cell fresh install the
    /// simulator matrix relied on: iOS resets the one-time Local Network
    /// permission together with the container on uninstall, and per-cell
    /// reinstall would demand a manual prompt tap for every matrix cell.
    /// Must run before the pipeline counts diskEntriesAtStart so cold
    /// artifacts cannot silently pass as pre-populated.
    private void ClearDiskCacheUnlessWarmMeasured() {
        if (config.cacheState == "warm" && config.run > 0) return;
        try {
            var root = System.IO.Path.Combine(Application.persistentDataPath, "imgcache");
            if (System.IO.Directory.Exists(root)) System.IO.Directory.Delete(root, recursive: true);
        } catch (Exception e) {
            Debug.LogWarning($"imgcache clear failed: {e.Message}");
        }
    }

    private async void Start() {
        config = PocConfig.FromCommandLine();
        TriggerLocalNetworkPrompt();
        // The physical matrix runs unattended for hours; an auto-lock
        // mid-cell suspends the app and silently invalidates measurement.
        Screen.sleepTimeout = SleepTimeout.NeverSleep;
        Application.targetFrameRate = config.targetFrameRate;
        QualitySettings.vSyncCount = 0;
        EnsureCamera();
        perf = new PerfRecorder(config);
        vsync = new VsyncBridge();
        vsync.Start();
        perf.NativeVsyncActive = vsync.UsingNativeVsync;
        perf.SetCounter("managedLaunchArgCount", config.managedLaunchArgCount);
        perf.SetCounter("nativeLaunchArgCount", config.nativeLaunchArgCount);
        perf.SetCounter("launchArgSourceNative", config.launchArgSource == "native" ? 1 : 0);
        perf.SetCounter("viewportWidthPoints", LogicalUnits.ScreenWidthPoints);
        perf.SetCounter("viewportHeightPoints", LogicalUnits.ScreenHeightPoints);
        engineReadyAt = NativeClock.Now();
        perf.Mark("engine-ready");
        perf.SetCounter("configuredDurationSec", config.perfDurationSec);
        bootMarked = true;

        api = new BookqApi(config.serverUrl, config.testToken);
        ClearDiskCacheUnlessWarmMeasured();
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
            // Device-side observability: the artifact is the only reliable
            // channel back from a physical device (no console access in the
            // matrix), so the failure reason travels inside it.
            perf.Mark("boot-error:" + PerfRecorder.SanitizeDiagnostic(e.GetType().Name + " " + e.Message));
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
        var allowed = roots.All(n =>
            n.name.StartsWith("grid_work_", StringComparison.Ordinal)
            || n.name == "format_work"
            || n.name == "archive_work.zip"
            || n.name == "reader_stress");
        var readerRoot = roots.FirstOrDefault(n => n.name == "reader_stress");
        var ok = allowed && roots.Count == 123 && CountImages(readerRoot) == 108;
        if (!ok) {
            perf.Mark("fixture-validation-failed");
            throw new InvalidOperationException("server tree is not the synthetic perf fixture");
        }
        perf.Mark("fixture-validation-ok");
    }

    private static int CountImages(TreeNode node) {
        if (node == null) return 0;
        var count = node.IsImage ? 1 : 0;
        foreach (var child in node.children ?? new List<TreeNode>()) count += CountImages(child);
        return count;
    }

    private void BuildControllers() {
        var readerDriven = config.autoOpenReader
            || config.scenario.StartsWith("reader", StringComparison.Ordinal)
            || config.scenario == "memory-soak";
        if (!readerDriven) {
            var browseGo = new GameObject("BrowseGrid");
            browseGo.transform.SetParent(transform, false);
            browse = browseGo.AddComponent<BrowseGridController>();
            var entries = RootEntries(tree.nodes);
            browse.Init(entries, api, pipeline, perf, config, path => _ = OpenReader(path));
        }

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
            // Position is no longer stamped here: controllers record timestamped
            // position samples on change, and PerfRecorder resolves each drained
            // frame against the position that was current at that frame's own
            // display timestamp (correct even for backfilled batched samples).
            var n = vsync.Read(frameDts, frameReceiptTimestamps, frameDisplayTimestamps);
            for (var i = 0; i < n; i++) perf?.Frame(frameDts[i], frameReceiptTimestamps[i], frameDisplayTimestamps[i]);
        }
        if (!bootMarked || perf == null) return;
        // Do not serialize periodic snapshots during the measured window.
        // JSON serialization and file IO run on Unity's main thread here and
        // would contaminate the very frame pacing being measured; the final
        // write happens after the configured input window.
        // The measurement deadline is wall-clock time, not accumulated frame
        // delta. Unity may coalesce, clamp, or batch update/render callbacks
        // differently under load; using frame deltas here would silently move
        // the artifact-final boundary and change how much post-input tail was
        // captured. NativeClock shares the event/frame clock epoch on-device
        // and the realtime-since-startup epoch in the editor fallback.
        finishTimer = (float)(NativeClock.Now() - engineReadyAt);
        if (!finishStarted && finishTimer >= config.perfDurationSec) {
            finishStarted = true;
            perf.SetCounter("elapsedSinceEngineReadySec", finishTimer);
            // Freeze measurement before draining write-behind persistence. The
            // drain is a cache-state correctness step, not additional measured
            // input/rendering time.
            perf.Freeze();
            _ = FinishPerf();
        }
    }

    private async Task FinishPerf() {
        // The duration boundary has already been recorded. A short drain here
        // makes warm-seed disk occupancy deterministic without moving cache
        // persistence into the measured input/rendering critical path.
        if (pipeline != null) await pipeline.DrainDiskWritesAsync();
        var path = await perf.FinishAndWriteAsync();
        if (!string.IsNullOrEmpty(path)) Debug.Log($"perf written: {path}");
    }

    private void OnDestroy() {
        vsync?.Dispose();
    }
}
