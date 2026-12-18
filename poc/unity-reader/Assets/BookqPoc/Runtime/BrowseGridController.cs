using System;
using System.Collections.Generic;
using System.Threading;
using UnityEngine;

public sealed class BrowseEntry {
    public string path;
    public TreeNode node;
    public bool leaf;
}

/// Fixed-cell virtualized browse grid. Cells are pre-created but inactive
/// outside the visible window; image fetches are tied to cell generation so
/// a stale completion can never bind to the wrong visible tile.
public sealed class BrowseGridController : MonoBehaviour {
    private sealed class Cell {
        public int index;
        public GameObject go;
        public MeshRenderer renderer;
        public string url;
        public string boundUrl;
        public int generation;
        public CancellationTokenSource cts;
    }

    private const float WorldHeight = 10f;
    private const int Columns = 3;

    // SwiftUI lays the control grid out in logical points with 8pt padding
    // and row gaps. Keep the gap in that same logical-unit space instead of
    // hardcoding a world-size constant that would make Unity cells
    // systematically smaller on the target phone.
    private static float PointWorld => LogicalUnits.PointsToWorld(1f, WorldHeight);
    private static float GapWorld => LogicalUnits.PointsToWorld(8f, WorldHeight);

    private readonly List<Cell> cells = new();
    private List<BrowseEntry> entries = new();
    private BookqApi api;
    private ImagePipeline pipeline;
    private PerfRecorder perf;
    private PocConfig config;
    private Action<string> openReader;
    private Texture2D placeholder;
    private float scrollPosBacking;
    // Same timestamped-history funnel as ReaderController.pos.
    private float scrollPos {
        get => scrollPosBacking;
        set {
            if (Mathf.Approximately(scrollPosBacking, value)) { scrollPosBacking = value; return; }
            scrollPosBacking = value;
            perf?.RecordPosition(value);
        }
    }
    /// Scroll offset in world units, sampled per display frame for stall
    /// detection. Read-only: scrolling writes stay inside the controller.
    public float CurrentScrollPos => scrollPos;
    private float maxScroll;
    private bool dragging;
    private Vector2 pointerStart;
    private Vector2 pointerLast;
    private int autoPhase;
    private double autoPhaseStartAt = -1;
    private bool autoInputMarked;
    private bool imageQuiescenceTimeoutMarked;
    private bool scrollSweepsCompleteMarked;

    private float Aspect => Mathf.Max(0.1f, (float)Screen.width / Mathf.Max(1, Screen.height));
    private float WorldWidth => WorldHeight * Aspect;
    private float PixelsPerWorldUnit => Screen.height / WorldHeight;

    public void Init(List<BrowseEntry> entries, BookqApi api, ImagePipeline pipeline,
                     PerfRecorder perf, PocConfig config, Action<string> openReader) {
        this.entries = entries;
        this.api = api;
        this.pipeline = pipeline;
        this.perf = perf;
        this.config = config;
        this.openReader = openReader;
        placeholder = new Texture2D(2, 3, TextureFormat.RGBA32, false);
        var pixels = new Color32[6];
        for (var i = 0; i < pixels.Length; i++) pixels[i] = new Color32(38, 38, 42, 255);
        placeholder.SetPixels32(pixels);
        placeholder.Apply();
        CreateCells();
        LayoutAndActivate();
        perf.SetCounter("browseColumns", Columns);
        perf.SetCounter("browseCellWidthPoints", LogicalUnits.WorldToPoints(CellWidth, WorldHeight));
        perf.SetCounter("browseRowPitchPoints", LogicalUnits.WorldToPoints(RowHeight, WorldHeight));
        perf.SetCounter("browseOverdrawRows", 1);
        // Same total-freeze evidence rationale as ReaderController.Open.
        perf.RecordPosition(scrollPos);
        perf.Mark("browse-content-ready");
    }

    private void CreateCells() {
        foreach (Transform child in transform) Destroy(child.gameObject);
        cells.Clear();
        for (var i = 0; i < entries.Count; i++) {
            var go = GameObject.CreatePrimitive(PrimitiveType.Quad);
            Destroy(go.GetComponent<Collider>());
            go.name = $"tile-{i}";
            go.transform.SetParent(transform, false);
            var renderer = go.GetComponent<MeshRenderer>();
            var shader = Shader.Find("Unlit/Texture");
            if (shader == null) throw new InvalidOperationException("Unlit/Texture shader stripped from player build");
            renderer.sharedMaterial = new Material(shader);
            renderer.sharedMaterial.mainTexture = placeholder;
            go.SetActive(false);
            cells.Add(new Cell { index = i, go = go, renderer = renderer, generation = 0 });
        }
    }

    private float CellWidth => (WorldWidth - GapWorld * (Columns + 1)) / Columns;
    private float CellHeight => CellWidth * 1.5f;
    private float RowHeight => CellHeight + GapWorld;

    private void LayoutAndActivate() {
        if (entries.Count == 0) return;
        var rows = (entries.Count + Columns - 1) / Columns;
        // SwiftUI's perf workload has 8pt LazyVStack padding at both ends
        // plus a 1pt bottom scroll sentinel. Rows themselves use the same
        // 8pt inter-row spacing modeled by RowHeight.
        var contentHeight = rows * CellHeight + (rows + 1) * GapWorld + PointWorld;
        maxScroll = Mathf.Max(0, contentHeight - WorldHeight);
        scrollPos = Mathf.Clamp(scrollPos, 0, maxScroll);

        var left = -WorldWidth / 2f;
        var top = WorldHeight / 2f;
        foreach (var cell in cells) {
            var row = cell.index / Columns;
            var col = cell.index % Columns;
            var x = left + GapWorld + CellWidth / 2f + col * (CellWidth + GapWorld);
            var y = top - GapWorld - CellHeight / 2f - row * RowHeight + scrollPos;
            cell.go.transform.localPosition = new Vector3(x, y, 0);
            cell.go.transform.localScale = new Vector3(CellWidth, CellHeight, 1);
            var visible = y + CellHeight / 2f > -WorldHeight / 2f - RowHeight
                       && y - CellHeight / 2f < WorldHeight / 2f + RowHeight;
            if (visible && !cell.go.activeSelf) Activate(cell);
            else if (!visible && cell.go.activeSelf) Deactivate(cell);
        }
    }

    private void Activate(Cell cell) {
        cell.go.SetActive(true);
        perf.Mark("tile-needed", cell.index);
        var entry = entries[cell.index];
        var url = api.CoverUrl(entry.node, entry.path, config.thumbWidth);
        if (url == cell.boundUrl) return;
        cell.url = url;
        cell.generation++;
        var generation = cell.generation;
        cell.cts?.Cancel();
        cell.cts = new CancellationTokenSource();
        // Visible cells own a pin for the whole load lifecycle, not only after
        // decode completion; otherwise an over-budget insert can evict the
        // visible texture before this controller ever protects it.
        if (!string.IsNullOrEmpty(url) && cell.boundUrl != url) {
            if (!string.IsNullOrEmpty(cell.boundUrl)) pipeline.Unpin(cell.boundUrl);
            pipeline.Pin(url);
            cell.boundUrl = url;
        }
        if (!string.IsNullOrEmpty(url)) _ = LoadCover(cell, url, generation, cell.cts.Token);
    }

    private void Deactivate(Cell cell) {
        cell.go.SetActive(false);
        cell.generation++;
        cell.cts?.Cancel();
        if (!string.IsNullOrEmpty(cell.boundUrl)) {
            pipeline.Unpin(cell.boundUrl);
            cell.boundUrl = null;
        }
        cell.renderer.sharedMaterial.mainTexture = placeholder;
    }

    private async System.Threading.Tasks.Task LoadCover(Cell cell, string url, int generation, CancellationToken token) {
        try {
            // Stock/parity preserves incumbent weak cancellation semantics:
            // a recycled cell cannot be bound by the stale completion, but
            // the underlying fetch/decode continues. Optimized cancellation
            // is the ablation being measured.
            var effectiveToken = config.pipeline == PerfPipelineMode.Optimized ? token : CancellationToken.None;
            var texture = await pipeline.LoadAsync(url, priority: 50, effectiveToken);
            if (token.IsCancellationRequested || generation != cell.generation || texture == null) return;
            cell.renderer.sharedMaterial.mainTexture = texture;
            perf.ImageBound(cell.index);
        } catch (OperationCanceledException) {
        } catch (Exception e) {
            Debug.LogWarning($"cover load failed: {e.Message}");
        }
    }

    private void Update() {
        HandleInput();
        if (config != null && config.scenario == "browse-scroll") AutoScroll();
        LayoutAndActivate();
    }

    private static float RoundTripProgress(float t) {
        // One cycle: 3.0s down, 0.3s hold, 3.0s up, 0.3s hold — the same
        // nominal timing as the SwiftUI control driver's programmatic animation.
        if (t >= 19.8f) return 0f;
        var local = t % 6.6f;
        if (local < 3.0f) return local / 3.0f;
        if (local < 3.3f) return 1f;
        if (local < 6.3f) return 1f - (local - 3.3f) / 3.0f;
        return 0f;
    }

    private void AdvanceAutoPhase(int phase) {
        autoPhase = phase;
        autoPhaseStartAt = NativeClock.Now();
    }

    private bool ImageQueueDrained() {
        if (pipeline.PendingRequests == 0 && pipeline.PendingDiskWrites == 0) return true;
        if (!imageQuiescenceTimeoutMarked && NativeClock.Now() - autoPhaseStartAt > 10.0) {
            perf.Mark("browse-image-quiescence-timeout");
            imageQuiescenceTimeoutMarked = true;
        }
        return false;
    }

    private void AutoScroll() {
        if (maxScroll <= 0) return;
        if (autoPhaseStartAt < 0) AdvanceAutoPhase(0);
        var now = NativeClock.Now();
        if (autoPhase == 0) {
            // The first viewport/overdraw covers are startup traffic, not part
            // of the scroll interaction. Wait for them before starting even the
            // nominal lead-in; otherwise whichever renderer happens to complete
            // those requests after the input baseline reports startup bytes as
            // scroll-measured bytes.
            if (ImageQueueDrained()) AdvanceAutoPhase(1);
            return;
        }
        if (autoPhase == 1) {
            if (now - autoPhaseStartAt < 1.0) return;
            AdvanceAutoPhase(config.cacheState == "hot" ? 2 : 4);
        }
        if (autoPhase == 2) {
            // Same-process memory-revisit seed. This silent round trip is not
            // part of the measured input window.
            var primeT = (float)(now - autoPhaseStartAt);
            if (primeT < 6.6f) {
                scrollPos = RoundTripProgress(primeT) * maxScroll;
                return;
            }
            scrollPos = 0;
            perf.Mark("browse-hot-priming-complete");
            AdvanceAutoPhase(3);
            return;
        }
        if (autoPhase == 3) {
            // Hot priming must also be causally closed: cover fetches still in
            // flight when priming ends cannot be allowed to complete after the
            // measured baseline and masquerade as measured scroll traffic.
            if (!ImageQueueDrained()) return;
            AdvanceAutoPhase(4);
        }

        // Measured phase. Use wall-clock time rather than accumulated frame
        // delta: a long hitch must compress/skip motion just as it does for a
        // user-visible animation clock, not stretch the deterministic workload
        // beyond the artifact boundary.
        var t = (float)(now - autoPhaseStartAt);
        if (!autoInputMarked) {
            perf.Input("programmatic-scroll-sweeps");
            autoInputMarked = true;
        }
        scrollPos = RoundTripProgress(t) * maxScroll;
        if (!scrollSweepsCompleteMarked && t >= 19.8f) {
            perf.Mark("browse-scroll-sweeps-complete");
            scrollSweepsCompleteMarked = true;
        }
    }

    private void HandleInput() {
        if (Input.touchCount == 0 && !Input.GetMouseButton(0) && !Input.GetMouseButtonDown(0)) {
            dragging = false;
            return;
        }
        Vector2 pos;
        var phase = TouchPhase.Moved;
        if (Input.touchCount > 0) {
            var t = Input.GetTouch(0);
            pos = t.position;
            phase = t.phase;
        } else {
            pos = Input.mousePosition;
            phase = Input.GetMouseButtonDown(0) ? TouchPhase.Began : TouchPhase.Moved;
            if (Input.GetMouseButtonUp(0)) phase = TouchPhase.Ended;
        }

        if (phase == TouchPhase.Began) {
            dragging = true;
            pointerStart = pos;
            pointerLast = pos;
        } else if (dragging && phase == TouchPhase.Moved) {
            var dy = pos.y - pointerLast.y;
            pointerLast = pos;
            scrollPos = Mathf.Clamp(scrollPos + dy / PixelsPerWorldUnit, 0, maxScroll);
        } else if (dragging && (phase == TouchPhase.Ended || phase == TouchPhase.Canceled)) {
            dragging = false;
            var dist = Vector2.Distance(pos, pointerStart);
            if (dist < 12f) HandleTap(pos);
        }
    }

    private void HandleTap(Vector2 screenPos) {
        var world = ScreenToWorld(screenPos);
        var left = -WorldWidth / 2f;
        var col = Mathf.FloorToInt((world.x - left - GapWorld) / (CellWidth + GapWorld));
        var yFromTop = WorldHeight / 2f - world.y + scrollPos - GapWorld;
        var row = Mathf.FloorToInt(yFromTop / RowHeight);
        var index = row * Columns + col;
        if (index >= 0 && index < entries.Count && col >= 0 && col < Columns) {
            var entry = entries[index];
            perf.Input("tap-tile", index);
            if (entry.leaf) openReader?.Invoke(entry.path);
        }
    }

    private Vector3 ScreenToWorld(Vector2 screen) {
        var x = (screen.x / Screen.width - 0.5f) * WorldWidth;
        var y = (screen.y / Screen.height - 0.5f) * WorldHeight;
        return new Vector3(x, y, 0);
    }

    private void OnDestroy() {
        foreach (var cell in cells) {
            cell.cts?.Cancel();
            if (!string.IsNullOrEmpty(cell.boundUrl)) pipeline?.Unpin(cell.boundUrl);
        }
        if (placeholder != null) Destroy(placeholder);
    }
}
