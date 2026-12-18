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

public sealed class PerfRecorderPositionHistoryTests {
    private static List<PerfRecorder.FrameSample> Frames(PerfRecorder perf) {
        var field = typeof(PerfRecorder).GetField("frames", BindingFlags.NonPublic | BindingFlags.Instance);
        Assert.NotNull(field);
        return (List<PerfRecorder.FrameSample>)field.GetValue(perf);
    }

    // The position sample lands at some unknown instant inside the RecordPosition
    // call, but always within [before, after] captured around it. Tests pick frame
    // timestamps relative to those bounds instead of absolute offsets, which keeps
    // them correct under any clock granularity.
    private static double SpinUntil(PerfRecorder perf, double target) {
        var spin = 0.0;
        while (perf.Now < target) spin += 1.0;
        return spin;
    }

    [Test]
    public void PositionLookupPicksLatestSampleAtOrBeforeFrameTime() {
        // Regression for the single-stamp design: native display samples drain
        // in batches, and stamping all of them with the position at drain time
        // misattributes pre-movement frames, corrupting stall measurement
        // exactly during the hitches it exists to detect.
        var perf = new PerfRecorder(new PocConfig());
        var before1 = perf.Now;
        perf.RecordPosition(4.0);
        var after1 = perf.Now;
        SpinUntil(perf, after1 + 0.02);
        var before2 = perf.Now;
        perf.RecordPosition(5.0);
        var after2 = perf.Now;
        SpinUntil(perf, after2 + 0.02);

        // Frame in the gap between the two samples must carry the first position.
        var gapMid = (after1 + before2) / 2.0;
        perf.Frame(0.016f, gapMid, gapMid);
        // Frame after the second sample must carry the second position.
        perf.Frame(0.016f, after2 + 0.01, after2 + 0.01);
        // Frame before any position sample must carry none.
        perf.Frame(0.016f, before1 - 0.01, before1 - 0.01);

        var frames = Frames(perf);
        Assert.AreEqual(4.0, frames[frames.Count - 3].pos ?? -1, 0.000001, "gap frame");
        Assert.AreEqual(5.0, frames[frames.Count - 2].pos ?? -1, 0.000001, "post-second-sample frame");
        Assert.IsNull(frames[frames.Count - 1].pos, "frame predating any position sample must not invent one");
    }

    [Test]
    public void BatchedDrainDoesNotBackdateLaterPositionOntoEarlierFrames() {
        // The exact failure mode of the old design: positions advance while a
        // hitch backlog accumulates, then one drain delivers several frames.
        // Each frame must be evaluated against the position current at its own
        // display timestamp, not the drain-time position.
        var perf = new PerfRecorder(new PocConfig());
        var before1 = perf.Now;
        perf.RecordPosition(1.0);
        var after1 = perf.Now;
        SpinUntil(perf, after1 + 0.02);
        var before2 = perf.Now;
        perf.RecordPosition(2.0);
        SpinUntil(perf, before2 + 0.02);

        // One batched drain: three frames, two from before the advance, one after.
        // In-gap frame times are fractions of the gap itself so they stay
        // strictly inside (after1, before2) regardless of how wide it is.
        var gap = before2 - after1;
        perf.Frame(0.016f, after1 + gap * 0.3, after1 + gap * 0.3);
        perf.Frame(0.016f, after1 + gap * 0.6, after1 + gap * 0.6);
        perf.Frame(0.016f, before2 + 0.01, before2 + 0.01);

        var frames = Frames(perf);
        Assert.AreEqual(1.0, frames[frames.Count - 3].pos ?? -1, 0.000001);
        Assert.AreEqual(1.0, frames[frames.Count - 2].pos ?? -1, 0.000001);
        Assert.AreEqual(2.0, frames[frames.Count - 1].pos ?? -1, 0.000001,
            "the post-advance frame is the only one that may carry the advanced position");
    }
}
