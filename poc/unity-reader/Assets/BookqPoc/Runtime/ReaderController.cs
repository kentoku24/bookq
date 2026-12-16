using System;
using System.Collections.Generic;
using System.Threading;
using UnityEngine;

/// Continuous-position RTL reader strip. Visual position `pos` is the only
/// truth; pooled spread objects are rebound by generation so stale async
/// completions cannot paint into a recycled spread.
public sealed class ReaderController : MonoBehaviour {
    private sealed class PageView {
        public GameObject go;
        public MeshRenderer renderer;
        public string url;
        public string boundUrl;
        public int generation;
        public CancellationTokenSource cts;
        public float aspect = 2f / 3f;
        public int pageIndex = -1;
    }

    private sealed class SpreadView {
        public GameObject root;
        public PageView[] pages;
        public int spreadIndex = -1;
        public int generation;
    }

    private const float WorldHeight = 10f;
    private const int PoolRadius = 3;
    private static readonly float DefaultAspect = 2f / 3f;

    private ReaderWork work;
    private BookqApi api;
    private ImagePipeline pipeline;
    private PerfRecorder perf;
    private PocConfig config;
    private readonly List<SpreadView> pool = new();
    private Texture2D placeholder;
    private float pos;
    private int posTarget;
    private bool posAnimating;
    private int currentIdx;
    private int spreadOffset;
    private bool dragging;
    private Vector2 pointerStart;
    private Vector2 pointerLast;
    private float dragBase;
    private float dragTransBase;
    private bool dragLocked;
    private CancellationTokenSource prefetchCts;
    private float autoTimer;
    private int autoTurns;
    private int autoPhase = 2;
    private bool autoInputMarked;
    private bool swipeActive;
    private float swipeStart;
    private float swipeTarget;
    private float swipeElapsed;
    private ReaderPageMode activeMode;

    private float Aspect => Mathf.Max(0.1f, (float)Screen.width / Mathf.Max(1, Screen.height));
    private float WorldWidth => WorldHeight * Aspect;

    public void Init(BookqApi api, ImagePipeline pipeline, PerfRecorder perf, PocConfig config) {
        this.api = api;
        this.pipeline = pipeline;
        this.perf = perf;
        this.config = config;
        placeholder = new Texture2D(2, 3, TextureFormat.RGBA32, false);
        var pixels = new Color32[6];
        for (var i = 0; i < pixels.Length; i++) pixels[i] = new Color32(24, 24, 28, 255);
        placeholder.SetPixels32(pixels);
        placeholder.Apply();
        CreatePool();
    }

    private void CreatePool() {
        foreach (Transform child in transform) Destroy(child.gameObject);
        pool.Clear();
        for (var i = 0; i < PoolRadius * 2 + 1; i++) {
            var root = new GameObject($"spread-slot-{i}");
            root.transform.SetParent(transform, false);
            var sv = new SpreadView { root = root, pages = new PageView[2] };
            for (var p = 0; p < 2; p++) {
                var go = GameObject.CreatePrimitive(PrimitiveType.Quad);
                Destroy(go.GetComponent<Collider>());
                go.name = $"page-{p}";
                go.transform.SetParent(root.transform, false);
                var renderer = go.GetComponent<MeshRenderer>();
                renderer.sharedMaterial = new Material(Shader.Find("Unlit/Texture"));
                renderer.sharedMaterial.mainTexture = placeholder;
                sv.pages[p] = new PageView { go = go, renderer = renderer };
            }
            root.SetActive(false);
            pool.Add(sv);
        }
    }

    public void Open(ReaderWork newWork) {
        work = newWork;
        activeMode = work.pageMode;
        currentIdx = FirstRealPageIndex();
        pos = posTarget = work.SpreadOf(currentIdx);
        posAnimating = false;
        dragging = false;
        autoTimer = 0;
        autoTurns = 0;
        autoPhase = IsHotReaderScenario ? 0 : 2;
        autoInputMarked = false;
        gameObject.SetActive(true);
        perf.Mark("reader-opened", currentIdx);
        PrefetchAround(currentIdx);
        AssignSpreads();
    }

    private int FirstRealPageIndex() {
        if (work == null) return 0;
        for (var i = 0; i < work.images.Count; i++) if (!work.images[i].isSpacer) return i;
        return 0;
    }

    private ReaderPageMode DesiredMode => WorldWidth >= WorldHeight ? ReaderPageMode.Spread : ReaderPageMode.Single;

    private void Update() {
        if (work == null || !gameObject.activeSelf) return;
        HandleModeChange();
        HandleInput();
        UpdateChase();
        UpdateAutoScenario();
        AssignSpreads();
    }

    private void HandleModeChange() {
        var desired = DesiredMode;
        if (desired == activeMode) return;
        activeMode = desired;
        work.pageMode = desired;
        work.RebuildSpreads(spreadOffset);
        var target = work.SpreadOf(currentIdx);
        pos = posTarget = target;
        posAnimating = false;
        dragging = false;
        perf.Mark("reader-rebuilt", target);
    }

    private void HandleInput() {
        if (Input.touchCount == 0 && !Input.GetMouseButton(0) && !Input.GetMouseButtonDown(0)) {
            if (!Input.GetMouseButtonUp(0)) dragging = false;
            return;
        }
        Vector2 screen;
        var phase = TouchPhase.Moved;
        if (Input.touchCount > 0) {
            var touch = Input.GetTouch(0);
            screen = touch.position;
            phase = touch.phase;
        } else {
            screen = Input.mousePosition;
            phase = Input.GetMouseButtonDown(0) ? TouchPhase.Began : TouchPhase.Moved;
            if (Input.GetMouseButtonUp(0)) phase = TouchPhase.Ended;
        }

        if (phase == TouchPhase.Began) {
            dragging = true;
            dragLocked = false;
            pointerStart = screen;
            pointerLast = screen;
            dragTransBase = 0;
        } else if (dragging && phase == TouchPhase.Moved) {
            var dxTotal = screen.x - pointerStart.x;
            var dyTotal = screen.y - pointerStart.y;
            if (!dragLocked) {
                var dir = PageTurnMath.DragDirection(dxTotal, dyTotal);
                if (dir.HasValue && !posAnimating) {
                    dragLocked = true;
                    dragBase = pos;
                    dragTransBase = dxTotal;
                    perf.Input(dir.Value > 0 ? "drag-forward-begin" : "drag-backward-begin", currentIdx);
                }
            }
            if (dragLocked) {
                var dx = dxTotal - dragTransBase;
                pos = PageTurnMath.RangeClamp(dragBase + PageTurnMath.DragDelta(dx, Screen.width), 0, Math.Max(0, work.spreads.Count - 1));
            }
            pointerLast = screen;
        } else if (dragging && (phase == TouchPhase.Ended || phase == TouchPhase.Canceled)) {
            dragging = false;
            if (dragLocked) {
                var dxTotal = screen.x - pointerStart.x - dragTransBase;
                // Unity's legacy touch API does not expose a reliable predicted-end
                // position. Use the last frame delta as a coarse flick estimate.
                var predicted = dxTotal + (screen.x - pointerLast.x) * 8f;
                var commit = PageTurnMath.CommitDirection(dxTotal, predicted, Screen.width);
                var target = posTarget;
                if (commit.HasValue) {
                    var t = commit.Value > 0 ? Mathf.CeilToInt(pos) : Mathf.FloorToInt(pos);
                    if (Mathf.Approximately(t, pos)) t += commit.Value;
                    target = Mathf.Clamp(t, 0, work.spreads.Count - 1);
                }
                SnapToSpread(target, inputName: commit.HasValue ? "drag-commit" : "drag-cancel");
            } else {
                var dist = Vector2.Distance(screen, pointerStart);
                if (dist < 12f) HandleTap(screen);
            }
            dragLocked = false;
        }
    }

    private void HandleTap(Vector2 screen) {
        var frac = screen.x / Mathf.Max(1, Screen.width);
        if (frac < 0.30f) Turn(1, "tap-forward");
        else if (frac > 0.70f) Turn(-1, "tap-backward");
    }

    private void Turn(int dir, string inputName) {
        var s = work.SpreadOf(currentIdx);
        var target = Mathf.Clamp(s + dir, 0, work.spreads.Count - 1);
        if (target == s) return;
        perf.Input(inputName, currentIdx);
        SnapToSpread(target, inputName: null);
    }

    private void SnapToSpread(int target, string inputName, bool instant = false) {
        if (work.spreads.Count == 0) return;
        target = Mathf.Clamp(target, 0, work.spreads.Count - 1);
        if (!string.IsNullOrEmpty(inputName)) perf.Input(inputName, currentIdx);
        posTarget = target;
        posAnimating = !instant;
        if (instant) pos = target;
        var first = work.spreads[target][0];
        currentIdx = first;
        MarkPerfTargetIfAlreadyRenderable(currentIdx);
        PrefetchAround(currentIdx);
    }

    // A memory-resident target produces no new image-bound event after the
    // input. Queue its next-display-callback visible mark directly so cache-hit
    // input latency is measured as a frame response rather than being paired
    // with a much later unrelated tier upgrade.
    private void MarkPerfTargetIfAlreadyRenderable(int idx) {
        if (idx < 0 || idx >= work.images.Count || work.images[idx].isSpacer) return;
        var url = UrlFor(work.images[idx], settled: false);
        if (pipeline.HasMemory(url)) perf.PageRenderable(idx);
    }

    private void UpdateChase() {
        if (!posAnimating) return;
        var diff = posTarget - pos;
        var dist = Mathf.Abs(diff);
        if (dist < 0.02f) {
            pos = posTarget;
            posAnimating = false;
            perf.Mark("reader-settled", currentIdx);
            return;
        }
        var scaled = PageTurnMath.ChaseSpreadsPerSecond * Mathf.Min(Mathf.Max(dist / 3f, 1f), 10f);
        var speed = Mathf.Min(scaled, dist / 0.12f);
        pos += Mathf.Sign(diff) * Mathf.Min(speed * Time.deltaTime, dist);
    }

    private bool IsHotReaderScenario =>
        config.cacheState == "hot"
        && (config.scenario == "reader-tap" || config.scenario == "reader-swipe");

    private void SilentTurn(int dir) {
        var s = work.SpreadOf(currentIdx);
        var target = Mathf.Clamp(s + dir, 0, work.spreads.Count - 1);
        if (target != s) SnapToSpread(target, inputName: null);
    }

    private void UpdateAutoScenario() {
        if (autoPhase == 0) {
            // Same-process memory-revisit seed. These turns intentionally emit
            // no input events; the measured input window starts after returning
            // to the initial page.
            autoTimer += Time.deltaTime;
            if (autoTimer >= 0.25f && autoTurns < 20) {
                autoTimer = 0;
                autoTurns++;
                SilentTurn(1);
            }
            if (autoTurns >= 20) {
                autoPhase = 3;
                autoTimer = 0;
                autoTurns = 0;
            }
            return;
        }
        if (autoPhase == 3) {
            // Return through the same corridor instead of snapping home. The
            // reverse pass refreshes the LRU order for the exact pages the hot
            // measured burst is about to revisit.
            autoTimer += Time.deltaTime;
            if (autoTimer >= 0.25f && autoTurns < 20) {
                autoTimer = 0;
                autoTurns++;
                SilentTurn(-1);
            }
            if (autoTurns >= 20) {
                autoPhase = 1;
                autoTimer = 0;
                autoTurns = 0;
            }
            return;
        }
        if (autoPhase == 1) {
            if (posAnimating) return;
            autoTimer += Time.deltaTime;
            if (autoTimer < 1f) return;
            autoPhase = 2;
            autoTimer = 0;
            autoTurns = 0;
        }
        if (config.scenario == "reader-tap" || config.scenario == "memory-soak") {
            if (!autoInputMarked) {
                perf.Input("programmatic-tap-burst");
                autoInputMarked = true;
            }
            autoTimer += Time.deltaTime;
            var maxTurns = config.scenario == "memory-soak" ? 100 : 20;
            if (autoTimer >= 0.35f && autoTurns < maxTurns) {
                autoTimer = 0;
                autoTurns++;
                Turn(1, "tap-forward");
            }
            return;
        }
        if (config.scenario != "reader-swipe") return;
        if (!autoInputMarked) {
            perf.Input("programmatic-swipe-burst");
            autoInputMarked = true;
        }
        if (swipeActive) {
            swipeElapsed += Time.deltaTime;
            var alpha = Mathf.Min(1f, swipeElapsed / 0.28f);
            pos = Mathf.Lerp(swipeStart, swipeTarget, alpha);
            if (alpha < 1f) return;
            swipeActive = false;
            var target = Mathf.Clamp(Mathf.RoundToInt(swipeTarget), 0, work.spreads.Count - 1);
            pos = target;
            perf.Input("programmatic-drag-forward-commit", currentIdx);
            SnapToSpread(target, inputName: null);
            autoTimer = 0;
            return;
        }
        autoTimer += Time.deltaTime;
        if (autoTimer < 0.5f || autoTurns >= 10 || posAnimating) return;
        var startSpread = work.SpreadOf(currentIdx);
        var nextSpread = Mathf.Min(startSpread + 1, work.spreads.Count - 1);
        if (nextSpread == startSpread) {
            autoTurns = 10;
            return;
        }
        autoTurns++;
        perf.Input("programmatic-drag-forward-begin", currentIdx);
        swipeActive = true;
        swipeStart = pos;
        swipeTarget = nextSpread;
        swipeElapsed = 0;
    }

    private void AssignSpreads() {
        if (work == null || work.spreads.Count == 0) return;
        var center = Mathf.RoundToInt(pos);
        var slotOffset = 0;
        for (var spread = center - PoolRadius; spread <= center + PoolRadius; spread++, slotOffset++) {
            var sv = pool[slotOffset];
            if (spread < 0 || spread >= work.spreads.Count) {
                if (sv.root.activeSelf) DeactivateSpread(sv);
                continue;
            }
            if (!sv.root.activeSelf || sv.spreadIndex != spread) ActivateSpread(sv, spread);
            RefreshTierUrls(sv, spread);
            sv.root.transform.localPosition = new Vector3((pos - spread) * WorldWidth, 0, 0);
        }
    }

    private void RefreshTierUrls(SpreadView sv, int spreadIndex) {
        var settled = !posAnimating && !dragging && Mathf.Approximately(pos, posTarget);
        foreach (var pv in sv.pages) {
            if (!pv.go.activeSelf || pv.pageIndex < 0 || pv.pageIndex >= work.images.Count) continue;
            var page = work.images[pv.pageIndex];
            var desired = UrlFor(page, settled);
            if (desired != pv.url) _ = LoadPage(pv, page, sv.generation, spreadIndex);
        }
    }

    private void ActivateSpread(SpreadView sv, int spreadIndex) {
        sv.root.SetActive(true);
        sv.spreadIndex = spreadIndex;
        sv.generation++;
        var generation = sv.generation;
        var pages = work.spreads[spreadIndex];
        for (var i = 0; i < sv.pages.Length; i++) {
            var pv = sv.pages[i];
            if (i < pages.Count) {
                pv.go.SetActive(true);
                pv.pageIndex = pages[i];
                LoadPage(pv, work.images[pages[i]], generation, spreadIndex);
            } else {
                pv.go.SetActive(false);
                pv.pageIndex = -1;
                UnbindPage(pv);
            }
        }
        LayoutSpread(sv);
    }

    private void DeactivateSpread(SpreadView sv) {
        sv.root.SetActive(false);
        sv.spreadIndex = -1;
        sv.generation++;
        foreach (var pv in sv.pages) UnbindPage(pv);
    }

    private void UnbindPage(PageView pv) {
        pv.generation++;
        pv.cts?.Cancel();
        if (!string.IsNullOrEmpty(pv.boundUrl)) {
            pipeline.Unpin(pv.boundUrl);
            pv.boundUrl = null;
        }
        pv.url = null;
        pv.renderer.sharedMaterial.mainTexture = placeholder;
        pv.aspect = DefaultAspect;
    }

    private string UrlFor(PageRef page, bool settled) {
        if (config.pipeline == PerfPipelineMode.Optimized) {
            return api.ViewUrl(page.folder, page.name, config.readerWidth);
        }
        return settled
            ? api.ViewUrlNoWidth(page.folder, page.name)
            : api.ViewUrl(page.folder, page.name, config.readerWidth);
    }

    private async System.Threading.Tasks.Task LoadPage(PageView pv, PageRef page, int spreadGeneration, int spreadIndex) {
        var settled = !posAnimating && !dragging && Mathf.Approximately(pos, posTarget);
        var url = UrlFor(page, settled);
        if (pv.url == url) return;
        pv.url = url;
        pv.generation++;
        var generation = pv.generation;
        pv.cts?.Cancel();
        pv.cts = new CancellationTokenSource();
        // Pin while the fetch is still in flight. Otherwise an over-budget
        // completion can be evicted inside AddMemory before the visible cell
        // has its first chance to protect the texture.
        if (pv.boundUrl != url) {
            if (!string.IsNullOrEmpty(pv.boundUrl)) pipeline.Unpin(pv.boundUrl);
            pipeline.Pin(url);
            pv.boundUrl = url;
        }
        try {
            var priority = Mathf.Abs(spreadIndex - Mathf.RoundToInt(pos)) == 0 ? 100 : 80;
            var texture = await pipeline.LoadAsync(url, priority, pv.cts.Token);
            if (pv.cts.IsCancellationRequested || generation != pv.generation || texture == null) return;
            pv.renderer.sharedMaterial.mainTexture = texture;
            pv.aspect = Mathf.Max(0.05f, (float)texture.width / Mathf.Max(1, texture.height));
            perf.ImageBound(pv.pageIndex);
            var parent = pv.go.transform.parent;
            var sv = pool.Find(x => x.root == parent.gameObject);
            if (sv != null) LayoutSpread(sv);
        } catch (OperationCanceledException) {
        } catch (Exception e) {
            Debug.LogWarning($"page load failed: {e.Message}");
        }
    }

    private void LayoutSpread(SpreadView sv) {
        if (sv.spreadIndex < 0) return;
        var active = new List<PageView>();
        foreach (var pv in sv.pages) if (pv.go.activeSelf) active.Add(pv);
        if (active.Count == 0) return;
        const float gap = 0.08f;
        var height = WorldHeight * 0.96f;
        var widths = new float[active.Count];
        var total = gap * (active.Count - 1);
        for (var i = 0; i < active.Count; i++) {
            widths[i] = active[i].aspect * height;
            total += widths[i];
        }
        if (total > WorldWidth * 0.98f) {
            var scale = WorldWidth * 0.98f / total;
            height *= scale;
            total = gap * (active.Count - 1);
            for (var i = 0; i < active.Count; i++) {
                widths[i] = active[i].aspect * height;
                total += widths[i];
            }
        }
        // RTL: first page of the spread is on the right, second on the left.
        if (active.Count == 1) {
            var pv = active[0];
            pv.go.transform.localPosition = Vector3.zero;
            pv.go.transform.localScale = new Vector3(widths[0], height, 1);
        } else {
            var first = active[0];
            var second = active[1];
            first.go.transform.localPosition = new Vector3(total / 2f - widths[0] / 2f, 0, 0);
            first.go.transform.localScale = new Vector3(widths[0], height, 1);
            second.go.transform.localPosition = new Vector3(-total / 2f + widths[1] / 2f, 0, 0);
            second.go.transform.localScale = new Vector3(widths[1], height, 1);
        }
    }

    private void PrefetchAround(int idx) {
        prefetchCts?.Cancel();
        prefetchCts = new CancellationTokenSource();
        var token = prefetchCts.Token;
        var lo = Mathf.Max(0, idx - config.prefetchBehind);
        var hi = Mathf.Min(work.images.Count - 1, idx + config.prefetchAhead);
        for (var i = lo; i <= hi; i++) {
            var page = work.images[i];
            if (page.isSpacer) continue;
            var url = UrlFor(page, settled: true);
            var priority = i >= idx ? 30 : 20;
            pipeline.Prefetch(url, priority, token);
        }
    }

    private void OnDestroy() {
        prefetchCts?.Cancel();
        foreach (var sv in pool) {
            sv.generation++;
            foreach (var pv in sv.pages) {
                pv.cts?.Cancel();
                if (!string.IsNullOrEmpty(pv.boundUrl)) pipeline?.Unpin(pv.boundUrl);
            }
        }
        if (placeholder != null) Destroy(placeholder);
    }
}
