using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Threading.Tasks;
using Newtonsoft.Json;
using UnityEngine;
using UnityEngine.Networking;

/// Scenario-local performance recorder. The schema intentionally stores
/// compact frame samples separately from semantic events; frame timestamps
/// are display-callback relative and are primarily for alignment/debugging,
/// while dtMs is the primary cross-arm signal.
public sealed class PerfRecorder {
    public sealed class PerfEvent {
        public double t;
        public string type;
        public string name;
        public int index = -1;
        public int? target;
        // page-visible only: true when the page was already renderable at input
        // time (memory hit), false when a decode/bind produced it. Hit and miss
        // latencies measure different mechanisms and are aggregated separately.
        public bool? cacheHit;
    }

    public sealed class FrameSample {
        // t is callback receipt time; frameT/startT are the monotonic display
        // clock. Keeping them separate prevents a delayed/batched callback from
        // moving a long display interval out of the input window it caused.
        public double t;
        public double startT;
        public double frameT;
        public double dtMs;
        // Content position (reader strip pos in pages, or browse scroll offset
        // in world units) sampled at this display callback. Renderer-independent
        // stall evidence: while an input demands motion, frames whose position
        // does not advance are hitches no matter what the callback interval says.
        public double? pos;
    }

    private readonly PocConfig config;
    private readonly List<PerfEvent> events = new();
    private readonly List<FrameSample> frames = new();
    private readonly Dictionary<string, double> counters = new();
    private Dictionary<string, double> counterBaseline;
    // Timestamped content-position history. Position changes happen on the
    // main thread while native display samples drain in batches, so stamping
    // one current value onto a whole batch would misattribute pre-hitch
    // frames. Each frame instead looks up the position that was current at
    // its own display timestamp.
    private readonly List<(double t, double pos)> positionHistory = new();
    private const int PositionHistoryCapacity = 8192;
    private readonly Dictionary<int, double> pendingVisible = new();
    // Hit/miss origin of each queued visibility mark. First enqueue wins so a
    // memory hit is never reclassified by a tier upgrade inside the same frame.
    private readonly Dictionary<int, bool> pendingVisibleHit = new();
    private readonly List<(int index, double queuedAt)> pendingSettled = new();
    private readonly List<int> pendingVisibleReady = new();
    private readonly List<int> pendingSettledReady = new();
    private readonly object gate = new();
    private static readonly HashSet<string> PostFreezeIntegrityCounters = new() {
        "networkFailures", "imageDecodeFailures", "diskFailures",
        "diskWriteFailures", "diskWriteDrainTimeouts", "diskKeyCollisions",
    };
    private bool finished;
    private bool frozen;
    public bool NativeVsyncActive;

    private readonly int startThermalState;
    private readonly bool startLowPowerMode;

    public PerfRecorder(PocConfig config) {
        this.config = config;
        startThermalState = VsyncBridge.ThermalState();
        startLowPowerMode = VsyncBridge.LowPowerMode();
    }

    public double Now => NativeClock.Now();

    private double EventTime(double? nativeTimestamp = null) {
        // CADisplayLink.timestamp, CACurrentMediaTime and the editor fallback
        // already share their respective clock epoch. Do not synthesize an
        // offset from the first sample: doing so adds the polling delay to
        // every frame timestamp and biases input→visible latency.
        return nativeTimestamp ?? Now;
    }

    private bool IsMeasuredWindowStart(string name) {
        return config.scenario switch {
            "reader-open" => name == "open-reader",
            "browse-scroll" => name == "programmatic-scroll-sweeps",
            "reader-swipe" => name == "programmatic-swipe-burst",
            "reader-tap" or "memory-soak" => name == "programmatic-tap-burst",
            _ => false,
        };
    }

    public void Freeze() {
        lock (gate) {
            if (frozen) return;
            frozen = true;
            counters["physFootprintBytes"] = VsyncBridge.PhysFootprintBytes();
        }
    }

    private bool Frozen {
        get { lock (gate) return frozen; }
    }

    public void Input(string name, int index = -1, int? target = null, double? timestamp = null) {
        if (Frozen) return;
        if (IsMeasuredWindowStart(name)) {
            lock (gate) {
                counterBaseline ??= new Dictionary<string, double>(counters);
            }
        }
        AddEvent("input", name, index, target, timestamp);
    }
    public void Mark(string name, int index = -1) {
        if (Frozen) return;
        if (name == "reader-settled") {
            lock (gate) pendingSettled.Add((index, Now));
            return;
        }
        AddEvent("mark", name, index);
    }

    public void ImageBound(int index) {
        if (Frozen) return;
        lock (gate) {
            var now = Now;
            pendingVisible[index] = now;
            if (!pendingVisibleHit.ContainsKey(index)) pendingVisibleHit[index] = false;
            events.Add(new PerfEvent { t = now, type = "mark", name = "image-bound", index = index });
        }
    }

    // Cache-hit counterpart to ImageBound: queue only the next-display-callback
    // visibility mark when no new image binding is needed after an input.
    public void PageRenderable(int index) {
        if (Frozen) return;
        lock (gate) {
            pendingVisible[index] = Now;
            if (!pendingVisibleHit.ContainsKey(index)) pendingVisibleHit[index] = true;
        }
    }

    public void AddEvent(string type, string name, int index = -1, int? target = null, double? timestamp = null) {
        if (Frozen) return;
        lock (gate) {
            events.Add(new PerfEvent { t = timestamp ?? Now, type = type, name = name, index = index, target = target });
        }
    }

    /// Record the content position at the current time. Cheap; called by the
    /// reader/browse controllers whenever their position value changes.
    public void RecordPosition(double pos) {
        if (Frozen) return;
        lock (gate) {
            if (positionHistory.Count >= PositionHistoryCapacity) positionHistory.RemoveAt(0);
            positionHistory.Add((Now, pos));
        }
    }

    /// Latest recorded position at or before display time `t`, or null when
    /// nothing was published yet. History is append-only in time order, so
    /// scanning backwards exits early and stays near the tail.
    private double? PositionAtLocked(double t) {
        for (var i = positionHistory.Count - 1; i >= 0; i--) {
            if (positionHistory[i].t <= t + 0.0000001) return positionHistory[i].pos;
        }
        return null;
    }

    public void Frame(float dtSeconds, double? nativeTimestamp = null, double? nativeFrameTimestamp = null) {
        if (Frozen) return;
        lock (gate) {
            var t = EventTime(nativeTimestamp);
            var frameT = EventTime(nativeFrameTimestamp ?? nativeTimestamp);
            frames.Add(new FrameSample { t = t, startT = frameT - dtSeconds, frameT = frameT, dtMs = dtSeconds * 1000.0, pos = PositionAtLocked(frameT) });
            if (pendingVisible.Count > 0) {
                // Native display samples are drained in batches. A sample that
                // is only observed now can still carry a receipt timestamp from
                // before image-bound; flushing onto it would invert causality.
                pendingVisibleReady.Clear();
                foreach (var item in pendingVisible) {
                    if (item.Value <= t + 0.0000001) pendingVisibleReady.Add(item.Key);
                }
                foreach (var idx in pendingVisibleReady) {
                    pendingVisibleHit.TryGetValue(idx, out var hit);
                    events.Add(new PerfEvent { t = t, type = "mark", name = "page-visible", index = idx, cacheHit = hit });
                    pendingVisible.Remove(idx);
                    pendingVisibleHit.Remove(idx);
                }
            }
            if (pendingSettled.Count > 0) {
                pendingSettledReady.Clear();
                for (var i = 0; i < pendingSettled.Count; i++) {
                    if (pendingSettled[i].queuedAt <= t + 0.0000001) pendingSettledReady.Add(i);
                }
                foreach (var listIndex in pendingSettledReady) {
                    events.Add(new PerfEvent { t = t, type = "mark", name = "reader-settled", index = pendingSettled[listIndex].index });
                }
                for (var i = pendingSettledReady.Count - 1; i >= 0; i--) {
                    pendingSettled.RemoveAt(pendingSettledReady[i]);
                }
            }
        }
    }

    public void Count(string name, double amount = 1.0) {
        lock (gate) {
            if (frozen && !PostFreezeIntegrityCounters.Contains(name)) return;
            counters.TryGetValue(name, out var old);
            counters[name] = old + amount;
        }
    }

    public void SetCounter(string name, double value) {
        lock (gate) {
            if (frozen) return;
            counters[name] = value;
        }
    }

    /// Compact single-token-safe form for embedding diagnostics inside event
    /// names: alphanumerics plus a few separators, everything else collapsed,
    /// hard-truncated so the artifact stays schema-clean.
    public static string SanitizeDiagnostic(string text) {
        if (string.IsNullOrEmpty(text)) return "unknown";
        var sb = new StringBuilder(text.Length);
        var lastDash = false;
        foreach (var ch in text) {
            if (char.IsLetterOrDigit(ch) || ch == '.' || ch == '_' || ch == ':') {
                sb.Append(ch);
                lastDash = false;
            } else if (!lastDash) {
                sb.Append('-');
                lastDash = true;
            }
        }
        var outText = sb.ToString().Trim('-');
        return outText.Length <= 96 ? outText : outText.Substring(0, 96);
    }

    public async Task<string> FinishAndWriteAsync() {
        lock (gate) {
            if (finished) return null;
            finished = true;
        }
        var path = WriteSnapshot(final: true);
        if (!string.IsNullOrEmpty(config.uploadUrl)) {
            try {
                var json = File.ReadAllText(path);
                using var req = new UnityWebRequest(config.uploadUrl, UnityWebRequest.kHttpVerbPOST);
                req.uploadHandler = new UploadHandlerRaw(Encoding.UTF8.GetBytes(json));
                req.downloadHandler = new DownloadHandlerBuffer();
                req.SetRequestHeader("Content-Type", "application/json");
                var op = req.SendWebRequest();
                while (!op.isDone) await Task.Yield();
            } catch (Exception e) {
                Debug.LogWarning($"perf upload failed: {e.Message}");
                Mark("upload-error:" + SanitizeDiagnostic(e.GetType().Name + " " + e.Message));
            }
        }
        return path;
    }

    public string WriteSnapshot(bool final = false) {
        if (!Frozen) SetCounter("physFootprintBytes", VsyncBridge.PhysFootprintBytes());
        Dictionary<string, double> countersCopy;
        Dictionary<string, double> baselineCopy;
        List<PerfEvent> eventsCopy;
        List<FrameSample> framesCopy;
        lock (gate) {
            countersCopy = new Dictionary<string, double>(counters);
            baselineCopy = counterBaseline == null ? null : new Dictionary<string, double>(counterBaseline);
            eventsCopy = new List<PerfEvent>(events);
            framesCopy = new List<FrameSample>(frames);
        }
        Dictionary<string, double> measuredCopy = null;
        if (baselineCopy != null) {
            measuredCopy = new Dictionary<string, double>();
            foreach (var kv in countersCopy) {
                baselineCopy.TryGetValue(kv.Key, out var baseline);
                measuredCopy[kv.Key] = Math.Max(0, kv.Value - baseline);
            }
        }
        double refresh = 0;
        try {
            // Hardware maximum, not the opportunistic current rate: on
            // fixed-60Hz devices this yields 60 (correct denominator), on
            // ProMotion it yields 120 even if the system throttles downward
            // mid-run — which is exactly the anti-gaming property the
            // measurement deadline needs.
            refresh = VsyncBridge.MaxFramesPerSecond;
        } catch { }
        var payload = new {
            client = "unity",
            arm = config.Arm,
            scenario = config.scenario,
            run = config.run,
            cacheState = config.cacheState,
            device = new {
                model = SystemInfo.deviceModel,
                os = SystemInfo.operatingSystem,
                refreshHz = refresh,
                nativeVsync = NativeVsyncActive,
                // Thermal/power pressure invalidates cross-arm comparison but is
                // invisible in frame data alone; record both endpoints of the run.
                thermalStateStart = startThermalState,
                thermalStateEnd = VsyncBridge.ThermalState(),
                lowPowerModeStart = startLowPowerMode,
                lowPowerModeEnd = VsyncBridge.LowPowerMode()
            },
            config = new {
                targetFrameRate = config.targetFrameRate,
                readerWidth = config.readerWidth,
                thumbWidth = config.thumbWidth,
                prefetchAhead = config.prefetchAhead,
                prefetchBehind = config.prefetchBehind,
                textureBudgetMiB = config.textureBudgetMiB,
                diskCache = config.DiskCacheEnabled,
                concurrency = config.concurrency,
                nativeVsync = NativeVsyncActive,
                cacheState = config.cacheState,
                durationSec = config.perfDurationSec,
                launchArgSource = config.launchArgSource,
                managedLaunchArgCount = config.managedLaunchArgCount,
                nativeLaunchArgCount = config.nativeLaunchArgCount,
                buildConfiguration = config.buildConfiguration,
                // Compile-time fact (cannot be self-misreported): Unity development
                // builds change compilation/optimization and are never valid for
                // the authoritative matrix.
                developmentBuild = Debug.isDebugBuild,
                simulatorBuilt = VsyncBridge.SimulatorBuilt
            },
            events = eventsCopy,
            frames = framesCopy,
            counters = countersCopy,
            measuredCounters = measuredCopy,
            final = final
        };
        var json = JsonConvert.SerializeObject(payload, Formatting.Indented);
        Directory.CreateDirectory(Application.persistentDataPath);
        var name = final
            ? $"perf-{config.scenario}-run{config.run}-final.json"
            : "perf-latest.json";
        var path = Path.Combine(Application.persistentDataPath, name);
        File.WriteAllText(path, json);
        return path;
    }
}
