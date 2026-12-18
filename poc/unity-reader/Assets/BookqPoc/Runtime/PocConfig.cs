using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using UnityEngine;

public enum PerfPipelineMode {
    Stock,
    Optimized
}

/// Launch-argument driven configuration. Arguments use the same key/value
/// shape as the SwiftUI control: -serverURL <url> -perfPipeline stock|optimized.
public sealed class PocConfig {
    public string serverUrl = "http://127.0.0.1:8095";
    public string testToken = "";
    public PerfPipelineMode pipeline = PerfPipelineMode.Stock;
    public string scenario = "manual";
    public string cacheState = "unspecified";
    public string readerPath = "reader_stress/series/ch-01";
    public bool autoOpenReader;
    public string uploadUrl = "";
    public int run;
    public int targetFrameRate = 120;
    public int readerWidth = 1600;
    public int thumbWidth = 400;
    public int prefetchAhead = 8;
    public int prefetchBehind = 3;
    public int textureBudgetMiB = 384;
    public int diskCacheMiB = 512;
    public int concurrency = 0;
    public float perfDurationSec = 14f;
    public int managedLaunchArgCount;
    public int nativeLaunchArgCount;
    public string launchArgSource = "managed";
    // Runner-injected build configuration echo ("-buildConfiguration Release").
    // Combined with the compile-time developmentBuild fact in the artifact so a
    // Debug/-Onone artifact cannot pass strict validation as a Release measurement.
    public string buildConfiguration = "unspecified";

    public string Arm => pipeline == PerfPipelineMode.Optimized ? "unity-optimized" : "unity-parity";
    public bool DiskCacheEnabled => pipeline == PerfPipelineMode.Optimized;

#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")] private static extern IntPtr UnityLaunchArgsJoined();
    [DllImport("__Internal")] private static extern void UnityLaunchArgsFree(IntPtr ptr);

    private static string[] NativeLaunchArgs() {
        var ptr = UnityLaunchArgsJoined();
        if (ptr == IntPtr.Zero) return Array.Empty<string>();
        try {
            var joined = Marshal.PtrToStringUTF8(ptr) ?? "";
            return joined.Split('\n');
        } finally {
            UnityLaunchArgsFree(ptr);
        }
    }
#endif

    public static PocConfig FromCommandLine() {
        var cfg = new PocConfig();
        var args = Environment.GetCommandLineArgs();
        cfg.managedLaunchArgCount = args.Length;
#if UNITY_IOS && !UNITY_EDITOR
        // Unity iOS may expose only the executable path to managed code even
        // though devicectl passed scenario arguments. Prefer the native
        // NSProcessInfo copy whenever it contains more of the real argv.
        var nativeArgs = NativeLaunchArgs();
        cfg.nativeLaunchArgCount = nativeArgs.Length;
        if (nativeArgs.Length > args.Length) {
            args = nativeArgs;
            cfg.launchArgSource = "native";
        }
#endif
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (var i = 0; i < args.Length - 1; i++) {
            if (args[i].StartsWith("-", StringComparison.Ordinal)) {
                map[args[i].TrimStart('-')] = args[i + 1];
            }
        }
        string Value(params string[] names) {
            foreach (var name in names) {
                if (map.TryGetValue(name, out var v)) return v;
            }
            return null;
        }
        cfg.serverUrl = Value("serverURL", "serverUrl", "server") ?? cfg.serverUrl;
        cfg.buildConfiguration = Value("buildConfiguration", "buildConfig") ?? cfg.buildConfiguration;
        cfg.testToken = Value("testToken") ?? cfg.testToken;
        var pipeline = Value("perfPipeline", "pipeline");
        if (string.Equals(pipeline, "optimized", StringComparison.OrdinalIgnoreCase)) {
            cfg.pipeline = PerfPipelineMode.Optimized;
            cfg.concurrency = 4;
        }
        // Otherwise zero remains the recorded stock/parity contract value:
        // no explicit cap in ImagePipeline, not "start no requests".
        cfg.scenario = Value("perfScenario", "scenario") ?? cfg.scenario;
        cfg.cacheState = Value("perfCacheState", "cacheState") ?? cfg.cacheState;
        cfg.readerPath = Value("perfReaderPath", "readerPath") ?? cfg.readerPath;
        cfg.uploadUrl = Value("perfUploadURL", "perfUploadUrl", "uploadUrl") ?? cfg.uploadUrl;
        cfg.autoOpenReader = string.Equals(Value("perfAutoOpen", "autoOpenReader"), "1", StringComparison.OrdinalIgnoreCase)
            || string.Equals(Value("perfAutoOpen", "autoOpenReader"), "true", StringComparison.OrdinalIgnoreCase);
        if (int.TryParse(Value("perfRun", "run"), out var run)) cfg.run = run;
        if (int.TryParse(Value("targetFrameRate"), out var fps)) cfg.targetFrameRate = fps;
        if (float.TryParse(Value("perfDuration", "perfDurationSec"), out var dur)) cfg.perfDurationSec = dur;
        return cfg;
    }
}
