using System;
using System.Collections.Generic;
using Stopwatch = System.Diagnostics.Stopwatch;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using UnityEngine;
using UnityEngine.Networking;

/// Priority/coalescing image pipeline for the PoC. All public methods are
/// expected on Unity's main thread or on continuations captured from it;
/// texture creation/destruction is never intentionally moved to a threadpool.
public sealed class ImagePipeline {
    private sealed class CacheEntry {
        public Texture2D texture;
        public long bytes;
        public long lastUse;
    }

    private sealed class SharedRequest {
        public string url;
        public int priority;
        public int waiters;
        public bool started;
        public bool abortRequested;
        public UnityWebRequest webRequest;
        public readonly TaskCompletionSource<Texture2D> completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private readonly PocConfig config;
    private readonly PerfRecorder perf;
    private readonly string bearerToken;
    private readonly Dictionary<string, CacheEntry> memory = new();
    private readonly Dictionary<string, int> pinCounts = new();
    private readonly Dictionary<string, List<Texture2D>> destroyOnUnpin = new();
    private readonly Dictionary<string, SharedRequest> inflight = new();
    private readonly List<SharedRequest> queued = new();
    private readonly object gate = new();
    private readonly object diskWriteGate = new();
    private readonly string diskRoot;
    private readonly string diskKey;
    private int active;
    private int pendingDiskWrites;
    private long useClock;
    private long memoryBytes;

    public ImagePipeline(PocConfig config, PerfRecorder perf, string bearerToken = "") {
        this.config = config;
        this.perf = perf;
        this.bearerToken = bearerToken ?? "";
        diskRoot = Path.Combine(Application.persistentDataPath, "imgcache");
        if (config.DiskCacheEnabled) {
            perf.SetCounter("diskEntriesAtStart", CountPersistedDiskEntries());
        }
        diskKey = LoadOrCreateDiskKey();
    }

    private int CountPersistedDiskEntries() {
        try {
            return Directory.Exists(diskRoot) ? new DirectoryInfo(diskRoot).GetFiles("*.bin").Length : 0;
        } catch {
            return 0;
        }
    }

    public long ResidentBytes {
        get { lock (gate) return memoryBytes; }
    }

    // Queued plus active image requests. Browse uses this only as a startup
    // quiescence gate so pre-input cover traffic cannot leak across the
    // measured-input counter baseline merely because its completion raced it.
    public int PendingRequests {
        // Include detached active generations whose final waiter cancelled.
        // Zero/nonzero is what the quiescence gates need; max avoids
        // double-counting normal active requests that remain in inflight.
        get { lock (gate) return Math.Max(inflight.Count, active + queued.Count); }
    }

    // Detached write-behind commits. They are outside display latency, but a
    // measured counter baseline may not be taken while startup/priming writes
    // are still causally open.
    public int PendingDiskWrites {
        get { lock (gate) return pendingDiskWrites; }
    }

    public Texture2D TryGetMemory(string url) {
        lock (gate) {
            if (memory.TryGetValue(url, out var entry)) {
                entry.lastUse = ++useClock;
                perf.Count("imageMemoryHits");
                return entry.texture;
            }
        }
        return null;
    }

    // Unity forbids Object.Destroy outside play mode (EditMode tests), where
    // immediate destruction is required. In play mode deferred Destroy is
    // correct because the current frame may still reference the texture.
    private static void DestroyTexture(Texture2D tex) {
        if (tex == null) return;
        if (Application.isPlaying) UnityEngine.Object.Destroy(tex);
        else UnityEngine.Object.DestroyImmediate(tex);
    }

    // Measurement-only residency probe. Unlike TryGetMemory this does not count
    // a cache hit merely because the harness is deciding whether the target was
    // already renderable at input time.
    public bool HasMemory(string url) {
        lock (gate) return memory.ContainsKey(url);
    }

    public void Pin(string url) {
        lock (gate) {
            pinCounts[url] = pinCounts.TryGetValue(url, out var count) ? count + 1 : 1;
        }
    }

    public void Unpin(string url) {
        lock (gate) {
            if (!pinCounts.TryGetValue(url, out var count)) return;
            if (count <= 1) {
                pinCounts.Remove(url);
                // Textures whose destruction was deferred because the URL was
                // still pinned (see AddMemory) become collectable exactly here.
                if (destroyOnUnpin.TryGetValue(url, out var pending)) {
                    destroyOnUnpin.Remove(url);
                    foreach (var tex in pending) {
                        DestroyTexture(tex);
                    }
                }
            } else {
                pinCounts[url] = count - 1;
            }
        }
    }

    public async Task<Texture2D> LoadAsync(string url, int priority, CancellationToken cancellationToken) {
        if (string.IsNullOrEmpty(url) || cancellationToken.IsCancellationRequested) return null;
        var hit = TryGetMemory(url);
        if (hit != null) return hit;

        SharedRequest req;
        lock (gate) {
            if (!inflight.TryGetValue(url, out req)) {
                req = new SharedRequest { url = url, priority = priority };
                inflight[url] = req;
                queued.Add(req);
            } else if (priority > req.priority) {
                req.priority = priority;
            }
            req.waiters++;
            PumpLocked();
        }

        try {
            return await WithCancellation(req.completion.Task, cancellationToken);
        } finally {
            SharedRequest toAbort = null;
            lock (gate) {
                req.waiters = Math.Max(0, req.waiters - 1);
                if (req.waiters == 0 && !req.completion.Task.IsCompleted) {
                    req.abortRequested = true;
                    // A zero-waiter generation is dead even when it has started
                    // but not yet reached the UnityWebRequest assignment (for
                    // example while probing/decoding the disk tier). Detach it
                    // immediately so a visible re-entry cannot join a generation
                    // whose abort flag suppresses the network fallback; the old
                    // generation may finish only as an explicitly counted orphan.
                    inflight.Remove(req.url);
                    if (req.webRequest != null) {
                        toAbort = req;
                    } else if (!req.started) {
                        // Queued requests have no UnityWebRequest to Abort yet;
                        // remove them before a slot opens so scrolling away cannot
                        // create orphaned network/decode work with zero waiters.
                        queued.Remove(req);
                        req.completion.TrySetCanceled();
                        perf.Count("cancelledRequests");
                    }
                }
            }
            if (toAbort != null) {
                try {
                    toAbort.webRequest.Abort();
                } catch { }
            }
        }
    }

    public void Prefetch(string url, int priority, CancellationToken cancellationToken) {
        _ = PrefetchSwallowed(url, priority, cancellationToken);
    }

    private async Task PrefetchSwallowed(string url, int priority, CancellationToken cancellationToken) {
        try { _ = await LoadAsync(url, priority, cancellationToken); }
        catch (OperationCanceledException) { }
        catch (Exception e) { Debug.LogWarning($"prefetch failed: {e.Message}"); }
    }

    private static async Task<T> WithCancellation<T>(Task<T> task, CancellationToken token) {
        if (!token.CanBeCanceled) return await task;
        var cancel = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        using (token.Register(() => cancel.TrySetResult(true))) {
            var done = await Task.WhenAny(task, cancel.Task);
            if (done == cancel.Task) throw new OperationCanceledException(token);
            return await task;
        }
    }

    private void PumpLocked() {
        var concurrencyLimit = config.concurrency > 0 ? config.concurrency : int.MaxValue;
        while (active < concurrencyLimit) {
            SharedRequest next = null;
            foreach (var req in queued) {
                if (!req.started && (next == null || req.priority > next.priority)) next = req;
            }
            if (next == null) return;
            next.started = true;
            queued.Remove(next);
            active++;
            _ = RunRequest(next);
        }
    }

    private void FinishRequest(SharedRequest req) {
        lock (gate) {
            active = Math.Max(0, active - 1);
            if (inflight.TryGetValue(req.url, out var current) && ReferenceEquals(current, req)) {
                inflight.Remove(req.url);
            }
            PumpLocked();
        }
    }

    private async Task RunRequest(SharedRequest req) {
        Texture2D texture = null;
        Exception failure = null;
        try {
            if (config.DiskCacheEnabled) {
                texture = await TryLoadDisk(req.url, req);
            }
            if (texture == null && !req.abortRequested) {
                // A zero-waiter request must not fall through into a fresh
                // network fetch merely because its cache-file decode was aborted.
                texture = await LoadNetwork(req);
            }
            if (texture != null) {
                AddMemory(req.url, texture);
                bool orphaned;
                lock (gate) orphaned = req.waiters == 0;
                if (orphaned) perf.Count("orphanedDecodes");
            }
        } catch (Exception e) {
            failure = e;
        }

        if (texture != null) req.completion.TrySetResult(texture);
        else req.completion.TrySetException(failure ?? new InvalidOperationException("image load failed"));
        FinishRequest(req);
    }

    public static UnityWebRequest CreateTextureRequest(string url) {
        // UnityWebRequestTexture.GetTexture uses DownloadedTextureParams.Default,
        // which includes a mip chain. Mip generation adds decode/upload cost and
        // ~33% memory that SwiftUI does not pay for these full-screen quads. The
        // pages are never sampled from C#, so leave Readable off as well; that
        // avoids a second CPU-side texture copy.
        var parameters = new DownloadedTextureParams {
            flags = DownloadedTextureFlags.None,
            mipmapCount = -1,
        };
        var uwr = new UnityWebRequest(url, UnityWebRequest.kHttpVerbGET);
        uwr.downloadHandler = new DownloadHandlerTexture(parameters);
        return uwr;
    }

    private async Task<Texture2D> LoadNetwork(SharedRequest req) {
        if (req.abortRequested) return null;
        var sw = Stopwatch.StartNew();
        using var uwr = CreateTextureRequest(req.url);
        req.webRequest = uwr;
        if (!string.IsNullOrEmpty(bearerToken)) uwr.SetRequestHeader("Authorization", "Bearer " + bearerToken);
        var op = uwr.SendWebRequest();
        while (!op.isDone) await Task.Yield();
        sw.Stop();

        var handler = (DownloadHandlerTexture)uwr.downloadHandler;
        // DownloadHandlerTexture.data can be null in modern Unity versions even
        // after a successful texture decode. nativeData is the supported
        // allocation-free view of the compressed response; copy it only when the
        // disk-cache arm needs persistence. Extract the byte count before the
        // result branch: unsupported original GIF/WebP bytes are still network
        // workload in the parity arm even though their decode must fail closed.
        var nativeData = handler.nativeData;
        byte[] compressedBytes = null;
        var compressedLength = 0;
        if (nativeData.IsCreated && nativeData.Length > 0) {
            compressedLength = nativeData.Length;
            if (config.DiskCacheEnabled) compressedBytes = nativeData.ToArray();
        } else if (handler.data != null && handler.data.Length > 0) {
            compressedBytes = handler.data;
            compressedLength = handler.data.Length;
        } else if (uwr.downloadedBytes > 0) {
            // Never silently report a zero-byte network workload on a Unity
            // version whose texture handler hides the compressed buffer.
            compressedLength = (int)Math.Min(int.MaxValue, uwr.downloadedBytes);
        }
        if (compressedLength > 0
            && (uwr.result == UnityWebRequest.Result.Success || uwr.result == UnityWebRequest.Result.DataProcessingError)) {
            perf.Count("imageNetworkBytes", compressedLength);
        }
        if (uwr.result != UnityWebRequest.Result.Success) {
            // DownloadHandlerTexture reports unsupported/corrupt image data as
            // DataProcessingError. That is a decode boundary, not a transport
            // failure; conflating it would invalidate the parity arm for the
            // exact GIF/WebP passthrough behavior the fixture is meant to expose.
            if (req.abortRequested) perf.Count("cancelledRequests");
            else if (uwr.result == UnityWebRequest.Result.DataProcessingError) perf.Count("imageDecodeFailures");
            else perf.Count("networkFailures");
            return null;
        }
        var texture = handler.texture;
        if (texture == null) {
            perf.Count("imageDecodeFailures");
            return null;
        }
        perf.Count("unityNetworkDecodeMsTotal", sw.Elapsed.TotalMilliseconds);
        if (config.DiskCacheEnabled && compressedBytes != null && compressedBytes.Length > 0) {
            lock (gate) pendingDiskWrites++;
            _ = WriteDiskTracked(req.url, compressedBytes);
        }
        return texture;
    }

    private static long EstimatedTextureBytes(Texture2D texture) {
        // Cache capacity is a cross-renderer control variable, not a claim
        // about Unity's opaque backing-store format. Use the same canonical
        // RGBA texel cost as the SwiftUI arms; phys_footprint remains the
        // actual memory measurement.
        return (long)texture.width * texture.height * 4;
    }

    private void AddMemory(string url, Texture2D texture) {
        if (texture == null) return;
        var cost = EstimatedTextureBytes(texture);
        lock (gate) {
            if (memory.TryGetValue(url, out var old)) {
                memoryBytes -= old.bytes;
                // A pinned old texture may still be on screen in a page whose
                // replacement has not bound yet; destroying it here would blank
                // visible content. Defer destruction to the final unpin instead.
                if (old.texture != texture && old.texture != null) {
                    if (pinCounts.ContainsKey(url)) {
                        if (!destroyOnUnpin.TryGetValue(url, out var pending)) {
                            destroyOnUnpin[url] = pending = new List<Texture2D>();
                        }
                        pending.Add(old.texture);
                    } else {
                        DestroyTexture(old.texture);
                    }
                }
            }
            memory[url] = new CacheEntry { texture = texture, bytes = cost, lastUse = ++useClock };
            memoryBytes += cost;
            perf.Count("imageBytesBound", cost);
            EvictLocked();
        }
    }

    private void EvictLocked() {
        var budget = (long)config.textureBudgetMiB * 1024 * 1024;
        while (memoryBytes > budget) {
            var candidate = memory
                .Where(kv => !pinCounts.ContainsKey(kv.Key))
                .OrderBy(kv => kv.Value.lastUse)
                .Select(kv => kv.Key)
                .FirstOrDefault();
            if (candidate == null) {
                perf.Count("pinBlockedEvictions");
                return;
            }
            var entry = memory[candidate];
            memory.Remove(candidate);
            memoryBytes -= entry.bytes;
            perf.Count("textureEvictions");
            DestroyTexture(entry.texture);
        }
    }

    // MARK: compressed disk cache


    private static string HexString(byte[] bytes) {
        return BitConverter.ToString(bytes).Replace("-", "").ToLowerInvariant();
    }

    private string LoadOrCreateDiskKey() {
        try {
            Directory.CreateDirectory(diskRoot);
            // Keep the keyed-hash material outside the *.bin cache-entry
            // namespace; PruneDisk must never mistake it for an evictable image.
            var path = Path.Combine(diskRoot, "cache.key");
            if (File.Exists(path)) return HexString(File.ReadAllBytes(path));
            var bytes = new byte[32];
            using (var rng = RandomNumberGenerator.Create()) rng.GetBytes(bytes);
            File.WriteAllBytes(path, bytes);
            return HexString(bytes);
        } catch {
            return "no-key";
        }
    }

    private string DiskKey(string url) {
        using var sha = SHA256.Create();
        var bytes = sha.ComputeHash(Encoding.UTF8.GetBytes(diskKey + "\n" + url));
        return HexString(bytes).ToLowerInvariant();
    }

    private (string bin, string url) DiskPaths(string url) {
        var key = DiskKey(url);
        return (Path.Combine(diskRoot, key + ".bin"), Path.Combine(diskRoot, key + ".url"));
    }

    private async Task<Texture2D> TryLoadDisk(string url, SharedRequest req) {
        var (bin, urlPath) = DiskPaths(url);
        var diskState = await Task.Run(() => {
            try {
                if (!File.Exists(bin) || !File.Exists(urlPath)) return (exists: false, storedUrl: (string)null, collision: false);
                var storedUrl = File.ReadAllText(urlPath);
                return (exists: true, storedUrl, collision: storedUrl != url);
            } catch {
                return (exists: false, storedUrl: (string)null, collision: false);
            }
        });
        if (!diskState.exists) return null;
        if (diskState.collision) {
            perf.Count("diskKeyCollisions");
            return null;
        }
        // Count the compressed-byte hit before decode so a corrupt cache
        // entry is visible as both a hit and a decode/disk failure.
        perf.Count("imageDiskHits");

        // Route the cached compressed bytes back through DownloadHandlerTexture
        // by file URL. This preserves the same worker-thread decode path as the
        // network arm; Texture2D.LoadImage here would be a synchronous main-thread
        // decode and would intentionally invalidate the optimized-pipeline comparison.
        var sw = Stopwatch.StartNew();
        using var uwr = CreateTextureRequest(new Uri(bin).AbsoluteUri);
        req.webRequest = uwr;
        var op = uwr.SendWebRequest();
        while (!op.isDone) await Task.Yield();
        sw.Stop();
        if (uwr.result != UnityWebRequest.Result.Success) {
            perf.Count(req.abortRequested ? "cancelledRequests" : "diskFailures");
            return null;
        }
        var texture = ((DownloadHandlerTexture)uwr.downloadHandler).texture;
        if (texture == null) {
            perf.Count("imageDecodeFailures");
            return null;
        }
        perf.Count("unityDiskDecodeMsTotal", sw.Elapsed.TotalMilliseconds);
        // Pruning is LRU, not FIFO: a successful disk hit renews recency.
        try { File.SetLastWriteTimeUtc(bin, DateTime.UtcNow); } catch { }
        return texture;
    }

    // Write-behind persistence must stay off the input→visible critical path,
    // but seed-process termination still needs a deterministic drain point.
    // The counter is process-local bookkeeping only; writes themselves remain
    // detached from the request completion path.
    private async Task WriteDiskTracked(string url, byte[] data) {
        try {
            await WriteDisk(url, data);
        } finally {
            lock (gate) pendingDiskWrites = Math.Max(0, pendingDiskWrites - 1);
        }
    }

    public async Task DrainDiskWritesAsync(double timeoutSec = 5) {
        var started = DateTime.UtcNow;
        var stableMs = 0.0;
        while (true) {
            int writes;
            int requests;
            lock (gate) {
                writes = pendingDiskWrites;
                requests = Math.Max(inflight.Count, active + queued.Count);
            }
            // A response landing after a write-only drain can create a new
            // cache write. For warm seeds, wait until request traffic and its
            // write-behind tail are simultaneously stable.
            if (writes == 0 && requests == 0) {
                stableMs += 10;
                if (stableMs >= 100) return;
            } else {
                stableMs = 0;
            }
            if ((DateTime.UtcNow - started).TotalSeconds >= timeoutSec) {
                perf.Count("diskWriteDrainTimeouts");
                return;
            }
            await Task.Delay(10);
        }
    }

    private async Task WriteDisk(string url, byte[] data) {
        var sw = Stopwatch.StartNew();
        try {
            var (bin, urlPath) = DiskPaths(url);
            // Concurrent re-fetches of the same URL can happen after an
            // abort/re-entry. A fixed tmp name would make those write-behind
            // tasks delete or move each other's partial file.
            var tmp = bin + "." + Guid.NewGuid().ToString("N") + ".tmp";
            await Task.Run(() => {
                // write-behind tasks are intentionally concurrent for latency,
                // but destination replacement for one key must be atomic with
                // respect to another generation of the same key. Serialize the
                // short critical section instead of letting Exists/Delete/Move
                // probes interleave into spurious cache-write failures.
                lock (diskWriteGate) {
                    Directory.CreateDirectory(diskRoot);
                    File.WriteAllBytes(tmp, data);
                    if (File.Exists(bin)) File.Delete(bin);
                    File.Move(tmp, bin);
                    File.WriteAllText(urlPath, url);
                    // Directory enumeration/eviction is disk IO too. Keep it off
                    // Unity's main thread just as the SwiftUI optimized store does.
                    PruneDisk();
                }
            });
        } catch (Exception e) {
            perf.Count("diskWriteFailures");
            Debug.LogWarning($"disk cache write failed: {e.Message}");
        } finally {
            sw.Stop();
            perf.Count("diskWriteMsTotal", sw.Elapsed.TotalMilliseconds);
        }
    }

    private void PruneDisk() {
        try {
            var budget = (long)config.diskCacheMiB * 1024 * 1024;
            var files = new DirectoryInfo(diskRoot).GetFiles("*.bin")
                .OrderBy(f => f.LastWriteTimeUtc).ToList();
            long total = files.Sum(f => f.Length);
            foreach (var file in files) {
                if (total <= budget) break;
                total -= file.Length;
                var key = Path.GetFileNameWithoutExtension(file.Name);
                file.Delete();
                var urlFile = Path.Combine(diskRoot, key + ".url");
                if (File.Exists(urlFile)) File.Delete(urlFile);
                perf.Count("diskEvictions");
            }
        } catch { }
    }
}
