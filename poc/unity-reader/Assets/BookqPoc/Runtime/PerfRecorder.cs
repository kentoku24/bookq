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
    }

    public sealed class FrameSample {
        public double t;
        public double dtMs;
    }

    private readonly PocConfig config;
    private readonly List<PerfEvent> events = new();
    private readonly List<FrameSample> frames = new();
    private readonly Dictionary<string, double> counters = new();
    private readonly HashSet<int> pendingVisible = new();
    private readonly List<int> pendingSettled = new();
    private readonly object gate = new();
    private bool finished;
    public bool NativeVsyncActive;

    public PerfRecorder(PocConfig config) {
        this.config = config;
    }

    public double Now => NativeClock.Now();

    private double EventTime(double? nativeTimestamp = null) {
        // CADisplayLink.timestamp, CACurrentMediaTime and the editor fallback
        // already share their respective clock epoch. Do not synthesize an
        // offset from the first sample: doing so adds the polling delay to
        // every frame timestamp and biases input→visible latency.
        return nativeTimestamp ?? Now;
    }

    public void Input(string name, int index = -1) => AddEvent("input", name, index);
    public void Mark(string name, int index = -1) {
        if (name == "reader-settled") {
            lock (gate) pendingSettled.Add(index);
            return;
        }
        AddEvent("mark", name, index);
    }

    public void ImageBound(int index) {
        lock (gate) {
            pendingVisible.Add(index);
            events.Add(new PerfEvent { t = Now, type = "mark", name = "image-bound", index = index });
        }
    }

    // Cache-hit counterpart to ImageBound: queue only the next-display-callback
    // visibility mark when no new image binding is needed after an input.
    public void PageRenderable(int index) {
        lock (gate) pendingVisible.Add(index);
    }

    public void AddEvent(string type, string name, int index = -1) {
        lock (gate) {
            events.Add(new PerfEvent { t = Now, type = type, name = name, index = index });
        }
    }

    public void Frame(float dtSeconds, double? nativeTimestamp = null) {
        lock (gate) {
            var t = EventTime(nativeTimestamp);
            frames.Add(new FrameSample { t = t, dtMs = dtSeconds * 1000.0 });
            if (pendingVisible.Count > 0) {
                foreach (var idx in pendingVisible) {
                    events.Add(new PerfEvent { t = t, type = "mark", name = "page-visible", index = idx });
                }
                pendingVisible.Clear();
            }
            if (pendingSettled.Count > 0) {
                foreach (var idx in pendingSettled) {
                    events.Add(new PerfEvent { t = t, type = "mark", name = "reader-settled", index = idx });
                }
                pendingSettled.Clear();
            }
        }
    }

    public void Count(string name, double amount = 1.0) {
        lock (gate) {
            counters.TryGetValue(name, out var old);
            counters[name] = old + amount;
        }
    }

    public void SetCounter(string name, double value) {
        lock (gate) {
            counters[name] = value;
        }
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
            }
        }
        return path;
    }

    public string WriteSnapshot(bool final = false) {
        SetCounter("physFootprintBytes", VsyncBridge.PhysFootprintBytes());
        Dictionary<string, double> countersCopy;
        List<PerfEvent> eventsCopy;
        List<FrameSample> framesCopy;
        lock (gate) {
            countersCopy = new Dictionary<string, double>(counters);
            eventsCopy = new List<PerfEvent>(events);
            framesCopy = new List<FrameSample>(frames);
        }
        double refresh = 0;
        try {
            refresh = Screen.currentResolution.refreshRateRatio.value;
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
                nativeVsync = NativeVsyncActive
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
                cacheState = config.cacheState
            },
            events = eventsCopy,
            frames = framesCopy,
            counters = countersCopy,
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
