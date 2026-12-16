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
    private readonly Dictionary<string, SharedRequest> inflight = new();
    private readonly List<SharedRequest> queued = new();
    private readonly object gate = new();
    private readonly string diskRoot;
    private readonly string diskKey;
    private int active;
    private long useClock;
    private long memoryBytes;

    public ImagePipeline(PocConfig config, PerfRecorder perf, string bearerToken = "") {
        this.config = config;
        this.perf = perf;
        this.bearerToken = bearerToken ?? "";
        diskRoot = Path.Combine(Application.persistentDataPath, "imgcache");
        diskKey = LoadOrCreateDiskKey();
    }

    public long ResidentBytes {
        get { lock (gate) return memoryBytes; }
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
            if (count <= 1) pinCounts.Remove(url);
            else pinCounts[url] = count - 1;
        }
    }

    public async Task<Texture2D> LoadAsync(string url, int priority, CancellationToken cancellationToken) {
        if (string.IsNullOrEmpty(url)) return null;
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
                    if (req.webRequest != null) {
                        toAbort = req;
                    } else if (!req.started) {
                        // Queued requests have no UnityWebRequest to Abort yet;
                        // remove them before a slot opens so scrolling away cannot
                        // create orphaned network/decode work with zero waiters.
                        queued.Remove(req);
                        inflight.Remove(req.url);
                        req.completion.TrySetCanceled();
                        perf.Count("cancelledRequests");
                    }
                }
            }
            if (toAbort != null) {
                try {
                    if (toAbort.webRequest.downloadedBytes > 0) perf.Count("orphanedDecodes");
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
        while (active < config.concurrency) {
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
            inflight.Remove(req.url);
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
            if (texture != null) AddMemory(req.url, texture);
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
        // avoids a second CPU-side texture copy; the cache then estimates cost
        // from the actual TextureFormat rather than assuming RGBA32.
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

        if (uwr.result != UnityWebRequest.Result.Success) {
            perf.Count(req.abortRequested ? "cancelledRequests" : "networkFailures");
            return null;
        }
        var handler = (DownloadHandlerTexture)uwr.downloadHandler;
        // DownloadHandlerTexture.data can be null in modern Unity versions even
        // after a successful texture decode. nativeData is the supported
        // allocation-free view of the compressed response; copy it only when the
        // disk-cache arm needs persistence.
        var nativeData = handler.nativeData;
        var compressedLength = nativeData.IsCreated ? nativeData.Length : 0;
        if (compressedLength > 0) perf.Count("imageNetworkBytes", compressedLength);
        var texture = handler.texture;
        if (texture == null) {
            perf.Count("imageDecodeFailures");
            return null;
        }
        perf.Count("networkImageLoadMsTotal", sw.Elapsed.TotalMilliseconds);
        if (config.DiskCacheEnabled && compressedLength > 0) {
            _ = WriteDisk(req.url, nativeData.ToArray());
        }
        return texture;
    }

    private static long EstimatedTextureBytes(Texture2D texture) {
        var pixels = (long)texture.width * texture.height;
        return texture.format switch {
            TextureFormat.Alpha8 => pixels,
            TextureFormat.RGB24 => pixels * 3,
            TextureFormat.RGB565 => pixels * 2,
            _ => pixels * 4,
        };
    }

    private void AddMemory(string url, Texture2D texture) {
        if (texture == null) return;
        var cost = EstimatedTextureBytes(texture);
        lock (gate) {
            if (memory.TryGetValue(url, out var old)) {
                memoryBytes -= old.bytes;
                if (old.texture != texture && old.texture != null) UnityEngine.Object.Destroy(old.texture);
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
            if (entry.texture != null) UnityEngine.Object.Destroy(entry.texture);
        }
    }

    // MARK: compressed disk cache


    private static string HexString(byte[] bytes) {
        return BitConverter.ToString(bytes).Replace("-", "").ToLowerInvariant();
    }

    private string LoadOrCreateDiskKey() {
        try {
            Directory.CreateDirectory(diskRoot);
            var path = Path.Combine(diskRoot, "key.bin");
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
        try {
            if (!File.Exists(bin) || !File.Exists(urlPath)) return null;
            var storedUrl = File.ReadAllText(urlPath);
            if (storedUrl != url) {
                perf.Count("diskKeyCollisions");
                return null;
            }
            // Count the compressed-byte hit before decode so a corrupt cache
            // entry is visible as both a hit and a decode/disk failure.
            perf.Count("imageDiskHits");
        } catch {
            return null;
        }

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
        perf.Count("unityDecodeMsTotal", sw.Elapsed.TotalMilliseconds);
        // Pruning is LRU, not FIFO: a successful disk hit renews recency.
        try { File.SetLastWriteTimeUtc(bin, DateTime.UtcNow); } catch { }
        return texture;
    }

    private async Task WriteDisk(string url, byte[] data) {
        var sw = Stopwatch.StartNew();
        try {
            Directory.CreateDirectory(diskRoot);
            var (bin, urlPath) = DiskPaths(url);
            var tmp = bin + ".tmp";
            await Task.Run(() => {
                File.WriteAllBytes(tmp, data);
                if (File.Exists(bin)) File.Delete(bin);
                File.Move(tmp, bin);
                File.WriteAllText(urlPath, url);
            });
            PruneDisk();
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
