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
    private const float GapWorld = 0.22f;

    private readonly List<Cell> cells = new();
    private List<BrowseEntry> entries = new();
    private BookqApi api;
    private ImagePipeline pipeline;
    private PerfRecorder perf;
    private PocConfig config;
    private Action<string> openReader;
    private Texture2D placeholder;
    private float scrollPos;
    private float maxScroll;
    private bool dragging;
    private Vector2 pointerStart;
    private Vector2 pointerLast;
    private float autoTime;
    private bool autoInputMarked;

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
            renderer.sharedMaterial = new Material(Shader.Find("Unlit/Texture"));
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
        var contentHeight = rows * RowHeight + GapWorld;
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
            var texture = await pipeline.LoadAsync(url, priority: 50, token);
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
        // One cycle: 3.0s down, 0.22s hold, 3.0s up, 0.22s hold — the same
        // timing as the SwiftUI control driver's programmatic animation.
        if (t >= 19.32f) return 0f;
        var local = t % 6.44f;
        if (local < 3.0f) return local / 3.0f;
        if (local < 3.22f) return 1f;
        if (local < 6.22f) return 1f - (local - 3.22f) / 3.0f;
        return 0f;
    }

    private void AutoScroll() {
        if (maxScroll <= 0) return;
        autoTime += Time.deltaTime;
        // Match the SwiftUI control driver: after a 1s idle lead-in, perform
        // three down+up full-content round trips. In hot state one silent
        // round trip first seeds the memory tier; no input event is emitted
        // until the measured revisit starts.
        if (autoTime < 1f) return;
        var t = autoTime - 1f;
        if (config.cacheState == "hot") {
            if (t < 6.44f) {
                scrollPos = RoundTripProgress(t) * maxScroll;
                return;
            }
            t -= 6.44f;
        }
        if (!autoInputMarked) {
            perf.Input("programmatic-scroll-sweeps");
            autoInputMarked = true;
        }
        scrollPos = RoundTripProgress(t) * maxScroll;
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
