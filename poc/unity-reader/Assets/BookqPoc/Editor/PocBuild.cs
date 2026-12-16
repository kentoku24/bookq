using System;
using System.IO;
using System.Reflection;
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
        PlayerSettings.SetScriptingBackend(NamedBuildTarget.iOS, ScriptingImplementation.IL2CPP);
        PlayerSettings.iOS.appleDeveloperTeamID = "H3643W6HXA";
        PlayerSettings.colorSpace = ColorSpace.Linear;
        PlayerSettings.iOS.targetOSVersionString = "17.0";
        PlayerSettings.iOS.targetDevice = iOSTargetDevice.iPhoneAndiPad;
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
    }
}
