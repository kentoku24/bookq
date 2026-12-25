using System;
using System.Runtime.InteropServices;
using UnityEngine;

/// Reads CADisplayLink intervals on iOS so the Unity arm uses the same
/// measurement kernel as the SwiftUI control arm. Editor/player fallbacks
/// use Unity frame deltas and are marked as such in the report.
public sealed class VsyncBridge : IDisposable {
#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")] private static extern void UnityVsyncStart();
    [DllImport("__Internal")] private static extern int UnityVsyncRead([Out] double[] outIntervals, [Out] double[] outTimestamps, [Out] double[] outFrameTimestamps, int capacity);
    [DllImport("__Internal")] private static extern void UnityVsyncStop();
    [DllImport("__Internal")] private static extern ulong UnityPerfPhysFootprintBytes();
    [DllImport("__Internal")] private static extern int UnityDeviceThermalState();
    [DllImport("__Internal")] private static extern bool UnityDeviceLowPowerMode();
    [DllImport("__Internal")] private static extern int UnitySimulatorBuilt();
    [DllImport("__Internal")] private static extern int UnityMaxFramesPerSecond();
#endif

    /// Compile-time fact from the native plugin: true only when this player
    /// binary was compiled for the iOS simulator. Unity iOS simulator players
    /// are always development builds (documented platform constraint), so
    /// strict validation uses this to distinguish simulator harness artifacts
    /// from device measurement artifacts instead of rejecting development
    /// unconditionally. Editor and device players both report false here;
    /// only simulator players report true.
    public static bool SimulatorBuilt {
        get {
#if UNITY_IOS && !UNITY_EDITOR
            return UnitySimulatorBuilt() != 0;
#else
            return false;
#endif
        }
    }

    /// Hardware maximum frame rate (120 on ProMotion, 60 on fixed-refresh
    /// devices). Unlike Screen.currentResolution.refreshRateRatio this never
    /// drops opportunistically, so it is the correct missed-vsync deadline
    /// denominator. Editor fallback keeps tests hermetic.
    public static int MaxFramesPerSecond {
        get {
#if UNITY_IOS && !UNITY_EDITOR
            int v = UnityMaxFramesPerSecond();
            return v > 0 ? v : 60;
#else
            return 60;
#endif
        }
    }

    private readonly double[] buffer = new double[512];
    private readonly double[] timestamps = new double[512];
    private readonly double[] frameTimestampsBuffer = new double[512];
    private bool started;
    private double lastFallbackTime;

    public bool UsingNativeVsync { get; private set; }

    public void Start() {
#if UNITY_IOS && !UNITY_EDITOR
        UnityVsyncStart();
        UsingNativeVsync = true;
#else
        UsingNativeVsync = false;
#endif
        started = true;
        lastFallbackTime = Time.realtimeSinceStartupAsDouble;
    }

    /// Poll newly observed display intervals. dt values are seconds.
    public int Read(Span<float> destination, Span<double> timestampDestination, Span<double> frameTimestampDestination) {
        if (!started || destination.Length == 0 || timestampDestination.Length == 0 || frameTimestampDestination.Length == 0) return 0;
#if UNITY_IOS && !UNITY_EDITOR
        var n = UnityVsyncRead(buffer, timestamps, frameTimestampsBuffer,
            Math.Min(buffer.Length, Math.Min(destination.Length, Math.Min(timestampDestination.Length, frameTimestampDestination.Length))));
        for (var i = 0; i < n; i++) {
            destination[i] = (float)buffer[i];
            timestampDestination[i] = timestamps[i];
            frameTimestampDestination[i] = frameTimestampsBuffer[i];
        }
        return n;
#else
        var now = Time.realtimeSinceStartupAsDouble;
        var dt = now - lastFallbackTime;
        lastFallbackTime = now;
        if (dt <= 0) return 0;
        destination[0] = (float)dt;
        timestampDestination[0] = now;
        frameTimestampDestination[0] = now;
        return 1;
#endif
    }

    public void Dispose() {
#if UNITY_IOS && !UNITY_EDITOR
        if (started) UnityVsyncStop();
#endif
        started = false;
    }

    public static ulong PhysFootprintBytes() {
#if UNITY_IOS && !UNITY_EDITOR
        return UnityPerfPhysFootprintBytes();
#else
        return 0;
#endif
    }

    /// NSProcessInfo.thermalState (0 nominal … 3 critical); -1 off-device.
    public static int ThermalState() {
#if UNITY_IOS && !UNITY_EDITOR
        return UnityDeviceThermalState();
#else
        return -1;
#endif
    }

    /// NSProcessInfo.isLowPowerModeEnabled; false off-device.
    public static bool LowPowerMode() {
#if UNITY_IOS && !UNITY_EDITOR
        return UnityDeviceLowPowerMode();
#else
        return false;
#endif
    }
}
