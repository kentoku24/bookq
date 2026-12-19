using System.Runtime.InteropServices;
using UnityEngine;

/// Device builds use CACurrentMediaTime so input/mark timestamps share the
/// exact clock epoch of CADisplayLink timestamps (and the SwiftUI harness).
/// Editor fallback only needs internal consistency.
public static class NativeClock {
#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")] private static extern double UnityVsyncNow();
#endif

    public static double Now() {
#if UNITY_IOS && !UNITY_EDITOR
        return UnityVsyncNow();
#else
        return Time.realtimeSinceStartupAsDouble;
#endif
    }
}
