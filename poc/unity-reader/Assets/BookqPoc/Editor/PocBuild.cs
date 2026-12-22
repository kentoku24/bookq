using System;
using System.IO;
using System.Reflection;
using System.Text.RegularExpressions;
using UnityEditor;
using UnityEditor.Build;
using UnityEditor.Build.Reporting;
using UnityEditor.SceneManagement;
using UnityEngine;
using UnityEditor.iOS.Xcode;

public static class PocBuild {
    private const string ScenePath = "Assets/Scenes/PocScene.unity";
    private const string BundleId = "dev.bookq.unitypoc";

    public static void BuildIos() {
        ConfigureProject();
        EnsureScene();
        var output = Environment.GetEnvironmentVariable("BOOKQ_UNITY_XCODE_OUT");
        var args = Environment.GetCommandLineArgs();
        for (var i = 0; i < args.Length - 1; i++) {
            if ((args[i] == "-buildOutput" || args[i] == "--output") && !string.IsNullOrEmpty(args[i + 1])) {
                output = args[i + 1];
            }
        }
        if (string.IsNullOrEmpty(output)) output = Path.Combine(Directory.GetCurrentDirectory(), "Build/iOS");
        var options = new BuildPlayerOptions {
            scenes = new[] { ScenePath },
            locationPathName = output,
            target = BuildTarget.iOS,
            options = BuildOptions.None
        };
        var report = BuildPipeline.BuildPlayer(options);
        if (report.summary.result != BuildResult.Succeeded) {
            throw new Exception($"Unity iOS build failed: {report.summary.result}");
        }
        Debug.Log($"Unity iOS Xcode project written: {output}");
    }

    public static void ConfigureProject() {
        PlayerSettings.productName = "Bookq Unity PoC";
        PlayerSettings.companyName = "bookq";
        PlayerSettings.SetApplicationIdentifier(NamedBuildTarget.iOS, BundleId);
        // The perf fixture is served over plaintext LAN http on physical
        // devices. UnityWebRequest enforces a player-level cleartext block
        // *before* NSURLSession/ATS is consulted, throwing
        // "Insecure connection not allowed" at SendWebRequest time; the check
        // is baked into the player from this setting — editing the exported
        // plist afterwards does not lift it (verified on-device). Loopback is
        // exempt, which is why the simulator measurement never hit it. This
        // throwaway measurement binary never ships and carries only the
        // fixture test token.
        PlayerSettings.iOS.allowHTTPDownload = true;
        PlayerSettings.SetScriptingBackend(NamedBuildTarget.iOS, ScriptingImplementation.IL2CPP);
        PlayerSettings.iOS.appleDeveloperTeamID = "H3643W6HXA";
        PlayerSettings.colorSpace = ColorSpace.Linear;
        // Unity 6000.3 serializes metalFramebufferOnly but does not expose it
        // as a public compile-time property. Use reflection as with ProMotion;
        // the PoC never reads the backbuffer, so the write-only optimization is
        // production-appropriate rather than a renderer-specific cheat.
        var metalFramebufferOnly = typeof(PlayerSettings).GetProperty("metalFramebufferOnly", BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic);
        if (metalFramebufferOnly != null && metalFramebufferOnly.CanWrite) metalFramebufferOnly.SetValue(null, true);
        PlayerSettings.iOS.targetOSVersionString = "17.0";
        PlayerSettings.iOS.targetDevice = iOSTargetDevice.iPhoneAndiPad;
        // Device remains the authoritative default. Simulator exports are an
        // opt-in local sanity target for launch-argument/native-plugin smoke
        // checks; never infer the SDK from a previously mutated project file.
        var simulatorExport =
            string.Equals(Environment.GetEnvironmentVariable("BOOKQ_UNITY_IOS_SDK"), "simulator", StringComparison.OrdinalIgnoreCase);
        PlayerSettings.iOS.sdkVersion = simulatorExport ? iOSSdkVersion.SimulatorSDK : iOSSdkVersion.DeviceSDK;
        if (simulatorExport) {
            // Unity otherwise exports an x86_64-only simulator slice, which is
            // the wrong architecture for launch/native-plugin sanity on this
            // Apple Silicon measurement host. Device builds are unaffected.
            PlayerSettings.iOS.simulatorSdkArchitecture = AppleMobileArchitectureSimulator.ARM64;
        }
        PlayerSettings.iOS.appleEnableAutomaticSigning = true;
        PlayerSettings.iOS.applicationDisplayName = "BookqPoc";
        // appleEnableProMotion is intentionally internal in some Unity lines;
        // reflection keeps this setup compatible across patch versions.
        var iosType = typeof(PlayerSettings.iOS);
        foreach (var name in new[] { "appleEnableProMotion", "proMotionSupport", "enableProMotion" }) {
            var prop = iosType.GetProperty(name, BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic);
            if (prop != null && prop.CanWrite) {
                prop.SetValue(null, true);
                break;
            }
        }
        AssetDatabase.SaveAssets();
    }

    private static void EnsureScene() {
        Directory.CreateDirectory("Assets/Scenes");
        if (File.Exists(ScenePath)) return;
        var scene = EditorSceneManager.NewScene(NewSceneSetup.EmptyScene, NewSceneMode.Single);
        EditorSceneManager.SaveScene(scene, ScenePath);
        AssetDatabase.SaveAssets();
    }
}

/// ProMotion on iPhone requires the plist key in addition to Unity's target
/// frame rate. Keep this explicit and auditable rather than relying only on
/// a PlayerSettings checkbox whose serialization has changed across versions.
public sealed class PocIosPostprocess : IPostprocessBuildWithReport {
    public int callbackOrder => 1000;

    public void OnPostprocessBuild(BuildReport report) {
        if (report.summary.platform != BuildTarget.iOS) return;
        var plistPath = Path.Combine(report.summary.outputPath, "Info.plist");
        if (!File.Exists(plistPath)) return;
        var plist = new PlistDocument();
        plist.ReadFromFile(plistPath);
        plist.root.SetBoolean("CADisableMinimumFrameDurationOnPhone", true);
        // Orientation changes the reader from single pages to two-page spreads
        // and changes browse cell aspect/column geometry. Lock the throwaway
        // measurement player to portrait so this first comparison is not at
        // the mercy of how the physical phone happened to be held.
        foreach (var key in new[] {
            "UISupportedInterfaceOrientations",
            "UISupportedInterfaceOrientations~iphone",
            "UISupportedInterfaceOrientations~ipad",
        }) {
            if (plist.root.values.ContainsKey(key)) plist.root.values.Remove(key);
        }
        var orientations = plist.root.CreateArray("UISupportedInterfaceOrientations");
        orientations.AddString("UIInterfaceOrientationPortrait");
        var iphoneOrientations = plist.root.CreateArray("UISupportedInterfaceOrientations~iphone");
        iphoneOrientations.AddString("UIInterfaceOrientationPortrait");
        var ipadOrientations = plist.root.CreateArray("UISupportedInterfaceOrientations~ipad");
        ipadOrientations.AddString("UIInterfaceOrientationPortrait");
        // The physical-device perf fixture is exposed over a temporary LAN
        // loopback forwarder. iOS 17+ requires this explicit local-networking
        // relaxation for direct RFC1918 IP HTTP endpoints; it does not weaken
        // ATS for public hostnames.
        var ats = plist.root.values.ContainsKey("NSAppTransportSecurity")
            ? plist.root["NSAppTransportSecurity"].AsDict()
            : plist.root.CreateDict("NSAppTransportSecurity");
        ats.SetBoolean("NSAllowsLocalNetworking", true);
        // UnityWebRequest enforces its own cleartext policy in the player
        // *before* NSURLSession/ATS is even consulted, and that policy only
        // exempts loopback — which is why the simulator measurement worked
        // while the physical device failed fast with "Insecure connection not
        // allowed" despite identical plist contents. The player-level policy
        // is lifted only by NSAllowsArbitraryLoads. This is a throwaway
        // measurement binary that never ships and whose only credential is
        // the fixture test token, so the broad relaxation carries no
        // production-security implication here.
        ats.SetBoolean("NSAllowsArbitraryLoads", true);
        plist.root.SetString("NSLocalNetworkUsageDescription",
            "同じネットワーク上のbookqサーバーに接続するためにローカルネットワークを使用します。");
        plist.WriteToFile(plistPath);

        // Unity can emit a manual provisioning target attribute even when the
        // target build settings use automatic signing. Personal-team device
        // builds then fail before compiling with "requires a provisioning
        // profile". Flip only the generated throwaway project to Automatic.
        var projectPath = PBXProject.GetPBXProjectPath(report.summary.outputPath);
        if (File.Exists(projectPath)) {
            var projectText = File.ReadAllText(projectPath);
            projectText = projectText.Replace("ProvisioningStyle = Manual;", "ProvisioningStyle = Automatic;");
            File.WriteAllText(projectPath, projectText);
        }

        // Unity 6000.3 exposes Metal write-only backbuffer only in the
        // inspector's serialized UI state, not through a public/reflectable
        // PlayerSettings API. The exported ObjC++ bootstrap still queries the
        // player-native default at these two call sites. This throwaway PoC
        // never reads the backbuffer, so pin the generated measurement player
        // to the production-optimized path explicitly rather than letting the
        // conservative default handicap the Unity renderer.
        foreach (var relative in new[] {
            "Classes/UI/UnityView.mm",
            "Classes/Unity/DisplayManager.mm",
        }) {
            var path = Path.Combine(report.summary.outputPath, relative);
            if (!File.Exists(path)) continue;
            var text = File.ReadAllText(path);
            var patched = text.Replace("UnityMetalFramebufferOnly()", "1");
            if (relative.EndsWith("DisplayManager.mm", StringComparison.Ordinal)) {
                // The resize/recreate path in Unity 6000.3 is hard-coded back to
                // the conservative readable surface even when the initial main
                // surface was write-only. The fixed-orientation measurement PoC
                // never reads that surface; do not let a recreation silently
                // downgrade the renderer being evaluated.
                patched = Regex.Replace(
                    patched,
                    @"(\.metalFramebufferOnly\s*=\s*)0(\s*,)",
                    "${1}1$2");
            }
            if (patched == text) {
                Debug.LogWarning($"metalFramebufferOnly patch found no call sites in {relative}; inspect the Unity template before trusting device measurements");
            } else {
                File.WriteAllText(path, patched);
            }
        }
    }
}
