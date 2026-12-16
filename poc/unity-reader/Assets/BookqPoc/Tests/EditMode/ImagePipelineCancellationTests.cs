using System;
using System.Collections;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;
using NUnit.Framework;

/// Cancellation-domain regression coverage. A zero-waiter generation must be
/// detached even before its UnityWebRequest exists; otherwise a visible
/// re-entry can join a generation whose abort flag suppresses network fallback.
public sealed class ImagePipelineCancellationTests {
    private static IDictionary Inflight(ImagePipeline pipeline) {
        var field = typeof(ImagePipeline).GetField("inflight", BindingFlags.NonPublic | BindingFlags.Instance);
        Assert.NotNull(field);
        return (IDictionary)field.GetValue(pipeline);
    }

    private static ImagePipeline Pipeline() {
        var config = new PocConfig {
            pipeline = PerfPipelineMode.Optimized,
            concurrency = 1,
        };
        return new ImagePipeline(config, new PerfRecorder(config));
    }

    [Test]
    public async Task CancelledStartedRequestDetachesBeforeWebRequestAssignment() {
        var pipeline = Pipeline();
        var inflight = Inflight(pipeline);
        using var cts = new CancellationTokenSource();
        var load = pipeline.LoadAsync("http://127.0.0.1:9/cancellation-probe.jpg", 10, cts.Token);
        Assert.AreEqual(1, inflight.Count, "the first load should be registered before cancellation");

        cts.Cancel();
        try {
            _ = await load;
        } catch (OperationCanceledException) {
            // Expected consumer-facing cancellation. The assertion below is the
            // regression contract: the orphaned generation must not remain joinable.
        }
        Assert.AreEqual(0, inflight.Count, "zero-waiter generation stayed joinable in inflight");
    }

    [Test]
    public async Task PreCancelledRequestDoesNotEnqueueWork() {
        var pipeline = Pipeline();
        var inflight = Inflight(pipeline);
        using var cts = new CancellationTokenSource();
        cts.Cancel();
        var result = await pipeline.LoadAsync("http://127.0.0.1:9/pre-cancelled-probe.jpg", 10, cts.Token);
        Assert.IsNull(result);
        Assert.AreEqual(0, inflight.Count, "pre-cancelled consumer created pipeline work");
    }
}
