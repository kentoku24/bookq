using System.Runtime.InteropServices;
using UnityEngine;

/// Conversion from iOS logical points (SwiftUI layout units) into the PoC's
/// orthographic world units. Scene world height is conventionally 10 units.
public static class LogicalUnits {
#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")] private static extern float UnityScreenLogicalHeight();
    [DllImport("__Internal")] private static extern float UnityScreenLogicalWidth();
#endif

    public static float ScreenWidthPoints {
        get {
#if UNITY_IOS && !UNITY_EDITOR
            var w = UnityScreenLogicalWidth();
            if (w > 1f) return w;
#endif
            return Mathf.Max(1, Screen.width);
        }
    }

    public static float ScreenHeightPoints {
        get {
#if UNITY_IOS && !UNITY_EDITOR
            var h = UnityScreenLogicalHeight();
            if (h > 1f) return h;
#endif
            return Mathf.Max(1, Screen.height);
        }
    }

    public static float PointsToWorld(float points, float worldHeight) {
        return points * worldHeight / ScreenHeightPoints;
    }

    public static float WorldToPoints(float worldUnits, float worldHeight) {
        return worldUnits / worldHeight * ScreenHeightPoints;
    }
}
