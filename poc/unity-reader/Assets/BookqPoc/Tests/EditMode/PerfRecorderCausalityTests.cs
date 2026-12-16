using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using NUnit.Framework;

/// Regression coverage for batch-drained display timestamps: a visibility or
/// settle mark must never be attached to a callback that was received before
/// the work that made the page ready.
public sealed class PerfRecorderCausalityTests {
    private static List<PerfRecorder.PerfEvent> Events(PerfRecorder perf) {
        var field = typeof(PerfRecorder).GetField("events", BindingFlags.NonPublic | BindingFlags.Instance);
        Assert.NotNull(field);
        return (List<PerfRecorder.PerfEvent>)field.GetValue(perf);
    }

    [Test]
    public void RenderablePageDoesNotFlushOntoPrecedingDisplaySample() {
        var perf = new PerfRecorder(new PocConfig());
        var queuedAround = perf.Now;
        perf.PageRenderable(7);

        perf.Frame(0.016f, queuedAround - 0.001);
        Assert.IsFalse(Events(perf).Any(e => e.name == "page-visible"), "pre-bind sample must not claim visibility");

        perf.Frame(0.016f, queuedAround + 0.001);
        var visible = Events(perf).Where(e => e.name == "page-visible").ToList();
        Assert.AreEqual(1, visible.Count);
        Assert.AreEqual(7, visible[0].index);
        Assert.AreEqual(queuedAround + 0.001, visible[0].t, 0.000001);
    }


    [Test]
    public void ProgrammaticInputUsesScheduledTimestamp() {
        var perf = new PerfRecorder(new PocConfig());
        var scheduled = perf.Now - 0.025;
        perf.Input("tap-forward", 3, 4, scheduled);
        var input = Events(perf).Single(e => e.name == "tap-forward");
        Assert.AreEqual(scheduled, input.t, 0.000001);
        Assert.AreEqual(3, input.index);
        Assert.AreEqual(4, input.target);
    }

    [Test]
    public void ReaderSettledDoesNotFlushOntoPrecedingDisplaySample() {
        var perf = new PerfRecorder(new PocConfig());
        var queuedAround = perf.Now;
        perf.Mark("reader-settled", 3);

        perf.Frame(0.016f, queuedAround - 0.001);
        Assert.IsFalse(Events(perf).Any(e => e.name == "reader-settled"), "pre-settle sample must not claim settlement");

        perf.Frame(0.016f, queuedAround + 0.001);
        var settled = Events(perf).Where(e => e.name == "reader-settled").ToList();
        Assert.AreEqual(1, settled.Count);
        Assert.AreEqual(3, settled[0].index);
        Assert.AreEqual(queuedAround + 0.001, settled[0].t, 0.000001);
    }
    [Test]
    public void MeasuredCounterBaselineStartsAtScenarioInputBurst() {
        var config = new PocConfig { scenario = "reader-tap" };
        var perf = new PerfRecorder(config);
        perf.Count("imageNetworkBytes", 100);
        perf.Input("open-reader");
        perf.Count("imageNetworkBytes", 25);
        var field = typeof(PerfRecorder).GetField("counterBaseline", BindingFlags.NonPublic | BindingFlags.Instance);
        Assert.NotNull(field);
        Assert.IsNull(field.GetValue(perf), "the automatic open must not baseline a tap scenario");

        perf.Input("programmatic-tap-burst");
        perf.Count("imageNetworkBytes", 50);
        var baseline = (Dictionary<string, double>)field.GetValue(perf);
        Assert.NotNull(baseline);
        Assert.AreEqual(125, baseline["imageNetworkBytes"], 0.000001);
    }

    [Test]
    public void FreezeStopsWorkloadCaptureButKeepsIntegrityFailures() {
        var perf = new PerfRecorder(new PocConfig());
        perf.Count("imageNetworkBytes", 100);
        perf.Freeze();

        perf.Count("imageNetworkBytes", 50);
        perf.Count("networkFailures", 1);
        perf.Mark("browse-scroll-sweeps-complete");
        perf.Frame(0.016f, perf.Now);

        var counterField = typeof(PerfRecorder).GetField("counters", BindingFlags.NonPublic | BindingFlags.Instance);
        var frameField = typeof(PerfRecorder).GetField("frames", BindingFlags.NonPublic | BindingFlags.Instance);
        Assert.NotNull(counterField);
        Assert.NotNull(frameField);
        var counters = (Dictionary<string, double>)counterField.GetValue(perf);
        var frames = (List<PerfRecorder.FrameSample>)frameField.GetValue(perf);
        Assert.AreEqual(100, counters["imageNetworkBytes"], 0.000001);
        Assert.AreEqual(1, counters["networkFailures"], 0.000001);
        Assert.IsFalse(Events(perf).Any(e => e.name == "browse-scroll-sweeps-complete"));
        Assert.IsEmpty(frames);
    }


}
